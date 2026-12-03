require "./spec_helper"
require "compress/gzip"

private def tar_header(name : String, size : Int64, typeflag : Char = '0', prefix : String = "", linkname : String = "", mode : Int32 = 0o644) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte if index < 100 }
  mode_field = (mode & 0o7777).to_s(8).rjust(7, '0')
  mode_field.to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size_field = size.to_s(8).rjust(11, '0')
  size_field.to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = typeflag.ord.to_u8
  linkname.to_slice.each_with_index { |byte, index| header[157 + index] = byte if index < 100 }
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = 0x30_u8 # '0'
  header[264] = 0x30_u8 # '0'
  prefix.to_slice.each_with_index { |byte, index| header[345 + index] = byte if index < 155 }
  # checksum: sum of all bytes, with checksum field treated as spaces
  header[148, 8].fill(0x20_u8)
  checksum = 0_u64
  header.each { |byte| checksum += byte }
  checksum_field = checksum.to_s(8).rjust(6, '0')
  checksum_field.to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = 0x20_u8
  header
end

private def tar_padding(size : Int64) : Int32
  rem = (size % 512_i64).to_i32
  rem == 0 ? 0 : 512 - rem
end

private def write_tar_entry(io : IO, name : String, content : Bytes | String, typeflag : Char = '0', prefix : String = "", linkname : String = "", mode : Int32 = 0o644) : Nil
  bytes = content.is_a?(Bytes) ? content : content.to_slice
  io.write(tar_header(name, bytes.size.to_i64, typeflag, prefix, linkname, mode))
  io.write(bytes)
  pad = tar_padding(bytes.size.to_i64)
  io.write(Bytes.new(pad)) if pad > 0
end

private def write_tar_end(io : IO) : Nil
  io.write(Bytes.new(1024))
end

private def build_tar(entries : Array(NamedTuple(name: String, content: Bytes, typeflag: Char))) : Bytes
  io = IO::Memory.new
  entries.each do |e|
    write_tar_entry(io, e[:name], e[:content], e[:typeflag])
  end
  write_tar_end(io)
  io.to_slice.dup
end

private def build_simple_tar(name : String, content : Bytes) : Bytes
  build_tar([{name: name, content: content, typeflag: '0'}])
end

private def read_all_entries_each(tar : Bytes)
  entries = [] of {String, Int64, Bool, Bytes?}
  Celerite::Tar.each_entry(IO::Memory.new(tar)) do |entry, data|
    bytes = data ? data.gets_to_end.to_slice.dup : nil
    entries << {entry.name, entry.size, entry.directory, bytes}
  end
  entries
end

private def read_all_entries_streaming(tar : Bytes)
  entries = [] of {String, Int64, Bool, Bytes?}
  Celerite::Tar.each_entry_streaming(IO::Memory.new(tar)) do |entry, data|
    bytes = data ? data.gets_to_end.to_slice.dup : nil
    entries << {entry.name, entry.size, entry.directory, bytes}
  end
  entries
end

describe Celerite::Tar do
  describe ".each_entry_streaming" do
    it "reads a 2 MiB single-entry tar with bytes identical to each_entry" do
      size = 2 * 1024 * 1024
      random = Random.new(397_u64)
      content = Bytes.new(size)
      random.random_bytes(content)

      tar = build_simple_tar("big.bin", content)

      expected = read_all_entries_each(tar)
      actual = read_all_entries_streaming(tar)

      actual.size.should eq(1)
      expected.size.should eq(1)
      actual[0][0].should eq("big.bin")
      actual[0][1].should eq(size.to_i64)
      actual[0][2].should be_false
      actual[0][3].not_nil!.should eq(content)
      actual.should eq(expected)
    end

    it "reads a multi-entry tar with bytes identical to each_entry" do
      a = "alpha-content\n".to_slice
      b = Bytes.new(4096) { |i| (i % 251).to_u8 }
      c = "trailing".to_slice
      tar = build_tar([
        {name: "a.txt", content: a.dup, typeflag: '0'},
        {name: "dir/sub/b.bin", content: b.dup, typeflag: '0'},
        {name: "z.txt", content: c.dup, typeflag: '0'},
      ])

      expected = read_all_entries_each(tar)
      actual = read_all_entries_streaming(tar)
      actual.should eq(expected)
      actual.map(&.[0]).should eq(["a.txt", "dir/sub/b.bin", "z.txt"])
    end

    it "handles a 0-byte entry" do
      tar = build_tar([
        {name: "empty.txt", content: Bytes.empty, typeflag: '0'},
        {name: "after.txt", content: "ok".to_slice, typeflag: '0'},
      ])

      actual = read_all_entries_streaming(tar)
      actual.size.should eq(2)
      actual[0][0].should eq("empty.txt")
      actual[0][1].should eq(0_i64)
      actual[0][3].not_nil!.size.should eq(0)
      actual[1][0].should eq("after.txt")
      String.new(actual[1][3].not_nil!).should eq("ok")
      actual.should eq(read_all_entries_each(tar))
    end

    it "carries the tar mode field in both iteration APIs" do
      io = IO::Memory.new
      write_tar_entry(io, "tool.sh", "#!/bin/sh\n", mode: 0o755)
      write_tar_entry(io, "data.txt", "data", mode: 0o644)
      write_tar_entry(io, "readonly.txt", "ro", mode: 0o444)
      write_tar_end(io)
      tar = io.to_slice.dup

      each_modes = [] of Int32
      Celerite::Tar.each_entry(IO::Memory.new(tar)) do |entry, _data|
        each_modes << entry.mode
      end

      streaming_modes = [] of Int32
      Celerite::Tar.each_entry_streaming(IO::Memory.new(tar)) do |entry, _data|
        streaming_modes << entry.mode
      end

      each_modes.should eq([0o755, 0o644, 0o444])
      streaming_modes.should eq([0o755, 0o644, 0o444])
    end

    it "raises Tar::Error on a non-octal mode field" do
      tar = build_simple_tar("bad.txt", "x".to_slice)
      "00009abc".to_slice.each_with_index { |byte, index| tar[100 + index] = byte }

      each_error = expect_raises(Celerite::Tar::Error) do
        read_all_entries_each(tar)
      end
      each_error.message.to_s.should contain("invalid tar mode field")

      streaming_error = expect_raises(Celerite::Tar::Error) do
        read_all_entries_streaming(tar)
      end
      streaming_error.message.to_s.should contain("invalid tar mode field")
    end

    it "advances to next header when block is not fully read" do
      tar = build_tar([
        {name: "first.bin", content: "0123456789abcdef".to_slice, typeflag: '0'},
        {name: "second.txt", content: "after".to_slice, typeflag: '0'},
      ])

      names = [] of String
      partial = ""
      second = ""
      Celerite::Tar.each_entry_streaming(IO::Memory.new(tar)) do |entry, data|
        names << entry.name
        if entry.name == "first.bin"
          buf = Bytes.new(10)
          read = data.not_nil!.read(buf)
          partial = String.new(buf[0, read])
          # intentionally do not read remaining bytes
        elsif entry.name == "second.txt"
          second = data.not_nil!.gets_to_end
        end
      end

      names.should eq(["first.bin", "second.txt"])
      partial.should eq("0123456789")
      second.should eq("after")
    end

    it "raises when an entry size exceeds the actual stream length" do
      io = IO::Memory.new
      content = "short".to_slice
      io.write(tar_header("trunc.bin", 1024_i64, '0'))
      io.write(content)
      # no padding, no end blocks, stream ends early
      tar = io.to_slice

      expect_raises(Celerite::Tar::Error) do
        Celerite::Tar.each_entry_streaming(IO::Memory.new(tar)) do |_entry, data|
          data.not_nil!.gets_to_end
        end
      end
    end

    it "raises on truncated entry in each_entry as well" do
      io = IO::Memory.new
      io.write(tar_header("trunc.bin", 1024_i64, '0'))
      io.write("short".to_slice)
      tar = io.to_slice

      expect_raises(Celerite::Tar::Error) do
        read_all_entries_each(tar)
      end
    end

    it "drains remaining bytes even when the block raises" do
      tar = build_tar([
        {name: "boom.bin", content: "0123456789abcdef".to_slice, typeflag: '0'},
        {name: "ok.txt", content: "still-ok".to_slice, typeflag: '0'},
      ])

      io = IO::Memory.new(tar)
      seen = [] of String
      expect_raises(Exception, "boom") do
        Celerite::Tar.each_entry_streaming(io) do |entry, data|
          seen << entry.name
          if entry.name == "boom.bin"
            buf = Bytes.new(4)
            data.not_nil!.read(buf)
            raise "boom"
          end
        end
      end
      seen.should eq(["boom.bin"])

      # Continue on the SAME underlying IO: the ensure drained `boom.bin` and
      # skipped its padding, so the next header must be `ok.txt` with its full
      # content. A fresh IO would not prove the stream stayed aligned.
      next_names = [] of String
      next_contents = [] of String
      Celerite::Tar.each_entry_streaming(io) do |entry, data|
        next_names << entry.name
        next_contents << data.not_nil!.gets_to_end
      end
      next_names.should eq(["ok.txt"])
      next_contents.should eq(["still-ok"])
    end
  end

  describe ".each_gzip_entry_streaming" do
    it "extracts .gem-style data.tar.gz with bytes identical to each_gzip_entry" do
      metadata = "--- !ruby/object:Gem::Specification\nname: demo\nversion: !ruby/object:Gem::Version\n  version: 1.0.0\n".to_slice
      file_a = "hello from data\n".to_slice
      file_b = Bytes.new(8192) { |i| ((i * 7) % 253).to_u8 }

      data_tar_io = IO::Memory.new
      write_tar_entry(data_tar_io, "lib/demo.rb", file_a)
      write_tar_entry(data_tar_io, "lib/payload.bin", file_b)
      write_tar_end(data_tar_io)
      data_tar_gz = IO::Memory.new
      Compress::Gzip::Writer.open(data_tar_gz) { |gz| gz.write(data_tar_io.to_slice) }
      data_tar_gz_bytes = data_tar_gz.to_slice.dup

      gem_io = IO::Memory.new
      write_tar_entry(gem_io, "metadata.gz", metadata)
      write_tar_entry(gem_io, "data.tar.gz", data_tar_gz_bytes)
      write_tar_end(gem_io)
      gem_bytes = gem_io.to_slice.dup

      # Extract via existing each_gzip_entry
      expected = [] of {String, Bytes}
      Celerite::Tar.each_entry(IO::Memory.new(gem_bytes)) do |entry, data|
        next unless entry.name == "data.tar.gz"
        Celerite::Tar.each_gzip_entry(IO::Memory.new(data.not_nil!.gets_to_end.to_slice)) do |inner, inner_data|
          next if inner.directory
          expected << {inner.name, inner_data.not_nil!.gets_to_end.to_slice.dup}
        end
      end

      # Extract via streaming
      actual = [] of {String, Bytes}
      Celerite::Tar.each_entry_streaming(IO::Memory.new(gem_bytes)) do |entry, data|
        next unless entry.name == "data.tar.gz"
        Celerite::Tar.each_gzip_entry_streaming(data.not_nil!) do |inner, inner_data|
          next if inner.directory
          actual << {inner.name, inner_data.not_nil!.gets_to_end.to_slice.dup}
        end
      end

      actual.should eq(expected)
      actual.map(&.[0]).should eq(["lib/demo.rb", "lib/payload.bin"])
    end
  end
  describe Celerite::Installer do
    it "accepts nested payload paths inside the destination" do
      destination = File.join(Dir.tempdir, "celerite-t397-root")
      resolved = Celerite::Installer.payload_destination(destination, "lib/demo.rb")
      resolved.should eq(File.expand_path(File.join(destination, "lib", "demo.rb")))
    end

    it "rejects payload entries that escape the destination" do
      destination = File.join(Dir.tempdir, "celerite-t397-root")
      error = expect_raises(Celerite::Error) do
        Celerite::Installer.payload_destination(destination, "../escape.rb")
      end
      error.message.should eq("path traversal in gem payload: ../escape.rb")
    end

    it "rejects absolute payload entries" do
      destination = File.join(Dir.tempdir, "celerite-t397-root")
      expect_raises(Celerite::Error, "path traversal in gem payload") do
        Celerite::Installer.payload_destination(destination, "/etc/passwd")
      end
    end
  end
end
