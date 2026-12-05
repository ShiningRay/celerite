require "compress/gzip"
require "./tar"

module Celerite
  # Reads the `metadata.gz` entry out of a .gem tar container without
  # unpacking the payload. Fail-closed: any structural doubt yields Fallback,
  # never an exception and never a silent success.
  class GemPackage
    # `Static` only means `metadata.gz` was located within `limit` and
    # decompressed successfully. It does NOT mean the gemspec was parsed: no
    # gemspec YAML subset check ran and no install plan was generated.
    enum Status
      Static   # located and decompressed; gemspec semantics were not evaluated
      Fallback # caller must use the Ruby bridge
    end

    record Fallback, code : String, detail : String

    # Entry name carrying the marshalled gemspec inside a .gem container.
    METADATA_NAME = "metadata.gz"

    getter status : Status
    getter metadata_yaml : String?
    getter fallback : Fallback?

    private def initialize(@status : Status, @metadata_yaml : String?, @fallback : Fallback?)
    end

    # Reads and decompresses `metadata.gz` from *gem_path*. Any failure,
    # including a metadata entry larger than *limit*, is reported through
    # `status`/`fallback`; this method never raises for a readable path.
    def self.read_metadata(gem_path : String, limit : Int32 = 10 * 1024 * 1024) : GemPackage
      if limit < 0
        return failure("metadata_too_large", "limit must not be negative (got #{limit})")
      end

      File.open(gem_path, "rb") do |io|
        read_metadata(io, gem_path, limit)
      end
    rescue ex : File::NotFoundError
      failure("io_error", "cannot open #{gem_path}: #{ex.message}")
    rescue ex : IO::Error
      failure("io_error", "cannot read #{gem_path}: #{ex.message}")
    rescue ex : Tar::Error
      failure("corrupt_tar", ex.message || "corrupt tar container")
    end

    # Reads `metadata.gz` from an already open container. *label* plays the
    # role of *gem_path* in fallback details, so sharing one descriptor
    # between the metadata and payload scans keeps diagnostics identical.
    # The caller owns *io*; this method neither closes nor rewinds it.
    def self.read_metadata(io : IO, label : String, limit : Int32 = 10 * 1024 * 1024) : GemPackage
      if limit < 0
        return failure("metadata_too_large", "limit must not be negative (got #{limit})")
      end

      inspect_container(io, limit)
    rescue ex : IO::Error
      failure("io_error", "cannot read #{label}: #{ex.message}")
    rescue ex : Tar::Error
      failure("corrupt_tar", ex.message || "corrupt tar container")
    end

    # Single pass over the outer tar: validates every header, skips non-metadata
    # payloads, and copies the metadata body as soon as its header is seen.
    # The walk still continues to the end of the container, so a duplicate
    # metadata entry or a structural fault after `metadata.gz` is reported
    # before decompression, preserving the diagnostics of the former separate
    # structural pass. RubyGems writes `metadata.gz` first, but the entry list
    # is not trusted here.
    private def self.inspect_container(io : IO, limit : Int32) : GemPackage
      metadata_count = 0
      metadata_body : Bytes? = nil
      header = Bytes.new(512)

      loop do
        read = Tar.read_full(io, header)
        break if read == 0
        raise Tar::Error.new("truncated tar header (#{read} bytes)") if read < 512

        name = Tar.header_string(header, 0, 100)
        size_field = Tar.header_string(header, 124, 12)
        break if name.empty? && size_field.empty?

        typeflag = header[156].chr
        if typeflag == 'L' || typeflag == 'x' || typeflag == 'g'
          # RubyGems emits plain ustar headers. Extension headers would make
          # this structural pass and `Tar.each_entry` disagree on the entry
          # list, so treat them as structural doubt.
          return failure("corrupt_tar", "unsupported tar extension header #{typeflag.inspect}")
        end

        size = parse_size(size_field)
        prefix = Tar.header_string(header, 345, 155)
        linkname = Tar.header_string(header, 157, 100)
        full_name = prefix.empty? ? name : "#{prefix}/#{name}"
        directory = typeflag == '5' || full_name.ends_with?('/')

        capture_metadata = false
        if directory
          if size != 0
            return failure("corrupt_tar", "directory entry #{full_name.inspect} carries #{size} data bytes")
          end
        elsif (typeflag == '0' || typeflag == '\0') && linkname.empty?
          if full_name == METADATA_NAME
            if metadata_count > 0
              return failure("duplicate_metadata", "multiple #{METADATA_NAME} entries")
            end
            metadata_count = 1
            if size > limit
              return failure("metadata_too_large", "#{METADATA_NAME} entry is #{size} bytes (limit #{limit})")
            end
            capture_metadata = true
          elsif metadata_count == 0 && size > limit
            # Refusing oversized entries that precede the metadata keeps the
            # whole container walk bounded by the caller's limit.
            return failure("corrupt_tar", "entry #{full_name.inspect} before #{METADATA_NAME} is #{size} bytes (limit #{limit})")
          end
        end

        entry_start = io.pos
        if capture_metadata
          metadata_body = read_entry_bytes(io, size)
        else
          Tar.skip_bytes(io, size)
        end
        Tar.skip_padding(io, size)
        expected = entry_start + size + padding(size)
        if io.pos != expected
          raise Tar::Error.new("truncated tar entry #{full_name.inspect} (#{io.pos - entry_start} of #{size} data bytes)")
        end
      end

      if metadata_count == 0
        return failure("missing_metadata", "no #{METADATA_NAME} entry")
      end

      body = metadata_body
      # Unreachable: a counted metadata entry always captures its body above.
      return failure("corrupt_tar", "#{METADATA_NAME} body was not captured") unless body
      decode_metadata(IO::Memory.new(body), limit)
    end

    # Reads exactly *size* bytes. A short stream reports the same text
    # `Tar.skip_bytes` used when the metadata body was not read.
    private def self.read_entry_bytes(io : IO, size : Int64) : Bytes
      body = Bytes.new(size)
      offset = 0_i64
      while offset < size
        to_read = Math.min(size - offset, 8192_i64).to_i32
        read = io.read(body[offset, to_read])
        if read == 0
          raise Tar::Error.new("truncated tar entry (expected #{size} bytes to skip, #{size - offset} remaining)")
        end
        offset += read
      end
      body
    end

    private def self.decode_metadata(compressed : IO, limit : Int32) : GemPackage
      output = IO::Memory.new
      buffer = Bytes.new(8192)
      Compress::Gzip::Reader.open(compressed) do |gzip|
        while output.size <= limit
          remaining = Math.min(buffer.size.to_i64, limit.to_i64 + 1 - output.size)
          break if remaining <= 0
          read = gzip.read(buffer[0, remaining.to_i32])
          break if read == 0
          output.write(buffer[0, read])
        end
      end

      if output.size > limit
        return failure("metadata_too_large", "#{METADATA_NAME} decompresses to more than #{limit} bytes")
      end

      yaml = output.to_s
      if yaml.empty?
        return failure("corrupt_gzip", "#{METADATA_NAME} is empty")
      end
      unless yaml.valid_encoding?
        return failure("corrupt_gzip", "#{METADATA_NAME} is not valid UTF-8")
      end

      new(Status::Static, yaml, nil)
    rescue ex : Compress::Gzip::Error
      failure("corrupt_gzip", "cannot decompress #{METADATA_NAME}: #{ex.message}")
    rescue ex : Compress::Deflate::Error
      failure("corrupt_gzip", "cannot decompress #{METADATA_NAME}: #{ex.message}")
    rescue ex : IO::EOFError
      failure("corrupt_gzip", "truncated #{METADATA_NAME}: #{ex.message}")
    end

    private def self.parse_size(field : String) : Int64
      return 0_i64 if field.empty?
      size = field.to_i64?(base: 8)
      if size.nil?
        raise Tar::Error.new("invalid tar size field #{field.inspect}")
      end
      if size < 0
        raise Tar::Error.new("negative tar size #{size}")
      end
      size
    end

    private def self.padding(size : Int64) : Int64
      remainder = size % 512_i64
      remainder == 0 ? 0_i64 : 512_i64 - remainder
    end

    private def self.failure(code : String, detail : String) : GemPackage
      new(Status::Fallback, nil, Fallback.new(code, detail))
    end
  end
end
