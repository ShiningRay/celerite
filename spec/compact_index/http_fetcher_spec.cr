require "../spec_helper"
require "../../src/celerite/compact_index/cache"
require "http/server"
require "base64"
require "openssl"

private def tls_http_fixture(name : String) : String
  File.expand_path("../fixtures/tls/#{name}", __DIR__)
end

module Celerite
  # Local HTTP server used to prove that credentials, mirrors and retries on
  # `HttpFetcher` take effect against a real socket (not just by argument
  # plumbing).
  class AuthTestServer
    getter port : Int32
    getter requests : Array(String)
    getter paths : Array(String)
    getter targets : Array(String)
    @server : HTTP::Server

    # `sequence` programs one response per request, in order: `{status,
    # location}`. The placeholder `{self}` in a location expands to this
    # server's own absolute base URL, so a sequence can produce absolute
    # redirects without knowing the ephemeral port up front. Once the
    # sequence is exhausted the server answers with `status`/`body`.
    def initialize(expected_auth : String?, body : String, status : Int32 = 200, fail_first : Int32 = 0,
                   sequence : Array({Int32, String?})? = nil,
                   tls_context : OpenSSL::SSL::Context::Server? = nil)
      @requests = [] of String
      @paths = [] of String
      @targets = [] of String
      @expected_auth = expected_auth
      @body = body
      @status = status
      @fail_first = fail_first
      @sequence = sequence
      @sequence_index = 0
      @closed = false
      self_port = 0
      server = HTTP::Server.new do |context|
        auth = context.request.headers["Authorization"]?
        @requests << (auth || "")
        @paths << context.request.path
        @targets << context.request.resource
        if @expected_auth && auth != @expected_auth
          context.response.status_code = 401
          context.response.print "unauthorized"
        elsif seq = @sequence
          entry = seq[@sequence_index]? || {200, nil.as(String?)}
          @sequence_index += 1
          status_code, location = entry
          context.response.status_code = status_code
          if loc = location
            context.response.headers["Location"] = loc.gsub("{self}", "http://127.0.0.1:#{self_port}").gsub("{host}", "127.0.0.1:#{self_port}")
          end
          context.response.print @body
        elsif @fail_first > 0
          @fail_first -= 1
          context.response.status_code = 500
          context.response.print "boom"
        else
          context.response.status_code = @status
          context.response.print @body
        end
        context.response.close
      end
      address = tls_context ? server.bind_tls("127.0.0.1", 0, tls_context) : server.bind_tcp("127.0.0.1", 0)
      @port = address.port
      self_port = @port
      @server = server
      spawn do
        server.listen
      end
      sleep 20.milliseconds
    end

    def close : Nil
      return if @closed
      @closed = true
      @server.close
    end
  end

  describe CompactIndex::HttpFetcher do
    it "sends resolved credentials and applies configured retries" do
      server = AuthTestServer.new("Basic #{Base64.strict_encode("user:s3cret")}", "---\n")
      begin
        fetcher = CompactIndex::HttpFetcher.for(
          "http://127.0.0.1:#{server.port}/", {"user", "s3cret"}, retries: 0
        )
        response = fetcher.call("/info/demo", {} of String => String)
        response.status.should eq(200)
        response.body.should eq("---\n")
        server.requests.size.should eq(1)
        server.requests.first.should eq("Basic #{Base64.strict_encode("user:s3cret")}")
      ensure
        server.close
      end
    end

    it "fails without credentials when the remote requires them" do
      server = AuthTestServer.new("Basic #{Base64.strict_encode("user:s3cret")}", "---\n")
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        # fetcher/downloader.rb:70-71: a 401 without credentials raises the
        # reference authentication error instead of returning a raw response.
        expect_raises(Celerite::AuthenticationRequiredError, "Authentication is required for 127.0.0.1.") do
          fetcher.call("/info/demo", {} of String => String)
        end
      ensure
        server.close
      end
    end

    it "retries a failing HTTP status before succeeding" do
      server = AuthTestServer.new(nil, "---\n", fail_first: 1)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 1)
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        # one 500 followed by the successful retry
        server.requests.size.should eq(2)
      ensure
        server.close
      end
    end

    it "falls back to the original remote when the mirror answers an error" do
      mirror = AuthTestServer.new(nil, "mirror", status: 500)
      origin = AuthTestServer.new(nil, "origin")
      begin
        fetcher = CompactIndex::HttpFetcher.for(
          "http://127.0.0.1:#{origin.port}/", nil, retries: 0,
          mirror_url: "http://127.0.0.1:#{mirror.port}/"
        )
        response = fetcher.call("/versions", {} of String => String)
        response.body.should eq("origin")
        mirror.requests.size.should eq(1)
        origin.requests.size.should eq(1)
      ensure
        mirror.close
        origin.close
      end
    end

    it "uses the mirror when it answers successfully" do
      mirror = AuthTestServer.new(nil, "mirror")
      origin = AuthTestServer.new(nil, "origin")
      begin
        fetcher = CompactIndex::HttpFetcher.for(
          "http://127.0.0.1:#{origin.port}/", nil, retries: 0,
          mirror_url: "http://127.0.0.1:#{mirror.port}/"
        )
        response = fetcher.call("/versions", {} of String => String)
        response.body.should eq("mirror")
        origin.requests.should be_empty
      ensure
        mirror.close
        origin.close
      end
    end

    it "follows a single 302 redirect" do
      steps = [] of {Int32, String?}
      steps << {302, "{self}/mirror/versions"}
      server = AuthTestServer.new(nil, "---\n", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        response.body.should eq("---\n")
        server.paths.should eq(["/versions", "/mirror/versions"])
      ensure
        server.close
      end
    end

    it "resolves a relative Location against the current URI" do
      steps = [] of {Int32, String?}
      steps << {302, "/mirror/versions"}
      server = AuthTestServer.new(nil, "---\n", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        response.body.should eq("---\n")
        server.paths.should eq(["/versions", "/mirror/versions"])
      ensure
        server.close
      end
    end

    it "follows a protocol-relative Location on an http source" do
      target = AuthTestServer.new(nil, "---\n")
      steps = [] of {Int32, String?}
      steps << {302, "//127.0.0.1:#{target.port}/versions"}
      origin = AuthTestServer.new(nil, "origin", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{origin.port}/", nil, retries: 0)
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        response.body.should eq("---\n")
        target.paths.should eq(["/versions"])
      ensure
        origin.close
        target.close
      end
    end

    it "inherits the https scheme for a protocol-relative Location" do
      context = OpenSSL::SSL::Context::Server.new
      context.certificate_chain = tls_http_fixture("server.pem")
      context.private_key = tls_http_fixture("server.key")
      steps = [] of {Int32, String?}
      steps << {302, "//{host}/mirror/versions"}
      server = AuthTestServer.new(nil, "---\n", sequence: steps, tls_context: context)
      begin
        fetcher = CompactIndex::HttpFetcher.for(
          "https://127.0.0.1:#{server.port}/", nil, retries: 0,
          ssl_ca_cert: tls_http_fixture("ca.pem")
        )
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        server.paths.should eq(["/versions", "/mirror/versions"])
      ensure
        server.close
      end
    end

    it "keeps the current path when the first redirect is query-only" do
      steps = [] of {Int32, String?}
      steps << {302, "?q=1"}
      server = AuthTestServer.new(nil, "---\n", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        server.targets.should eq(["/versions", "/versions?q=1"])
      ensure
        server.close
      end
    end

    it "follows five redirects and returns the final response" do
      steps = [] of {Int32, String?}
      5.times { |i| steps << {302, "{self}/hop#{i + 1}"} }
      server = AuthTestServer.new(nil, "---\n", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        response = fetcher.call("/versions", {} of String => String)
        response.status.should eq(200)
        server.paths.size.should eq(6)
      ensure
        server.close
      end
    end

    it "rejects the sixth redirect with the gem downloader's error" do
      steps = [] of {Int32, String?}
      6.times { |i| steps << {302, "{self}/hop#{i + 1}"} }
      steps << {200, nil}
      server = AuthTestServer.new(nil, "---\n", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        error = expect_raises(Celerite::DownloadError, /Too many redirects \(>5\)/) do
          fetcher.call("/versions", {} of String => String)
        end
        error.message.not_nil!.should contain("Too many redirects")
        # The sixth redirect response is the last request; its target is never
        # fetched.
        server.paths.size.should eq(6)
      ensure
        server.close
      end
    end

    it "refuses an https -> http redirect downgrade" do
      plain = AuthTestServer.new(nil, "plain")
      context = OpenSSL::SSL::Context::Server.new
      context.certificate_chain = tls_http_fixture("server.pem")
      context.private_key = tls_http_fixture("server.key")
      steps = [] of {Int32, String?}
      steps << {302, "http://127.0.0.1:#{plain.port}/versions"}
      secure = AuthTestServer.new(nil, "---\n", sequence: steps, tls_context: context)
      begin
        fetcher = CompactIndex::HttpFetcher.for(
          "https://127.0.0.1:#{secure.port}/", nil, retries: 0,
          ssl_ca_cert: tls_http_fixture("ca.pem")
        )
        expect_raises(Celerite::DownloadError, /non-https/) do
          fetcher.call("/versions", {} of String => String)
        end
        plain.requests.should be_empty
        secure.paths.size.should eq(1)
      ensure
        secure.close
        plain.close
      end
    end

    it "rejects a redirect without a Location header" do
      steps = [] of {Int32, String?}
      steps << {302, nil}
      server = AuthTestServer.new(nil, "---\n", sequence: steps)
      begin
        fetcher = CompactIndex::HttpFetcher.for("http://127.0.0.1:#{server.port}/", nil, retries: 0)
        expect_raises(Celerite::DownloadError, /missing a Location header/) do
          fetcher.call("/versions", {} of String => String)
        end
        server.paths.size.should eq(1)
      ensure
        server.close
      end
    end
  end
end
