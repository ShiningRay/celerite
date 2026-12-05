require "./spec_helper"

# task-441: pax extended headers ('x') carry paths that do not fit the 100-byte
# ustar name field (long ASCII names, and any non-ASCII name, which pax writers
# escape with a `path=` record). Both iteration APIs must apply that record to
# the next entry, and malformed records must fail closed instead of silently
# falling back to the short header name.
private PAX_FIXTURE_DIR = File.expand_path("fixtures/tar", __DIR__)
private PAX_LONG_PATH   = "lib/" + ("a" * 120) + ".rb"
private PAX_UNI_PATH    = "lib/日本語.rb"

private def pax_tar_header(name : String, size : Int64, typeflag : Char = '0', mode : Int32 = 0o644) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte if index < 100 }
  mode_field = (mode & 0o7777).to_s(8).rjust(7, '0')
  mode_field.to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size_field = size.to_s(8).rjust(11, '0')
  size_field.to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = typeflag.ord.to_u8
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = 0x30_u8
  header[264] = 0x30_u8
  header[148, 8].fill(0x20_u8)
  checksum = 0_u64
  header.each { |byte| checksum += byte }
  checksum_field = checksum.to_s(8).rjust(6, '0')
  checksum_field.to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = 0x20_u8
  header
end

private def pax_write_entry(io : IO, name : String, content : Bytes, typeflag : Char = '0') : Nil
  io.write(pax_tar_header(name, content.size.to_i64, typeflag))
  io.write(content)
  padding = (512 - (content.size % 512)) % 512
  io.write(Bytes.new(padding)) if padding > 0
end

# Builds one well-formed pax record: `<length> <keyword>=<value>\n`, where the
# length counts the whole record including its own digits.
private def pax_record(keyword : String, value : String) : String
  pax_owned_record("#{keyword}=#{value}\n")
end

# Prefixes `body` with its own byte length. Used to craft records whose body is
# deliberately malformed while the length prefix stays consistent.
private def pax_owned_record(body : String) : String
  length = body.bytesize + 2
  loop do
    candidate = "#{length} #{body}"
    return candidate if candidate.bytesize == length
    length = candidate.bytesize
  end
end

private def pax_read_each(io : IO) : Array({String, Int64, Bool, String})
  entries = [] of {String, Int64, Bool, String}
  Celerite::Tar.each_entry(io) do |entry, data|
    entries << {entry.name, entry.size, entry.directory, data ? data.gets_to_end : ""}
  end
  entries
end

private def pax_read_streaming(io : IO) : Array({String, Int64, Bool, String})
  entries = [] of {String, Int64, Bool, String}
  Celerite::Tar.each_entry_streaming(io) do |entry, data|
    entries << {entry.name, entry.size, entry.directory, data ? data.gets_to_end : ""}
  end
  entries
end

private def pax_fixture_bytes(name : String) : Bytes
  File.read(File.join(PAX_FIXTURE_DIR, name)).to_slice
end

private def pax_tar_with(&) : Bytes
  io = IO::Memory.new
  yield io
  io.write(Bytes.new(1024))
  io.to_slice.dup
end

describe Celerite::Tar do
  describe "pax extended headers" do
    it "applies a path longer than the ustar name field in both APIs" do
      PAX_LONG_PATH.bytesize.should be > 100
      bytes = pax_fixture_bytes("pax_long_path.tar")

      # The fixture's ustar header only holds the short placeholder name; the
      # long name exists solely in the `x` header's `path=` record.
      each_entries = pax_read_each(IO::Memory.new(bytes))
      streaming_entries = pax_read_streaming(IO::Memory.new(bytes))

      [each_entries, streaming_entries].each do |entries|
        entries.size.should eq(1)
        entries[0][0].should eq(PAX_LONG_PATH)
        entries[0][0].should_not eq("lib/long-truncated.rb")
        entries[0][3].should eq("long pax path payload\n")
      end
      streaming_entries.should eq(each_entries)
    end

    it "applies a non-ASCII (UTF-8) pax path in both APIs" do
      bytes = pax_fixture_bytes("pax_nonascii.tar")

      each_entries = pax_read_each(IO::Memory.new(bytes))
      streaming_entries = pax_read_streaming(IO::Memory.new(bytes))

      [each_entries, streaming_entries].each do |entries|
        entries.size.should eq(1)
        entries[0][0].should eq(PAX_UNI_PATH)
        entries[0][0].bytesize.should eq(PAX_UNI_PATH.bytesize)
        entries[0][3].should eq("non-ascii pax path payload\n")
      end
      streaming_entries.should eq(each_entries)
    end

    it "ignores a global 'g' pax header when naming the following entry" do
      bytes = pax_fixture_bytes("pax_global.tar")

      # The fixture's global header carries `path=lib/hijacked.rb`; it is
      # global metadata, not an extension for the next entry.
      each_entries = pax_read_each(IO::Memory.new(bytes))
      streaming_entries = pax_read_streaming(IO::Memory.new(bytes))

      [each_entries, streaming_entries].each do |entries|
        entries.size.should eq(1)
        entries[0][0].should eq("lib/plain.rb")
        entries[0][3].should eq("global header must not rename me\n")
      end
      streaming_entries.should eq(each_entries)
    end

    it "applies a pax path only to the next entry" do
      bytes = pax_tar_with do |io|
        pax_write_entry(io, "PaxHeaders/first", pax_record("path", PAX_LONG_PATH).to_slice, 'x')
        pax_write_entry(io, "lib/first-header.rb", "first".to_slice)
        pax_write_entry(io, "lib/second.rb", "second".to_slice)
      end

      names = pax_read_each(IO::Memory.new(bytes)).map(&.[0])
      names.should eq([PAX_LONG_PATH, "lib/second.rb"])
      pax_read_streaming(IO::Memory.new(bytes)).map(&.[0]).should eq(names)
    end

    it "keeps the header name when the pax header carries no path record" do
      bytes = pax_tar_with do |io|
        pax_write_entry(io, "PaxHeaders/mtime", pax_record("mtime", "1700000000").to_slice, 'x')
        pax_write_entry(io, "lib/short.rb", "short".to_slice)
      end

      pax_read_each(IO::Memory.new(bytes)).map(&.[0]).should eq(["lib/short.rb"])
      pax_read_streaming(IO::Memory.new(bytes)).map(&.[0]).should eq(["lib/short.rb"])
    end

    it "raises Tar::Error when a pax record length prefix exceeds the body in both APIs" do
      bytes = pax_fixture_bytes("pax_malformed.tar")

      each_error = expect_raises(Celerite::Tar::Error) { pax_read_each(IO::Memory.new(bytes)) }
      each_error.message.to_s.should contain("exceeds")
      streaming_error = expect_raises(Celerite::Tar::Error) { pax_read_streaming(IO::Memory.new(bytes)) }
      streaming_error.message.to_s.should contain("exceeds")
    end

    it "raises Tar::Error on a pax record without '=' or without a newline in both APIs" do
      no_equals = pax_tar_with do |io|
        pax_write_entry(io, "PaxHeaders/no-equals", pax_owned_record("mtime1700000000\n").to_slice, 'x')
        pax_write_entry(io, "lib/never.rb", "never".to_slice)
      end
      each_error = expect_raises(Celerite::Tar::Error) { pax_read_each(IO::Memory.new(no_equals)) }
      each_error.message.to_s.should contain("missing '='")
      streaming_error = expect_raises(Celerite::Tar::Error) { pax_read_streaming(IO::Memory.new(no_equals)) }
      streaming_error.message.to_s.should contain("missing '='")

      no_newline = pax_tar_with do |io|
        pax_write_entry(io, "PaxHeaders/no-newline", pax_owned_record("path=lib/x.rbX").to_slice, 'x')
        pax_write_entry(io, "lib/never.rb", "never".to_slice)
      end
      each_error = expect_raises(Celerite::Tar::Error) { pax_read_each(IO::Memory.new(no_newline)) }
      each_error.message.to_s.should contain("missing newline")
      streaming_error = expect_raises(Celerite::Tar::Error) { pax_read_streaming(IO::Memory.new(no_newline)) }
      streaming_error.message.to_s.should contain("missing newline")
    end

    it "raises Tar::Error when a pax body exceeds the 64 KiB bound in both APIs" do
      huge = IO::Memory.new
      # 65_536 is the reader's documented bound; keep it literal so this spec can
      # also run against revisions that predate the constant.
      huge.write(pax_tar_header("PaxHeaders/huge", 65_536_i64 + 1, 'x'))
      bytes = huge.to_slice.dup

      # The bound is checked from the header alone, before the body is read.
      expect_raises(Celerite::Tar::Error, "exceeding") { pax_read_each(IO::Memory.new(bytes)) }
      expect_raises(Celerite::Tar::Error, "exceeding") { pax_read_streaming(IO::Memory.new(bytes)) }
    end

    [{"pax_long_path.gem", PAX_LONG_PATH, "long pax path payload\n"},
     {"pax_nonascii.gem", PAX_UNI_PATH, "non-ascii pax path payload\n"}].each do |gem_name, expected_name, expected_content|
      it "reads the pax path from #{gem_name} through both .gem iteration APIs" do
        gem_bytes = pax_fixture_bytes(gem_name)
        each_entries = [] of {String, String}
        Celerite::Tar.each_entry(IO::Memory.new(gem_bytes)) do |entry, data|
          next unless entry.name == "data.tar.gz"
          Celerite::Tar.each_gzip_entry(IO::Memory.new(data.not_nil!.gets_to_end.to_slice)) do |inner, inner_data|
            each_entries << {inner.name, inner_data.not_nil!.gets_to_end}
          end
        end

        streaming_entries = [] of {String, String}
        Celerite::Tar.each_entry_streaming(IO::Memory.new(gem_bytes)) do |entry, data|
          next unless entry.name == "data.tar.gz"
          Celerite::Tar.each_gzip_entry_streaming(data.not_nil!) do |inner, inner_data|
            streaming_entries << {inner.name, inner_data.not_nil!.gets_to_end}
          end
        end

        each_entries.should eq([{expected_name, expected_content}])
        streaming_entries.should eq(each_entries)
      end
    end
  end
end
