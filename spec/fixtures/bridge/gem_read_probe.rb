# RUBYOPT probe for task-422 (`M9 L177` slice S1).
#
# Injected into the bridge process with `RUBYOPT=-r<this file>` by
# `spec/m9_l177_single_read_spec.cr`. It appends one JSON line per full-package
# `Gem::Package#verify` and per `File.open` of a `*.gem` to the file named by
# `CELERITE_GEM_READ_LOG`; without that variable it is inert. The bridge itself
# never learns the probe exists, so the counters describe the real spawned
# server (no mocks).
require "json"

module CeleriteGemReadProbe
  LOG_KEY = "CELERITE_GEM_READ_LOG"

  def self.record(kind, path, site = nil)
    log = ENV[LOG_KEY]
    return if log.nil? || log.empty?

    File.open(log, "a") do |file|
      entry = {"kind" => kind, "path" => path.to_s}
      entry["site"] = site if site
      file.puts(JSON.generate(entry))
    end
  rescue StandardError
    nil
  end

  # First stack frame that belongs to the bridge, so the tally can attribute a
  # read to the `op_*` that issued it (the probe never changes bridge behavior).
  def self.bridge_site
    caller.find { |line| line.include?("server.rb:") }
  rescue StandardError
    nil
  end

  # `Gem::Package#spec` calls `verify` unless `@spec` is already set
  # (`rubygems/package.rb:616-620`); counting the call is the contract under
  # test. `@gem` is a `Gem::Package::FileSource` whose `#path` is the `.gem`.
  module PackageHook
    def verify(*args, **kwargs, &block)
      source = instance_variable_get(:@gem)
      path = source.respond_to?(:path) ? source.path : source
      CeleriteGemReadProbe.record("verify", path, CeleriteGemReadProbe.bridge_site)
      super
    end
  end

  # `Gem::Package#verify` reads through `FileSource#with_read_io`, which is
  # `File.open path, "rb"` (`rubygems/package/file_source.rb:29-31`). Count only
  # `.gem` opens so the probe's own log writes stay out of the tally.
  module FileHook
    def open(path, *args, **kwargs, &block)
      CeleriteGemReadProbe.record("open", path, CeleriteGemReadProbe.bridge_site) if path.to_s.end_with?(".gem")
      super
    end
  end
end

require "rubygems/package"

Gem::Package.prepend(CeleriteGemReadProbe::PackageHook)
File.singleton_class.prepend(CeleriteGemReadProbe::FileHook)
