module QuickHeadlines::Constants
  CONCURRENCY               =   4
  CACHE_RETENTION_HOURS     = 168
  CACHE_RETENTION_DAYS      = CACHE_RETENTION_HOURS // 24
  DB_SIZE_WARNING_THRESHOLD = 50 * 1024 * 1024
  DB_SIZE_HARD_LIMIT        = 100 * 1024 * 1024
  DB_VACUUM_THRESHOLD       = 10 * 1024 * 1024
  DB_TIME_FORMAT            = "%Y-%m-%d %H:%M:%S"

  HTTP_CONNECT_TIMEOUT     = 10
  HTTP_READ_TIMEOUT        = 30
  HTTP_WRITE_TIMEOUT       = 10
  WS_WRITE_TIMEOUT_SECONDS = 10
  FETCH_TIMEOUT_SECONDS    = 45
  # Whole-request ceiling per HTTP attempt (redirects + body), enforced by
  # the fetcher shard. Kept below FETCH_TIMEOUT_SECONDS so one attempt
  # finishes before the per-feed waiter gives up.
  HTTP_TOTAL_TIMEOUT     =  40
  MAX_REDIRECTS          =  10
  MAX_RETRIES            =   2
  MAX_BACKOFF_SECONDS    =  10
  MAX_CONNECTIONS        = 100
  MAX_CONNECTIONS_PER_IP =  10
  STALE_CONNECTION_AGE   = 120
  CONNECTION_QUEUE_SIZE  =  50

  SECONDS_PER_MINUTE      =  60
  CACHE_FRESHNESS_MINUTES =   5
  FETCH_BUFFER_ITEMS      =  50
  BROADCAST_TIMEOUT_MS    = 100

  AGGRESSIVE_CLEANUP_DAYS      =   3
  VERY_AGGRESSIVE_CLEANUP_DAYS =   1
  MIN_DB_SIZE_BYTES            = 100

  MAX_REQUEST_BODY_SIZE = 1_048_576

  MAX_PARALLEL_CLUSTERING    =   6
  CLUSTERING_TIMEOUT_SECONDS = 120
  FEED_FETCH_TIMEOUT_SECONDS = 300

  RATE_LIMITER_INSTANCE_TTL     = 3600
  RATE_LIMITER_CLEANUP_INTERVAL =   60

  FAVICON_MAX_SIZE           = 100 * 1024
  FAVICON_HASH_PREFIX_LENGTH = 16

  COLOR_CACHE_MAX_SIZE    = 100
  COLOR_CACHE_EXPIRY_DAYS =   1

  WEBSOCKET_CHANNEL_SIZE      = 50
  WEBSOCKET_HEARTBEAT_SECONDS = 30
  WEBSOCKET_SEND_TIMEOUT_MS   = 10

  CLUSTERING_INTERVAL   = 60.minutes
  CLEANUP_INTERVAL      = 6.hours
  WS_JANITOR_INTERVAL   = 5.minutes
  INITIAL_CLUSTER_DELAY = 30.seconds

  CACHE_ONE_YEAR = 31536000
  CACHE_ONE_HOUR =     3600

  PROXY_DEFAULT_MAX_BYTES = 2 * 1024 * 1024
  PROXY_MAX_ALLOWED_BYTES = 10_i64 * 1024 * 1024 # Hard ceiling to prevent abuse

  SQLITE_BUSY_TIMEOUT_MS = 30000

  NORMALIZE_BATCH_SIZE = 500
  MAX_FEED_ITEMS_LOAD  = 100
  DB_MAX_POOL_SIZE     =   4
  # WAL checkpoint threshold - smaller value = more frequent checkpoints = less WAL growth
  WAL_AUTOCHECKPOINT_PAGES = 1000

  # Network ports
  HTTP_PORT  =  80
  HTTPS_PORT = 443

  # Controller cache TTLs (seconds)
  API_CACHE_TTL_SECONDS      = 600
  TIMELINE_CACHE_TTL_SECONDS = 360

  # Pagination
  DEFAULT_FEED_MORE_LIMIT = 30
  BATCH_INSERT_SIZE       = 50

  # Storage sizes
  BYTES_PER_KB     = 1024
  BUFFER_SIZE      = 8192
  MAX_FAVICON_HASH = 4096

  # Clustering
  LSH_BANDS = 16

  # Private IP ranges (CGNAT)
  CGNAT_OCTET_START    = 100
  CGNAT_RANGE_MIN_BITS =  64
  CGNAT_RANGE_MAX_BITS = 127
  PRIVATE_172_PREFIX   = 172
  PRIVATE_172_MIN_BITS =  16
  PRIVATE_172_MAX_BITS =  31

  # A refresh that runs longer than refresh_interval * this is cancelled.
  OUTER_TIMEOUT_MULTIPLIER = 1.5
  # Consecutive cycles skipped because a cancelled worker has not exited
  # before the process exits (only when WATCHDOG_ESCALATE_EXIT is set).
  STUCK_WORKER_EXIT_AFTER_SKIPS = 3
  # Abandoned-but-still-running refresh workers tolerated before the
  # supervisor stops starting new ones.
  MAX_ABANDONED_WORKERS = 2

  # Color cache
  COLOR_CACHE_MAX_ENTRIES = 24

  CLUSTER_TITLE_TRUNCATE_LENGTH = 50

  ALLOWED_PROXY_DOMAINS = {
    "i.imgur.com",
    "pbs.twimg.com",
    "avatars.githubusercontent.com",
    "lh3.googleusercontent.com",
    "i.pravatar.cc",
    "images.unsplash.com",
    "fastly.picsum.photos",
  }

  # Exit the process (for an external supervisor to restart it) when a
  # refresh worker is wedged. Opt-in via QUICKHEADLINES_WATCHDOG_EXIT_ON_FAIL=true.
  WATCHDOG_ESCALATE_EXIT = if ENV["QUICKHEADLINES_WATCHDOG_EXIT_ON_FAIL"]? && ENV["QUICKHEADLINES_WATCHDOG_EXIT_ON_FAIL"] == "true"
                             true
                           else
                             false
                           end
end
