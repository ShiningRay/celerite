require "./spec_helper"
require "../src/celerite/bridge/client"
require "../src/celerite/downloader"
require "../src/celerite/install_error"
require "../src/celerite/installer"
require "file_utils"

# task-408: the tar size field and the streaming cleanup path are fail-closed.
#
# Before this task `Tar.parse_size` returned 0 for a size field it could not
# parse (GNU base-256 or any non-octal byte), so the payload size check saw an
# empty entry and accepted it. The streaming `ensure` also let a `Tar::Error`
# from `BoundedReader#drain` replace the block's exception: an oversized payload
# reported `InstallError` (exit 5) to the extractor, but the CLI saw a tar error
# and exited 1. These examples pin both directions plus the legal encodings.
private def ts_header(name : String, size_field : Bytes) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  "0000644".to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size_field.copy_to(header[124, size_field.size])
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

private def ts_octal_field(size : Int64) : Bytes
  field = Bytes.new(12)
  size.to_s(8).rjust(11, '0').to_slice.copy_to(field)
  field
end

private def ts_tar_header(name : String, size : Int64) : Bytes
  ts_header(name, ts_octal_field(size))
end

private def ts_gzip(data : Bytes) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(data) }
  io.to_slice
end

private def ts_collect(tar : Bytes, streaming : Bool) : Array({String, Int64, String})
  entries = [] of {String, Int64, String}
  io = IO::Memory.new(tar)
  if streaming
    Celerite::Tar.each_entry_streaming(io) do |entry, data|
      entries << {entry.name, entry.size, data.not_nil!.gets_to_end}
    end
  else
    Celerite::Tar.each_entry(io) do |entry, data|
      entries << {entry.name, entry.size, data.not_nil!.gets_to_end}
    end
  end
  entries
end

private def ts_collect_error(tar : Bytes, streaming : Bool) : Exception?
  err = nil
  io = IO::Memory.new(tar)
  begin
    if streaming
      Celerite::Tar.each_entry_streaming(io) { |_entry, _data| }
    else
      Celerite::Tar.each_entry(io) { |_entry, _data| }
    end
  rescue ex
    err = ex
  end
  err
end

private def ts_metadata(name : String) : String
  <<-YAML
  --- !ruby/object:Gem::Specification
  name: #{name}
  version: !ruby/object:Gem::Version
    version: 1.0.0
  platform: ruby
  original_platform: ""
  authors:
  - test
  bindir: bin
  cert_chain: []
  date: 2026-01-01 00:00:00.000000000 Z
  dependencies: []
  description: test gem
  email:
  executables: []
  extensions: []
  extra_rdoc_files: []
  files:
  - lib/#{name}.rb
  homepage: ""
  licenses: []
  metadata: {}
  rdoc_options: []
  require_paths:
  - lib
  required_ruby_version: !ruby/object:Gem::Requirement
    requirements:
    - - ">="
      - !ruby/object:Gem::Version
        version: '0'
  required_rubygems_version: !ruby/object:Gem::Requirement
    requirements:
    - - ">="
      - !ruby/object:Gem::Version
        version: '0'
  requirements: []
  rubygems_version: 3.5.0
  specification_version: 4
  summary: test gem
  test_files: []
  YAML
end

# Writes a .gem whose `data.tar.gz` contains one well-formed entry followed by a
# header that declares 4096 bytes but supplies only 1024: the per-entry limit
# check raises `InstallError` before reading it, and the cleanup drain then runs
# out of gzip stream. There is deliberately no padding or end-of-archive block.
private def ts_write_truncated_gem(path : String, name : String) : Nil
  data = IO::Memory.new
  first = "abcd".to_slice
  data.write(ts_tar_header("lib/ok.txt", first.bytesize.to_i64))
  data.write(first)
  data.write(Bytes.new((512 - first.bytesize % 512) % 512))

  second = Bytes.new(1024, 0x78_u8) # 'x' * 1024
  data.write(ts_tar_header("lib/truncated.bin", 4096_i64))
  data.write(second)

  metadata = ts_metadata(name)
  File.open(path, "wb") do |io|
    [{"metadata.gz", ts_gzip(metadata.to_slice)}, {"data.tar.gz", ts_gzip(data.to_slice)}].each do |entry_name, content|
      io.write(ts_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      io.write(Bytes.new((512 - content.bytesize % 512) % 512))
    end
    io.write(Bytes.new(1024))
  end
end

private def ts_with_env(vars : Hash(String, String?), &) : Nil
  saved = {} of String => String?
  vars.each_key { |key| saved[key] = ENV[key]? }
  vars.each do |key, value|
    if value.nil?
      ENV.delete(key)
    else
      ENV[key] = value
    end
  end
  begin
    yield
  ensure
    saved.each do |key, value|
      if value.nil?
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
  end
end

private def ts_install_error(dir : String, root : String, gem_file : String, name : String) : Exception
  err = nil
  with_client do |client|
    installer = Celerite::Installer.new(root, "4.0.0", client,
      Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")), IO::Memory.new)
    begin
      installer.install(name, "1.0.0", "ruby", nil, gem_file: gem_file)
    rescue ex
      err = ex
    end
  end
  raise "expected #{name} install to fail" if err.nil?
  err.not_nil!
end

describe "task-408 tar size field" do
  describe "malformed size fields" do
    it "rejects a non-octal size field" do
      field = Bytes.new(12)
      "xxxxxxxxxxx".to_slice.copy_to(field)
      tar = ts_header("bad.txt", field)
      {false, true}.each do |streaming|
        err = ts_collect_error(tar, streaming)
        err.should be_a(Celerite::Tar::Error)
        err.as(Celerite::Tar::Error).message.to_s.should contain("invalid octal size field")
        err.as(Celerite::Tar::Error).message.to_s.should contain("xxxxxxxxxxx")
      end
    end

    it "rejects a negative size field instead of reading it as zero" do
      field = Bytes.new(12)
      "-1".to_slice.copy_to(field)
      tar = ts_header("negative.bin", field)
      {false, true}.each do |streaming|
        err = ts_collect_error(tar, streaming)
        err.should be_a(Celerite::Tar::Error)
        err.as(Celerite::Tar::Error).message.to_s.should contain("invalid octal size field")
      end
    end

    it "rejects a GNU base-256 size field with its own message" do
      field = Bytes.new(12)
      field[0] = 0x80_u8
      field[11] = 0x01_u8
      tar = ts_header("base256.bin", field)
      {false, true}.each do |streaming|
        err = ts_collect_error(tar, streaming)
        err.should be_a(Celerite::Tar::Error)
        message = err.as(Celerite::Tar::Error).message.to_s
        message.should contain("unsupported base-256 size field")
        message.should_not contain("invalid octal size field")
      end
    end

    it "still reads plain octal and space-padded size fields" do
      plain = ts_tar_header("plain.txt", 100)
      spaced_field = Bytes.new(12)
      "00000000007 ".to_slice.copy_to(spaced_field)
      padded = ts_header("spaced.txt", spaced_field)

      tar = Bytes.new(1024 + 1024)
      plain.copy_to(tar[0, 512])
      Bytes.new(100, 0x61_u8).copy_to(tar[512, 100]) # 'a' * 100
      padded.copy_to(tar[1024, 512])
      "1234567".to_slice.copy_to(tar[1536, 7])

      {false, true}.each do |streaming|
        entries = ts_collect(tar, streaming)
        entries.map { |entry| entry[0] }.should eq(["plain.txt", "spaced.txt"])
        entries.map { |entry| entry[1] }.should eq([100_i64, 7_i64])
        entries[0][2].should eq("a" * 100)
        entries[1][2].should eq("1234567")
      end
    end
  end

  describe "streaming cleanup" do
    it "keeps the block's InstallError when the remaining entry is truncated" do
      tar = Bytes.new(512 + 1024)
      ts_tar_header("truncated.bin", 4096).copy_to(tar[0, 512])
      Bytes.new(1024, 0x78_u8).copy_to(tar[512, 1024])

      err = nil
      begin
        Celerite::Tar.each_entry_streaming(IO::Memory.new(tar)) do |_entry, _data|
          raise Celerite::InstallError.new("payload entry is over the limit")
        end
      rescue ex
        err = ex
      end

      err.should be_a(Celerite::InstallError)
      err.as(Celerite::InstallError).message.to_s.should contain("payload entry is over the limit")
    end

    it "still raises Tar::Error when a successful block leaves the entry truncated" do
      tar = Bytes.new(512 + 1024)
      ts_tar_header("truncated.bin", 4096).copy_to(tar[0, 512])
      Bytes.new(1024, 0x78_u8).copy_to(tar[512, 1024])

      err = nil
      begin
        Celerite::Tar.each_entry_streaming(IO::Memory.new(tar)) { |_entry, _data| }
      rescue ex
        err = ex
      end

      err.should be_a(Celerite::Tar::Error)
      err.as(Celerite::Tar::Error).message.to_s.should contain("truncated tar entry")
    end
  end

  describe "install failure" do
    it "surfaces InstallError (exit 5) instead of a tar truncation from the drain" do
      pending! "ruby not available" unless ruby_available?
      dir = File.tempname("tar-408", "spec")
      Dir.mkdir_p(dir)
      begin
        gem_file = File.join(dir, "truncgem-1.0.0.gem")
        ts_write_truncated_gem(gem_file, "truncgem")
        ts_with_env({"CELERITE_MAX_PAYLOAD_ENTRY_BYTES" => "8"}) do
          err = ts_install_error(dir, File.join(dir, "install"), gem_file, "truncgem")
          err.should be_a(Celerite::InstallError)
          err.as(Celerite::InstallError).status_code.should eq(5)
          err.as(Celerite::InstallError).message.to_s.should contain("lib/truncated.bin")
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "exits 5 from the CLI when the truncated payload hits the entry limit" do
      pending! "ruby not available" unless ruby_available?
      dir = File.tempname("tar-408-cli", "spec")
      Dir.mkdir_p(dir)
      begin
        project = File.join(dir, "project")
        Dir.mkdir_p(File.join(project, "vendor", "cache"))
        index = File.expand_path("../fixtures/gem-index", __DIR__)
        File.write(File.join(project, "Gemfile"),
          %(source "#{file_source_url(index)}"\ngem "truncgem"\n))
        ts_write_truncated_gem(File.join(project, "vendor", "cache", "truncgem-1.0.0.gem"), "truncgem")

        home = File.join(dir, "home")
        Dir.mkdir_p(File.join(home, "appcfg"))
        ts_with_env({
          "CELERITE_MAX_PAYLOAD_ENTRY_BYTES" => "8",
          "HOME"                             => home,
          "USERPROFILE"                      => home,
          "BUNDLE_PATH"                      => File.join(dir, "bundle"),
          "BUNDLE_APP_CONFIG"                => File.join(home, "appcfg"),
          "GEM_HOME"                         => File.join(home, "gems"),
          "GEM_PATH"                         => File.join(home, "gems"),
          "CELERITE_BRIDGE_SERVER"           => File.expand_path("../assets/bridge/server.rb", __DIR__),
        }) do
          code, out, err_out = Dir.cd(project) { run_cli(["install", "--local"]) }
          code.should eq(5)
          combined = out + err_out
          combined.should contain("lib/truncated.bin")
          combined.should contain("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
