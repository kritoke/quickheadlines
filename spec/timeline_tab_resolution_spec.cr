require "./spec_helper"
require "../src/controllers/timeline_controller"

describe "TimelineController.resolve_feed_urls" do
  config = Config.from_yaml(<<-YAML)
    cache_dir: /tmp
    feeds:
      - title: Top
        url: http://top.test/rss
    tabs:
      - name: Tech
        feeds:
          - title: A
            url: http://a.test/rss
      - name: Empty
        feeds: []
    YAML
  resolve = ->(tab : String?) { QuickHeadlines::Controllers::TimelineController.resolve_feed_urls(config, tab) }

  it "returns nil (no filter) for no tab or 'all'" do
    resolve.call(nil).should be_nil
    resolve.call("All").should be_nil
  end

  it "returns the tab's configured feeds, case-insensitively" do
    resolve.call("tech").should eq ["http://a.test/rss"]
  end

  it "returns an empty list (not 'all feeds') for an empty or unknown tab" do
    resolve.call("Empty").should eq [] of String
    resolve.call("Nope").should eq [] of String
  end

  it "accepts a configured feed URL as a single-feed tab" do
    resolve.call("http://top.test/rss").should eq ["http://top.test/rss"]
  end
end
