require "log"
require "../config"
require "../models"
require "../constants"
require "./feed_fetcher"
require "./monitoring"
require "./semaphore_pool"
require "../services/fiber_tracker"

# Per-feed concurrent fetch logic used by the refresh loop.
#
# Splits the "what to fetch" strategy (`feed_fetcher.cr`) from the
# "how to fetch concurrently" mechanism (this file). Owns:
# - The per-feed fiber spawn + per-feed timeout + fallback policy
# - The channel-based fan-in and the overall refresh timeout
# - The "best available feed" resolution (fresh-good > stale-good >
#   fresh-bad > stale-bad > synthetic error) used by `refresh_all` and
#   the tab builder
#
# The semaphore that gates the number of in-flight fetches is passed
# in as a `SemaphorePool` instance (see `semaphore_pool.cr`) so the
# module owns no global state.
module RefreshLoop
  module FeedFetcherConcurrent
    # Default ceiling on the wall-clock time spent in `fetch_all`. Callers
    # pass a smaller budget when the supervisor's own timeout is shorter.
    OVERALL_FETCH_TIMEOUT = 10.minutes

    # Fetches that timed out from the caller's view but whose fiber is still
    # running (holding its pool permit). The fetcher's total request timeout
    # bounds how long each one can live; a growing count means something
    # other than HTTP (e.g. parsing) is hanging.
    @@abandoned = Atomic(Int32).new(0)

    def self.abandoned_count : Int32
      @@abandoned.get
    end

    # Fans out one fiber per feed and collects results until every feed has
    # reported, `overall_timeout` elapses, or `cancel_ch` fires (which raises
    # `RefreshLoop::CancelError`). Feeds that never get a pool slot before
    # the overall deadline fall back to cached data.
    def self.fetch_all(
      all_configs : Hash(String, Feed),
      existing_data : Hash(String, FeedData),
      config : Config,
      semaphore : SemaphorePool,
      cancel_ch : Channel(Nil)? = nil,
      overall_timeout : Time::Span = OVERALL_FETCH_TIMEOUT,
    ) : Hash(String, FeedData)
      channel = Channel(FeedData?).new(all_configs.size)
      # Closed when fetch_all returns, so fibers still queued for a slot stop
      # waiting instead of starting fetches nobody will read.
      done = Channel(Nil).new
      deadline = Time.instant + overall_timeout
      feed_index = 0
      all_configs.each_value do |feed|
        current_index = feed_index
        feed_index += 1
        previous_feed_data = existing_data[feed.url]?
        RefreshLoop::FiberTracker.tracked_spawn("feed_fetch_outer_#{current_index}") do
          fetch_one(feed, config, previous_feed_data, channel, current_index, semaphore, deadline, done)
        end
        Fiber.yield
      end

      fetched_map = {} of String => FeedData
      completed = 0
      total_feeds = all_configs.size
      never_cancel = Channel(Nil).new

      begin
        # Loop on real completions, bounded only by the overall deadline. A
        # `select` timeout is just a wake-up to re-check the deadline; it
        # must not count as a completed feed.
        while completed < total_feeds
          remaining = deadline - Time.instant
          break if remaining <= Time::Span.zero

          select
          when feed_data = channel.receive?
            if feed_data
              fetched_map[feed_data.url] = feed_data
            elsif config.debug?
              Log.for("quickheadlines.feed").warn { "fetch_all: failed to fetch feed" }
            end
            completed += 1
          when (cancel_ch || never_cancel).receive?
            raise CancelError.new
          when timeout(remaining.clamp(100.milliseconds, 10.seconds))
            # wake up and re-check the overall deadline
          end
        end
      ensure
        done.close
        channel.close
      end

      if completed < total_feeds
        Log.for("quickheadlines.feed").warn { "fetch_all: fetched #{completed}/#{total_feeds} feeds" }
      end
      if (abandoned = abandoned_count) > 0
        Log.for("quickheadlines.feed").warn { "fetch_all: #{abandoned} timed-out fetches still running" }
      end
      fetched_map
    end

    # Resolve the best available data for a feed.
    # Priority: any good value (fetched first, then existing) >
    # any bad value (fetched first, then existing) > synthetic
    # error. In other words: prefer a known-good value; if
    # neither is good, take whatever we have; build an error only
    # when both fetched and existing are nil. Freshness does not
    # matter — the order is "fetched before existing" within each
    # tier because fetched carries the most recent signal.
    def self.best_available_feed(feed : Feed, fetched : FeedData?, existing : FeedData?) : FeedData
      return fetched if fetched && !fetched.failed?
      return existing if existing && !existing.failed?
      fetched || existing || FeedFetcher.instance.build_error_feed(feed, "Failed to fetch")
    end

    private def self.fetch_one(
      feed : Feed,
      config : Config,
      previous_feed_data : FeedData?,
      channel : Channel(FeedData?),
      index : Int32,
      semaphore : SemaphorePool,
      deadline : Time::Instant,
      done : Channel(Nil),
    ) : Nil
      begin
        RefreshLoop::Monitoring.feed_fetch_started
        result = fetch_one_with_timeout(feed, config, previous_feed_data, index, semaphore, deadline, done)
        begin
          channel.send(result)
        rescue Channel::ClosedError
        end
      rescue ex : Exception
        Log.for("quickheadlines.feed").error(exception: ex) { "fetch_one: error fetching #{feed.url}" }
        fallback = fallback_feed(feed, previous_feed_data, "Error: #{ex.class}", "fetch_one: using cached data after outer error")
        begin
          channel.send(fallback)
        rescue Channel::ClosedError
        end
      ensure
        RefreshLoop::Monitoring.feed_fetch_completed
      end
    end

    private def self.fetch_one_with_timeout(
      feed : Feed,
      config : Config,
      previous_feed_data : FeedData?,
      index : Int32,
      semaphore : SemaphorePool,
      overall_deadline : Time::Instant,
      done : Channel(Nil),
    ) : FeedData
      timeout_seconds = QuickHeadlines::Constants::FETCH_TIMEOUT_SECONDS

      # Waiting for a slot is bounded by the refresh's overall deadline, not
      # the per-feed timeout: with N feeds and CONCURRENCY slots, late feeds
      # legitimately queue for a while and must not be starved every cycle.
      slot_wait = {overall_deadline - Time.instant, Time::Span.zero}.max
      permit = semaphore.acquire?(slot_wait, done)
      unless permit
        Log.for("quickheadlines.feed").warn { "fetch_one_with_timeout: no fetch slot for #{feed.url} before the refresh deadline" }
        return fallback_feed(feed, previous_feed_data, "Error: No fetch slot before refresh deadline", "fetch_one_with_timeout")
      end

      # Buffered channel (size 1) so the inner fiber never blocks on send()
      # after the waiter gave up.
      result_channel = Channel(FeedData?).new(1)
      # 0 = running, 1 = finished, 2 = abandoned by the waiter.
      state = Atomic(Int32).new(0)

      # The inner fiber owns the permit and releases it only when the fetch
      # really ends, so in-flight requests never exceed the pool size. The
      # fetcher's total request timeout bounds how long that can take.
      RefreshLoop::FiberTracker.tracked_spawn("feed_fetch_inner_#{index}") do
        fetch_result = FeedFetcher.fetch(feed, config.item_limit, config.db_fetch_limit, previous_feed_data)
        result_channel.send(fetch_result)
      rescue Channel::ClosedError
        # The waiter timed out and closed the channel; result unwanted.
      rescue ex : Exception
        Log.for("quickheadlines.feed").error(exception: ex) { "Fetch failed for #{feed.url}" }
        begin
          result_channel.send(nil)
        rescue Channel::ClosedError
        end
      ensure
        permit.release
        @@abandoned.sub(1) if state.swap(1) == 2
      end

      # The per-feed timer starts only once the fetch actually has a slot.
      select
      when value = result_channel.receive?
        return value || fallback_feed(feed, previous_feed_data, "Error: Fetch failed or nil", "fetch_one_with_timeout")
      when timeout(timeout_seconds.seconds)
        # Count first so the fiber's ensure can never decrement before us;
        # undo if the fetch finished in the gap.
        @@abandoned.add(1)
        @@abandoned.sub(1) unless state.compare_and_set(0, 2)[1]
        result_channel.close
      end

      Log.for("quickheadlines.feed").warn { "fetch_one_with_timeout: feed #{feed.url} timed out after #{timeout_seconds}s" }
      fallback_feed(feed, previous_feed_data, "Error: Fetch timeout after #{timeout_seconds}s", "fetch_one_with_timeout")
    end

    # Returns previous FeedData if it exists and is not a failed feed,
    # otherwise builds a synthetic error feed. Used by all per-feed
    # fallback paths (timeout, exception, nil result, outer error) so the
    # "use cached, else build error" policy lives in exactly one place.
    private def self.fallback_feed(feed : Feed, previous : FeedData?, error_message : String, context : String) : FeedData
      if previous && !previous.failed?
        Log.for("quickheadlines.feed").info { "#{context}: using cached data for #{feed.url}" }
        previous
      else
        FeedFetcher.instance.build_error_feed(feed, error_message)
      end
    end
  end
end
