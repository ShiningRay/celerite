require "./errors"
require "./install_plan"
require "./tar"

module Celerite
  # Header-only summary of the `data.tar.gz` payload inside a gem package.
  #
  # task-438 (`docs/roadmap.md:177`) requires the install plan to carry the file
  # operations the unpacker will perform, so the unpacker can verify that it
  # extracted exactly what the plan announced. The manifest is built from tar
  # headers only: no entry body is materialized and nothing is written to disk.
  # Gzip is a sequential stream, so reaching the next tar header necessarily
  # inflates the bytes in between; that inflation runs through fixed-size
  # buffers (the measured read pattern is pinned in
  # `spec/m9_payload_manifest_spec.cr`), never through an entry-sized
  # allocation. `total_bytes` is the sum of the declared regular-file sizes.
  #
  # Failures use the `StaticGemspec` fallback vocabulary instead of raising:
  # a gem whose payload cannot be proven static falls back to the Ruby bridge,
  # exactly like an unprovable gemspec. Mixing "parser says no" and exceptions
  # in one API would force `from_gem` to handle two error styles.
  class PayloadManifest
    record Fallback, code : String, detail : String

    # A payload with more entries than this is not a static plan: RubyGems
    # gems in the wild stay far below it, and the bound keeps a hostile
    # archive from growing the plan without limit.
    DEFAULT_MAX_ENTRIES = 65_536

    getter entries : Array(InstallPlan::PayloadEntry)
    getter total_bytes : Int64
    getter fallback : Fallback?

    private def initialize(@entries : Array(InstallPlan::PayloadEntry),
                           @total_bytes : Int64,
                           @fallback : Fallback?)
    end

    # Reads the payload manifest of the gem at *gem_path*. `max_entries` is
    # part of the bound, not a tuning knob: a caller that lowers it gets
    # `too_many_entries` as soon as the payload exceeds that many entries.
    def self.read(gem_path : String, max_entries : Int32 = DEFAULT_MAX_ENTRIES) : PayloadManifest
      File.open(gem_path, "rb") do |io|
        return read(io, gem_path, max_entries)
      end
    rescue ex : File::NotFoundError
      failure("io_error", "cannot read #{gem_path}: #{ex.message}")
    rescue ex : IO::Error
      failure("io_error", "cannot read #{gem_path}: #{ex.class}: #{ex.message}")
    end

    # Streams an already-open gem container. Exposed so a spec can wrap the IO
    # and count the read pattern without touching the filesystem.
    def self.read(io : IO, label : String, max_entries : Int32 = DEFAULT_MAX_ENTRIES) : PayloadManifest
      entries = [] of InstallPlan::PayloadEntry
      total = 0_i64
      found = false
      Tar.each_entry_streaming(io) do |entry, data|
        next unless entry.name == "data.tar.gz"

        found = true
        Tar.each_gzip_entry_streaming(data.not_nil!) do |file_entry, _file_data|
          if entries.size >= max_entries
            return new(entries, total, Fallback.new("too_many_entries",
              "gem payload has more than #{max_entries} entries"))
          end
          entries << InstallPlan::PayloadEntry.new(
            file_entry.name, file_entry.size, file_entry.mode, file_entry.directory)
          total += file_entry.size unless file_entry.directory
        end
        break
      end
      return new(entries, total, nil) if found

      failure("missing_data_tar", "#{label} has no data.tar.gz entry")
    rescue ex : Tar::Error
      failure("corrupt_tar", "corrupt payload tar in #{label}: #{ex.message}")
    rescue ex : IO::Error
      failure("io_error", "cannot read #{label}: #{ex.class}: #{ex.message}")
    rescue ex
      # `Compress::Gzip::Error` and any other structural failure while walking
      # the payload are package corruption from this layer's point of view.
      failure("corrupt_tar", "cannot scan #{label}: #{ex.class}: #{ex.message}")
    end

    private def self.failure(code : String, detail : String) : PayloadManifest
      new([] of InstallPlan::PayloadEntry, 0_i64, Fallback.new(code, detail))
    end
  end
end
