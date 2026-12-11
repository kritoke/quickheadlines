require "./spec_helper"

private def make_feed(i : Int32) : Feed
  Feed.from_yaml("title: F#{i}\nurl: http://pool#{i}.test/rss\n")
end

private def ok_data(feed : Feed) : FeedData
  FeedData.new(title: feed.title, url: feed.url, site_link: feed.url, header_color: nil, header_text_color: nil, items: [] of Item)
end

private def pool_config : Config
  Config.from_yaml("cache_dir: #{Dir.tempdir}\nitem_limit: 5\ndb_fetch_limit: 50\n")
end

describe "FeedFetcherConcurrent.fetch_all pool behaviour" do
  it "fetches every queued feed and never exceeds the pool size" do
    in_flight = Atomic(Int32).new(0)
    peak = Atomic(Int32).new(0)
    FeedFetcher.fetch_override = ->(feed : Feed, _l : Int32, _d : Int32, _p : FeedData?) do
      now = in_flight.add(1) + 1
      peak.max(now)
      sleep 50.milliseconds
      in_flight.sub(1)
      ok_data(feed)
    end
    begin
      feeds = (0...12).map { |i| make_feed(i) }.index_by(&.url)
      result = RefreshLoop::FeedFetcherConcurrent.fetch_all(feeds, {} of String => FeedData, pool_config, RefreshLoop::SemaphorePool.new(2))
      result.size.should eq 12
      result.values.none?(&.failed?).should be_true
      peak.get.should be <= 2
    ensure
      FeedFetcher.fetch_override = nil
    end
  end

  it "falls back for feeds that get no slot before the overall deadline" do
    FeedFetcher.fetch_override = ->(feed : Feed, _l : Int32, _d : Int32, _p : FeedData?) do
      sleep 400.milliseconds
      ok_data(feed)
    end
    begin
      feeds = (0...3).map { |i| make_feed(i) }.index_by(&.url)
      result = RefreshLoop::FeedFetcherConcurrent.fetch_all(feeds, {} of String => FeedData, pool_config, RefreshLoop::SemaphorePool.new(1), nil, 1.second)
      result.values.count { |feed_data| !feed_data.failed? }.should be >= 1
    ensure
      FeedFetcher.fetch_override = nil
    end
  end

  it "raises CancelError when the supervisor cancels mid-fetch" do
    FeedFetcher.fetch_override = ->(feed : Feed, _l : Int32, _d : Int32, _p : FeedData?) do
      sleep 2.seconds
      ok_data(feed)
    end
    begin
      feeds = {make_feed(0).url => make_feed(0)}
      cancel = Channel(Nil).new(1)
      spawn { sleep 100.milliseconds; cancel.send(nil) }
      started = Time.instant
      expect_raises(RefreshLoop::CancelError) do
        RefreshLoop::FeedFetcherConcurrent.fetch_all(feeds, {} of String => FeedData, pool_config, RefreshLoop::SemaphorePool.new(1), cancel)
      end
      (Time.instant - started).should be < 1.second
    ensure
      FeedFetcher.fetch_override = nil
    end
  end
end

describe "RefreshLoop.fetch_budget" do
  it "is capped by the supervisor's outer timeout for short refresh intervals" do
    config = Config.from_yaml("cache_dir: #{Dir.tempdir}\nrefresh_minutes: 2\n")
    RefreshLoop.fetch_budget(config).should be < RefreshLoop::FeedFetcherConcurrent::OVERALL_FETCH_TIMEOUT
  end
end
