require "compress/gzip"
require "./errors"

module Celerite
  # Minimal tar reader covering the subset used inside .gem packages
  # (ustar/gnu regular files and directories). Long-name (gnu 'L') entries
  # and pax extended headers ('x') are handled for name purposes: a pax
  # `path=` record overrides the name of the next file entry, which is how
  # archives carry paths longer than the 100-byte ustar name field. Global
  # pax headers ('g') are skipped without renaming anything.
  module Tar
    class Error < Celerite::Error
    end

    # Upper bound for one pax extended header body. Real writers need a few
    # hundred bytes for `path=`; anything larger is rejected before reading so
    # a hostile archive cannot force an unbounded allocation (task-441).
    MAX_PAX_BODY_BYTES = 65_536_i64

    struct Entry
      getter name : String
      getter size : Int64
      getter directory : Bool
      # Raw tar header mode (offset 100), parsed as a strict octal integer.
      # Callers that materialize files apply the process umask themselves;
      # this value is exactly what the archive declared.
      getter mode : Int32

      def initialize(@name : String, @size : Int64, @directory : Bool, @mode : Int32)
      end
    end

    # Read-only bounded view over an IO, capping reads at `remaining` bytes so
    # a tar entry consumer cannot read past the entry boundary. Draining skips
    # any unread bytes to keep the underlying tar stream aligned.
    private class BoundedReader < IO
      getter remaining : Int64

      def initialize(@io : IO, @remaining : Int64)
      end

      def read(slice : Bytes) : Int32
        return 0 if @remaining <= 0

        to_read = Math.min(slice.size.to_i64, @remaining).to_i32
        read_bytes = @io.read(slice[0, to_read])
        @remaining -= read_bytes if read_bytes > 0
        read_bytes
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("read-only stream")
      end

      # Consumes any unread bytes within the entry bound so the next tar
      # header is reachable. Raises when the underlying stream ends early.
      def drain : Nil
        return if @remaining <= 0

        remaining = @remaining
        buffer = Bytes.new(8192)
        while remaining > 0
          to_read = Math.min(remaining, 8192_i64).to_i32
          read_bytes = @io.read(buffer[0, to_read])
          if read_bytes == 0
            raise Tar::Error.new(
              "truncated tar entry (expected #{@remaining} unread bytes, got #{@remaining - remaining})"
            )
          end
          remaining -= read_bytes
        end
        @remaining = 0_i64
      end
    end

    private enum EntryKind
      Regular
      Directory
      Skip
      LongName
      Pax
    end

    private struct Header
      getter name : String
      getter full_name : String
      getter size : Int64
      getter typeflag : Char
      getter linkname : String
      getter mode : Int32
      getter kind : EntryKind

      def initialize(@name : String, @full_name : String, @size : Int64,
                     @typeflag : Char, @linkname : String, @mode : Int32, @kind : EntryKind)
      end
    end

    # Iterates entries of a tar stream, yielding (Entry, data_io_or_nil).
    # File data is read fully into memory, preserving the original semantics;
    # use `each_entry_streaming` for payloads that must not be buffered.
    def self.each_entry(io : IO, & : Entry, IO? ->) : Nil
      each_entry_common(io, materialize: true) do |entry, data|
        yield entry, data
      end
    end

    # Iterates entries of a tar stream, yielding (Entry, data_io_or_nil) where
    # regular-file data is a bounded read-only view over the underlying IO.
    # The view is drained after the block returns (including on exception) so
    # the next tar header stays aligned. When the block raised, a drain failure
    # is suppressed: the block's exception is the one callers must see (for the
    # payload extractor that is `InstallError`, exit 5, not a tar truncation).
    def self.each_entry_streaming(io : IO, & : Entry, IO? ->) : Nil
      each_entry_common(io, materialize: false) do |entry, data|
        yield entry, data
      end
    end

    private def self.each_entry_common(io : IO, materialize : Bool, & : Entry, IO? ->) : Nil
      pending_long_name : String? = nil
      pending_pax_path : String? = nil
      loop do
        header = read_header(io)
        break unless header

        case header.kind
        when EntryKind::LongName
          data = read_entry_bytes(io, header.size)
          skip_padding(io, header.size)
          pending_long_name = String.new(data).chomp('\0')
          next
        when EntryKind::Pax
          if header.typeflag == 'x'
            # The extended header applies to the next file entry. Keeping the
            # previous value when this header carries no `path=` merges
            # consecutive extended headers, as readers like GNU tar do.
            pending_pax_path = read_pax_path(io, header.size) || pending_pax_path
          else
            # 'g' is global metadata: its body is advisory for the names we
            # yield, so it is skipped and never touches `pending_*`.
            skip_bytes(io, header.size)
          end
          skip_padding(io, header.size)
          next
        when EntryKind::Directory
          entry_name = pending_pax_path || pending_long_name || header.full_name
          pending_pax_path = nil
          pending_long_name = nil
          yield Entry.new(entry_name.chomp('/'), 0, true, header.mode), nil
          next
        when EntryKind::Skip
          pending_pax_path = nil
          pending_long_name = nil
          skip_bytes(io, header.size)
          skip_padding(io, header.size)
          next
        when EntryKind::Regular
          entry_name = pending_pax_path || pending_long_name || header.full_name
          pending_pax_path = nil
          pending_long_name = nil
          if materialize
            data = read_entry_bytes(io, header.size)
            yield Entry.new(entry_name, header.size, false, header.mode), IO::Memory.new(data)
            skip_padding(io, header.size)
          else
            reader = BoundedReader.new(io, header.size)
            begin
              yield Entry.new(entry_name, header.size, false, header.mode), reader
            rescue ex
              # The block failed (the payload extractor raises `InstallError`
              # for an oversized entry). Draining still *attempts* to realign
              # the stream for callers that keep reading, but a truncation
              # discovered here must not replace the original error: doing so
              # masked exit 5 as a tar error and sent the CLI down the generic
              # exit-1 path (task-408).
              begin
                reader.drain
                skip_padding(io, header.size)
              rescue
                # Deliberately ignored: `ex` below is the error that matters.
              end
              raise ex
            end
            # Normal exit: a truncated entry or padding is a genuine error.
            reader.drain
            skip_padding(io, header.size)
          end
          next
        end
      end
    end

    private def self.read_header(io : IO) : Header?
      header = Bytes.new(512)
      read = read_full(io, header)
      return nil if read == 0

      if read < 512
        raise Error.new("truncated tar header (#{read} bytes)")
      end

      name = header_string(header, 0, 100)
      size_field = header_string(header, 124, 12)
      typeflag = header[156].chr
      prefix = header_string(header, 345, 155)
      linkname = header_string(header, 157, 100)

      return nil if name.empty? && size_field.empty?

      mode = parse_mode(header[100, 8])
      size = parse_size(header[124, 12])
      full_name = prefix.empty? ? name : "#{prefix}/#{name}"
      kind = classify_entry(typeflag, full_name, linkname)
      Header.new(name, full_name, size, typeflag, linkname, mode, kind)
    end

    private def self.classify_entry(typeflag : Char, full_name : String, linkname : String) : EntryKind
      case typeflag
      when 'L'
        EntryKind::LongName
      when 'x', 'g'
        EntryKind::Pax
      when '5'
        EntryKind::Directory
      when '0', '\0'
        if full_name.ends_with?("/")
          EntryKind::Directory
        elsif linkname.empty?
          EntryKind::Regular
        else
          EntryKind::Skip
        end
      else
        EntryKind::Skip
      end
    end

    private def self.read_entry_bytes(io : IO, size : Int64) : Bytes
      data = Bytes.new(size)
      read_exact(io, data, size)
      data
    end

    # Reads and parses the body of a pax extended header (`x`) and returns the
    # `path` override, if any. The body is bounded before allocation: a header
    # claiming more than `MAX_PAX_BODY_BYTES` is a malformed archive, not a
    # huge path.
    private def self.read_pax_path(io : IO, size : Int64) : String?
      if size > MAX_PAX_BODY_BYTES
        raise Error.new(
          "pax extended header body is #{size} bytes, " \
          "exceeding the #{MAX_PAX_BODY_BYTES}-byte limit")
      end
      parse_pax_body(read_entry_bytes(io, size))
    end

    # Parses pax keyword records of the form `<length> <keyword>=<value>\n`,
    # where `<length>` is the whole record in bytes and counts its own digits.
    # Every structural defect raises `Tar::Error`: skipping a malformed record
    # would silently fall back to the short header name, which is exactly the
    # silent mismatch this parser exists to prevent.
    private def self.parse_pax_body(data : Bytes) : String?
      path : String? = nil
      offset = 0
      while offset < data.size
        record_start = offset
        length = 0_i64
        digit_count = 0
        while offset < data.size && data[offset] != 0x20_u8
          byte = data[offset]
          unless byte >= 0x30_u8 && byte <= 0x39_u8
            raise Error.new("invalid pax record at byte #{record_start}: non-decimal length prefix")
          end
          digit_count += 1
          if digit_count > 18
            raise Error.new("invalid pax record at byte #{record_start}: length prefix has too many digits")
          end
          length = length * 10 + (byte - 0x30_u8).to_i64
          offset += 1
        end
        if digit_count == 0
          raise Error.new("invalid pax record at byte #{record_start}: empty length prefix")
        end
        # `offset` stops either on the separating space or at the body end.
        if offset >= data.size
          raise Error.new("invalid pax record at byte #{record_start}: missing space after length prefix")
        end
        prefix_bytes = (offset - record_start + 1).to_i64
        offset += 1
        # The record must at least cover its prefix, a keyword separator and
        # the trailing newline.
        if length < prefix_bytes + 2
          raise Error.new("invalid pax record at byte #{record_start}: length #{length} is too small")
        end
        remaining = (data.size - record_start).to_i64
        if length > remaining
          raise Error.new(
            "invalid pax record at byte #{record_start}: length #{length} exceeds the #{remaining} remaining bytes")
        end
        record_end = (record_start + length).to_i32
        unless data[record_end - 1] == 0x0a_u8
          raise Error.new("invalid pax record at byte #{record_start}: missing newline at record end")
        end
        content = data[offset, record_end - 1 - offset]
        separator = content.index(0x3d_u8)
        if separator.nil?
          raise Error.new("invalid pax record at byte #{record_start}: missing '='")
        end
        if separator == 0
          raise Error.new("invalid pax record at byte #{record_start}: empty keyword")
        end
        keyword = String.new(content[0, separator])
        if keyword == "path"
          # Later records win, matching pax's replacement semantics.
          path = String.new(content[separator + 1, content.size - separator - 1])
        end
        offset = record_end
      end
      path
    end

    # Parses the 12-byte tar size field at offset 124. POSIX tar writes it as
    # octal ASCII digits, NUL/space padded. GNU's base-256 extension (first
    # byte's high bit set) and any non-octal byte are rejected rather than
    # treated as 0: silently reading a malformed size as an empty entry let the
    # payload limit check see 0 bytes and accept an entry the header never
    # described (task-408).
    private def self.parse_size(field : Bytes) : Int64
      if !field.empty? && (field[0] & 0x80_u8) != 0
        raise Error.new("unsupported base-256 size field: #{String.new(field).inspect}")
      end

      value = 0_i64
      digits = 0
      terminated = false
      field.each do |byte|
        if byte >= 0x30_u8 && byte <= 0x37_u8
          if terminated
            raise Error.new("invalid octal size field: #{String.new(field).inspect}")
          end
          value = value * 8 + byte.to_i64 - 0x30_i64
          digits += 1
        elsif byte == 0x00_u8 || byte == 0x20_u8
          terminated = true if digits > 0
        else
          raise Error.new("invalid octal size field: #{String.new(field).inspect}")
        end
      end
      if digits == 0
        raise Error.new("invalid octal size field: #{String.new(field).inspect}")
      end
      value
    end

    # Parses the 8-byte tar mode field at offset 100. POSIX tar writes it as
    # octal ASCII digits padded with NULs or spaces. This deliberately does not
    # reuse `parse_size`: a malformed mode must fail the install instead of
    # silently defaulting to 0 (which would strip every permission bit).
    private def self.parse_mode(field : Bytes) : Int32
      value = 0_i32
      digits = 0
      terminated = false
      field.each do |byte|
        if byte >= 0x30_u8 && byte <= 0x37_u8
          if terminated
            raise Error.new("invalid tar mode field: #{String.new(field).inspect}")
          end
          value = value * 8 + byte.to_i32 - 0x30
          digits += 1
        elsif byte == 0x00_u8 || byte == 0x20_u8
          terminated = true if digits > 0
        else
          raise Error.new("invalid tar mode field: #{String.new(field).inspect}")
        end
      end
      if digits == 0
        raise Error.new("invalid tar mode field: #{String.new(field).inspect}")
      end
      value
    end

    def self.header_string(header : Bytes, offset : Int32, length : Int32) : String
      slice = header[offset, length]
      end_index = 0
      while end_index < length && slice[end_index] != 0
        end_index += 1
      end
      # strip trailing spaces (numeric fields are right-aligned)
      text = String.new(slice[0, end_index]).rstrip
      text
    end

    def self.read_full(io : IO, buffer : Bytes) : Int32
      total = 0
      while total < buffer.size
        read = io.read(buffer[total..])
        break if read == 0
        total += read
      end
      total
    end

    def self.read_exact(io : IO, buffer : Bytes, expected : Int64) : Nil
      read = read_full(io, buffer)
      if read.to_i64 != expected
        raise Error.new("truncated tar entry (expected #{expected} bytes, got #{read})")
      end
    end

    def self.skip_bytes(io : IO, size : Int64) : Nil
      remaining = size
      buffer = Bytes.new(8192)
      while remaining > 0
        to_read = Math.min(remaining, 8192_i64).to_i32
        read = io.read(buffer[0, to_read])
        if read == 0
          raise Error.new("truncated tar entry (expected #{size} bytes to skip, #{remaining} remaining)")
        end
        remaining -= read
      end
    end

    def self.skip_padding(io : IO, size : Int64) : Nil
      padding = (512_i64 - (size % 512_i64)) % 512_i64
      skip_bytes(io, padding) if padding > 0
    end

    # Iterates entries of a .tar.gz stream.
    def self.each_gzip_entry(io : IO, & : Entry, IO? ->) : Nil
      Compress::Gzip::Reader.open(io) do |reader|
        each_entry(reader) do |entry, data|
          yield entry, data
        end
      end
    end

    # Iterates entries of a .tar.gz stream, yielding bounded streaming data
    # views for regular-file entries.
    def self.each_gzip_entry_streaming(io : IO, & : Entry, IO? ->) : Nil
      Compress::Gzip::Reader.open(io) do |reader|
        each_entry_streaming(reader) do |entry, data|
          yield entry, data
        end
      end
    end
  end
end
