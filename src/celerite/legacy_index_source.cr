require "./bridge/client"
require "./compact_index/cache"
require "./errors"
require "./file_url"
require "./gem/platform"
require "./gem/version"
require "./legacy_index"
require "./resolver/source"

module Celerite
  # Reader for the legacy RubyGems index that Bundler falls back to when the
  # compact index is unavailable (`Bundler::Fetcher::Index`, fetcher/index.rb).
  #
  # The index itself is `specs.4.8.gz` (+ `prerelease_specs.4.8.gz`): a gzip
  # Marshal stream of `[name, Gem::Version, platform]` tuples with **no**
  # dependencies. Dependencies only exist in
  # `quick/Marshal.4.8/<full_name>.gemspec.rz`, a zlib-deflated
  # `Gem::Specification` that must be inflated and loaded by Ruby, so each
  # candidate is materialized through the bridge on demand and cached for the
  # rest of the process.
  #
  # Fail-closed: a missing or unreadable gemspec raises `Error` (exit 17, like
  # the reference's `Bundler::HTTPError`) rather than returning a candidate
  # whose dependency set is silently empty.
  class LegacyIndexSource
    # Wraps every failure of this source so the CLI reports one explicit
    # message and the documented status instead of a bare io error.
    class Error < Celerite::Error
      def status_code : Int32
        17
      end
    end

    INDEX_FILE      = "specs.4.8.gz"
    PRERELEASE_FILE = "prerelease_specs.4.8.gz"
    QUICK_SPECS_DIR = "quick/Marshal.4.8"

    getter remote : String

    @entries : Array(LegacyIndex::Entry)?
    @materialized : Hash(String, Resolver::IndexSpec)

    # `reader` is the bridge seam (`Bridge::Client` in production); `fetcher`
    # is the same `CompactIndex::Fetcher` the compact path uses, so file://
    # reads, TLS, retries, proxies and the 401/403 mapping stay shared.
    def initialize(@remote : String, @reader : Bridge::LegacyGemspecReader,
                   @fetcher : CompactIndex::Fetcher, @prerelease : Bool = true)
      @materialized = {} of String => Resolver::IndexSpec
    end

    # Every candidate the index lists for `name`, with dependencies
    # materialized from the per-gem quick specs.
    def specs_for(name : String) : Array(Resolver::IndexSpec)
      entries.select { |entry| entry.name == name }.map { |entry| spec_for(entry) }
    end

    # The parsed index, loaded once per source instance. Stable entries (the
    # index has no timestamps) keep the source usable for a whole command.
    def entries : Array(LegacyIndex::Entry)
      @entries ||= begin
        list = index_entries(INDEX_FILE)
        list.concat(index_entries(PRERELEASE_FILE, required: false)) if @prerelease
        list
      end
    end

    # The index's file names are stable, so the display name is the remote as
    # the caller declared it.
    def display_name : String
      @remote
    end

    private def index_entries(relative : String, required = true) : Array(LegacyIndex::Entry)
      body = fetch(relative, required: required)
      return [] of LegacyIndex::Entry if body.nil?
      LegacyIndex.parse(decompress(body, relative))
    rescue ex : LegacyIndexError
      raise Error.new("Could not fetch specs from #{filtered_remote}: #{relative} is not a valid legacy index (#{ex.message})")
    rescue ex : IndexError | ArgumentError | OverflowError
      # The gzip layer already raised `Error`; a malformed Marshal tuple is a
      # parse failure of the same file and belongs to the same status (17).
      raise Error.new("Could not fetch specs from #{filtered_remote}: #{relative} is not a valid legacy index (#{ex.message})")
    end

    private def spec_for(entry : LegacyIndex::Entry) : Resolver::IndexSpec
      platform = entry.platform.empty? || entry.platform == "ruby" ? Gem::Platform::RUBY : Gem::Platform.new(entry.platform)
      full_name = platform.ruby? ? "#{entry.name}-#{entry.version}" : "#{entry.name}-#{entry.version}-#{entry.platform}"
      if cached = @materialized[full_name]?
        return cached
      end

      gemspec = read_gemspec(full_name)
      dependencies = gemspec.dependencies.map do |dep|
        Resolver::DepSpec.new(dep.name, requirement(to_requirement_text(dep)))
      end
      spec = Resolver::IndexSpec.new(
        entry.name,
        Gem::Version.new(entry.version),
        platform,
        dependencies,
        requirement(gemspec.required_ruby_version),
        requirement(gemspec.required_rubygems_version),
      )
      @materialized[full_name] = spec
      spec
    end

    # `Gem::Dependency#requirement.as_list` is what the bridge sends; the
    # flat `requirement` string is the fallback for an older bridge.
    private def to_requirement_text(dep : Bridge::LegacyGemspec::LegacyGemspecDependency) : String?
      if requirements = dep.requirements
        return nil if requirements.empty?
        return requirements.join(", ")
      end
      dep.requirement
    end

    private def read_gemspec(full_name : String) : Bridge::LegacyGemspec
      relative = "#{QUICK_SPECS_DIR}/#{full_name}.gemspec.rz"
      body = fetch(relative)
      begin
        @reader.read_legacy_gemspec(body.not_nil!)
      rescue ex : Bridge::BridgeError
        raise Error.new("Could not read spec #{full_name} from #{filtered_remote}: #{relative} (#{ex.message})")
      end
    end

    # `nil` only for an optional file (the prerelease index is absent on some
    # mirrors). Everything else either returns the body or raises.
    private def fetch(relative : String, required = true) : Bytes?
      response = @fetcher.call("/#{relative}", {} of String => String)
      if response.status == 404
        return nil unless required
        raise Error.new("Could not fetch spec from #{filtered_remote}: #{relative} was not found")
      end
      unless response.status == 200
        raise Error.new("Could not fetch spec from #{filtered_remote}: #{relative} returned HTTP #{response.status}")
      end
      response.body.to_slice
    end

    # `specs.4.8.gz` is a gzip stream. A mirror (or a proxy) can serve HTML, a
    # truncated body or plain bytes with a 200; `Gzip::Reader` raises before any
    # return statement runs, so the old `raise` below was unreachable and the
    # CLI reported `celerite internal error: Invalid gzip header` (exit 1).
    # Wrap both the gzip and copy failures in the source's own error (exit 17).
    private def decompress(body : Bytes, relative : String) : Bytes
      input = IO::Memory.new(body)
      Compress::Gzip::Reader.open(input) do |gzip|
        output = IO::Memory.new
        IO.copy(gzip, output)
        output.to_slice
      end
    rescue ex
      raise Error.new("Could not fetch specs from #{filtered_remote}: #{relative} is not a valid gzip file (#{ex.message})")
    end

    private def requirement(text : String?) : Gem::Requirement
      return Gem::Requirement.new if text.nil? || text.empty?
      clauses = text.split(",").map(&.strip).reject(&.empty?)
      return Gem::Requirement.new if clauses.empty?
      Gem::Requirement.new(clauses)
    end

    private def filtered_remote : String
      URICredentialsFilter.credential_filtered_uri(@remote)
    end
  end
end
