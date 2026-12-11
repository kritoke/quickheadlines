require "./api_base_controller"
require "../fetcher/refresh_loop"

class QuickHeadlines::Controllers::TimelineController < QuickHeadlines::Controllers::ApiBaseController
  @[ARTA::Get(path: "/api/timeline")]
  def timeline(request : AHTTP::Request) : QuickHeadlines::DTOs::TimelinePageResponse
    check_rate_limit!(request, "api_timeline", QuickHeadlines::Constants::TIMELINE_CACHE_TTL_SECONDS, 60)

    # Capture config once to avoid race condition from config reloading mid-request
    config = StateStore.config
    default_limit = config.try(&.db_fetch_limit) || 500
    default_days = (config.try(&.cache_retention_hours) || 168) / 24
    limit = validate_limit(request.query_params["limit"]?, default_limit, max: 1000)
    offset = validate_offset(request.query_params["offset"]?)
    days = validate_days(request.query_params["days"]?, default_days.to_i32)
    tab = request.query_params["tab"]?

    allowed_feed_urls = self.class.resolve_feed_urls(config, tab)
    if allowed_feed_urls && allowed_feed_urls.empty?
      # A tab that resolves to no feeds has an empty timeline; an empty
      # filter would otherwise mean "all feeds".
      return QuickHeadlines::DTOs::TimelinePageResponse.new(
        items: [] of QuickHeadlines::DTOs::TimelineItemResponse,
        has_more: false,
        total_count: 0,
        clustering: StateStore.clustering?
      )
    end

    story_repo = QuickHeadlines::Repositories::StoryRepository.new(@db_service)
    result = QuickHeadlines::Services::StoryService.get_timeline(
      story_repo,
      limit,
      offset,
      days,
      allowed_feed_urls || [] of String
    )

    QuickHeadlines::DTOs::TimelinePageResponse.new(
      items: result.items,
      has_more: result.has_more?,
      total_count: result.total_count,
      clustering: StateStore.clustering?
    )
  end

  # nil = no filter (all feeds); otherwise the feed URLs of the tab, which
  # may be empty. Tab membership comes from the config, the source of
  # truth, so it does not depend on what the refresh or cache has loaded.
  # A feed URL is also accepted as a single-feed "tab".
  def self.resolve_feed_urls(config : Config?, tab : String?) : Array(String)?
    return unless tab && tab.downcase != "all"
    return [] of String unless config

    if tab_config = config.tabs.find { |cfg_tab| cfg_tab.name.downcase == tab.downcase }
      return tab_config.feeds.map(&.url)
    end
    config.all_feed_urls.includes?(tab) ? [tab] : [] of String
  end
end
