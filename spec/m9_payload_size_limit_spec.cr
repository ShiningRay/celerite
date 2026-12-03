require "./spec_helper"
require "../src/celerite/bridge/client"
require "../src/celerite/downloader"
require "../src/celerite/install_error"
require "../src/celerite/installer"
require "file_utils"
require "json"

# task-406: bound `.gem` payload entries during extraction.
#
# RubyGems 4.0.16 caps metadata (10 MiB), checksums (10 MiB) and signatures
# (1 MiB) through `limit_read` (`rubygems/package.rb:750-754`, `:541-548`,
# `:580`, `:689`) but copies payload entries with `IO.copy_stream(entry.size)`
# (`:745-747`) without any bound. The per-entry (1 GiB) and total (4 GiB) caps
# are therefore celerite's own hardening, stricter than the reference on
# purpose. The limits are lowered through the documented environment overrides
# so the suite never materializes a GiB-sized payload; both comparisons are
# strict `>`, so an entry/total exactly at the limit is accepted.
private def m9s_tar_header(name : String, size : Int64) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  "0000644".to_slice.each_with_index { |byte, index| header[100 + index] = byte }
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

private def m9s_gzip(data : Bytes) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(data) }
  io.to_slice
end

# Synthetic gem whose payload entries are supplied verbatim, so a case can make
# one entry larger than the configured per-entry limit. The metadata mirrors
# `spec/m9_install_failure_cleanup_spec.cr` (a real Gem::Specification YAML that
# the static parser and the bridge both accept) with no executables/extensions,
# keeping the install path to extraction + spec publication.
private def m9s_metadata(name : String, version : String) : String
  <<-YAML
  --- !ruby/object:Gem::Specification
  name: #{name}
  version: !ruby/object:Gem::Version
    version: #{version}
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

private def m9s_write_gem(path : String, name : String, entries : Array({String, String}),
                          version : String = "1.0.0") : Nil
  data_tar_io = IO::Memory.new
  entries.each do |entry_name, content|
    payload = content.to_slice
    data_tar_io.write(m9s_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))

  metadata = m9s_metadata(name, version)
  File.open(path, "wb") do |io|
    [{"metadata.gz", m9s_gzip(metadata.to_slice)}, {"data.tar.gz", m9s_gzip(data_tar_io.to_slice)}].each do |entry_name, content|
      io.write(m9s_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

private def m9s_install_error(dir : String, root : String, gem_file : String,
                              name : String, version : String = "1.0.0") : Exception
  err = nil
  with_client do |client|
    installer = Celerite::Installer.new(root, "4.0.0", client,
      Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")), IO::Memory.new)
    begin
      installer.install(name, version, "ruby", nil, gem_file: gem_file)
    rescue ex
      err = ex
    end
  end
  raise "expected #{name} install to fail" if err.nil?
  err.not_nil!
end

describe "task-406 gem payload size limits" do
  describe "limits and overrides" do
    it "defaults to 1 GiB per entry and 4 GiB in total" do
      Celerite::Installer::MAX_PAYLOAD_ENTRY_BYTES.should eq(1_i64 << 30)
      Celerite::Installer::MAX_PAYLOAD_TOTAL_BYTES.should eq(4_i64 << 30)
      Celerite::Installer::MAX_PAYLOAD_ENTRY_BYTES.should eq(1073741824_i64)
      Celerite::Installer::MAX_PAYLOAD_TOTAL_BYTES.should eq(4294967296_i64)
    end

    it "reads the documented environment overrides" do
      ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = "8"
      Celerite::Installer.payload_limit(Celerite::Installer::PAYLOAD_ENTRY_LIMIT_ENV,
        Celerite::Installer::MAX_PAYLOAD_ENTRY_BYTES).should eq(8_i64)
    end

    it "falls back to the compiled default for missing, empty or malformed overrides" do
      default = Celerite::Installer::MAX_PAYLOAD_ENTRY_BYTES
      ENV.delete("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")
      Celerite::Installer.payload_limit("CELERITE_MAX_PAYLOAD_ENTRY_BYTES", default).should eq(default)
      # Negative values are treated as typos rather than "no limit": only `>` is
      # a rejection, and any negative bound would reject every entry.
      ["", "not-a-number", "-1", "8MB", "1.5"].each do |raw|
        ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = raw
        Celerite::Installer.payload_limit("CELERITE_MAX_PAYLOAD_ENTRY_BYTES", default).should eq(default)
      end
    end
  end

  describe "extraction bounds" do
    it "rejects an entry larger than the per-entry limit before writing it" do
      pending! "ruby not available" unless ruby_available?
      ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = "8"
      dir = File.tempname("m9s-entry", "spec")
      Dir.mkdir_p(dir)
      begin
        gem_file = File.join(dir, "biggem-1.0.0.gem")
        m9s_write_gem(gem_file, "biggem", [
          {"lib/huge.bin", "123456789"}, # 9 bytes > 8-byte limit
          {"lib/biggem.rb", "ok"},       # must never be reached
        ])
        root = File.join(dir, "install")
        err = m9s_install_error(dir, root, gem_file, "biggem")

        err.should be_a(Celerite::InstallError)
        err.as(Celerite::InstallError).status_code.should eq(5)
        message = err.message.to_s
        message.should contain("lib/huge.bin")
        message.should contain("9 bytes")
        message.should contain("8-byte per-entry limit")
        message.should contain("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")

        # The extraction only ever happens in the per-gem temp dir, which the
        # existing failure cleanup removes; nothing may surface in the root.
        File.exists?(File.join(root, "gems", "biggem-1.0.0")).should be_false
        File.exists?(File.join(root, "gems", "biggem-1.0.0", "lib", "huge.bin")).should be_false
        File.exists?(File.join(root, "gems", "biggem-1.0.0", "lib", "biggem.rb")).should be_false
        File.exists?(File.join(root, "specifications", "biggem-1.0.0.gemspec")).should be_false
        File.exists?(File.join(root, "cache", "biggem-1.0.0.gem")).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a payload whose accumulated regular-file bytes exceed the total limit" do
      pending! "ruby not available" unless ruby_available?
      # Three 2-byte files: the second write lands exactly on the 4-byte limit
      # (accepted), the third takes the running total to 6 bytes (rejected), so
      # this case also pins the strict-`>` boundary.
      ENV["CELERITE_MAX_PAYLOAD_TOTAL_BYTES"] = "4"
      dir = File.tempname("m9s-total", "spec")
      Dir.mkdir_p(dir)
      begin
        gem_file = File.join(dir, "biggems-1.0.0.gem")
        m9s_write_gem(gem_file, "biggems", [
          {"lib/a.bin", "aa"},
          {"lib/b.bin", "bb"},
          {"lib/c.bin", "cc"},
        ])
        root = File.join(dir, "install")
        err = m9s_install_error(dir, root, gem_file, "biggems")

        err.should be_a(Celerite::InstallError)
        err.as(Celerite::InstallError).status_code.should eq(5)
        message = err.message.to_s
        message.should contain("total size limit")
        message.should contain("6 bytes written")
        message.should contain("limit 4 bytes")
        message.should contain("CELERITE_MAX_PAYLOAD_TOTAL_BYTES")

        File.exists?(File.join(root, "gems", "biggems-1.0.0")).should be_false
        File.exists?(File.join(root, "specifications", "biggems-1.0.0.gemspec")).should be_false
        File.exists?(File.join(root, "cache", "biggems-1.0.0.gem")).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "accepts entries and totals exactly at the limits" do
      pending! "ruby not available" unless ruby_available?
      ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = "8"
      ENV["CELERITE_MAX_PAYLOAD_TOTAL_BYTES"] = "16" # exactly two 8-byte files
      dir = File.tempname("m9s-equal", "spec")
      Dir.mkdir_p(dir)
      begin
        gem_file = File.join(dir, "edgegem-1.0.0.gem")
        m9s_write_gem(gem_file, "edgegem", [
          {"lib/first.bin", "abcdefgh"},
          {"lib/second.bin", "12345678"},
        ])
        root = File.join(dir, "install")
        installer_ref = nil
        with_client do |client|
          installer = Celerite::Installer.new(root, "4.0.0", client,
            Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")), IO::Memory.new)
          installer_ref = installer
          installer.install("edgegem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
        end

        File.read(File.join(root, "gems", "edgegem-1.0.0", "lib", "first.bin")).should eq("abcdefgh")
        File.read(File.join(root, "gems", "edgegem-1.0.0", "lib", "second.bin")).should eq("12345678")
        File.exists?(File.join(root, "specifications", "edgegem-1.0.0.gemspec")).should be_true
        installer_ref.not_nil!.installed?("edgegem", "1.0.0", "ruby").should be_true
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "CLI exit code" do
    it "exits 5 for a cached gem whose payload exceeds the entry limit" do
      pending! "ruby not available" unless ruby_available?
      ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = "8"
      dir = File.tempname("m9s-cli", "spec")
      Dir.mkdir_p(dir)
      begin
        project = File.join(dir, "project")
        Dir.mkdir_p(File.join(project, "vendor", "cache"))
        index = File.expand_path("fixtures/gem-index", __DIR__)
        File.write(File.join(project, "Gemfile"),
          %(source "#{file_source_url(index)}"\ngem "biggems"\n))
        m9s_write_gem(File.join(project, "vendor", "cache", "biggems-1.0.0.gem"),
          "biggems", [{"lib/huge.bin", "123456789"}])

        home = File.join(dir, "home")
        Dir.mkdir_p(File.join(home, "appcfg"))
        ENV["HOME"] = home
        ENV["USERPROFILE"] = home
        ENV["BUNDLE_PATH"] = File.join(dir, "bundle")
        ENV["BUNDLE_APP_CONFIG"] = File.join(home, "appcfg")
        ENV["GEM_HOME"] = File.join(home, "gems")
        ENV["GEM_PATH"] = File.join(home, "gems")
        ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)

        code, out, err_out = Dir.cd(project) { run_cli(["install", "--local"]) }
        code.should eq(5)
        combined = out + err_out
        # friendly-errors word-wraps at 80 columns when stdout is not a tty, so
        # the message breaks after "per-entry"; assert the stable fragments.
        combined.should contain("gem payload entry 'lib/huge.bin' is 9 bytes")
        combined.should contain("8-byte per-entry")
        combined.should contain("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")
        Dir.glob(File.join(dir, "bundle", "*", "*", "gems", "biggems-1.0.0").gsub('\\', "/"))
          .should be_empty
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
