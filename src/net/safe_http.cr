require "http/client"
require "openssl"
require "socket"
require "uri"
require "../utils"
require "../constants"

# SafeHttp — the one way QuickHeadlines makes outbound HTTP requests to
# hosts that come from untrusted input (feed/HTML favicon URLs, proxied
# images). Feed fetching itself goes through the fetcher shard, which has
# its own equivalent protections.
#
# Every request:
# - resolves the host ONCE, rejects it if any address is non-public
#   (unless `allow_private`), and connects to that exact address — so a
#   DNS answer cannot change between the check and the connect (rebinding);
# - re-validates every redirect hop the same way (plus the caller's
#   `allow_hop` policy);
# - bounds connect/read/write per socket operation, the whole request with
#   a `total` deadline, and the body with `max_bytes` (streamed, never
#   buffered past the cap).
#
# Connections are never pooled: each hop gets a fresh, pinned socket.
module SafeHttp
  class Error < Exception; end

  # Host resolved to a non-public address, or `allow_hop` rejected the URL.
  class Blocked < Error; end

  class TooLarge < Error; end

  class Timeout < Error; end

  record Response, status_code : Int32, headers : HTTP::Headers, body : Bytes, url : URI do
    def success? : Bool
      200 <= status_code < 300
    end

    def content_type : String?
      headers["Content-Type"]?.try(&.split(';').first.strip.downcase).presence
    end
  end

  DEFAULT_TOTAL         = 20.seconds
  DEFAULT_MAX_REDIRECTS =    3
  READ_CHUNK            = 8192

  def self.get(
    url : String,
    max_bytes : Int64,
    *,
    headers : HTTP::Headers = HTTP::Headers.new,
    max_redirects : Int32 = DEFAULT_MAX_REDIRECTS,
    total : Time::Span = DEFAULT_TOTAL,
    allow_private : Bool = false,
    allow_hop : Proc(URI, Bool)? = nil,
  ) : Response
    deadline = Time.instant + total
    uri = URI.parse(url)
    redirects = 0
    loop do
      check_hop(uri, allow_hop)
      response = get_once(uri, headers, max_bytes, deadline, allow_private)
      location = response.headers["Location"]?
      return response unless 300 <= response.status_code < 400 && location
      redirects += 1
      raise Error.new("Too many redirects (#{max_redirects})") if redirects > max_redirects
      uri = uri.resolve(location)
    end
  end

  # Resolves `host` and returns the address to connect to. Raises Blocked
  # if resolution fails or ANY resolved address is non-public (fail closed:
  # a host that mixes public and private answers is not trusted).
  def self.resolve(host : String, port : Int32, allow_private : Bool = false) : Socket::IPAddress
    h = host.lchop('[').rchop(']')
    if Socket::IPAddress.valid?(h)
      ip = Socket::IPAddress.new(h, port)
      raise Blocked.new("Non-public address #{h}") if !allow_private && ::Utils.non_public_ip?(ip)
      return ip
    end
    raise Blocked.new("Private host #{h}") if !allow_private && ::Utils.private_host?(h)
    addrs = Socket::Addrinfo.resolve(h, port, type: Socket::Type::STREAM).map(&.ip_address)
    raise Blocked.new("Could not resolve #{h}") if addrs.empty?
    if !allow_private && (bad = addrs.find { |a| ::Utils.non_public_ip?(a) })
      raise Blocked.new("#{h} resolves to non-public address #{bad.address}")
    end
    addrs.first
  rescue ex : Socket::Error
    raise Blocked.new("Could not resolve #{host}: #{ex.message}")
  end

  private def self.check_hop(uri : URI, allow_hop : Proc(URI, Bool)?) : Nil
    raise Blocked.new("Unsupported scheme in #{uri}") unless uri.scheme.in?("http", "https")
    raise Blocked.new("Missing host in #{uri}") if uri.host.presence.nil?
    raise Blocked.new("Credentials in URL are not allowed") if uri.user || uri.password
    if policy = allow_hop
      raise Blocked.new("URL not allowed: #{uri}") unless policy.call(uri)
    end
  end

  private def self.get_once(uri : URI, headers : HTTP::Headers, max_bytes : Int64, deadline : Time::Instant, allow_private : Bool) : Response
    raise Timeout.new("Total request time exceeded") if Time.instant >= deadline
    host = uri.host || raise Blocked.new("Missing host in #{uri}")
    tls = uri.scheme == "https"
    port = uri.port || (tls ? 443 : 80)
    ip = resolve(host, port, allow_private)

    tcp = TCPSocket.new(ip.address, port, connect_timeout: QuickHeadlines::Constants::HTTP_CONNECT_TIMEOUT.seconds)
    tcp.read_timeout = QuickHeadlines::Constants::HTTP_READ_TIMEOUT.seconds
    tcp.write_timeout = QuickHeadlines::Constants::HTTP_WRITE_TIMEOUT.seconds
    io = if tls
           ctx = OpenSSL::SSL::Context::Client.new
           # Certificate is verified against the hostname, not the pinned IP.
           OpenSSL::SSL::Socket::Client.new(tcp, ctx, hostname: host.lchop('[').rchop(']'), sync_close: true)
         else
           tcp
         end
    begin
      # Raw request/response instead of HTTP::Client: the client's block API
      # swallows exceptions raised mid-body and "retries" on an injected
      # socket, and we must stop reading (not drain) on a cap or deadline.
      request = HTTP::Request.new("GET", uri.request_target, headers.dup)
      request.headers["Host"] = uri.port ? "#{host}:#{port}" : host
      request.headers["Connection"] = "close"
      request.to_io(io)
      io.flush
      response = HTTP::Client::Response.from_io(io, decompress: false) do |res|
        if (cl = res.headers["Content-Length"]?.try(&.to_i64?)) && cl > max_bytes
          raise TooLarge.new("Content-Length #{cl} exceeds #{max_bytes}")
        end
        Response.new(res.status_code, res.headers, read_capped(res.body_io?, max_bytes, deadline), uri)
      end
      response || raise Error.new("No response from #{uri}")
    rescue ex : IO::TimeoutError
      raise Timeout.new("Timed out fetching #{uri}: #{ex.message}")
    ensure
      io.close rescue nil
    end
  end

  private def self.read_capped(io : IO?, max_bytes : Int64, deadline : Time::Instant) : Bytes
    return Bytes.empty unless io
    body = IO::Memory.new
    buffer = Bytes.new(READ_CHUNK)
    while (n = io.read(buffer)) > 0
      raise TooLarge.new("Body exceeds #{max_bytes} bytes") if body.bytesize + n > max_bytes
      body.write(buffer[0, n])
      raise Timeout.new("Total request time exceeded while reading body") if Time.instant >= deadline
    end
    body.to_slice
  end
end
