require "openssl"
require "file_utils"
require "base64"
require "http/client"
require "./utils"
require "./storage/cache_utils"
require "./infrastructure/actor"
require "./net/safe_http"

# FaviconActor — manages saving and serving favicons as static files.
#
# All file I/O is serialized through the actor mailbox. This eliminates
# race conditions where concurrent save_favicon calls could write to
# the same file simultaneously (e.g., Google fallback for tiny favicons).
#
# Network I/O never runs inside the actor: downloads happen in the
# caller's fiber via SafeHttp (bounded by DOWNLOAD_SLOTS), and only the
# resulting bytes are sent to the actor. A slow favicon host therefore
# cannot stall lookups for every other favicon.
#
class FaviconActor < Actor
  POSSIBLE_EXTENSIONS = {"png", "jpg", "jpeg", "ico", "svg", "webp"}

  # Absolute minimum size for any favicon. Files smaller than this are
  # almost certainly broken/empty responses (a valid ICO header is at
  # least 22 bytes, a valid PNG signature is 8 bytes, etc.). Below this
  # threshold we still fall back to Google.
  FAVICON_ABSOLUTE_MIN = 100

  # =========================================================================
  # Messages
  # =========================================================================

  # Call messages (request-reply) — file I/O only
  def_call store_favicon(url : String, image_data : Bytes, content_type : String), String?
  def_call replace_favicon(url : String, original_path : String, image_data : Bytes, content_type : String), String?

  def_call get_or_fetch(url : String), String?

  # Cast messages (fire-and-forget)
  def_cast init_storage

  # =========================================================================
  # Actor state
  # =========================================================================

  # Concurrent favicon downloads across all callers.
  DOWNLOAD_SLOTS   = 4
  DOWNLOAD_TIMEOUT = 15.seconds
  MAX_REDIRECTS    = 3
  FETCH_HEADERS    = HTTP::Headers{"User-Agent" => "Mozilla/5.0 (compatible; QuickHeadlines/1.0)"}
  @@download_slots : Channel(Nil) = begin
    slots = Channel(Nil).new(DOWNLOAD_SLOTS)
    DOWNLOAD_SLOTS.times { slots.send(nil) }
    slots
  end

  @favicon_dir : String
  @initialized : Bool = false

  def initialize(@name : String = "FaviconActor")
    super(@name, mailbox_size: 100)
    @favicon_dir = compute_favicon_dir
  end

  private def compute_favicon_dir : String
    File.join(QuickHeadlines::CacheUtils.get_cache_dir(nil), "favicons")
  end

  # Class-level accessor — instance must be created and wired by AppBootstrap.
  @@instance : FaviconActor?

  def self.instance : FaviconActor
    @@instance || raise "FaviconActor not initialized. AppBootstrap must create and set FaviconActor.instance=."
  end

  def self.instance? : FaviconActor?
    @@instance
  end

  def self.instance=(value : FaviconActor)
    @@instance = value
  end

  def self.reset : Nil
    if inst = @@instance
      inst.shutdown rescue nil
    end
    @@instance = nil
  end

  # =========================================================================
  # Public API — runs in the caller's fiber
  # =========================================================================

  # Download a favicon and save it. Returns the local "/favicons/..." path.
  def fetch_and_save(url : String) : String?
    return unless url.starts_with?("http")
    response = FaviconActor.download(url)
    return unless response
    save_favicon(url, response.body, response.content_type || "image/png")
  end

  # Save favicon bytes; if they look broken, try Google's favicon service
  # and keep that instead only when it is strictly larger.
  def save_favicon(url : String, image_data : Bytes, content_type : String) : String?
    saved = store_favicon(url, image_data, content_type)
    return saved unless saved
    ext = FaviconActor.extension_from_content_type(content_type)
    return saved unless FaviconActor.needs_fallback?(image_data, ext)

    Log.for("quickheadlines.storage").debug { "Tiny favicon (#{image_data.size} bytes) for #{url}, trying Google fallback" }
    domain = FaviconActor.extract_domain_from_url(url)
    return saved unless domain
    google = FaviconActor.download("https://www.google.com/s2/favicons?domain=#{URI.encode_www_form(domain)}&sz=128")
    return saved unless google
    # Don't replace a real favicon with a smaller or equal-sized response:
    # Google often returns a ~100-300 byte stub PNG when it has no icon.
    if google.body.size <= image_data.size
      Log.for("quickheadlines.storage").debug { "Google fallback (#{google.body.size}B) not better than original (#{image_data.size}B), keeping original" }
      return saved
    end
    replace_favicon(url, saved, google.body, google.content_type || "image/png") || saved
  end

  # Bounded, SSRF-safe GET for favicon bytes. nil on any failure.
  def self.download(url : String) : SafeHttp::Response?
    @@download_slots.receive
    begin
      response = SafeHttp.get(url, QuickHeadlines::Constants::FAVICON_MAX_SIZE.to_i64,
        headers: FETCH_HEADERS, max_redirects: MAX_REDIRECTS, total: DOWNLOAD_TIMEOUT)
      response.success? ? response : nil
    ensure
      @@download_slots.send(nil)
    end
  rescue ex : SafeHttp::Error | URI::Error | Socket::Error | IO::Error | OpenSSL::Error
    Log.for("quickheadlines.storage").debug { "Favicon download failed for #{url}: #{ex.class}: #{ex.message}" }
    nil
  end

  # =========================================================================
  # Pure functions — no state, can be called directly
  # =========================================================================

  def self.favicon_dir : String
    instance.@favicon_dir
  end

  def self.disk_path(db_path : String) : String?
    disk_path_in(favicon_dir, db_path)
  end

  def self.disk_path_in(dir : String, db_path : String) : String?
    return unless db_path.starts_with?("/favicons/")
    filename = db_path.lchop("/favicons/")
    return if filename.includes?('/') || filename.includes?("..")
    File.join(dir, filename)
  end

  def self.favicon_hash_for_url(url : String) : String
    hash_input = url.size > QuickHeadlines::Constants::MAX_FAVICON_HASH ? url[0..QuickHeadlines::Constants::MAX_FAVICON_HASH] : url
    OpenSSL::Digest.new("SHA256").update(hash_input).final.hexstring
  end

  def self.favicon_filename(hash : String, ext : String) : String
    "#{hash[0...QuickHeadlines::Constants::FAVICON_HASH_PREFIX_LENGTH]}.#{ext}"
  end

  def self.valid_image_data?(data : Bytes) : Bool
    return false if data.size < 4
    str_start = String.new(data[0..Math.min(data.size - 1, 100)]).downcase
    if str_start.starts_with?("<?xml") || str_start.starts_with?("<html") || str_start.starts_with?("<!doctype")
      return false unless String.new(data).downcase.includes?("<svg")
    end

    case data[0]
    when 0x89
      data.size >= 8 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 && data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A
    when 0xFF
      data.size >= 3 && data[1] == 0xD8 && data[2] == 0xFF
    when 0x00
      (data.size >= 4 && data[1] == 0x00 && data[2] == 0x01 && data[3] == 0x00) ||
        (data.size >= 4 && data[1] == 0x00 && data[2] == 0x02 && data[3] == 0x00)
    when 0x52
      data.size >= 12 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46 && data[8] == 0x57 && data[9] == 0x45 && data[10] == 0x42 && data[11] == 0x50
    else
      str_start.includes?("<svg")
    end
  end

  # Parse ICO header to extract frame count and the largest dimension.
  # Returns nil if the data isn't a valid ICO file. Used to validate that
  # a real .ico favicon (e.g. 318-byte single-frame 16x16) shouldn't be
  # treated as a "tiny placeholder" by the Google fallback heuristic.
  #
  # ICO header layout (per Microsoft spec):
  #   bytes 0-1: reserved (0x0000)
  #   bytes 2-3: type (0x0001 for icon, 0x0002 for cursor)
  #   bytes 4-5: number of images (little-endian)
  #   bytes 6+:  16-byte directory entries, each with width (byte 6),
  #              height (byte 7) at the start
  def self.parse_ico_info(data : Bytes) : {Int32, Int32}?
    return if data.size < 6
    return unless data[0] == 0x00 && data[1] == 0x00
    return unless (data[2] == 0x01 || data[2] == 0x02) && data[3] == 0x00

    frame_count = data[4].to_i + (data[5].to_i << 8)
    return if frame_count == 0

    # Header is 6 bytes + 16 bytes per directory entry. Need at least
    # the first entry's directory to validate.
    return if data.size < 6 + 16

    largest_dim = 0
    frame_count.times do |i|
      entry_offset = 6 + (i * 16)
      break if entry_offset + 2 > data.size
      # Width/height are 0x00 in the entry → 256 in the icon
      w_raw = data[entry_offset].to_i
      h_raw = data[entry_offset + 1].to_i
      w = w_raw == 0 ? 256 : w_raw
      h = h_raw == 0 ? 256 : h_raw
      max_dim = {w, h}.max
      largest_dim = max_dim if max_dim > largest_dim
    end

    {frame_count, largest_dim}
  end

  # Determine whether a freshly-saved favicon warrants a Google fallback
  # attempt. Replaces the old size-based heuristic that mis-classified
  # real 16x16 single-frame ICOs (typically 318-1500 bytes) as "tiny".
  #
  # A favicon is treated as broken/tiny only when:
  #   - it is smaller than FAVICON_ABSOLUTE_MIN bytes (broken/empty response)
  #   - OR it's an ICO with an invalid header / zero frames (corrupt)
  # Real 16x16 single-frame ICOs are valid even at ~318 bytes, so we no
  # longer trigger Google fallback for them.
  def self.needs_fallback?(image_data : Bytes, ext : String) : Bool
    return true if image_data.size < FAVICON_ABSOLUTE_MIN

    if ext == "ico"
      info = parse_ico_info(image_data)
      return true if info.nil? || info[0] == 0
    end

    false
  end

  # =========================================================================
  # Dispatch — routes messages to handlers
  # =========================================================================

  def dispatch(message : Message) : Nil
    case message
    when CallStoreFavicon   then message.deliver_reply_json(handle_store_favicon(message.url, message.image_data, message.content_type).to_json)
    when CallReplaceFavicon then message.deliver_reply_json(handle_replace_favicon(message.url, message.original_path, message.image_data, message.content_type).to_json)
    when CallGetOrFetch     then message.deliver_reply_json(handle_get_or_fetch(message.url).to_json)
    when CastInitStorage    then handle_init_storage
    else                         raise "Unknown message: #{message.class.name}"
    end
  end

  # =========================================================================
  # Handlers — all file I/O happens here, single-threaded
  # =========================================================================

  private def handle_init_storage : Nil
    return if @initialized
    FileUtils.mkdir_p(@favicon_dir) unless Dir.exists?(@favicon_dir)
    @initialized = true
  end

  private def write_atomically(filepath : String, data : Bytes) : Bool
    return true if File.exists?(filepath)
    temp_path = "#{filepath}.tmp"
    begin
      File.write(temp_path, data)
      File.rename(temp_path, filepath)
      true
    rescue ex
      Log.for("quickheadlines.storage").error(exception: ex) { "Error writing file atomically: #{filepath}" }
      begin
        File.delete(temp_path)
      rescue
      end
      false
    end
  end

  private def handle_store_favicon(url : String, image_data : Bytes, content_type : String) : String?
    return if image_data.size > QuickHeadlines::Constants::FAVICON_MAX_SIZE
    return unless FaviconActor.valid_image_data?(image_data)

    filename = FaviconActor.favicon_filename(FaviconActor.favicon_hash_for_url(url), FaviconActor.extension_from_content_type(content_type))
    write_atomically(File.join(@favicon_dir, filename), image_data) ? "/favicons/#{filename}" : nil
  end

  # Swap the saved favicon at `original_path` for better bytes. The
  # original is removed first so a replacement with the same extension
  # (same filename) is actually written.
  private def handle_replace_favicon(url : String, original_path : String, image_data : Bytes, content_type : String) : String?
    return if image_data.size > QuickHeadlines::Constants::FAVICON_MAX_SIZE
    return unless FaviconActor.valid_image_data?(image_data)

    if (original = FaviconActor.disk_path_in(@favicon_dir, original_path)) && File.exists?(original)
      File.delete(original)
    end
    handle_store_favicon(url, image_data, content_type)
  end

  private def handle_get_or_fetch(url : String) : String?
    hash = FaviconActor.favicon_hash_for_url(url)

    POSSIBLE_EXTENSIONS.each do |ext|
      filename = FaviconActor.favicon_filename(hash, ext)
      filepath = File.join(@favicon_dir, filename)
      return "/favicons/#{filename}" if File.exists?(filepath)
    end

    nil
  end

  # =========================================================================
  # Private helpers — called from within actor fiber
  # =========================================================================

  def self.extract_domain_from_url(url : String) : String?
    URI.parse(url).host
  rescue ex : URI::Error
    Log.for("quickheadlines.storage").debug { "extract_domain_from_url: failed to parse '#{url}': #{ex.message}" }
    nil
  end

  def self.extension_from_content_type(content_type : String) : String
    case content_type.downcase
    when "image/png"                then "png"
    when "image/jpeg"               then "jpg"
    when "image/jpg"                then "jpg"
    when "image/x-icon"             then "ico"
    when "image/vnd.microsoft.icon" then "ico"
    when "image/svg+xml"            then "svg"
    when "image/webp"               then "webp"
    else                                 "png"
    end
  end
end
