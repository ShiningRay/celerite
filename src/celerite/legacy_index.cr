require "compress/gzip"

require "./errors"

module Celerite
  # Raised when a legacy RubyGems index (`specs.4.8.gz` family) is not in the
  # exact gzip + Marshal 4.8 shape this reader can prove. The reader never
  # guesses: unknown tags, wrong arities, truncated streams, runaway nesting and
  # oversized entry/object tables are all fatal.
  class LegacyIndexError < Error
  end

  # Reader for the legacy RubyGems index files Bundler falls back to when the
  # compact index is unavailable.
  #
  # The payload is a gzip-compressed `Marshal.dump` of
  # `[[name, Gem::Version, platform], ...]` written by RubyGems'
  # `indexer.rb`. Marshal is a versioned, general-purpose format; this module
  # accepts only the subset those files actually use and fails closed on
  # everything else. It never shells out to Ruby.
  #
  # `each_gz` / `each` stream tuples instead of materialising the root array:
  # a tuple is read, yielded once, and then released from the Marshal object
  # table, so the real rubygems.org index (1,777,227 entries) can be walked
  # without keeping every tuple alive. Strings and `Gem::Version` wrappers stay
  # alive because later `@` links reuse them; a link into a released tuple is an
  # error rather than a silent resurrection.
  module LegacyIndex
    record Entry, name : String, version : String, platform : String

    # Upper bounds keep a hostile or corrupt index from exhausting memory.
    MAX_DECOMPRESSED_BYTES = 64 * 1024 * 1024
    # rubygems.org's real `specs.4.8.gz` carries 1,777,227 tuples; the bound is
    # deliberately above that so the whole index parses, yet still finite.
    MAX_ENTRIES = 4_000_000
    # Real indexes nest three levels (root array, tuple, version payload). A
    # 100,000-deep array must fail with `LegacyIndexError`, not take the Crystal
    # runtime stack down with it.
    MAX_DEPTH = 512
    # Link-reusable objects (strings and `Gem::Version` wrappers) stay live for
    # the whole stream; tuples are released after their entry is yielded and do
    # not count against this bound.
    MAX_OBJECTS = 4_000_000

    MARSHAL_MAJOR = 4_u8
    MARSHAL_MINOR = 8_u8

    # Parses a gzip-compressed index file.
    def self.parse_gz(path : String) : Array(Entry)
      entries = [] of Entry
      each_gz(path) { |entry| entries << entry }
      entries
    end

    # Parses an already-decompressed Marshal payload.
    def self.parse(bytes : Bytes) : Array(Entry)
      entries = [] of Entry
      each(bytes) { |entry| entries << entry }
      entries
    end

    # Streams a gzip-compressed index file, yielding one entry at a time.
    def self.each_gz(path : String, & : Entry ->) : Nil
      Reader.new(decompress(path)).each { |entry| yield entry }
    end

    # Streams an already-decompressed Marshal payload, yielding one entry at a
    # time.
    def self.each(bytes : Bytes, & : Entry ->) : Nil
      Reader.new(bytes).each { |entry| yield entry }
    end

    private def self.decompress(path : String) : Bytes
      output = IO::Memory.new
      File.open(path, "rb") do |file|
        Compress::Gzip::Reader.open(file) do |gzip|
          buffer = Bytes.new(8192)
          loop do
            read = gzip.read(buffer)
            break if read == 0

            if output.size + read > MAX_DECOMPRESSED_BYTES
              raise LegacyIndexError.new(
                "#{path}: decompressed index exceeds #{MAX_DECOMPRESSED_BYTES} bytes"
              )
            end
            output.write(buffer[0, read])
          end
        end
      end
      output.to_slice
    rescue ex : LegacyIndexError
      raise ex
    rescue ex : Compress::Gzip::Error | IO::Error | File::Error
      raise LegacyIndexError.new("cannot decompress #{path}: #{ex.message}")
    end

    private class Reader
      abstract class Value
        getter offset : Int32
        # Index into the Marshal object table, or -1 when the value has no slot.
        property object_index : Int32 = -1

        def initialize(@offset : Int32)
        end
      end

      private class StringValue < Value
        getter value : String

        def initialize(offset : Int32, @value : String)
          super(offset)
        end
      end

      private class VersionValue < Value
        property value : String

        def initialize(offset : Int32, @value : String)
          super(offset)
        end
      end

      private class BoolValue < Value
        getter value : Bool

        def initialize(offset : Int32, @value : Bool)
          super(offset)
        end
      end

      private class ArrayValue < Value
        getter items : Array(Value)

        def initialize(offset : Int32, @items : Array(Value))
          super(offset)
        end
      end

      MAX_IVARS = 64

      def initialize(@bytes : Bytes)
        @offset = 0
        @symbols = [] of String
        @objects = [] of Value?
        @retained_objects = 0
      end

      # Walks the root array one tuple at a time, yielding each `Entry` and then
      # releasing its tuple slot. Reading lazily is what makes the release
      # observable: a later `@` link to an already-yielded tuple fails closed.
      def each(& : Entry ->) : Nil
        read_magic
        root_offset = @offset
        unless @bytes[@offset]? == 0x5b_u8 # [
          # A non-array root falls through the ordinary reader so an
          # unsupported root tag still reports as an unsupported tag rather
          # than as a shape error.
          read_value
          fail!("expected Array root", root_offset)
        end

        @offset += 1
        length = read_long
        if length < 0 || length > MAX_ENTRIES
          fail!("array length #{length} exceeds limit #{MAX_ENTRIES}", root_offset)
        end

        # Ruby's Marshal gives the root array object slot 0; links in real
        # indexes are numbered against it, so it must be reserved even though
        # its elements are streamed rather than stored.
        root = ArrayValue.new(root_offset, [] of Value)
        register(root, retained: false, offset: root_offset)

        length.to_i32.times do
          item = read_value(1)
          entry = read_entry(item)
          yield entry
          release(item)
        end

        if @offset != @bytes.size
          fail!("trailing bytes after marshal root", @offset)
        end
      end

      private def release(value : Value) : Nil
        index = value.object_index
        return if index < 0

        @objects[index] = nil
      end

      private def read_magic : Nil
        major = read_byte
        minor = read_byte
        return if major == MARSHAL_MAJOR && minor == MARSHAL_MINOR

        fail!("unsupported marshal version #{major}.#{minor}", 0)
      end

      private def read_entry(value : Value) : Entry
        tuple = value.as?(ArrayValue)
        unless tuple
          fail!("expected 3-element tuple", value.offset)
        end
        unless tuple.items.size == 3
          fail!("expected 3-element tuple (got #{tuple.items.size})", tuple.offset)
        end

        name = string_field(tuple.items[0], "name")
        version = version_field(tuple.items[1])
        platform = string_field(tuple.items[2], "platform")

        Entry.new(name, version, platform)
      end

      private def string_field(value : Value, field : String) : String
        case value
        when StringValue
          value.value
        else
          fail!("expected String #{field}", value.offset)
        end
      end

      private def version_field(value : Value) : String
        case value
        when VersionValue
          value.value
        else
          fail!("expected Gem::Version", value.offset)
        end
      end

      private def read_value(depth : Int32 = 0) : Value
        start = @offset
        if depth > MAX_DEPTH
          fail!("marshal nesting depth #{depth} exceeds limit #{MAX_DEPTH}", start)
        end

        tag = read_byte

        case tag
        when 0x54_u8 # T
          BoolValue.new(start, true)
        when 0x49_u8 # I
          value = read_value(depth + 1)
          count = read_long
          if count < 0 || count > MAX_IVARS
            fail!("invalid ivar count #{count}", start)
          end
          count.times do
            read_symbol
            read_value(depth + 1)
          end
          value
        when 0x22_u8 # "
          value = StringValue.new(start, read_string_body(start))
          register(value, retained: true, offset: start)
          value
        when 0x5b_u8 # [
          length = read_long
          if length < 0 || length > MAX_ENTRIES
            fail!("array length #{length} exceeds limit #{MAX_ENTRIES}", start)
          end

          items = [] of Value
          value = ArrayValue.new(start, items)
          register(value, retained: false, offset: start)
          length.to_i32.times { items << read_value(depth + 1) }
          value
        when 0x55_u8 # U
          class_name = read_symbol
          unless class_name == "Gem::Version"
            fail!("unsupported user-defined class #{class_name}", start)
          end

          value = VersionValue.new(start, "")
          register(value, retained: true, offset: start)
          value.value = read_version_payload(start, depth + 1)
          value
        when 0x40_u8 # @
          index = read_long
          if index < 0 || index >= @objects.size
            fail!("object link #{index} out of range (#{@objects.size} objects)", start)
          end

          linked = @objects[index.to_i32]
          unless linked
            fail!("object link to released tuple", start)
          end
          linked
        else
          fail!("unsupported marshal tag 0x#{tag.to_s(16).rjust(2, '0')}", start)
        end
      end

      private def register(value : Value, retained : Bool, offset : Int32) : Nil
        if retained
          @retained_objects += 1
          if @retained_objects > MAX_OBJECTS
            fail!(
              "index retains #{@retained_objects} linkable objects (limit #{MAX_OBJECTS})",
              offset
            )
          end
        end

        value.object_index = @objects.size
        @objects << value
      end

      private def read_version_payload(offset : Int32, depth : Int32) : String
        payload = read_value(depth)

        case payload
        when VersionValue
          payload.value
        when StringValue
          payload.value
        when ArrayValue
          unless payload.items.size == 1
            fail!("Gem::Version payload must contain one version string", offset)
          end

          item = payload.items[0]
          case item
          when StringValue, VersionValue
            item.value
          else
            fail!("Gem::Version payload must be a version string", item.offset)
          end
        else
          fail!("Gem::Version payload must be a version string", offset)
        end
      end

      private def read_symbol : String
        start = @offset
        tag = read_byte

        case tag
        when 0x3a_u8 # :
          symbol = read_string_body(start)
          @symbols << symbol
          symbol
        when 0x3b_u8 # ;
          index = read_long
          if index < 0 || index >= @symbols.size
            fail!("symbol link #{index} out of range (#{@symbols.size} symbols)", start)
          end
          @symbols[index.to_i32]
        else
          fail!("expected Symbol, got tag 0x#{tag.to_s(16).rjust(2, '0')}", start)
        end
      end

      private def read_string_body(start : Int32) : String
        length = read_long
        if length < 0 || length > @bytes.size - @offset
          fail!("invalid string length #{length}", start)
        end

        value = String.new(@bytes[@offset, length.to_i32])
        @offset += length.to_i32
        unless value.valid_encoding?
          fail!("string is not valid UTF-8", start)
        end
        value
      end

      private def read_long : Int64
        byte = read_byte.to_i32

        if byte == 0
          0_i64
        elsif byte > 4 && byte < 128
          # Small positive: encoded as value + 5.
          (byte - 5).to_i64
        elsif byte >= 128 && byte < 251
          # Small negative: encoded as (value - 5) in signed int8 space.
          (byte - 251).to_i64
        elsif byte >= 1 && byte <= 4
          # Positive multi-byte value, little-endian.
          value = 0_u64
          byte.times do |index|
            value |= read_byte.to_u64 << (8 * index)
          end
          value.to_i64
        else
          # Negative multi-byte value (byte is 251..255 => signed -5..-1):
          # read |count| bytes little-endian, then sign-extend by
          # subtracting 2**(8*count).
          count = 256 - byte
          value = 0_u64
          count.times do |index|
            value |= read_byte.to_u64 << (8 * index)
          end
          (value.to_i64 - (1_i64 << (8 * count)))
        end
      end

      private def read_byte : UInt8
        if @offset >= @bytes.size
          raise LegacyIndexError.new("unexpected end of marshal stream at offset #{@offset}")
        end

        byte = @bytes[@offset]
        @offset += 1
        byte
      end

      private def fail!(message : String, offset : Int32) : NoReturn
        raise LegacyIndexError.new("#{message} at offset #{offset}")
      end
    end
  end
end
