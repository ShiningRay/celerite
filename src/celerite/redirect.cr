require "uri"
require "./errors"

module Celerite
  # Redirect semantics shared by the gem downloader and the compact index
  # fetcher, pinned to Bundler's `Fetcher::Downloader`:
  #
  # - a bounded number of hops per request (reference default: 5);
  # - `Location` may be relative and resolves against the URI that produced
  #   the redirect (RFC 9110 §10.2.2);
  # - a 3xx without `Location` is an error, not a response to pass upward;
  # - https -> http (or any non-https) downgrade is refused, since the next
  #   request would otherwise send the source's credentials in plaintext.
  module RedirectPolicy
    DEFAULT_MAX_REDIRECTS = 5

    def self.redirect_status?(status : Int32) : Bool
      status == 301 || status == 302 || status == 303 || status == 307 || status == 308
    end

    # Resolve one `Location` against the URI that produced it (RFC 3986 §5.2):
    # an absolute reference wins, a protocol-relative reference (`//host/path`)
    # inherits the base scheme, and `?query`/`#fragment`/relative paths merge
    # into the base path. A malformed location is kept verbatim so the request
    # error names it instead of silently following a different path.
    def self.resolve(base : URI, location : String) : URI
      ref = URI.parse(location)
      return ref if ref.scheme
      base.resolve(ref)
    rescue
      URI.parse(location)
    end

    def self.resolve(base : String, location : String) : String
      resolve(URI.parse(base), location).to_s
    rescue
      location
    end

    # fetcher/downloader.rb:44-48 refuses to follow a redirect that leaves
    # https. The reference compares only the target scheme, so an https
    # source redirecting to http:// is rejected even when the host is equal.
    def self.downgrade?(from : URI, to : URI) : Bool
      from.scheme == "https" && to.scheme != "https"
    end

    def self.too_many_redirects(max : Int32, uri : URI) : DownloadError
      DownloadError.new("Too many redirects (>#{max}) for #{uri}")
    end

    def self.non_https_redirect(to : URI) : DownloadError
      DownloadError.new("Redirecting to a non-https URI is not allowed: #{to}")
    end

    def self.missing_location(uri : URI) : DownloadError
      DownloadError.new("Redirect response from #{uri} is missing a Location header")
    end

    # The URI that produced a request: scheme/host/port from `uri` plus the
    # request target actually sent (`path`, which may carry a query). Relative
    # `Location` values must resolve against this, not against the source root.
    def self.request_base(uri : URI, path : String) : URI
      uri.resolve(path)
    end
  end
end
