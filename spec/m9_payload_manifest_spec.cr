require "./spec_helper"
require "../src/celerite/bridge/client"
require "../src/celerite/downloader"
require "../src/celerite/install_error"
require "../src/celerite/installer"
require "../src/celerite/payload_manifest"
require "file_utils"

# task-438 (`docs/roadmap.md:177`): the install plan carries the payload file
# operations and the unpacker verifies its writes against them.
#
# The manifest is a header-only scan: it never materializes an entry body and
# never writes to disk. The negative extraction case injects a *stale* plan
# (`plan_override`) captured before the gem's payload was rewritten; that is the
# only way to make a self-consistent `.gem` disagree with its own plan in one
# process, and it models the real hazard the check exists for: the archive
# changing between planning and extraction.
private def m9pm_tar_header(name : String, size : Int64, typeflag : Char = '0',
                            mode : String = "0000644") : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  mode.to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size.to_s(8).rjust(11, '0').to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = typeflag.ord.to_u8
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

private def m9pm_gzip(data : Bytes) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(data) }
  bytes = io.to_slice
  # `Compress::Gzip::Writer` stamps MTIME with the wall clock; zero it so two
  # builds of the same fixture are byte-identical (the field is not CRC'd).
  bytes[4, 4].fill(0_u8) if bytes.size >= 8
  bytes
end

private def m9pm_metadata(name : String, version : String) : String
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

private def m9pm_append_entry(io : IO, name : String, content : Bytes) : Nil
  io.write(m9pm_tar_header(name, content.bytesize.to_i64))
  io.write(content)
  padding = (512 - (content.bytesize % 512)) % 512
  io.write(Bytes.new(padding)) if padding > 0
end

private def m9pm_data_tar(entries : Array({String, Bytes}),
                          directories : Array(String) = [] of String) : Bytes
  io = IO::Memory.new
  directories.each do |name|
    io.write(m9pm_tar_header(name.ends_with?("/") ? name : "#{name}/", 0_i64, '5'))
  end
  entries.each { |name, content| m9pm_append_entry(io, name, content) }
  io.write(Bytes.new(1024))
  io.to_slice
end

private def m9pm_build_gem(name : String, version : String,
                           entries : Array({String, Bytes}),
                           directories : Array(String) = [] of String) : Bytes
  data = m9pm_gzip(m9pm_data_tar(entries, directories))
  metadata = m9pm_gzip(m9pm_metadata(name, version).to_slice)
  io = IO::Memory.new
  m9pm_append_entry(io, "metadata.gz", metadata)
  m9pm_append_entry(io, "data.tar.gz", data)
  io.write(Bytes.new(1024))
  io.to_slice
end

private def m9pm_write_gem(path : String, name : String, version : String,
                           entries : Array({String, Bytes}),
                           directories : Array(String) = [] of String) : Nil
  File.write(path, m9pm_build_gem(name, version, entries, directories))
end

private def m9pm_write_gem_without_payload(path : String, name : String, version : String) : Nil
  metadata = m9pm_gzip(m9pm_metadata(name, version).to_slice)
  File.open(path, "wb") do |io|
    m9pm_append_entry(io, "metadata.gz", metadata)
    io.write(Bytes.new(1024))
  end
end

private def m9pm_manifest(path : String) : Celerite::PayloadManifest
  manifest = Celerite::PayloadManifest.read(path)
  manifest.fallback.should be_nil
  manifest
end

private def m9pm_fallback_code(path : String, max_entries : Int32 = Celerite::PayloadManifest::DEFAULT_MAX_ENTRIES) : String
  manifest = Celerite::PayloadManifest.read(path, max_entries: max_entries)
  failure = manifest.fallback || fail("expected a payload manifest fallback")
  failure.code
end

# Counts what the manifest actually asks the container IO for, so the
# "header-only" claim is measured instead of asserted in prose.
private class M9pmCountingIO < IO
  getter bytes_read = 0_i64
  getter max_request = 0
  getter read_calls = 0

  def initialize(@io : IO)
  end

  def read(slice : Bytes) : Int32
    @read_calls += 1
    @max_request = slice.size if slice.size > @max_request
    read = @io.read(slice)
    @bytes_read += read if read > 0
    read
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("read-only")
  end
end

describe "task-438 payload manifest" do
  it "summarizes payload headers in archive order and carries them in the plan" do
    dir = File.tempname("m9pm-manifest", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "demo-1.0.0.gem")
      m9pm_write_gem(gem_file, "demo", "1.0.0",
        [{"lib/demo.rb", "module Demo\nend\n".to_slice}, {"lib/extra.rb", "X".to_slice}],
        ["lib/nested"])

      manifest = m9pm_manifest(gem_file)
      manifest.entries.map(&.path).should eq(["lib/nested", "lib/demo.rb", "lib/extra.rb"])
      manifest.entries.map(&.size).should eq([0_i64, 16_i64, 1_i64])
      manifest.entries.map(&.directory).should eq([true, false, false])
      manifest.entries[1].mode.should eq(0o644)
      manifest.total_bytes.should eq(17_i64)

      result = Celerite::StaticGemspec.from_gem(gem_file)
      result.status.should eq(Celerite::StaticGemspec::Status::Static)
      plan = result.plan || fail("expected an install plan")
      plan.schema_version.should eq(5)
      plan.payload_entries.size.should eq(3)
      plan.payload_entries.map(&.path).should eq(manifest.entries.map(&.path))

      # The getter keeps the same defensive-copy contract as every other array.
      returned = plan.payload_entries
      returned << Celerite::InstallPlan::PayloadEntry.new("lib/injected.rb", 1_i64, 0o644, false)
      plan.payload_entries.size.should eq(3)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "reads the checked-in json_pure fixture without a fallback" do
    path = File.expand_path("fixtures/gem-index/gems/json_pure-2.6.0.gem", __DIR__ + "/..")
    File.exists?(path).should be_true
    manifest = m9pm_manifest(path)
    manifest.entries.should_not be_empty
    declared_total = 0_i64
    manifest.entries.each { |entry| declared_total += entry.size unless entry.directory }
    manifest.total_bytes.should eq(declared_total)
    manifest.entries.any? { |entry| entry.path.starts_with?("lib/") }.should be_true
    manifest.entries.all? { |entry| !entry.path.starts_with?("/") && !entry.path.includes?("..") }.should be_true
  end

  it "reports the documented fallback codes instead of raising" do
    dir = File.tempname("m9pm-fallback", "spec")
    Dir.mkdir_p(dir)
    begin
      missing = File.join(dir, "missing.gem")
      m9pm_fallback_code(missing).should eq("io_error")

      garbage = File.join(dir, "garbage.gem")
      random = Random.new(438_u64)
      File.write(garbage, Bytes.new(200) { random.rand(256).to_u8 })
      m9pm_fallback_code(garbage).should eq("corrupt_tar")

      without_payload = File.join(dir, "no-payload.gem")
      m9pm_write_gem_without_payload(without_payload, "no-payload", "1.0.0")
      m9pm_fallback_code(without_payload).should eq("missing_data_tar")

      too_many = File.join(dir, "too-many.gem")
      m9pm_write_gem(too_many, "too-many", "1.0.0",
        [{"lib/a.rb", "a".to_slice}, {"lib/b.rb", "b".to_slice}])
      m9pm_fallback_code(too_many, max_entries: 1).should eq("too_many_entries")

      corrupt_gzip = File.join(dir, "corrupt-gzip.gem")
      File.open(corrupt_gzip, "wb") do |io|
        m9pm_append_entry(io, "metadata.gz", m9pm_gzip(m9pm_metadata("corrupt", "1.0.0").to_slice))
        m9pm_append_entry(io, "data.tar.gz", "not a gzip stream".to_slice)
        io.write(Bytes.new(1024))
      end
      m9pm_fallback_code(corrupt_gzip).should eq("corrupt_tar")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "streams the payload through fixed-size buffers instead of materializing it" do
    payload_size = 16_i64 * 1024 * 1024
    body = Bytes.new(payload_size) # zero-filled; gzip keeps the container small
    gem_bytes = m9pm_build_gem("big", "1.0.0", [{"lib/big.bin", body}])

    counting = M9pmCountingIO.new(IO::Memory.new(gem_bytes))
    GC.collect
    heap_before = GC.stats.heap_size
    manifest = Celerite::PayloadManifest.read(counting, "big-1.0.0.gem")
    GC.collect
    heap_delta = GC.stats.heap_size.to_i64 - heap_before.to_i64

    manifest.fallback.should be_nil
    manifest.entries.size.should eq(1)
    manifest.entries.first.size.should eq(payload_size)
    manifest.total_bytes.should eq(payload_size)

    # The declared body is 16 MiB; the container is ~16 KiB because the body
    # compresses. If the scanner buffered the body, either the read total or
    # the heap delta would grow with `payload_size`.
    counting.max_request.should be <= 64 * 1024
    counting.bytes_read.should be < 1024 * 1024
    heap_delta.should be < payload_size / 2
  end

  it "installs a gem whose payload matches the plan" do
    pending! "ruby not available" unless ruby_available?
    dir = File.tempname("m9pm-install", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "match-1.0.0.gem")
      m9pm_write_gem(gem_file, "match", "1.0.0",
        [{"lib/match.rb", "module Match\nend\n".to_slice}], ["lib/nested"])
      root = File.join(dir, "install")
      with_client do |client|
        installer = Celerite::Installer.new(root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")),
          IO::Memory.new)
        installer.install("match", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
        installer.last_install_plan.not_nil!.payload_entries.size.should eq(2)
      end
      File.read(File.join(root, "gems", "match-1.0.0", "lib", "match.rb"))
        .should eq("module Match\nend\n")
      Dir.exists?(File.join(root, "gems", "match-1.0.0", "lib", "nested")).should be_true
      File.exists?(File.join(root, "specifications", "match-1.0.0.gemspec")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "refuses a payload that no longer matches the plan and drops the staging tree" do
    dir = File.tempname("m9pm-mismatch", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "tampered-1.0.0.gem")
      m9pm_write_gem(gem_file, "tampered", "1.0.0", [{"lib/tampered.rb", "one".to_slice}])
      stale_plan = Celerite::StaticGemspec.from_gem(gem_file).plan || fail("expected a plan")
      # Rewrite the archive with one extra entry; the metadata (and therefore
      # the gemspec) is unchanged, only the payload grew.
      m9pm_write_gem(gem_file, "tampered", "1.0.0",
        [{"lib/tampered.rb", "one".to_slice}, {"lib/extra.rb", "two".to_slice}])

      root = File.join(dir, "install")
      failure = nil
      with_client do |client|
        installer = Celerite::Installer.new(root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")),
          IO::Memory.new)
        begin
          installer.stage_install(gem_file, "tampered", "1.0.0", "ruby", "tampered-1.0.0",
            plan_override: stale_plan)
        rescue ex
          failure = ex
        end
      end

      error = failure || fail("expected the extraction check to fail")
      error.should be_a(Celerite::InstallError)
      error.as(Celerite::InstallError).status_code.should eq(5)
      message = error.message.to_s
      message.should contain("gem payload does not match the install plan")
      message.should contain("plan lists 1 payload entries, extraction wrote 2")

      Dir.glob(File.join(root, ".celerite-install-*").gsub('\\', "/"),
        match: File::MatchOptions::All).should be_empty
      File.exists?(File.join(root, "gems", "tampered-1.0.0")).should be_false
      Dir.glob(File.join(root, "gems", "*")).should be_empty
      Dir.glob(File.join(root, "specifications", "*")).should be_empty
      File.exists?(File.join(root, "cache", "tampered-1.0.0.gem")).should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
