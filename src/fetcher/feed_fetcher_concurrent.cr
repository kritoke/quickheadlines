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
    # Hard ceiling on the wall-clock time spent in `fetch_all`. If the
    # fan-in channel does not produce a result for every feed inside
    # this window, `fetch_all` returns what it has and logs a warning.
    OVERALL_FETCH_TIMEOUT = 10.minutes

    def self.fetch_all(
      all_configs : Hash(String, Feed),
      existing_data : Hash(String, FeedData),
      config : Config,
      semaphore : SemaphorePool,
    ) : Hash(String, FeedData)
      channel = Channel(FeedData?).new(all_configs.size)
      feed_index = 0
      all_configs.each_value do |feed|
        current_index = feed_index
        feed_index += 1
        previous_feed_data = existing_data[feed.url]?
        RefreshLoop::FiberTracker.tracked_spawn("feed_fetch_outer_#{current_index}") do
          fetch_one(feed, config, previous_feed_data, channel, current_index, semaphore)
        end
        Fiber.yield
      end

      fetched_map = {} of String => FeedData
      completed = 0
      total_feeds = all_configs.size

      end_time = Time.utc + OVERALL_FETCH_TIMEOUT
      # Loop on real completions, bounded only by the overall deadline. A
      # `select` timeout is just a wake-up to re-check the deadline; it must
      # not count as a completed feed.
      while completed < total_feeds
        remaining = (end_time - Time.utc).total_seconds
        break if remaining <= 0

        select
        when feed_data = channel.receive?
          if feed_data
            fetched_map[feed_data.url] = feed_data
          elsif config.debug?
            Log.for("quickheadlines.feed").warn { "fetch_all: failed to fetch feed" }
          end
          completed += 1
        when timeout(remaining.clamp(0.1, 10.0).seconds)
          # wake up and re-check the overall deadline
        end
      end

      if completed < total_feeds
        Log.for("quickheadlines.feed").warn { "fetch_all: fetched #{completed}/#{total_feeds} feeds" }
      end
      channel.close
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
    ) : Nil
      begin
        RefreshLoop::Monitoring.feed_fetch_started
        result = fetch_one_with_timeout(feed, config, previous_feed_data, index, semaphore)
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
    ) : FeedData
      timeout_seconds = QuickHeadlines::Constants::FETCH_TIMEOUT_SECONDS

      # Buffered channel (size 1) prevents inner fiber from blocking on send()
      # after timeout. Without buffering, the fiber would block forever waiting
      # for a receiver that already returned.
      result_channel = Channel(FeedData?).new(1)

      # The whole per-feed budget covers waiting for a fetch slot too, so a
      # saturated pool can never block a feed (and the refresh) indefinitely.
      deadline = Time.instant + timeout_seconds.seconds
      permit = semaphore.acquire?(timeout_seconds.seconds)
      unless permit
        Log.for("quickheadlines.feed").warn { "fetch_one_with_timeout: no fetch slot free for #{feed.url} within #{timeout_seconds}s" }
        return fallback_feed(feed, previous_feed_data, "Error: No fetch slot within #{timeout_seconds}s", "fetch_one_with_timeout")
      end

      RefreshLoop::FiberTracker.tracked_spawn("feed_fetch_inner_#{index}") do
        fetch_result = FeedFetcher.fetch(feed, config.item_limit, config.db_fetch_limit, previous_feed_data)
        result_channel.send(fetch_result)
      rescue Channel::ClosedError
        # The outer fiber already closed the channel (per-feed timeout, or
        # fetch_all finished); the result is no longer wanted. Not a failure.
      rescue ex : Exception
        Log.for("quickheadlines.feed").error(exception: ex) { "Fetch failed for #{feed.url}" }
        begin
          result_channel.send(nil)
        rescue Channel::ClosedError
        end
      ensure
        permit.release
      end

      timed_out = false
      channel_result = nil
      remaining = {deadline - Time.instant, 0.seconds}.max

      select
      when value = result_channel.receive?
        channel_result = value
      when timeout(remaining)
        timed_out = true
        result_channel.close
        # The hung fetch keeps running, but its slot goes back to the pool
        # (Permit#release is idempotent, so its own release later is a no-op).
        permit.release
      end

      if timed_out
        Log.for("quickheadlines.feed").warn { "fetch_one_with_timeout: feed #{feed.url} timed out after #{timeout_seconds}s" }
        fallback_feed(feed, previous_feed_data, "Error: Fetch timeout after #{timeout_seconds}s", "fetch_one_with_timeout")
      elsif channel_result
        channel_result
      else
        fallback_feed(feed, previous_feed_data, "Error: Fetch failed or nil", "fetch_one_with_timeout")
      end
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
