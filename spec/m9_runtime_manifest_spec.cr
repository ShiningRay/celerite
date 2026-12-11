require "./spec_helper"
require "../src/celerite/runtime_manifest"
require "../src/celerite/installer"
require "../src/celerite/downloader"
require "file_utils"
require "json"

# task-416: the S1 runtime manifest. The unit examples exercise the schema and
# validator directly; the wiring examples run a real `Installer` against a
# synthetic `.gem` and a minimal fake bridge, which is the same shape used by
# `spec/m9_install_failure_cleanup_spec.cr`.

private def m9rm_abi : String
  "4.0.0"
end

private def m9rm_platform : String
  Celerite::Gem::Platform.local.to_s
end

private def m9rm_tempdir : String
  dir = File.tempname("m9rm-manifest", "spec")
  Dir.mkdir_p(dir)
  dir
end

private def m9rm_relative(root : String, path : String) : String
  absolute_root = File.expand_path(root)
  relative = Path[File.expand_path(path)].relative_to?(Path[absolute_root])
  relative.not_nil!.to_s.tr("\\", "/")
end

# A complete, self-consistent installed tree plus the manifest that describes
# it. Optional extension entries add a marker so the positive extension case
# has a real artifact.
private def m9rm_fixture(dir : String, with_extension : Bool = false) : {Celerite::RuntimeManifest, String}
  root = File.join(dir, "install")
  full_name = "demo-1.0.0"
  gem_dir = File.join(root, "gems", full_name)
  spec_dir = File.join(root, "specifications")
  Dir.mkdir_p(File.join(gem_dir, "lib"))
  File.write(File.join(gem_dir, "lib", "demo.rb"), "module Demo\nend\n")
  Dir.mkdir_p(spec_dir)
  spec_path = File.join(spec_dir, "#{full_name}.gemspec")
  File.write(spec_path, "# installed spec\n")

  extension_dir = nil
  build_complete = true
  extensions = [] of String
  if with_extension
    extensions = ["ext/demo/extconf.rb"]
    absolute_extension_dir = File.join(root, "extensions", m9rm_platform, m9rm_abi, full_name)
    Dir.mkdir_p(absolute_extension_dir)
    File.write(File.join(absolute_extension_dir, "gem.build_complete"), "")
    extension_dir = m9rm_relative(root, absolute_extension_dir)
  end

  gem = Celerite::RuntimeManifest::RuntimeGem.new(
    name: "demo",
    version: "1.0.0",
    platform: "ruby",
    full_name: full_name,
    bindir: "bin",
    gem_dir: m9rm_relative(root, gem_dir),
    spec_path: m9rm_relative(root, spec_path),
    build_complete: build_complete,
    require_paths: ["lib"],
    extensions: extensions,
    executables: ["demo"],
    dependencies: [
      Celerite::RuntimeManifest::RuntimeGem::Dependency.new("dep", "runtime", [">= 0"]),
    ],
    checksum: "a" * 64,
    original_platform: nil,
    extension_dir: extension_dir,
  )

  manifest = Celerite::RuntimeManifest.new(
    generator: "celerite spec",
    ruby_abi: m9rm_abi,
    platform: m9rm_platform,
    install_root: root,
    generated_at: "2026-12-04T00:00:00Z",
    gems: [gem],
    lockfile_digest: nil,
  )
  {manifest, root}
end

private def m9rm_validate(manifest : Celerite::RuntimeManifest, root : String,
                          ruby_abi : String = m9rm_abi,
                          platform : String = m9rm_platform,
                          lockfile_digest : String? = nil,
                          checksums : Hash(String, String)? = nil) : {Bool, String}
  Celerite::RuntimeManifest.validate(manifest, root, ruby_abi, platform, lockfile_digest, checksums)
end

private def m9rm_mutated(manifest : Celerite::RuntimeManifest,
                         & : Hash(String, JSON::Any) ->) : Celerite::RuntimeManifest
  hash = JSON.parse(manifest.to_json).as_h
  yield hash
  Celerite::RuntimeManifest.from_json(hash.to_json)
end

private def m9rm_mutated_gem(manifest : Celerite::RuntimeManifest,
                             & : Hash(String, JSON::Any) ->) : Celerite::RuntimeManifest
  m9rm_mutated(manifest) do |hash|
    gem = hash["gems"].as_a.first.as_h
    yield gem
  end
end

private def m9rm_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def m9rm_tar_header(name : String, size : Int64) : Bytes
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

private def m9rm_gzip(data : String | Bytes) : Bytes
  bytes = data.is_a?(String) ? data.to_slice : data
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
  io.to_slice
end

# Synthetic gem with metadata matching the manifest fields the installer
# reads: one executable, bindir "bin", no extensions.
private def m9rm_write_gem(path : String, name : String, version : String = "1.0.0") : Nil
  metadata = <<-YAML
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
executables:
- tool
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

  entries = {
    "lib/#{name}.rb" => "module #{name.capitalize}\nend\n",
  }

  data_tar_io = IO::Memory.new
  entries.each do |entry_name, content|
    payload = content.to_slice
    data_tar_io.write(m9rm_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))

  File.open(path, "wb") do |io|
    [{"metadata.gz", m9rm_gzip(metadata)}, {"data.tar.gz", m9rm_gzip(data_tar_io.to_slice)}].each do |entry_name, content|
      io.write(m9rm_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

# Minimal bridge: writes the installed spec from the synthetic package, emits
# the expected bin wrapper, and can fail a chosen op through M9RM_FAIL_OP.
private def m9rm_write_bridge(dir : String) : String
  path = File.join(dir, "manifest_bridge.rb")
  File.write(path, <<-'RUBY')
require "json"
require "rubygems/package"
require "fileutils"

$stdout.sync = true
fail_op = ENV["M9RM_FAIL_OP"].to_s

while line = $stdin.gets
  request = JSON.parse(line)
  id = request["id"]
  op = request["op"].to_s
  payload = request["payload"] || {}

  if !fail_op.empty? && fail_op == op
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => true,
      "result" => { "error" => "injected failure at #{op}", "backtrace" => [] } })
    next
  end

  begin
    result = case op
    when "ping"
      { "ruby" => RUBY_VERSION, "features" => [] }
    when "write_installed_spec"
      gem_path = payload["gem_path"].to_s
      destination = payload["destination"].to_s
      gem_dir = payload["gem_dir"].to_s
      spec = Gem::Package.new(gem_path).spec
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      FileUtils.mkdir_p(File.dirname(destination))
      File.binwrite(destination, spec.to_ruby_for_cache)
      {
        "name" => spec.name,
        "full_name" => spec.full_name,
        "executables" => spec.executables,
        "bindir" => spec.bindir,
        "extensions" => spec.extensions,
      }
    when "generate_bin_stubs"
      destination = payload["destination"].to_s
      gem_path = payload["gem_path"].to_s
      spec = Gem::Package.new(gem_path).spec
      FileUtils.mkdir_p(destination)
      written = []
      spec.executables.each do |exe|
        File.write(File.join(destination, exe), "#!/usr/bin/env ruby\n")
        written << exe
      end
      { "written" => written }
    when "generate_plugins"
      { "plugins" => [] }
    else
      {}
    end
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => true, "result" => result })
  rescue => e
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => false,
      "error" => { "class" => e.class.name, "message" => e.message, "backtrace" => e.backtrace.first(4) } })
  end
end
RUBY
  path
end

private def m9rm_with_client(server_path : String, fail_op : String? = nil,
                             & : Celerite::Bridge::Client ->)
  previous = ENV["M9RM_FAIL_OP"]?
  if fail_op
    ENV["M9RM_FAIL_OP"] = fail_op
  else
    ENV.delete("M9RM_FAIL_OP")
  end
  client = Celerite::Bridge::Client.new(server_path: server_path)
  begin
    yield client
  ensure
    client.close
    if previous
      ENV["M9RM_FAIL_OP"] = previous
    else
      ENV.delete("M9RM_FAIL_OP")
    end
  end
end

describe "task-416 runtime manifest (S1)" do
  describe "RuntimeManifest" do
    it "round-trips every field through JSON and validates against its own tree" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        path = Celerite::RuntimeManifest.path_for(root)
        manifest.write_atomic(path)

        File.file?(path).should be_true
        Dir.glob("#{path}.tmp.*").should be_empty

        loaded, reason = Celerite::RuntimeManifest.load(path)
        reason.should be_nil
        loaded.should eq(manifest)

        gem = loaded.not_nil!.gems.first
        gem.name.should eq("demo")
        gem.version.should eq("1.0.0")
        gem.platform.should eq("ruby")
        gem.full_name.should eq("demo-1.0.0")
        gem.require_paths.should eq(["lib"])
        gem.executables.should eq(["demo"])
        gem.bindir.should eq("bin")
        gem.build_complete.should be_true
        gem.dependencies.first.name.should eq("dep")
        gem.dependencies.first.type.should eq("runtime")
        gem.dependencies.first.requirements.should eq([">= 0"])

        # Stored paths are relative and stay below the install root when
        # expanded, so the manifest remains usable after the root moves.
        Path[gem.gem_dir].absolute?.should be_false
        Path[gem.spec_path].absolute?.should be_false
        Path[File.expand_path(gem.gem_dir, root)].relative_to?(Path[File.expand_path(root)]).should_not be_nil

        ok, message = m9rm_validate(loaded.not_nil!, root)
        ok.should be_true
        message.should eq("")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "replaces an existing manifest on a second write without leaving a temp file" do
      dir = m9rm_tempdir
      begin
        first, root = m9rm_fixture(dir)
        path = Celerite::RuntimeManifest.path_for(root)
        first.write_atomic(path)

        second = Celerite::RuntimeManifest.new(
          generator: "celerite spec",
          ruby_abi: m9rm_abi,
          platform: m9rm_platform,
          install_root: root,
          generated_at: "2026-12-05T00:00:00Z",
          gems: first.gems,
          lockfile_digest: "lock-digest",
        )
        second.write_atomic(path)

        Dir.glob("#{path}.tmp.*").should be_empty
        loaded, reason = Celerite::RuntimeManifest.load(path)
        reason.should be_nil
        loaded.should eq(second)
        loaded.not_nil!.generated_at.should eq("2026-12-05T00:00:00Z")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "validates an extension gem whose build marker is present" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir, with_extension: true)
        gem = manifest.gems.first
        gem.extension_dir.should_not be_nil
        gem.extensions.should eq(["ext/demo/extconf.rb"])
        ok, message = m9rm_validate(manifest, root)
        ok.should be_true
        message.should eq("")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "accepts a checksum map that does not mention every gem" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        ok, _ = m9rm_validate(manifest, root, checksums: {"another-gem-1.0.0" => "b" * 64})
        ok.should be_true
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a schema version it does not know" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        mutated = m9rm_mutated(manifest) { |hash| hash["schema_version"] = JSON::Any.new(3_i64) }
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("schema version mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an unknown format string" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        mutated = m9rm_mutated(manifest) do |hash|
          hash["format"] = JSON::Any.new("celerite-runtime-manifest/0")
        end
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("format mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an unknown top-level key instead of ignoring it" do
      dir = m9rm_tempdir
      begin
        manifest, _ = m9rm_fixture(dir)
        expect_raises(Celerite::RuntimeManifest::ParseError, /unknown key/) do
          m9rm_mutated(manifest) { |hash| hash["future_field"] = JSON::Any.new(true) }
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an unknown gem key instead of ignoring it" do
      dir = m9rm_tempdir
      begin
        manifest, _ = m9rm_fixture(dir)
        expect_raises(Celerite::RuntimeManifest::ParseError, /unknown key/) do
          m9rm_mutated_gem(manifest) { |gem| gem["future_field"] = JSON::Any.new(true) }
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a missing gem_dir" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        mutated = m9rm_mutated_gem(manifest) do |gem|
          gem["gem_dir"] = JSON::Any.new("gems/not-installed")
        end
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("gem_dir missing")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a missing spec_path" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        mutated = m9rm_mutated_gem(manifest) do |gem|
          gem["spec_path"] = JSON::Any.new("specifications/not-installed.gemspec")
        end
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("spec_path missing")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an extension gem whose build marker is missing" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir, with_extension: true)
        extension_dir = manifest.gems.first.extension_dir.not_nil!
        File.delete(File.join(root, extension_dir, "gem.build_complete"))
        ok, reason = m9rm_validate(manifest, root)
        ok.should be_false
        reason.should contain("build_complete missing")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an extension gem that records build_complete false" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir, with_extension: true)
        mutated = m9rm_mutated_gem(manifest) do |gem|
          gem["build_complete"] = JSON::Any.new(false)
        end
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("build_complete missing")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an extension gem without an extension_dir" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir, with_extension: true)
        mutated = m9rm_mutated_gem(manifest) { |gem| gem.delete("extension_dir") }
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("extension_dir missing")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a manifest built for another ruby ABI" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        ok, reason = m9rm_validate(manifest, root, ruby_abi: "3.4.0")
        ok.should be_false
        reason.should contain("ruby ABI mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a manifest built for another platform" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        ok, reason = m9rm_validate(manifest, root, platform: foreign_lock_platform)
        ok.should be_false
        reason.should contain("platform mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a manifest built for another install root" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        other_root = File.join(dir, "elsewhere")
        Dir.mkdir_p(other_root)
        ok, reason = m9rm_validate(manifest, other_root)
        ok.should be_false
        reason.should contain("install_root mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a lockfile digest mismatch" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        ok, reason = m9rm_validate(manifest, root, lockfile_digest: "deadbeef")
        ok.should be_false
        reason.should contain("lockfile digest mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a `..` path escape" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        mutated = m9rm_mutated_gem(manifest) do |gem|
          gem["gem_dir"] = JSON::Any.new("../outside")
        end
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("path escape: gem_dir")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects an absolute path" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        mutated = m9rm_mutated_gem(manifest) do |gem|
          gem["spec_path"] = JSON::Any.new(File.join(root, gem["spec_path"].as_s))
        end
        ok, reason = m9rm_validate(mutated, root)
        ok.should be_false
        reason.should contain("path escape: spec_path")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects a checksum that disagrees with the caller's value" do
      dir = m9rm_tempdir
      begin
        manifest, root = m9rm_fixture(dir)
        full_name = manifest.gems.first.full_name
        ok, reason = m9rm_validate(manifest, root, checksums: {full_name => "b" * 64})
        ok.should be_false
        reason.should contain("checksum mismatch")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "returns a reason instead of raising for corrupt JSON" do
      dir = m9rm_tempdir
      begin
        _, root = m9rm_fixture(dir)
        path = Celerite::RuntimeManifest.path_for(root)
        File.write(path, "{ this is not json")

        manifest, reason = Celerite::RuntimeManifest.load(path)
        manifest.should be_nil
        reason.not_nil!.should contain("invalid runtime manifest JSON")

        ok, validation_reason = Celerite::RuntimeManifest.validate_file(
          path, root, m9rm_abi, m9rm_platform, nil
        )
        ok.should be_false
        validation_reason.should contain("invalid runtime manifest JSON")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "returns a reason instead of raising for a missing manifest file" do
      dir = m9rm_tempdir
      begin
        _, root = m9rm_fixture(dir)
        path = Celerite::RuntimeManifest.path_for(root)
        manifest, reason = Celerite::RuntimeManifest.load(path)
        manifest.should be_nil
        reason.not_nil!.should contain("cannot read runtime manifest")

        ok, _ = Celerite::RuntimeManifest.validate_file(path, root, m9rm_abi, m9rm_platform, nil)
        ok.should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "Installer wiring" do
    it "writes a valid manifest after a successful publish" do
      pending! "ruby not available" unless m9rm_ruby_available?
      dir = m9rm_tempdir
      begin
        server = m9rm_write_bridge(dir)
        gem_file = File.join(dir, "toolgem-1.0.0.gem")
        m9rm_write_gem(gem_file, "toolgem")
        install_root = File.join(dir, "install")

        m9rm_with_client(server) do |client|
          installer = Celerite::Installer.new(install_root, m9rm_abi, client,
            Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
        end

        path = Celerite::RuntimeManifest.path_for(install_root)
        File.file?(path).should be_true
        Dir.glob("#{path}.tmp.*").should be_empty
        File.file?(File.join(install_root, "bin", "tool")).should be_true

        manifest, reason = Celerite::RuntimeManifest.load(path)
        reason.should be_nil
        manifest.should_not be_nil
        manifest.not_nil!.install_root.should eq(File.expand_path(install_root))
        manifest.not_nil!.ruby_abi.should eq(m9rm_abi)
        manifest.not_nil!.platform.should eq(m9rm_platform)
        manifest.not_nil!.lockfile_digest.should be_nil
        manifest.not_nil!.gems.size.should eq(1)

        gem = manifest.not_nil!.gems.first
        gem.name.should eq("toolgem")
        gem.version.should eq("1.0.0")
        gem.full_name.should eq("toolgem-1.0.0")
        gem.gem_dir.should eq("gems/toolgem-1.0.0")
        gem.spec_path.should eq("specifications/toolgem-1.0.0.gemspec")
        gem.executables.should eq(["tool"])
        gem.build_complete.should be_true
        gem.extension_dir.should be_nil

        ok, validation_reason = Celerite::RuntimeManifest.validate_file(
          path, install_root, m9rm_abi, m9rm_platform, nil
        )
        ok.should be_true
        validation_reason.should eq("")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "leaves no manifest and no temp file when the publish fails" do
      pending! "ruby not available" unless m9rm_ruby_available?
      dir = m9rm_tempdir
      begin
        server = m9rm_write_bridge(dir)
        gem_file = File.join(dir, "toolgem-1.0.0.gem")
        m9rm_write_gem(gem_file, "toolgem")
        install_root = File.join(dir, "install")

        error = nil
        installer_ref = nil
        m9rm_with_client(server, fail_op: "generate_plugins") do |client|
          installer = Celerite::Installer.new(install_root, m9rm_abi, client,
            Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
          installer_ref = installer
          begin
            installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
          rescue ex
            error = ex
          end
        end

        error.should_not be_nil
        error.not_nil!.message.to_s.should contain("plugin generation failed")
        installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false

        path = Celerite::RuntimeManifest.path_for(install_root)
        File.file?(path).should be_false
        Dir.glob("#{path}.tmp.*").should be_empty
        Dir.glob(File.join(install_root, "**", ".celerite-runtime-manifest.json*")).should be_empty
        Dir.exists?(File.join(install_root, "gems", "toolgem-1.0.0")).should be_false
        File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")).should be_false
        File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem")).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "does not write a manifest for --no-install (cache only)" do
      pending! "ruby not available" unless m9rm_ruby_available?
      dir = m9rm_tempdir
      begin
        server = m9rm_write_bridge(dir)
        gem_file = File.join(dir, "toolgem-1.0.0.gem")
        m9rm_write_gem(gem_file, "toolgem")
        install_root = File.join(dir, "install")

        m9rm_with_client(server) do |client|
          installer = Celerite::Installer.new(install_root, m9rm_abi, client,
            Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
          installer.no_install = true
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
        end

        File.file?(File.join(install_root, "cache", "toolgem-1.0.0.gem")).should be_true
        Dir.exists?(File.join(install_root, "gems", "toolgem-1.0.0")).should be_false
        File.file?(Celerite::RuntimeManifest.path_for(install_root)).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end

# An installer wired like the CLI, with the manifest signal channel captured so
# the examples can read what the installer would print to STDERR.
private def m9rm_installer(install_root : String, client : Celerite::Bridge::Client,
                           dir : String, manifest_log : IO = IO::Memory.new) : Celerite::Installer
  Celerite::Installer.new(
    install_root, m9rm_abi, client,
    Celerite::Downloader.new("https://example.test", File.join(dir, "cache")),
    IO::Memory.new, manifest_log
  )
end

private def m9rm_install_gem(installer : Celerite::Installer, dir : String, name : String,
                             version : String = "1.0.0", checksum : String? = nil,
                             force : Bool = false) : Bool
  gem_file = File.join(dir, "#{name}-#{version}.gem")
  m9rm_write_gem(gem_file, name, version) unless File.file?(gem_file)
  installer.install(name, version, "ruby", checksum, force: force, gem_file: gem_file)
end

private def m9rm_load_manifest(install_root : String) : {Celerite::RuntimeManifest?, String?}
  Celerite::RuntimeManifest.load(Celerite::RuntimeManifest.path_for(install_root))
end

# Same synthetic package as `m9rm_write_gem`, but with an unknown top-level
# metadata key. The strict static parser rejects it (StaticGemspec fallback,
# `plan` nil), while RubyGems still loads the specification - the shape of a
# gem whose metadata only the dynamic parser understands.
private def m9rm_write_fallback_gem(path : String, name : String, version : String = "1.0.0") : Nil
  metadata = <<-YAML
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
executables:
- tool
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
future_field: 1
YAML

  entries = {
    "lib/#{name}.rb" => "module #{name.capitalize}\nend\n",
    # RubyGems' bin stub generation reads the executable from the extracted
    # payload, so a gem that declares executables must ship them.
    "bin/tool" => "#!/usr/bin/env ruby\nputs \"tool\"\n",
  }

  data_tar_io = IO::Memory.new
  entries.each do |entry_name, content|
    payload = content.to_slice
    data_tar_io.write(m9rm_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))

  File.open(path, "wb") do |io|
    [{"metadata.gz", m9rm_gzip(metadata)}, {"data.tar.gz", m9rm_gzip(data_tar_io.to_slice)}].each do |entry_name, content|
      io.write(m9rm_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

describe "task-417 cumulative runtime manifest" do
  it "keeps one entry per published gem, sorted by full_name" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")

      m9rm_with_client(server) do |client|
        installer = m9rm_installer(install_root, client, dir)
        # Deliberately not alphabetical: the manifest sorts, it does not keep
        # the publish order.
        m9rm_install_gem(installer, dir, "gamma").should be_true
        m9rm_install_gem(installer, dir, "beta").should be_true
        m9rm_install_gem(installer, dir, "alpha").should be_true
      end

      manifest, reason = m9rm_load_manifest(install_root)
      reason.should be_nil
      manifest.should_not be_nil
      manifest.not_nil!.gems.map(&.full_name).should eq(
        ["alpha-1.0.0", "beta-1.0.0", "gamma-1.0.0"]
      )

      manifest.not_nil!.gems.each do |gem|
        File.directory?(File.join(install_root, gem.gem_dir)).should be_true
        File.file?(File.join(install_root, gem.spec_path)).should be_true
        gem.metadata_source.should eq("plan")
      end

      ok, validation_reason = Celerite::RuntimeManifest.validate_file(
        Celerite::RuntimeManifest.path_for(install_root), install_root, m9rm_abi, m9rm_platform, nil
      )
      ok.should be_true
      validation_reason.should eq("")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "replaces the entry of a reinstalled full_name instead of appending it" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")

      # task-483 validates a caller-provided checksum against the package, so
      # use the real digest here: this example proves manifest replacement, not
      # a checksum bypass.
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9rm_write_gem(gem_file, "toolgem") unless File.file?(gem_file)
      second_checksum = Celerite::Checksum.file_sha256_hex(gem_file)

      m9rm_with_client(server) do |client|
        installer = m9rm_installer(install_root, client, dir)
        m9rm_install_gem(installer, dir, "toolgem").should be_true

        first, first_reason = m9rm_load_manifest(install_root)
        first_reason.should be_nil
        first.not_nil!.gems.size.should eq(1)
        first.not_nil!.gems.first.checksum.should be_nil

        # A forced reinstall is the only path that rewrites an installed gem.
        m9rm_install_gem(installer, dir, "toolgem", checksum: second_checksum, force: true).should be_true
      end

      manifest, reason = m9rm_load_manifest(install_root)
      reason.should be_nil
      manifest.not_nil!.gems.size.should eq(1)

      gem = manifest.not_nil!.gems.first
      gem.full_name.should eq("toolgem-1.0.0")
      gem.checksum.should eq(second_checksum)
      gem.build_complete.should be_true

      ok, _ = Celerite::RuntimeManifest.validate_file(
        Celerite::RuntimeManifest.path_for(install_root), install_root, m9rm_abi, m9rm_platform, nil
      )
      ok.should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rebuilds from an empty set and reports it when the existing manifest is corrupt" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")
      signal = IO::Memory.new

      m9rm_with_client(server) do |client|
        m9rm_install_gem(m9rm_installer(install_root, client, dir), dir, "toolgem").should be_true
      end

      path = Celerite::RuntimeManifest.path_for(install_root)
      File.file?(path).should be_true
      File.write(path, %({"format": "celerite-runtime-manifest/1", "gems": [))

      m9rm_with_client(server) do |client|
        m9rm_install_gem(m9rm_installer(install_root, client, dir, signal), dir, "othergem").should be_true
      end

      manifest, reason = m9rm_load_manifest(install_root)
      reason.should be_nil
      # The corrupt bytes were discarded, not merged: the lost toolgem entry
      # cannot be recovered from a manifest that does not parse.
      manifest.not_nil!.gems.map(&.full_name).should eq(["othergem-1.0.0"])

      signal.to_s.should contain("manifest_rebuilt")
      signal.to_s.should contain("invalid runtime manifest JSON")

      ok, _ = Celerite::RuntimeManifest.validate_file(
        path, install_root, m9rm_abi, m9rm_platform, nil
      )
      ok.should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "writes a minimal fallback entry when the metadata parser falls back" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      # The real bridge implements `load_installed_spec`, which the fallback
      # entry uses to recover require_paths/bindir/executables.
      server = File.expand_path("../assets/bridge/server.rb", __DIR__)
      install_root = File.join(dir, "install")
      gem_file = File.join(dir, "dynamicgem-1.0.0.gem")
      m9rm_write_fallback_gem(gem_file, "dynamicgem")

      m9rm_with_client(server) do |client|
        installer = m9rm_installer(install_root, client, dir)
        installer.install("dynamicgem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
        installer.last_install_plan.should be_nil
      end

      manifest, reason = m9rm_load_manifest(install_root)
      reason.should be_nil
      manifest.not_nil!.gems.size.should eq(1)

      gem = manifest.not_nil!.gems.first
      gem.name.should eq("dynamicgem")
      gem.full_name.should eq("dynamicgem-1.0.0")
      gem.metadata_source.should eq("fallback")
      gem.require_paths.should eq(["lib"])
      gem.bindir.should eq("bin")
      gem.executables.should eq(["tool"])
      gem.extensions.should be_empty
      File.directory?(File.join(install_root, gem.gem_dir)).should be_true
      File.file?(File.join(install_root, gem.spec_path)).should be_true

      ok, validation_reason = Celerite::RuntimeManifest.validate_file(
        Celerite::RuntimeManifest.path_for(install_root), install_root, m9rm_abi, m9rm_platform, nil
      )
      ok.should be_true
      validation_reason.should eq("")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "serializes two writers that target the same install root" do
    dir = m9rm_tempdir
    begin
      install_root = File.join(dir, "install")
      events = [] of String
      first_acquired = Channel(Nil).new
      second_attempted = Channel(Nil).new
      release_first = Channel(Nil).new
      finished = Channel(Nil).new

      spawn do
        Celerite::RuntimeManifest.with_file_lock(install_root) do
          events << "first-acquired"
          first_acquired.send(nil)
          release_first.receive
          events << "first-releasing"
        end
        events << "first-released"
      end

      spawn do
        first_acquired.receive
        events << "second-attempted"
        second_attempted.send(nil)
        Celerite::RuntimeManifest.with_file_lock(install_root, timeout: 5.seconds) do
          events << "second-acquired"
        end
        finished.send(nil)
      end

      second_attempted.receive
      # The second writer has tried the lock and is still waiting.
      events.should eq(["first-acquired", "second-attempted"])

      release_first.send(nil)
      finished.receive
      events.should eq([
        "first-acquired", "second-attempted",
        "first-releasing", "first-released", "second-acquired",
      ])
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-419: install `first`, replace the manifest bytes with `corrupt`'s output,
# then install `next_name`. Returns the reloaded manifest, the load reason, and
# everything the second installer wrote to its manifest log.
private def m9rm_install_after_corrupt(dir : String, server : String, install_root : String,
                                       first : String, next_name : String,
                                       corrupt : String -> String) : {Celerite::RuntimeManifest?, String?, String}
  signal = IO::Memory.new
  m9rm_with_client(server) do |client|
    m9rm_install_gem(m9rm_installer(install_root, client, dir, signal), dir, first).should be_true
  end

  path = Celerite::RuntimeManifest.path_for(install_root)
  File.write(path, corrupt.call(File.read(path)))
  signal.clear

  m9rm_with_client(server) do |client|
    m9rm_install_gem(m9rm_installer(install_root, client, dir, signal), dir, next_name).should be_true
  end

  manifest, load_reason = m9rm_load_manifest(install_root)
  {manifest, load_reason, signal.to_s}
end

# These examples deliberately use only the public surface that exists before
# task-419 (`Installer`, `RuntimeManifest.load`, `validate_file`), so the same
# spec compiles against the parent commit and fails there on behaviour, not on a
# renamed type.
describe "task-419 per-entry runtime manifest pruning" do
  it "prunes only the entry whose gem_dir is gone and keeps the rest" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")
      signal = IO::Memory.new

      m9rm_with_client(server) do |client|
        installer = m9rm_installer(install_root, client, dir, signal)
        m9rm_install_gem(installer, dir, "alpha").should be_true
        m9rm_install_gem(installer, dir, "beta").should be_true
        m9rm_install_gem(installer, dir, "gamma").should be_true
      end

      before, before_reason = m9rm_load_manifest(install_root)
      before_reason.should be_nil
      before.not_nil!.gems.map(&.full_name).should eq(
        ["alpha-1.0.0", "beta-1.0.0", "gamma-1.0.0"]
      )
      signal.clear

      # 3 gems published, then beta's gem directory disappears while its entry
      # (and spec file) stay behind. Only beta is invalid; alpha and gamma must
      # survive the publish of delta.
      FileUtils.rm_rf(File.join(install_root, "gems", "beta-1.0.0"))

      m9rm_with_client(server) do |client|
        installer = m9rm_installer(install_root, client, dir, signal)
        m9rm_install_gem(installer, dir, "delta").should be_true
      end

      manifest, load_reason = m9rm_load_manifest(install_root)
      load_reason.should be_nil
      manifest.not_nil!.gems.map(&.full_name).should eq(
        ["alpha-1.0.0", "delta-1.0.0", "gamma-1.0.0"]
      )

      log = signal.to_s
      log.should contain("manifest_pruned: beta-1.0.0: gem_dir missing: gems/beta-1.0.0")
      log.should_not contain("manifest_rebuilt")

      # The pruned file is self-consistent: every remaining entry resolves.
      ok, validation_reason = Celerite::RuntimeManifest.validate_file(
        Celerite::RuntimeManifest.path_for(install_root), install_root, m9rm_abi, m9rm_platform, nil
      )
      ok.should be_true
      validation_reason.should eq("")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rebuilds the whole file when the JSON itself is truncated" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")

      manifest, load_reason, log = m9rm_install_after_corrupt(
        dir, server, install_root, "toolgem", "othergem",
        ->(text : String) { text[0, text.size // 2] }
      )

      load_reason.should be_nil
      # Nothing in an unparseable file can be trusted, so the lost entry is not
      # recoverable and the new manifest starts from the incoming gem alone.
      manifest.not_nil!.gems.map(&.full_name).should eq(["othergem-1.0.0"])
      log.should contain("manifest_rebuilt")
      log.should contain("invalid runtime manifest JSON")
      log.should_not contain("manifest_pruned")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rebuilds the whole file for an unknown top-level key" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")

      manifest, load_reason, log = m9rm_install_after_corrupt(
        dir, server, install_root, "toolgem", "othergem",
        ->(text : String) do
          hash = JSON.parse(text).as_h
          hash["future_field"] = JSON::Any.new(true)
          hash.to_json
        end
      )

      load_reason.should be_nil
      manifest.not_nil!.gems.map(&.full_name).should eq(["othergem-1.0.0"])
      log.should contain("manifest_rebuilt")
      log.should contain("unknown key")
      log.should_not contain("manifest_pruned")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rebuilds the whole file when the schema version is unknown" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      server = m9rm_write_bridge(dir)
      install_root = File.join(dir, "install")

      manifest, load_reason, log = m9rm_install_after_corrupt(
        dir, server, install_root, "toolgem", "othergem",
        ->(text : String) do
          hash = JSON.parse(text).as_h
          hash["schema_version"] = JSON::Any.new(3_i64)
          hash.to_json
        end
      )

      load_reason.should be_nil
      manifest.not_nil!.gems.map(&.full_name).should eq(["othergem-1.0.0"])
      log.should contain("manifest_rebuilt")
      log.should contain("schema version mismatch")
      log.should_not contain("manifest_pruned")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-440 helpers: a manifest with no gems, plus a direct adapter run, so the
# lockfile-digest contract is exercised without installing anything.
private def m9rm_write_lock_manifest(root : String, digest : String?) : String
  absolute_root = File.expand_path(root)
  path = Celerite::RuntimeManifest.path_for(absolute_root)
  Celerite::RuntimeManifest.new(
    generator: "celerite spec",
    ruby_abi: m9rm_abi,
    platform: m9rm_platform,
    install_root: absolute_root,
    generated_at: "2026-12-05T00:00:00Z",
    lockfile_digest: digest,
  ).write_atomic(path)
  path
end

private def m9rm_run_adapter(manifest_path : String, root : String,
                             digest : String? = nil,
                             set_digest : Bool = false) : {Int32, String, String}
  script = File.expand_path("../assets/runtime/setup.rb", __DIR__)
  env = {
    "CELERITE_RUNTIME_ROOT"        => File.expand_path(root),
    "CELERITE_RUNTIME_MANIFEST"    => File.expand_path(manifest_path),
    "CELERITE_RUNTIME_SCOPE"       => nil,
    "CELERITE_RUNTIME_REQUIRE"     => nil,
    "CELERITE_RUNTIME_LOCK_DIGEST" => set_digest ? digest : nil,
  } of String => String?
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run("ruby", [script], env: env, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

describe "task-440 lockfile digest" do
  it "hashes file bytes as lowercase hex SHA-256 and reports unreadable paths" do
    dir = m9rm_tempdir
    begin
      path = File.join(dir, "Gemfile.lock")
      File.write(path, "")
      Celerite::RuntimeManifest.digest_file(path).should eq(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      )
      File.write(path, "abc")
      Celerite::RuntimeManifest.digest_file(path).should eq(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      )
      Celerite::RuntimeManifest.digest_file(File.join(dir, "missing.lock")).should be_nil
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "stamps an existing manifest without touching its entries and never creates one" do
    dir = m9rm_tempdir
    begin
      manifest, root = m9rm_fixture(dir)
      path = Celerite::RuntimeManifest.path_for(root)
      manifest.write_atomic(path)

      Celerite::RuntimeManifest.record_lockfile_digest(root, "deadbeef").should be_true
      loaded, reason = Celerite::RuntimeManifest.load(path)
      reason.should be_nil
      loaded.not_nil!.lockfile_digest.should eq("deadbeef")
      loaded.not_nil!.gems.should eq(manifest.gems)
      loaded.not_nil!.format.should eq(Celerite::RuntimeManifest::FORMAT)

      Celerite::RuntimeManifest.record_lockfile_digest(root, nil).should be_true
      cleared, _ = Celerite::RuntimeManifest.load(path)
      cleared.not_nil!.lockfile_digest.should be_nil

      empty_root = File.join(dir, "empty-root")
      Dir.mkdir_p(empty_root)
      Celerite::RuntimeManifest.record_lockfile_digest(empty_root, "deadbeef").should be_false
      File.file?(Celerite::RuntimeManifest.path_for(empty_root)).should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps a recorded digest when a nil-digest publish merges another entry" do
    dir = m9rm_tempdir
    begin
      manifest, root = m9rm_fixture(dir)
      manifest.with_lockfile_digest("deadbeef").write_atomic(Celerite::RuntimeManifest.path_for(root))

      result = Celerite::RuntimeManifest.publish(
        root, m9rm_abi, m9rm_platform, "celerite spec", manifest.gems.first
      )
      result.rebuilt_reason.should be_nil
      result.pruned.should be_empty
      loaded, _ = Celerite::RuntimeManifest.load(Celerite::RuntimeManifest.path_for(root))
      loaded.not_nil!.lockfile_digest.should eq("deadbeef")
      loaded.not_nil!.gems.size.should eq(1)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "runs the adapter's three lockfile-digest branches" do
    pending! "ruby not available" unless m9rm_ruby_available?
    dir = m9rm_tempdir
    begin
      root = File.join(dir, "install")
      Dir.mkdir_p(root)
      recorded = "a" * 64
      current = "b" * 64
      path = m9rm_write_lock_manifest(root, recorded)

      code, _, stderr = m9rm_run_adapter(path, root, digest: recorded, set_digest: true)
      code.should eq(0), "a matching digest was rejected: #{stderr.inspect}"

      code, _, stderr = m9rm_run_adapter(path, root, digest: current, set_digest: true)
      code.should eq(1)
      stderr.should contain(
        "celerite-runtime: runtime manifest was built from a different Gemfile.lock " \
        "(manifest #{recorded}, current #{current})"
      )

      code, _, stderr = m9rm_run_adapter(path, root)
      code.should eq(1)
      stderr.should contain("(manifest #{recorded}, current nil)")

      # A null digest means "not recorded": the historical no-lockfile usage
      # stays valid even when the caller supplies an unrelated value.
      path = m9rm_write_lock_manifest(root, nil)
      code, _, stderr = m9rm_run_adapter(path, root, digest: current, set_digest: true)
      code.should eq(0), "a null manifest digest was still checked: #{stderr.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
