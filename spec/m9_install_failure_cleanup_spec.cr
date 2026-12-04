require "./spec_helper"
require "../src/celerite/bridge/client"
require "../src/celerite/installer"
require "../src/celerite/downloader"
require "file_utils"
require "json"
require "digest/sha256"

private def m9c_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def m9c_tar_header(name : String, size : Int64) : Bytes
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

private def m9c_gzip(data : String | Bytes) : Bytes
  bytes = data.is_a?(String) ? data.to_slice : data
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
  io.to_slice
end

# Synthetic gem with one executable and one plugin source. The metadata carries
# executables=["tool"] and bindir="bin" so the static plan / written spec expose
# them; the payload carries lib/rubygems_plugin.rb so plugin generation is a
# realistic artifact.
private def m9c_write_gem(path : String, name : String, version : String = "1.0.0") : Nil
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
    data_tar_io.write(m9c_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))

  File.open(path, "wb") do |io|
    [{"metadata.gz", m9c_gzip(metadata)}, {"data.tar.gz", m9c_gzip(data_tar_io.to_slice)}].each do |entry_name, content|
      io.write(m9c_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

# Bridge that writes realistic bin/plugin artifacts and can fail at a chosen op.
# Env:
#   CELERITE_TEST_BRIDGE_LOG      - JSONL request log
#   CELERITE_TEST_FAIL_OP         - op name to fail with RuntimeError
#   CELERITE_TEST_ORDER_LOG       - append publish-order observations
private def m9c_write_bridge(dir : String) : String
  path = File.join(dir, "cleanup_bridge.rb")
  File.write(path, <<-'RUBY')
require "json"
require "rubygems/package"
require "fileutils"

$stdout.sync = true

def log_request(request)
  path = ENV["CELERITE_TEST_BRIDGE_LOG"]
  File.open(path, "a") { |f| f.puts(JSON.generate(request)) } if path
end

def order_log(message)
  path = ENV["CELERITE_TEST_ORDER_LOG"]
  File.open(path, "a") { |f| f.puts(message) } if path
end

while line = $stdin.gets
  request = JSON.parse(line)
  log_request(request)
  id = request["id"]
  op = request["op"].to_s
  payload = request["payload"] || {}

  # The real bridge reports operation failures inside a successful envelope
  # (`{ "error" => ..., "error_class" => ... }`), which is what makes the
  # installer raise InstallError / Error instead of a transport error. Mirror
  # that shape for injected failures and for build_extension so the cleanup
  # paths under test are the real ones.
  fail_op = ENV["CELERITE_TEST_FAIL_OP"].to_s
  if op == "build_extension"
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => true,
      "result" => { "error" => "ERROR: Failed to build gem native extension.",
                    "error_class" => "Gem::Ext::BuildError", "backtrace" => ["extconf.rb"] } })
    next
  end
  if !fail_op.empty? && fail_op == op
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => true,
      "result" => { "error" => "injected failure at #{op}", "backtrace" => [] } })
    next
  end
  # Partial plugin publication: write the plugin file first, then report an
  # error, so the installer sees a plugin already on disk when it fails.
  if op == "generate_plugins" && ENV["CELERITE_TEST_PARTIAL_PLUGINS"].to_s == "1"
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
      gem_path = payload["gem_path"].to_s
      destination = payload["destination"].to_s
      gem_dir = payload["gem_dir"].to_s
      spec = Gem::Package.new(gem_path).spec
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      spec.installed_by_version = Gem::VERSION if spec.respond_to?(:installed_by_version=)
      FileUtils.mkdir_p(File.dirname(destination))
      File.binwrite(destination, spec.to_ruby_for_cache)
      order_log("write_installed_spec plugins=#{Dir.exist?(File.join(File.dirname(File.dirname(destination)), 'plugins')) && !Dir.glob(File.join(File.dirname(File.dirname(destination)), 'plugins', '*')).empty?} cache=#{File.exist?(File.join(File.dirname(File.dirname(destination)), 'cache', spec.full_name + '.gem'))}")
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
      gem_path = payload["gem_path"].to_s
      spec = Gem::Package.new(gem_path).spec
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      FileUtils.mkdir_p(destination)
      written = []
      spec.executables.each do |exe|
        script = File.join(destination, exe)
        File.binwrite(script, "#!/usr/bin/env ruby\n# The application '#{spec.name}' is installed as part of a gem, and\n# this file is here to facilitate running it.\nGem.activate_and_load_bin_path('#{spec.name}', '#{exe}', version)\n")
        File.open("#{script}.bat", "w") { |f| f.write("@ECHO OFF\r\n@ruby.exe \"%~dpn0\" %*\r\n") }
        written << exe
      end
      { "written" => written }
    when "generate_plugins"
      install_root = payload["install_root"].to_s
      gem_path = payload["gem_path"].to_s
      gem_dir = payload["gem_dir"].to_s
      spec = Gem::Package.new(gem_path).spec
      spec.full_gem_path = gem_dir unless gem_dir.empty?
      plugins_dir = File.join(install_root, "plugins")
      FileUtils.mkdir_p(plugins_dir)
      plugin_target = File.join(gem_dir, "lib", "rubygems_plugin.rb")
      if File.exist?(plugin_target)
        plugin_name = File.join(plugins_dir, "#{spec.name}_plugin.rb")
        File.write(plugin_name, "require_relative '../gems/#{spec.full_name}/lib/rubygems_plugin.rb'\n")
        order_log("generate_plugins spec=#{File.exist?(File.join(install_root, 'specifications', spec.full_name + '.gemspec'))} cache=#{File.exist?(File.join(install_root, 'cache', spec.full_name + '.gem'))}")
        { "plugins" => [plugin_target] }
      else
        order_log("generate_plugins spec=#{File.exist?(File.join(install_root, 'specifications', spec.full_name + '.gemspec'))} cache=#{File.exist?(File.join(install_root, 'cache', spec.full_name + '.gem'))}")
        { "plugins" => [] }
      end
    when "read_gem_spec"
      spec = Gem::Package.new(payload["path"].to_s).spec
      {
        "name" => spec.name,
        "version" => spec.version.to_s,
        "platform" => spec.platform.to_s,
        "full_name" => spec.full_name,
        "executables" => spec.executables,
        "bindir" => spec.bindir,
        "required_ruby_version" => spec.required_ruby_version.to_s,
        "required_rubygems_version" => spec.required_rubygems_version.to_s,
        "extensions" => spec.extensions,
        "dependencies" => [],
      }
    else
      { "ok" => true }
    end
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => true, "result" => result })
  rescue => e
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => false, "error" => { "class" => e.class.name, "message" => e.message, "backtrace" => e.backtrace.first(4) } })
  end
end
RUBY
  path
end

private def m9c_with_client(log_path : String, server_path : String,
                            fail_op : String? = nil, order_log : String? = nil,
                            partial_plugins : Bool = false,
                            & : Celerite::Bridge::Client ->)
  prev = {
    "CELERITE_TEST_BRIDGE_LOG"      => ENV["CELERITE_TEST_BRIDGE_LOG"]?,
    "CELERITE_TEST_FAIL_OP"         => ENV["CELERITE_TEST_FAIL_OP"]?,
    "CELERITE_TEST_ORDER_LOG"       => ENV["CELERITE_TEST_ORDER_LOG"]?,
    "CELERITE_TEST_PARTIAL_PLUGINS" => ENV["CELERITE_TEST_PARTIAL_PLUGINS"]?,
  }
  ENV["CELERITE_TEST_BRIDGE_LOG"] = log_path
  fail_op ? (ENV["CELERITE_TEST_FAIL_OP"] = fail_op) : ENV.delete("CELERITE_TEST_FAIL_OP")
  order_log ? (ENV["CELERITE_TEST_ORDER_LOG"] = order_log) : ENV.delete("CELERITE_TEST_ORDER_LOG")
  partial_plugins ? (ENV["CELERITE_TEST_PARTIAL_PLUGINS"] = "1") : ENV.delete("CELERITE_TEST_PARTIAL_PLUGINS")
  client = Celerite::Bridge::Client.new(server_path: server_path)
  begin
    yield client
  ensure
    client.close
    prev.each do |k, v|
      v ? (ENV[k] = v) : ENV.delete(k)
    end
  end
end

private def m9c_residue(install_root : String, full_name : String, name : String) : Hash(String, Bool)
  residue = {
    "gems"  => Dir.exists?(File.join(install_root, "gems", full_name)),
    "spec"  => File.exists?(File.join(install_root, "specifications", "#{full_name}.gemspec")),
    "cache" => File.exists?(File.join(install_root, "cache", "#{full_name}.gem")),
    "bin"   => File.exists?(File.join(install_root, "bin", "tool")) ||
             File.exists?(File.join(install_root, "bin", "tool.bat")),
    "plugins" => File.exists?(File.join(install_root, "plugins", "#{name}_plugin.rb")) ||
                 File.exists?(File.join(install_root, "plugins", "#{name}_plugin")),
  }
  if dump_path = ENV["M9C_DUMP_RESIDUE"]?
    File.open(dump_path, "a") { |io| io.puts "RESIDUE #{name}: #{residue}" }
  end
  residue
end

describe "task-403 install failure cleanup and publish order" do
  it "removes cache/bin/plugins/spec/gems residue when plugin generation fails" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-cleanup", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9c_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      err = nil
      installer_ref = nil
      m9c_with_client(log_path, server, fail_op: "generate_plugins") do |client|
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
      m9c_residue(install_root, "toolgem-1.0.0", "toolgem").should eq({
        "gems"    => false,
        "spec"    => false,
        "cache"   => false,
        "bin"     => false,
        "plugins" => false,
      })
      # `installed?` keeps its spec+gems semantics (installer.cr:98) and is false.
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "removes a partially written plugin file when plugin generation fails" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-cleanup", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9c_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      err = nil
      m9c_with_client(log_path, server, partial_plugins: true) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        begin
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      err.should_not be_nil
      err.not_nil!.message.to_s.should contain("plugin generation failed")
      # `generate_plugins` is not the last writer: a plugin file can already be
      # on disk when it errors, so cleanup must remove it even though the op
      # never reported success.
      m9c_residue(install_root, "toolgem-1.0.0", "toolgem").should eq({
        "gems"    => false,
        "spec"    => false,
        "cache"   => false,
        "bin"     => false,
        "plugins" => false,
      })
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "removes cache/bin/plugins/spec/gems residue when bin stub generation fails before publish" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-cleanup", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9c_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      err = nil
      installer_ref = nil
      m9c_with_client(log_path, server, fail_op: "generate_bin_stubs") do |client|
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
      m9c_residue(install_root, "toolgem-1.0.0", "toolgem").should eq({
        "gems"    => false,
        "spec"    => false,
        "cache"   => false,
        "bin"     => false,
        "plugins" => false,
      })
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps gem dir on extension failure but removes cache/bin/plugins/spec residue" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-cleanup", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9c_write_bridge(dir)
      gem_file = File.join(dir, "extgem-1.0.0.gem")
      # Build a gem whose metadata declares extensions so installer takes the
      # extension path; our fake bridge will fail build_extension via env.
      metadata = <<-YAML
--- !ruby/object:Gem::Specification
name: extgem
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
executables:
- tool
extensions:
- ext/extconf.rb
extra_rdoc_files: []
files:
- ext/extconf.rb
- lib/extgem.rb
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
        "lib/extgem.rb"          => "module Extgem\nend\n",
        "lib/rubygems_plugin.rb" => "# plugin\n",
        "ext/extconf.rb"         => "exit 1\n",
      }
      data_tar_io = IO::Memory.new
      entries.each do |entry_name, content|
        payload = content.to_slice
        data_tar_io.write(m9c_tar_header(entry_name, payload.bytesize.to_i64))
        data_tar_io.write(payload)
        padding = (512 - (payload.bytesize % 512)) % 512
        data_tar_io.write(Bytes.new(padding)) if padding > 0
      end
      data_tar_io.write(Bytes.new(1024))
      File.open(gem_file, "wb") do |io|
        [{"metadata.gz", m9c_gzip(metadata)}, {"data.tar.gz", m9c_gzip(data_tar_io.to_slice)}].each do |entry_name, content|
          io.write(m9c_tar_header(entry_name, content.bytesize.to_i64))
          io.write(content)
          padding = (512 - (content.bytesize % 512)) % 512
          io.write(Bytes.new(padding)) if padding > 0
        end
        io.write(Bytes.new(1024))
      end

      install_root = File.join(dir, "install")
      err = nil
      installer_ref = nil
      m9c_with_client(log_path, server, fail_op: "build_extension") do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        begin
          installer.install("extgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      err.should_not be_nil
      err.not_nil!.should be_a(Celerite::InstallError)
      # Extension failure keeps gem dir for inspection (reference semantics), but
      # must not leave spec/cache/bin/plugins residue.
      m9c_residue(install_root, "extgem-1.0.0", "extgem").should eq({
        "gems"    => true,
        "spec"    => false,
        "cache"   => false,
        "bin"     => false,
        "plugins" => false,
      })
      installer_ref.not_nil!.installed?("extgem", "1.0.0", "ruby").should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "only removes bin stubs and plugins owned by this gem" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-cleanup", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9c_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")
      # Foreign artifacts that share a name with this gem's payload: another gem
      # can legitimately own `bin/tool`, and a plugin file for another gem is
      # never ours. A failed install must leave both untouched.
      Dir.mkdir_p(File.join(install_root, "bin"))
      Dir.mkdir_p(File.join(install_root, "plugins"))
      foreign_stub = "#!/usr/bin/env ruby\nputs 'other gem'\n"
      File.write(File.join(install_root, "bin", "tool"), foreign_stub)
      File.write(File.join(install_root, "bin", "tool.bat"), "@ECHO OFF\r\n")
      other_plugin = File.join(install_root, "plugins", "other_plugin.rb")
      File.write(other_plugin, "# other gem plugin\n")

      err = nil
      m9c_with_client(log_path, server, fail_op: "generate_plugins") do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        begin
          installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file)
        rescue ex
          err = ex
        end
      end

      err.should_not be_nil
      # Content guard: the same-named stub does not carry this gem's marker, so
      # it survives, together with its `.bat` pair.
      File.read(File.join(install_root, "bin", "tool")).should eq(foreign_stub)
      File.exists?(File.join(install_root, "bin", "tool.bat")).should be_true
      File.exists?(other_plugin).should be_true
      File.exists?(File.join(install_root, "plugins", "toolgem_plugin.rb")).should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "publishes plugins/spec before cache on success" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-cleanup", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      order_log = File.join(dir, "order.log")
      server = m9c_write_bridge(dir)
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      installer_ref = nil
      m9c_with_client(log_path, server, order_log: order_log) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer_ref = installer
        installer.install("toolgem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
      end

      # Success artifacts all present.
      File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem")).should be_true
      File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")).should be_true
      File.exists?(File.join(install_root, "plugins", "toolgem_plugin.rb")).should be_true
      File.exists?(File.join(install_root, "bin", "tool")).should be_true
      installer_ref.not_nil!.installed?("toolgem", "1.0.0", "ruby").should be_true

      # Publish-order evidence: when the plugin stub is generated (and visible in
      # the install root) neither the specification nor the cached package is
      # published yet; the spec bytes are still in the temp work dir. Cache is
      # the final rename in install_file, so a visible cache implies a visible
      # spec and plugin set.
      lines = File.exists?(order_log) ? File.read_lines(order_log) : [] of String
      plugin_line = lines.find(&.starts_with?("generate_plugins "))
      plugin_line.should_not be_nil
      plugin_line.not_nil!.should contain("spec=false")
      plugin_line.not_nil!.should contain("cache=false")
      # Optional evidence dump (same hook as `m9c_residue`), so a run can be
      # quoted in docs without re-reading the temp directory.
      if dump_path = ENV["M9C_DUMP_RESIDUE"]?
        File.open(dump_path, "a") { |io| io.puts "ORDER #{plugin_line}" }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-415: a failed reinstall of an already published `full_name` must not
# destroy the old `specifications/<full_name>.gemspec` and
# `cache/<full_name>.gem`. `clean_partial` deletes both unconditionally, while
# the old `gems/<full_name>/` and bin stubs stay behind, so before the fix the
# version degraded to a "gems/ + bin/ but no spec/cache" hybrid that `list`,
# `check` and `gem list` no longer see. The new cases reuse the task-403 fake
# bridge/gem fixture from this file and inject the two failure sources named by
# the task: an in-envelope `write_installed_spec` error and an
# `extract_payload` size-limit `InstallError`.

private M9C_OLD_GEM_LIB = "OLD-GEM: module Toolgem\nend\n"

private def m9c_old_spec(full_name : String) : String
  "# task-415 preinstall: old installed specification #{full_name}\n"
end

private def m9c_old_cache(full_name : String) : String
  # Binary-ish bytes so a text-mode rewrite would be visible in the digest.
  "task-415 preinstall: old cached package #{full_name}\n\x00\x01\x02\xFF"
end

private def m9c_old_stub(name : String) : String
  "#!/usr/bin/env ruby\n# task-415 preinstall stub\n" \
  "Gem.activate_and_load_bin_path('#{name}', 'tool', version)\n"
end

private def m9c_sha256(path : String) : String
  Digest::SHA256.hexdigest(File.read(path))
end

# Layout of an already-installed `name-version`: gem dir, installed
# specification, cached package and one bin stub. Returns the pre-attempt
# SHA-256 of every file a failed reinstall must leave byte-for-byte intact.
private def m9c_preinstall_published(install_root : String, name : String,
                                     version : String) : Hash(String, String)
  full_name = "#{name}-#{version}"
  paths = {
    "gems/#{full_name}/lib/#{name}.rb"    => M9C_OLD_GEM_LIB,
    "specifications/#{full_name}.gemspec" => m9c_old_spec(full_name),
    "cache/#{full_name}.gem"              => m9c_old_cache(full_name),
    "bin/tool"                            => m9c_old_stub(name),
  }
  before = {} of String => String
  paths.each do |relative, content|
    path = File.join(install_root, relative)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    before[relative] = m9c_sha256(path)
  end
  before
end

private def m9c_assert_preserved(install_root : String, before : Hash(String, String)) : Nil
  before.each do |relative, sha|
    path = File.join(install_root, relative)
    File.exists?(path).should be_true
    m9c_sha256(path).should eq(sha)
  end
end

private def m9c_dump_415(line : String) : Nil
  if path = ENV["M9C_DUMP_RESIDUE"]?
    File.open(path, "a") { |io| io.puts "M415 #{line}" }
  end
end

# Runs a doomed reinstall of `toolgem-1.0.0` against `install_root` and returns
# the raised exception plus the installer for `installed?` checks.
private def m9c_failed_reinstall(dir : String, install_root : String, gem_file : String,
                                 fail_op : String? = nil, entry_limit : String? = nil) : {Exception, Celerite::Installer}
  server = m9c_write_bridge(dir)
  previous_limit = ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"]?
  entry_limit ? (ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = entry_limit) : ENV.delete("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")
  err = nil
  installer_ref = nil
  begin
    m9c_with_client(File.join(dir, "bridge.log"), server, fail_op: fail_op) do |client|
      installer = Celerite::Installer.new(install_root, "4.0.0", client,
        Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")), IO::Memory.new)
      installer_ref = installer
      begin
        # `force: true` is what a reinstall of an already-installed version does;
        # without it `install` returns early on `installed?`.
        installer.install("toolgem", "1.0.0", "ruby", nil, force: true, gem_file: gem_file)
      rescue ex
        err = ex
      end
    end
  ensure
    previous_limit ? (ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = previous_limit) : ENV.delete("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")
  end
  raise "expected the reinstall to fail" if err.nil?
  {err.not_nil!, installer_ref.not_nil!}
end

describe "task-415 failed reinstall preserves the published spec and cache" do
  it "restores spec/cache byte-for-byte when write_installed_spec fails" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task415", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")
      before = m9c_preinstall_published(install_root, "toolgem", "1.0.0")

      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, fail_op: "write_installed_spec")

      # The injected failure must be the generic (non-`InstallError`) branch:
      # that is the path that used to delete the old gem dir as well.
      err.should_not be_a(Celerite::InstallError)
      File.read(File.join(dir, "bridge.log")).should contain("write_installed_spec")

      m9c_assert_preserved(install_root, before)
      File.read(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))
        .should eq(m9c_old_spec("toolgem-1.0.0"))
      File.read(File.join(install_root, "cache", "toolgem-1.0.0.gem"))
        .should eq(m9c_old_cache("toolgem-1.0.0"))
      File.read(File.join(install_root, "gems", "toolgem-1.0.0", "lib", "toolgem.rb"))
        .should eq(M9C_OLD_GEM_LIB)
      File.read(File.join(install_root, "bin", "tool")).should eq(m9c_old_stub("toolgem"))

      # The restored spec/cache still describe the surviving gem directory.
      installer.installed?("toolgem", "1.0.0", "ruby").should be_true

      m9c_dump_415("bridge spec before=#{before["specifications/toolgem-1.0.0.gemspec"]} after=#{m9c_sha256(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))}")
      m9c_dump_415("bridge cache before=#{before["cache/toolgem-1.0.0.gem"]} after=#{m9c_sha256(File.join(install_root, "cache", "toolgem-1.0.0.gem"))}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "restores spec/cache byte-for-byte when extract_payload exceeds the entry limit" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task415", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")
      before = m9c_preinstall_published(install_root, "toolgem", "1.0.0")

      # `lib/toolgem.rb` is 19 bytes, so an 8-byte per-entry limit rejects it
      # during extraction with the `InstallError` branch (gem dir kept).
      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, entry_limit: "8")
      err.should be_a(Celerite::InstallError)
      err.message.to_s.should contain("lib/toolgem.rb")
      err.message.to_s.should contain("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")

      m9c_assert_preserved(install_root, before)
      File.read(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))
        .should eq(m9c_old_spec("toolgem-1.0.0"))
      File.read(File.join(install_root, "cache", "toolgem-1.0.0.gem"))
        .should eq(m9c_old_cache("toolgem-1.0.0"))
      File.read(File.join(install_root, "gems", "toolgem-1.0.0", "lib", "toolgem.rb"))
        .should eq(M9C_OLD_GEM_LIB)
      File.read(File.join(install_root, "bin", "tool")).should eq(m9c_old_stub("toolgem"))
      installer.installed?("toolgem", "1.0.0", "ruby").should be_true

      m9c_dump_415("limit spec before=#{before["specifications/toolgem-1.0.0.gemspec"]} after=#{m9c_sha256(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))}")
      m9c_dump_415("limit cache before=#{before["cache/toolgem-1.0.0.gem"]} after=#{m9c_sha256(File.join(install_root, "cache", "toolgem-1.0.0.gem"))}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "does not invent a spec/cache when write_installed_spec fails with no old version" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task415", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, fail_op: "write_installed_spec")
      err.should_not be_a(Celerite::InstallError)

      File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")).should be_false
      File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem")).should be_false
      File.exists?(File.join(install_root, "gems", "toolgem-1.0.0")).should be_false
      File.exists?(File.join(install_root, "bin", "tool")).should be_false
      installer.installed?("toolgem", "1.0.0", "ruby").should be_false
      m9c_dump_415("bridge-negative spec=#{File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))} cache=#{File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem"))}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "does not invent a spec/cache when extract_payload rejects a fresh install" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task415", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, entry_limit: "8")
      err.should be_a(Celerite::InstallError)

      File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")).should be_false
      File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem")).should be_false
      File.exists?(File.join(install_root, "gems", "toolgem-1.0.0")).should be_false
      File.exists?(File.join(install_root, "bin", "tool")).should be_false
      installer.installed?("toolgem", "1.0.0", "ruby").should be_false
      m9c_dump_415("limit-negative spec=#{File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))} cache=#{File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem"))}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-418: two failure shapes left behind by task-415 at `e9d19e1`.
#
# A) A publish-stage generic failure (e.g. `generate_plugins`) removes the gem
# dir in `clean_partial`, but task-415 restored the old spec/cache afterwards,
# producing "specifications/ but no gems/" ghost entries: `installed?` is false
# while tools that scan `specifications/` still list the version. The restore is
# now gated on the gem dir (a missing gem dir restores neither spec nor cache).
#
# B) `clean_partial` deletes `extensions/<platform>/<abi>/<full_name>` for any
# failed `full_name`, and task-415 snapshotted only spec/cache, so a failed
# reinstall of a native gem lost the completed build tree (`gem.build_complete`
# included). The extension tree is now snapshotted with `FileUtils.cp_r` and
# restored under the same gem-dir gate.

private def m9c_extension_path(install_root : String, full_name : String) : String
  Celerite::Installer.extension_dir_for(install_root, "4.0.0", full_name)
end

private def m9c_preinstall_extension(install_root : String, full_name : String) : Hash(String, String)
  files = {
    "gem.build_complete" => "",
    "lib/toolgem_ext.so" => "task-418 old native extension payload\n",
  }
  before = {} of String => String
  files.each do |relative, content|
    path = File.join(m9c_extension_path(install_root, full_name), relative)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    before[relative] = m9c_sha256(path)
  end
  before
end

private def m9c_assert_extension_preserved(install_root : String, full_name : String,
                                           before : Hash(String, String)) : Nil
  extension_dir = m9c_extension_path(install_root, full_name)
  Dir.exists?(extension_dir).should be_true
  File.exists?(File.join(extension_dir, "gem.build_complete")).should be_true
  before.each do |relative, sha|
    path = File.join(extension_dir, relative)
    File.exists?(path).should be_true
    m9c_sha256(path).should eq(sha)
  end
end

private def m9c_dump_418(line : String) : Nil
  if path = ENV["M9C_DUMP_RESIDUE"]?
    File.open(path, "a") { |io| io.puts "M418 #{line}" }
  end
end

describe "task-418 no ghost install and extension tree restore" do
  it "restores the extension tree, spec and cache when a reinstall fails" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task418", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")
      before = m9c_preinstall_published(install_root, "toolgem", "1.0.0")
      extension_before = m9c_preinstall_extension(install_root, "toolgem-1.0.0")

      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, fail_op: "write_installed_spec")
      err.should_not be_a(Celerite::InstallError)
      File.read(File.join(dir, "bridge.log")).should contain("write_installed_spec")

      m9c_assert_preserved(install_root, before)
      m9c_assert_extension_preserved(install_root, "toolgem-1.0.0", extension_before)
      installer.installed?("toolgem", "1.0.0", "ruby").should be_true

      # The snapshot copy lives in the attempt's work directory, which is
      # removed on every exit path.
      Dir.glob(File.join(install_root, ".celerite-install-*")).should be_empty
      m9c_dump_418("extension restored=#{Dir.exists?(m9c_extension_path(install_root, "toolgem-1.0.0"))} " \
                   "build_complete=#{File.exists?(File.join(m9c_extension_path(install_root, "toolgem-1.0.0"), "gem.build_complete"))} " \
                   "sha=#{m9c_sha256(File.join(m9c_extension_path(install_root, "toolgem-1.0.0"), "lib", "toolgem_ext.so"))}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "leaves no specification-only ghost when a publish-stage generic failure removes the gem dir" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task418", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")
      m9c_preinstall_published(install_root, "toolgem", "1.0.0")

      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, fail_op: "generate_plugins")
      err.should_not be_a(Celerite::InstallError)
      File.read(File.join(dir, "bridge.log")).should contain("generate_plugins")

      gem_exists = Dir.exists?(File.join(install_root, "gems", "toolgem-1.0.0"))
      spec_path = File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")
      cache_path = File.join(install_root, "cache", "toolgem-1.0.0.gem")
      gem_exists.should be_false
      File.exists?(spec_path).should be_false
      File.exists?(cache_path).should be_false
      # The invariant the ghost violated: a specification or cache entry never
      # outlives the gem directory it describes.
      (File.exists?(spec_path) && !gem_exists).should be_false
      (File.exists?(cache_path) && !gem_exists).should be_false
      installer.installed?("toolgem", "1.0.0", "ruby").should be_false
      m9c_dump_418("ghost gems=#{gem_exists} spec=#{File.exists?(spec_path)} cache=#{File.exists?(cache_path)}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "does not invent spec/cache/extension artifacts when a fresh install fails" do
    pending! "ruby not available" unless m9c_ruby_available?
    dir = File.tempname("m9c-task418", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = File.join(dir, "toolgem-1.0.0.gem")
      m9c_write_gem(gem_file, "toolgem")
      install_root = File.join(dir, "install")

      err, installer = m9c_failed_reinstall(dir, install_root, gem_file, fail_op: "generate_plugins")
      err.should_not be_a(Celerite::InstallError)

      File.exists?(File.join(install_root, "gems", "toolgem-1.0.0")).should be_false
      File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec")).should be_false
      File.exists?(File.join(install_root, "cache", "toolgem-1.0.0.gem")).should be_false
      Dir.exists?(m9c_extension_path(install_root, "toolgem-1.0.0")).should be_false
      installer.installed?("toolgem", "1.0.0", "ruby").should be_false
      m9c_dump_418("fresh gems=#{Dir.exists?(File.join(install_root, "gems", "toolgem-1.0.0"))} " \
                   "spec=#{File.exists?(File.join(install_root, "specifications", "toolgem-1.0.0.gemspec"))} " \
                   "extensions=#{Dir.exists?(m9c_extension_path(install_root, "toolgem-1.0.0"))}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
