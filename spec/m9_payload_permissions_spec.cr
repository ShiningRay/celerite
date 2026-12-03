require "./spec_helper"
require "../src/celerite/gem_package"
require "../src/celerite/installer"
require "../src/celerite/downloader"
require "compress/gzip"
require "file_utils"

# Builds a ustar header whose mode field (offset 100) is 7 octal digits + NUL,
# the layout GNU tar and RubyGems write for regular files.
private def m9perm_tar_header(name : String, size : Int64, mode : Int32) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte if index < 100 }
  (mode & 0o7777).to_s(8).rjust(7, '0').to_slice.each_with_index do |byte, index|
    header[100 + index] = byte
  end
  size.to_s(8).rjust(11, '0').to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = '0'.ord.to_u8
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = 0x30_u8
  header[264] = 0x30_u8
  header[148, 8].fill(0x20_u8)
  checksum = 0_u64
  header.each { |byte| checksum += byte }
  checksum.to_s(8).rjust(6, '0').to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = 0x20_u8
  header
end

private def m9perm_write_entry(io : IO, name : String, content : String, mode : Int32) : Nil
  bytes = content.to_slice
  io.write(m9perm_tar_header(name, bytes.size.to_i64, mode))
  io.write(bytes)
  padding = (512 - (bytes.size % 512)) % 512
  io.write(Bytes.new(padding)) if padding > 0
end

private def m9perm_gzip(data : String | Bytes) : Bytes
  bytes = data.is_a?(String) ? data.to_slice : data
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
  io.to_slice
end

private def m9perm_write_gem(path : String, metadata_yaml : String) : Nil
  data_tar_io = IO::Memory.new
  m9perm_write_entry(data_tar_io, "lib/perm_exec.sh", "#!/bin/sh\nexit 0\n", 0o755)
  m9perm_write_entry(data_tar_io, "lib/perm_data.txt", "plain data\n", 0o644)
  m9perm_write_entry(data_tar_io, "lib/perm_readonly.txt", "read only\n", 0o444)
  data_tar_io.write(Bytes.new(1024))
  data_gz = m9perm_gzip(data_tar_io.to_slice)

  metadata_gz = m9perm_gzip(metadata_yaml)

  File.open(path, "wb") do |io|
    [{"metadata.gz", metadata_gz}, {"data.tar.gz", data_gz}].each do |entry_name, content|
      io.write(m9perm_tar_header(entry_name, content.bytesize.to_i64, 0o644))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

private def m9perm_umask : Int32
  {% if flag?(:windows) %}
    0
  {% else %}
    mask = LibC.umask(0)
    LibC.umask(mask)
    mask.to_i32
  {% end %}
end

describe "task-402 payload permissions" do
  {% if flag?(:windows) %}
    it "aligns extracted payload permissions with the tar mode on POSIX" do
      pending! "POSIX permission bits cannot be asserted on Windows: Crystal chmod maps only the read-only bit (crystal/system/win32/file.cr:224-249), so 0755/0644 both appear as 0644"
    end
  {% else %}
    it "aligns extracted payload permissions with the tar mode on POSIX" do
      pending! "ruby not available" unless ruby_available?

      dir = File.tempname("m9-perm", "spec")
      Dir.mkdir_p(dir)
      begin
        fixture = File.join(__DIR__, "..", "fixtures", "gem-index", "gems", "json_pure-2.6.0.gem")
        metadata = Celerite::GemPackage.read_metadata(fixture).metadata_yaml.not_nil!
        metadata = metadata
          .sub("name: json_pure", "name: permgem")
          .sub("version: 2.6.0", "version: 1.0.0")
        metadata.should contain("name: permgem")

        gem_path = File.join(dir, "permgem-1.0.0.gem")
        m9perm_write_gem(gem_path, metadata)

        install_root = File.join(dir, "install")
        with_client do |client|
          installer = Celerite::Installer.new(install_root, "4.0.0", client,
            Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
          installer.install("permgem", "1.0.0", "ruby", nil, gem_file: gem_path).should be_true
        end

        umask = m9perm_umask
        gem_dir = File.join(install_root, "gems", "permgem-1.0.0")
        {"lib/perm_exec.sh"      => 0o755,
         "lib/perm_data.txt"     => 0o644,
         "lib/perm_readonly.txt" => 0o444,
        }.each do |relative, mode|
          path = File.join(gem_dir, relative)
          File.file?(path).should be_true
          expected = (mode & 0o7777) & ~umask & 0o777
          File.info(path).permissions.value.should eq(expected)
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  {% end %}
end
