require "./spec_helper"
require "../src/celerite/bridge/client"
require "../src/celerite/installer"
require "../src/celerite/downloader"
require "digest/sha256"
require "file_utils"
require "json"

# task-405 regression: `clean_partial`/the failure path must not remove artifacts
# that belong to an already-installed version of the same gem.
#
# Scenario H: 0.9.0 is installed (`installed?` true) and a 1.0.0 install fails in
# `generate_plugins`; the 0.9.0 `bin/<exe>`, `bin/<exe>.bat` and
# `plugins/<name>_plugin.rb` must survive byte-for-byte.
# Scenario I: with no pre-installed version, a partially written 1.0.0 plugin is
# still removed so a failed install leaves no half-written artifact.

private def m9u_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def m9u_tar_header(name : String, size : Int64) : Bytes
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

private def m9u_gzip(data : String | Bytes) : Bytes
  bytes = data.is_a?(String) ? data.to_slice : data
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
  io.to_slice
end

# Synthetic gem with a RubyGems plugin payload and the given executables
# (one by default, matching the task-405 fixtures).
private def m9u_write_gem(path : String, name : String, version : String,
                          executables : Array(String) = ["tool"]) : Nil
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
#{executables.map { |executable| "- #{executable}" }.join("\n")}
extensions: []
extra_rdoc_files: []
files:
- lib/#{name}.rb
- lib/rubygems_plugin.rb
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
    "lib/#{name}.rb"         => "module #{name.capitalize}\nend\n",
    "lib/rubygems_plugin.rb" => "# plugin\n",
  }

  data_tar_io = IO::Memory.new
  entries.each do |entry_name, content|
    payload = content.to_slice
    data_tar_io.write(m9u_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))

  File.open(path, "wb") do |io|
    [{"metadata.gz", m9u_gzip(metadata)}, {"data.tar.gz", m9u_gzip(data_tar_io.to_slice)}].each do |entry_name, content|
      io.write(m9u_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

# Minimal Ruby bridge. Env:
#   CELERITE_TEST_UPGRADE_FAIL_OP          - op to fail with an in-envelope error
#   CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS  - write plugins/<name>_plugin.rb before
#                                            reporting the plugin error
#   CELERITE_TEST_UPGRADE_BIN_ORDER_LOG    - append the work/bin entry order that
#                                            `generate_bin_stubs` produced
private def m9u_write_bridge(dir : String) : String
  path = File.join(dir, "upgrade_failure_bridge.rb")
  File.write(path, <<-'RUBY')
require "json"
require "rubygems/package"
require "fileutils"

$stdout.sync = true

fail_op = ENV["CELERITE_TEST_UPGRADE_FAIL_OP"].to_s
partial_plugins = ENV["CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS"].to_s == "1"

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
  if op == "generate_plugins" && partial_plugins
    install_root = payload["install_root"].to_s
    spec = Gem::Package.new(payload["gem_path"].to_s).spec
    plugins_dir = File.join(install_root, "plugins")
    FileUtils.mkdir_p(plugins_dir)
    File.write(File.join(plugins_dir, "#{spec.name}_plugin.rb"), "# partial plugin write\n")
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => true,
      "result" => { "error" => "injected partial plugin write", "backtrace" => [] } })
    next
  end

  begin
    result = case op
    when "ping"
      { "ruby" => RUBY_VERSION, "features" => [] }
    when "write_installed_spec"
      spec = Gem::Package.new(payload["gem_path"].to_s).spec
      gem_dir = payload["gem_dir"].to_s
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      destination = payload["destination"].to_s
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
      gem_dir = payload["gem_dir"].to_s
      spec = Gem::Package.new(payload["gem_path"].to_s).spec
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      FileUtils.mkdir_p(destination)
      written = []
      spec.executables.each do |exe|
        script = File.join(destination, exe)
        File.binwrite(script, "#!/usr/bin/env ruby\n# The application '#{spec.name}' is installed as part of a gem, and\n# this file is here to facilitate running it.\nGem.activate_and_load_bin_path('#{spec.name}', '#{exe}', version)\n")
        # binwrite: text mode would double the CR on Windows, so the fixture
        # writes the launcher bytes as-is and the specs can assert them exactly.
        File.binwrite("#{script}.bat", "@ECHO OFF\r\n@ruby.exe \"%~dpn0\" %*\r\n")
        written << exe
      end
      if (order_log = ENV["CELERITE_TEST_UPGRADE_BIN_ORDER_LOG"]) && !order_log.empty?
        File.open(order_log, "a") { |f| f.puts(Dir.children(destination).join(",")) }
      end
      { "written" => written }
    when "generate_plugins"
      install_root = payload["install_root"].to_s
      gem_dir = payload["gem_dir"].to_s
      spec = Gem::Package.new(payload["gem_path"].to_s).spec
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      plugins_dir = File.join(install_root, "plugins")
      FileUtils.mkdir_p(plugins_dir)
      plugin_target = File.join(gem_dir, "lib", "rubygems_plugin.rb")
      if File.exist?(plugin_target)
        File.write(File.join(plugins_dir, "#{spec.name}_plugin.rb"),
          "require_relative '../gems/#{spec.full_name}/lib/rubygems_plugin.rb'\n")
        { "plugins" => [plugin_target] }
      else
        { "plugins" => [] }
      end
    else
      { "ok" => true }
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

private def m9u_with_client(server_path : String, fail_op : String? = nil,
                            partial_plugins : Bool = false,
                            bin_order_log : String? = nil,
                            & : Celerite::Bridge::Client ->)
  prev_fail = ENV["CELERITE_TEST_UPGRADE_FAIL_OP"]?
  prev_partial = ENV["CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS"]?
  prev_order = ENV["CELERITE_TEST_UPGRADE_BIN_ORDER_LOG"]?
  fail_op ? (ENV["CELERITE_TEST_UPGRADE_FAIL_OP"] = fail_op) : ENV.delete("CELERITE_TEST_UPGRADE_FAIL_OP")
  partial_plugins ? (ENV["CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS"] = "1") : ENV.delete("CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS")
  bin_order_log ? (ENV["CELERITE_TEST_UPGRADE_BIN_ORDER_LOG"] = bin_order_log) : ENV.delete("CELERITE_TEST_UPGRADE_BIN_ORDER_LOG")
  client = Celerite::Bridge::Client.new(server_path: server_path)
  begin
    yield client
  ensure
    client.close
    prev_fail ? (ENV["CELERITE_TEST_UPGRADE_FAIL_OP"] = prev_fail) : ENV.delete("CELERITE_TEST_UPGRADE_FAIL_OP")
    prev_partial ? (ENV["CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS"] = prev_partial) : ENV.delete("CELERITE_TEST_UPGRADE_PARTIAL_PLUGINS")
    prev_order ? (ENV["CELERITE_TEST_UPGRADE_BIN_ORDER_LOG"] = prev_order) : ENV.delete("CELERITE_TEST_UPGRADE_BIN_ORDER_LOG")
  end
end

private def m9u_sha256(path : String) : String
  Digest::SHA256.hexdigest(File.read(path))
end

# Optional evidence dump (`M9U_DUMP_EVIDENCE=<file>`), same pattern as the
# `M9C_DUMP_RESIDUE` hook in `m9_install_failure_cleanup_spec.cr`, so a run's
# hashes can be quoted in the evidence docs without re-reading temp dirs.
private def m9u_dump(line : String) : Nil
  if path = ENV["M9U_DUMP_EVIDENCE"]?
    File.open(path, "a") { |io| io.puts line }
  end
end

# Launcher bytes produced by `generate_bin_stubs` on every install.
private M9U_GENERATED_BAT = "@ECHO OFF\r\n@ruby.exe \"%~dpn0\" %*\r\n"

private OLD_TOOL_STUB = m9u_old_stub("tool")

# 0.9.0 preinstall launcher. Both the stub and this launcher carry a
# fixture-only marker so the installed bytes differ from anything a 1.0.0
# publish generates; a rollback that leaves the file untouched and one that
# restores the backup are then distinguishable by content, not only by name.
private OLD_TOOL_BAT = "REM fixture marker: 0.9.0 preinstall\r\n#{M9U_GENERATED_BAT}"

private OLD_PLUGIN = "require_relative '../gems/toolgem-0.9.0/lib/rubygems_plugin.rb'\n"

private def m9u_old_stub(exe : String) : String
  "#!/usr/bin/env ruby\n" \
  "# The application 'toolgem' is installed as part of a gem, and\n" \
  "# this file is here to facilitate running it.\n" \
  "Gem.activate_and_load_bin_path('toolgem', '#{exe}', version)\n" \
  "# fixture marker: 0.9.0 preinstall, absent from generated stubs\n"
end

# Gem directory, installed specification and plugin of the 0.9.0 layout; shared
# by the single-executable fixtures and the four-executable task-407 fixtures.
private def m9u_preinstall_090_common(install_root : String) : Nil
  gem_dir = File.join(install_root, "gems", "toolgem-0.9.0")
  Dir.mkdir_p(File.join(gem_dir, "lib"))
  File.write(File.join(gem_dir, "lib", "toolgem.rb"), "module Toolgem\nend\n")
  Dir.mkdir_p(File.join(install_root, "specifications"))
  File.write(File.join(install_root, "specifications", "toolgem-0.9.0.gemspec"),
    "# 0.9.0 installed specification\n")
  Dir.mkdir_p(File.join(install_root, "plugins"))
  File.write(File.join(install_root, "plugins", "toolgem_plugin.rb"), OLD_PLUGIN)
end

private def m9u_old_file_hashes(install_root : String) : Hash(String, String)
  {
    "plugins/toolgem_plugin.rb"            => m9u_sha256(File.join(install_root, "plugins", "toolgem_plugin.rb")),
    "specifications/toolgem-0.9.0.gemspec" => m9u_sha256(File.join(install_root, "specifications", "toolgem-0.9.0.gemspec")),
  }
end

# Lays out the artifacts of an installed 0.9.0 plus its plugin/bin stubs and
# returns the pre-attempt SHA-256 of each file a failed upgrade must preserve.
private def m9u_preinstall_090(install_root : String,
                               executables : Array(String) = ["tool"]) : Hash(String, String)
  m9u_preinstall_090_common(install_root)
  Dir.mkdir_p(File.join(install_root, "bin"))
  before = m9u_old_file_hashes(install_root)
  executables.each do |exe|
    stub = File.join(install_root, "bin", exe)
    bat = "#{stub}.bat"
    File.write(stub, m9u_old_stub(exe))
    File.write(bat, OLD_TOOL_BAT)
    before["bin/#{exe}"] = m9u_sha256(stub)
    before["bin/#{exe}.bat"] = m9u_sha256(bat)
  end
  before
end

# The four executables used by the task-407 publish-rollback fixtures.
private M9U_QUAD_EXECUTABLES = %w[alpha beta gamma zeta]

# Pre-attempt layout for the publish-rollback cases: the 0.9.0 gem/plugin plus
# exactly three bin files (alpha, alpha.bat, beta), so the failed 1.0.0 attempt
# has both old files to restore and new names (beta.bat, gamma*, zeta*) that
# must not survive.
private def m9u_preinstall_090_quad(install_root : String) : Hash(String, String)
  m9u_preinstall_090_common(install_root)
  Dir.mkdir_p(File.join(install_root, "bin"))
  before = m9u_old_file_hashes(install_root)
  {"alpha" => m9u_old_stub("alpha"), "alpha.bat" => OLD_TOOL_BAT, "beta" => m9u_old_stub("beta")}.each do |file, content|
    path = File.join(install_root, "bin", file)
    File.write(path, content)
    before["bin/#{file}"] = m9u_sha256(path)
  end
  before
end

# Recursive directory snapshot: directories are recorded as a "<rel>/" entry
# (so a directory blocking a stub target is part of the snapshot too), files as
# "<size>:<sha256>" — a rename/restore that changes bytes cannot pass equality.
private def m9u_collect_snapshot(relative : String, absolute : String,
                                 snapshot : Hash(String, String)) : Nil
  Dir.children(absolute).each do |child|
    rel = relative.empty? ? child : "#{relative}/#{child}"
    abs = File.join(absolute, child)
    if File.directory?(abs)
      snapshot["#{rel}/"] = "dir"
      m9u_collect_snapshot(rel, abs, snapshot)
    else
      snapshot[rel] = "#{File.size(abs)}:#{Digest::SHA256.hexdigest(File.read(abs))}"
    end
  end
end

private def m9u_bin_snapshot(install_root : String) : Hash(String, String)
  snapshot = {} of String => String
  bin = File.join(install_root, "bin")
  m9u_collect_snapshot("", bin, snapshot) if Dir.exists?(bin)
  snapshot
end

private def m9u_new_version_residue(install_root : String) : Hash(String, Bool)
  {
    "gems/1.0.0"  => Dir.exists?(File.join(install_root, "gems", "toolgem-1.0.0")),
    "spec/1.0.0"  => File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")),
    "cache/1.0.0" => File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem")),
  }
end

describe "task-405 failed upgrade preserves the installed version's artifacts" do
  it "keeps 0.9.0 bin stubs and plugin byte-for-byte when a 1.0.0 plugin generation fails" do
    pending! "ruby not available" unless m9u_ruby_available?
    dir = File.tempname("m9u-upgrade", "spec")
    Dir.mkdir_p(dir)
    begin
      server = m9u_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9u_write_gem(gem_file, "toolgem", "1.0.0")
      install_root = File.join(dir, "install")
      before = m9u_preinstall_090(install_root)

      err = nil
      installer_ref = nil
      m9u_with_client(server, partial_plugins: true) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        begin
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      err.should_not be_nil
      err.not_nil!.message.to_s.should contain("plugin generation failed")

      # Scenario H: the installed 0.9.0 artifacts are untouched, even though the
      # failed attempt wrote a partial plugin over the old one.
      File.exists?(File.join(install_root, "bin", "tool")).should be_true
      File.exists?(File.join(install_root, "bin", "tool.bat")).should be_true
      File.exists?(File.join(install_root, "plugins", "toolgem_plugin.rb")).should be_true
      m9u_sha256(File.join(install_root, "bin", "tool")).should eq(before["bin/tool"])
      m9u_sha256(File.join(install_root, "bin", "tool.bat")).should eq(before["bin/tool.bat"])
      m9u_sha256(File.join(install_root, "plugins", "toolgem_plugin.rb")).should eq(before["plugins/toolgem_plugin.rb"])
      File.read(File.join(install_root, "bin", "tool")).should eq(OLD_TOOL_STUB)
      File.read(File.join(install_root, "bin", "tool.bat")).should eq(OLD_TOOL_BAT)
      File.read(File.join(install_root, "plugins", "toolgem_plugin.rb")).should eq(OLD_PLUGIN)

      m9u_dump("H bin/tool before=#{before["bin/tool"]} after=#{m9u_sha256(File.join(install_root, "bin", "tool"))}")
      m9u_dump("H bin/tool.bat before=#{before["bin/tool.bat"]} after=#{m9u_sha256(File.join(install_root, "bin", "tool.bat"))}")
      m9u_dump("H plugins/toolgem_plugin.rb before=#{before["plugins/toolgem_plugin.rb"]} after=#{m9u_sha256(File.join(install_root, "plugins", "toolgem_plugin.rb"))}")
      m9u_dump("H residue=#{m9u_new_version_residue(install_root)}")

      # Nothing of the failed 1.0.0 attempt is left behind, and 0.9.0 still
      # satisfies `installed?`.
      m9u_new_version_residue(install_root).should eq({
        "gems/1.0.0"  => false,
        "spec/1.0.0"  => false,
        "cache/1.0.0" => false,
      })
      File.exists?(File.join(install_root, "gems", "toolgem-0.9.0", "lib", "toolgem.rb")).should be_true
      installer_ref.not_nil!.installed?("toolgem", "0.9.0", "ruby").should be_true
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps 0.9.0 bin stubs and plugin when a 1.0.0 bin stub generation fails" do
    pending! "ruby not available" unless m9u_ruby_available?
    dir = File.tempname("m9u-upgrade", "spec")
    Dir.mkdir_p(dir)
    begin
      server = m9u_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9u_write_gem(gem_file, "toolgem", "1.0.0")
      install_root = File.join(dir, "install")
      before = m9u_preinstall_090(install_root)

      err = nil
      installer_ref = nil
      m9u_with_client(server, fail_op: "generate_bin_stubs") do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        begin
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      err.should_not be_nil
      err.not_nil!.message.to_s.should contain("bin stub generation failed")
      m9u_sha256(File.join(install_root, "bin", "tool")).should eq(before["bin/tool"])
      m9u_sha256(File.join(install_root, "bin", "tool.bat")).should eq(before["bin/tool.bat"])
      m9u_sha256(File.join(install_root, "plugins", "toolgem_plugin.rb")).should eq(before["plugins/toolgem_plugin.rb"])
      m9u_new_version_residue(install_root).should eq({
        "gems/1.0.0"  => false,
        "spec/1.0.0"  => false,
        "cache/1.0.0" => false,
      })
      installer_ref.not_nil!.installed?("toolgem", "0.9.0", "ruby").should be_true
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "removes a partially written plugin when there is no installed version" do
    pending! "ruby not available" unless m9u_ruby_available?
    dir = File.tempname("m9u-upgrade", "spec")
    Dir.mkdir_p(dir)
    begin
      server = m9u_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9u_write_gem(gem_file, "toolgem", "1.0.0")
      install_root = File.join(dir, "install")

      err = nil
      installer_ref = nil
      m9u_with_client(server, partial_plugins: true) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        begin
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      err.should_not be_nil
      err.not_nil!.message.to_s.should contain("plugin generation failed")
      # Scenario I: the plugin created by the failed attempt is deleted; nothing
      # of 1.0.0 and no stub remains.
      File.exists?(File.join(install_root, "plugins", "toolgem_plugin.rb")).should be_false
      File.exists?(File.join(install_root, "bin", "tool")).should be_false
      m9u_dump("I plugins/toolgem_plugin.rb exists=#{File.exists?(File.join(install_root, "plugins", "toolgem_plugin.rb"))} bin/tool exists=#{File.exists?(File.join(install_root, "bin", "tool"))} residue=#{m9u_new_version_residue(install_root)}")
      m9u_new_version_residue(install_root).should eq({
        "gems/1.0.0"  => false,
        "spec/1.0.0"  => false,
        "cache/1.0.0" => false,
      })
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-407: `publish_bin_stubs` publishes the generated stubs as the final step
# of a successful install and rolls back its own partial move when a later
# rename fails. The trigger used here: the last target `bin/zeta.bat` is
# pre-created as a *directory*, so the eighth rename fails after alpha,
# alpha.bat, beta, beta.bat, gamma, gamma.bat and zeta were already moved into
# the shared `bin/`. The rollback must restore the full pre-attempt tree.
describe "task-407 bin stub publish rollback on failure" do
  it "restores the full bin tree when the last stub publish rename fails" do
    pending! "ruby not available" unless m9u_ruby_available?
    pending! "directory iteration order is filesystem-dependent; the blocked entry may be first on POSIX" unless host_lock_platform == "x64-mingw-ucrt"
    dir = File.tempname("m9u-rollback", "spec")
    Dir.mkdir_p(dir)
    begin
      server = m9u_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9u_write_gem(gem_file, "toolgem", "1.0.0", M9U_QUAD_EXECUTABLES)
      install_root = File.join(dir, "install")
      before = m9u_preinstall_090_quad(install_root)

      # Block the final target: `publish_bin_stubs` needs to rename the
      # generated `zeta.bat` onto this path, which is a directory.
      conflict = File.join(install_root, "bin", "zeta.bat")
      Dir.mkdir_p(conflict)
      bin_before = m9u_bin_snapshot(install_root)

      order_log = File.join(dir, "bin-order.log")
      err = nil
      installer_ref = nil
      m9u_with_client(server, bin_order_log: order_log) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        begin
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      # The attempt really reached the publish tail and failed on the blocked
      # target (not earlier, and not as a fixture error of another kind).
      err.should_not be_nil
      err.not_nil!.should be_a(File::Error)
      err.not_nil!.message.to_s.should contain("Error renaming file")
      err.not_nil!.message.to_s.should contain("zeta.bat")

      # `publish_bin_stubs` iterates `Dir.children(source)`; the fake bridge
      # records that same enumeration, so the blocked entry's position is the
      # number of renames that had already succeeded. It must not be first —
      # otherwise no rollback would be exercised. On NTFS the order is lexical
      # and `zeta.bat` is the eighth; on other filesystems this only requires
      # that some renames preceded the failure.
      order = File.read_lines(order_log).last.split(',')
      order.size.should eq(8)
      blocked = order.index("zeta.bat")
      blocked.should_not be_nil
      blocked.not_nil!.should be > 0
      m9u_dump("A blocked_index=#{blocked}")

      # Full-tree rollback: same entries, same bytes, directory placeholder
      # still there. `<size>:<sha256>` per file means a restore that changes a
      # byte fails this equality.
      m9u_bin_snapshot(install_root).should eq(bin_before)
      bin_before.size.should eq(4) # alpha, alpha.bat, beta, zeta.bat/
      before.each do |relative, sha|
        path = File.join(install_root, relative)
        File.exists?(path).should be_true
        m9u_sha256(path).should eq(sha)
      end
      File.read(File.join(install_root, "bin", "alpha")).should eq(m9u_old_stub("alpha"))
      File.read(File.join(install_root, "bin", "alpha.bat")).should eq(OLD_TOOL_BAT)
      File.read(File.join(install_root, "bin", "beta")).should eq(m9u_old_stub("beta"))
      # The plugin was overwritten by the 1.0.0 generation step; the snapshot
      # restore must have put the 0.9.0 bytes back.
      File.read(File.join(install_root, "plugins", "toolgem_plugin.rb")).should eq(OLD_PLUGIN)
      Dir.exists?(conflict).should be_true
      # None of the stubs published before the failure may survive.
      File.exists?(File.join(install_root, "bin", "gamma")).should be_false
      File.exists?(File.join(install_root, "bin", "gamma.bat")).should be_false
      File.exists?(File.join(install_root, "bin", "zeta")).should be_false

      m9u_dump("A order=#{order.join(",")}")
      m9u_dump("A bin_before=#{bin_before}")
      m9u_dump("A bin_after=#{m9u_bin_snapshot(install_root)}")
      m9u_dump("A err=#{err.not_nil!.class}: #{err.not_nil!.message.to_s.gsub("\n", " | ")}")
      m9u_dump("A plugins/toolgem_plugin.rb before=#{before["plugins/toolgem_plugin.rb"]} after=#{m9u_sha256(File.join(install_root, "plugins", "toolgem_plugin.rb"))}")
      m9u_dump("A residue=#{m9u_new_version_residue(install_root)}")

      # Nothing of the failed attempt is left behind, and 0.9.0 still satisfies
      # `installed?`.
      m9u_new_version_residue(install_root).should eq({
        "gems/1.0.0"  => false,
        "spec/1.0.0"  => false,
        "cache/1.0.0" => false,
      })
      installer_ref.not_nil!.installed?("toolgem", "0.9.0", "ruby").should be_true
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # Negative control: the same fixture without the directory conflict must
  # succeed and publish all four stubs plus their `.bat` launchers. Without this
  # the failure in the case above could be an artifact of the fixture itself.
  it "publishes all four stubs plus their .bat launchers when no target is blocked" do
    pending! "ruby not available" unless m9u_ruby_available?
    dir = File.tempname("m9u-rollback", "spec")
    Dir.mkdir_p(dir)
    begin
      server = m9u_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9u_write_gem(gem_file, "toolgem", "1.0.0", M9U_QUAD_EXECUTABLES)
      install_root = File.join(dir, "install")
      before = m9u_preinstall_090_quad(install_root)

      installer_ref = nil
      m9u_with_client(server) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
      end

      bin = File.join(install_root, "bin")
      Dir.children(bin).sort.should eq(%w[alpha alpha.bat beta beta.bat gamma gamma.bat zeta zeta.bat])
      M9U_QUAD_EXECUTABLES.each do |exe|
        stub = File.join(bin, exe)
        File.exists?(stub).should be_true
        File.read(stub).should contain("activate_and_load_bin_path('toolgem', '#{exe}'")
        File.exists?("#{stub}.bat").should be_true
        File.read("#{stub}.bat").should eq(M9U_GENERATED_BAT)
      end
      # The pre-existing alpha/beta files really were replaced by the 1.0.0
      # stubs: that is why case A's byte-identical alpha proves the rollback
      # restored it rather than the writer never touching it.
      File.read(File.join(bin, "alpha")).should_not eq(m9u_old_stub("alpha"))
      File.read(File.join(bin, "beta")).should_not eq(m9u_old_stub("beta"))
      plugin = File.join(install_root, "plugins", "toolgem_plugin.rb")
      File.read(plugin).should contain("toolgem-1.0.0")
      File.read(plugin).should_not eq(OLD_PLUGIN)

      m9u_new_version_residue(install_root).should eq({
        "gems/1.0.0"  => true,
        "spec/1.0.0"  => true,
        "cache/1.0.0" => true,
      })
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_true
      m9u_dump("B bin=#{Dir.children(bin).sort.join(",")}")
      m9u_dump("B bin/alpha=#{m9u_sha256(File.join(bin, "alpha"))} old=#{before["bin/alpha"]}")
      m9u_dump("B plugins/toolgem_plugin.rb=#{m9u_sha256(plugin)}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
