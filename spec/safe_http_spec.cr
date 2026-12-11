require "./spec_helper"
require "http/server"
require "../src/net/safe_http"

private def with_server(&)
  server = HTTP::Server.new do |ctx|
    case ctx.request.path
    when "/ok"
      ctx.response.content_type = "image/png; charset=binary"
      ctx.response.print "DATA"
    when "/big"
      ctx.response.print "z" * 20_000
    when "/redirect"
      ctx.response.status_code = 302
      ctx.response.headers["Location"] = "/ok"
    when "/loop"
      ctx.response.status_code = 302
      ctx.response.headers["Location"] = "/loop"
    when "/trickle"
      30.times do
        ctx.response.print "x"
        ctx.response.flush
        sleep 100.milliseconds
      end
    end
  rescue IO::Error
  end
  addr = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield "http://127.0.0.1:#{addr.port}"
  ensure
    server.close
  end
end

describe SafeHttp do
  it "fetches a body and exposes the bare content type" do
    with_server do |base|
      res = SafeHttp.get("#{base}/ok", 1000_i64, allow_private: true)
      res.success?.should be_true
      String.new(res.body).should eq "DATA"
      res.content_type.should eq "image/png"
    end
  end

  it "blocks private addresses by default (SSRF)" do
    with_server do |base|
      expect_raises(SafeHttp::Blocked) { SafeHttp.get("#{base}/ok", 1000_i64) }
    end
    expect_raises(SafeHttp::Blocked) { SafeHttp.get("http://localhost/", 1000_i64) }
  end

  it "rejects non-http schemes and credentials" do
    expect_raises(SafeHttp::Blocked) { SafeHttp.get("file:///etc/passwd", 1000_i64) }
    expect_raises(SafeHttp::Blocked) { SafeHttp.get("https://user:pw@example.com/", 1000_i64) }
  end

  it "follows redirects and runs the hop policy on every hop" do
    with_server do |base|
      seen = [] of String
      res = SafeHttp.get("#{base}/redirect", 1000_i64, allow_private: true,
        allow_hop: ->(uri : URI) { seen << uri.path; true })
      String.new(res.body).should eq "DATA"
      seen.should eq ["/redirect", "/ok"]
    end
  end

  it "stops after max_redirects" do
    with_server do |base|
      expect_raises(SafeHttp::Error, /Too many redirects/) do
        SafeHttp.get("#{base}/loop", 1000_i64, allow_private: true, max_redirects: 2)
      end
    end
  end

  it "caps the body size" do
    with_server do |base|
      expect_raises(SafeHttp::TooLarge) { SafeHttp.get("#{base}/big", 1000_i64, allow_private: true) }
    end
  end

  it "enforces the total deadline against a trickling server" do
    with_server do |base|
      started = Time.instant
      expect_raises(SafeHttp::Timeout) { SafeHttp.get("#{base}/trickle", 1000_i64, allow_private: true, total: 500.milliseconds) }
      (Time.instant - started).should be < 2.seconds
    end
  end
end
