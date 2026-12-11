require "./api_base_controller"
require "../favicon_cache"
require "../net/safe_http"

class QuickHeadlines::Controllers::ProxyController < QuickHeadlines::Controllers::ApiBaseController
  @[ARTA::Get(path: "/api/proxy-image")]
  def proxy_image(request : AHTTP::Request) : AHTTP::Response
    url = request.query_params["url"]?
    raw_max = request.query_params["max"]?
    # Parse max parameter and clamp to hard ceiling to prevent abuse
    max_bytes : Int64 = QuickHeadlines::Constants::PROXY_DEFAULT_MAX_BYTES.to_i64
    if parsed = raw_max.try(&.to_i64?)
      max_bytes = {parsed, QuickHeadlines::Constants::PROXY_MAX_ALLOWED_BYTES}.min
      max_bytes = {max_bytes, 1_i64}.max
    end

    raise AHK::Exception::BadRequest.new("Missing 'url' parameter") if url.nil? || url.strip.empty?

    check_rate_limit!(request, "proxy", 30, 60)

    # proxy_image_fetch validates URL + resolves DNS with pinning
    proxy_image_fetch(url, max_bytes)
  end

  MAX_PROXY_REDIRECTS = 5

  # Fetches through SafeHttp: DNS pinned per hop, every hop re-checked
  # against `allowed_proxy_url?`, body capped at `max_bytes`.
  private def proxy_image_fetch(url : String, max_bytes : Int64) : AHTTP::Response
    response = SafeHttp.get(
      url, max_bytes,
      max_redirects: MAX_PROXY_REDIRECTS,
      allow_private: allow_private_ips?,
      allow_hop: ->(hop : URI) { allowed_proxy_url?(hop) },
    )
    image_response(response)
  rescue URI::Error
    raise AHK::Exception::BadRequest.new("Invalid url")
  rescue ex : SafeHttp::Blocked
    Log.for("quickheadlines.proxy").warn { "Proxy blocked: #{ex.message}" }
    raise AHK::Exception::HTTPException.new(403, "Disallowed proxy domain")
  rescue SafeHttp::TooLarge
    raise AHK::Exception::HTTPException.new(413, "Image too large")
  rescue ex : AHK::Exception::HTTPException
    raise ex
  rescue ex
    Log.for("quickheadlines.http").error(exception: ex) { "Proxy image fetch error for #{url}" }
    raise AHK::Exception::HTTPException.new(502, "Bad Gateway")
  end

  # Policy for every hop: https, allowlisted domain, default port.
  private def allowed_proxy_url?(uri : URI) : Bool
    return false unless uri.scheme == "https"
    host = uri.host.try(&.downcase)
    return false if host.nil? || host.empty?
    return false unless QuickHeadlines::Constants::ALLOWED_PROXY_DOMAINS.includes?(host)
    port = uri.port
    port.nil? || port == QuickHeadlines::Constants::HTTPS_PORT
  end

  # Test seam: specs proxy from a local server.
  private def allow_private_ips? : Bool
    false
  end

  private def image_response(response : SafeHttp::Response) : AHTTP::Response
    raise AHK::Exception::HTTPException.new(502, "Bad Gateway") unless response.success?

    content_type = response.content_type || "application/octet-stream"
    raise AHK::Exception::HTTPException.new(415, "Not an image") unless content_type.starts_with?("image/")

    AHTTP::Response.new(String.new(response.body), 200, HTTP::Headers{
      "content-type"           => content_type,
      "cache-control"          => "public, max-age=86400",
      "x-content-type-options" => "nosniff",
    })
  end

  @[ARTA::Get(path: "/favicons/{hash}.{ext}")]
  def favicon_file(request : AHTTP::Request, hash : String, ext : String) : AHTTP::Response
    raise AHK::Exception::BadRequest.new("Invalid favicon hash") unless hash.matches?(/\A[a-f0-9]{16}\z/)
    raise AHK::Exception::BadRequest.new("Invalid favicon extension") unless ext.in?("png", "ico", "svg", "gif", "jpg", "jpeg", "webp")

    favicon_path = File.expand_path(File.join(FaviconActor.favicon_dir, "#{hash}.#{ext}"))
    favicon_base = File.expand_path(FaviconActor.favicon_dir) + "/"
    raise AHK::Exception::BadRequest.new("Invalid favicon path") unless favicon_path.starts_with?(favicon_base)

    cache_key = "#{hash}.#{ext}"

    cached = FaviconCache.get(cache_key)
    if cached
      AHTTP::Response.new(cached, 200, HTTP::Headers{
        "content-type"           => ::Utils.mime_type_from_ext(ext),
        "cache-control"          => "public, max-age=604800, immutable",
        "x-content-type-options" => "nosniff",
      })
    else
      raise AHK::Exception::NotFound.new("Favicon not found") unless File.exists?(favicon_path)

      # Read favicon as binary to avoid UTF-8 corruption of ICO files.
      # File.read decodes as UTF-8, replacing invalid byte sequences with U+FFFD.
      content = ::Utils.read_binary_file(favicon_path)
      FaviconCache.put(cache_key, content)
      AHTTP::Response.new(content, 200, HTTP::Headers{
        "content-type"           => ::Utils.mime_type_from_ext(ext),
        "cache-control"          => "public, max-age=604800, immutable",
        "x-content-type-options" => "nosniff",
      })
    end
  end
end
