require "./spec_helper"
require "../src/celerite/bridge/client"
require "../src/celerite/installer"
require "../src/celerite/downloader"
require "file_utils"
require "json"

private def m9_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def m9_write_recording_bridge(dir : String) : String
  path = File.join(dir, "recording_bridge.rb")
  File.write(path, <<-RUBY)
require "json"
require "rubygems/package"
require "fileutils"

$stdout.sync = true

def log_request(request)
  File.open(ENV.fetch("CELERITE_TEST_BRIDGE_LOG"), "a") { |f| f.puts(JSON.generate(request)) }
end

while line = $stdin.gets
  request = JSON.parse(line)
  log_request(request)
  id = request["id"]
  op = request["op"].to_s
  payload = request["payload"] || {}

  begin
    result = case op
    when "ping"
      { "ruby" => RUBY_VERSION, "features" => [] }
    when "write_installed_spec"
      gem_path = payload["gem_path"]
      destination = payload["destination"]
      gem_dir = payload["gem_dir"]
      # Always read from the package for a correct spec; the test inspects
      # the logged payload to verify metadata_yaml was/wasn't sent.
      spec = Gem::Package.new(gem_path).spec
      spec.full_gem_path = gem_dir if gem_dir && !gem_dir.empty?
      spec.installed_by_version = Gem::VERSION if spec.respond_to?(:installed_by_version=)
      FileUtils.mkdir_p(File.dirname(destination))
      if payload["unpack"] == "true" && gem_dir && !gem_dir.empty?
        FileUtils.rm_rf(gem_dir)
        FileUtils.mkdir_p(gem_dir)
        Gem::Package.new(gem_path).extract_files(gem_dir)
      end
      File.binwrite(destination, spec.to_ruby_for_cache)
      {
        "name" => spec.name,
        "full_name" => spec.full_name,
        "executables" => spec.executables,
        "bindir" => spec.bindir,
        "extensions" => spec.extensions,
      }
    when "generate_bin_stubs"
      { "written" => [] }
    when "generate_plugins"
      { "written" => [] }
    when "read_gem_spec"
      # Should not be called in the static path; record and return minimal.
      spec = Gem::Package.new(payload["path"]).spec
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
    $stdout.puts JSON.generate({ "proto" => request["proto"], "id" => id, "ok" => false, "error" => { "class" => e.class.name, "message" => e.message } })
  end
end
RUBY
  path
end

private def m9_logged_requests(log_path : String) : Array(JSON::Any)
  return [] of JSON::Any unless File.exists?(log_path)
  File.read_lines(log_path).reject(&.empty?).map { |line| JSON.parse(line) }
end

# The real gemspec YAML of a checked-in fixture, used as the base for the two
# fallback fixtures below. Starting from real RubyGems output keeps the
# synthetic .gem acceptable to `Gem::Package#spec` and to RubyGems' own YAML
# loader; only the fields the static parser refuses are added.
private def m9_fixture_yaml : String
  path = File.join(__DIR__, "..", "fixtures", "gem-index", "gems", "json_pure-2.6.0.gem")
  Celerite::GemPackage.read_metadata(path).metadata_yaml ||
    fail("expected metadata_yaml for #{path}")
end

private def m9_build_original_platform_gem(dir : String) : String
  # Legacy gems carry `original_platform`, a root key outside the static
  # parser's whitelist -> Status::Fallback. The package itself stays valid
  # RubyGems format so the bridge can read it on the fallback path.
  metadata = m9_fixture_yaml
    .sub("name: json_pure", "name: origplat")
    .sub("version: 2.6.0", "version: 1.0.0")
    .sub("platform: ruby\n", "platform: ruby\noriginal_platform: ruby\n")
  metadata.should contain("original_platform: ruby")
  gem_path = File.join(dir, "origplat-1.0.0.gem")
  m9_write_gem(gem_path, "origplat", metadata)
  gem_path
end

private def m9_build_anchor_gem(dir : String) : String
  # A YAML anchor in the gemspec is refused by the static parser (anchors are
  # not allowed anywhere in the document) -> Status::Fallback.
  metadata = m9_fixture_yaml
    .sub("name: json_pure", "name: &anchor anchorgem")
    .sub("version: 2.6.0", "version: 1.0.0")
  metadata.should contain("&anchor")
  gem_path = File.join(dir, "anchorgem-1.0.0.gem")
  m9_write_gem(gem_path, "anchorgem", metadata)
  gem_path
end

private def m9_tar_header(name : String, size : Int64) : Bytes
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

private def m9_gzip(data : String | Bytes) : Bytes
  bytes = data.is_a?(String) ? data.to_slice : data
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
  io.to_slice
end

private def m9_write_gem(path : String, name : String, metadata_yaml : String) : Nil
  data_tar_io = IO::Memory.new
  lib_content = "module #{name.capitalize}\nend\n"
  lib_name = "lib/#{name}.rb"
  [lib_name].each do |entry_name|
    payload = lib_content.to_slice
    data_tar_io.write(m9_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))
  data_gz = m9_gzip(data_tar_io.to_slice)

  metadata_gz = m9_gzip(metadata_yaml)

  File.open(path, "wb") do |io|
    [{"metadata.gz", metadata_gz}, {"data.tar.gz", data_gz}].each do |entry_name, content|
      io.write(m9_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

private def m9_with_recording_client(log_path : String, server_path : String, & : Celerite::Bridge::Client ->)
  previous = ENV["CELERITE_TEST_BRIDGE_LOG"]?
  ENV["CELERITE_TEST_BRIDGE_LOG"] = log_path
  client = Celerite::Bridge::Client.new(server_path: server_path)
  begin
    yield client
  ensure
    client.close
    if previous
      ENV["CELERITE_TEST_BRIDGE_LOG"] = previous
    else
      ENV.delete("CELERITE_TEST_BRIDGE_LOG")
    end
  end
end

describe "task-398 metadata_yaml handoff" do
  it "Static plan sends metadata_yaml to write_installed_spec and skips read_gem_spec" do
    pending! "ruby not available" unless m9_ruby_available?
    dir = File.tempname("m9-meta-yaml", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9_write_recording_bridge(dir)
      gem_file = File.join(__DIR__, "..", "fixtures", "gem-index", "gems", "json_pure-2.6.0.gem")
      File.exists?(gem_file).should be_true

      install_root = File.join(dir, "install")
      m9_with_recording_client(log_path, server) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer.install("json_pure", "2.6.0", "ruby", nil, gem_file: gem_file).should be_true
      end

      requests = m9_logged_requests(log_path)
      ops = requests.map { |request| request["op"].as_s }
      ops.should_not contain("read_gem_spec")

      write_requests = requests.select { |request| request["op"].as_s == "write_installed_spec" }
      write_requests.size.should eq(1)
      payload = write_requests.first["payload"]
      payload["metadata_yaml"]?.try(&.as_s?).should_not be_nil
      payload["metadata_yaml"].as_s.should contain("!ruby/object:Gem::Specification")
      payload["gem_path"].as_s.should eq(gem_file)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "Static (original_platform) records the legacy platform and still sends metadata_yaml" do
    pending! "ruby not available" unless m9_ruby_available?
    dir = File.tempname("m9-meta-yaml-fb", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9_write_recording_bridge(dir)
      gem_file = m9_build_original_platform_gem(dir)

      # `original_platform` is a standard RubyGems root key: the static parser
      # now accepts it and exposes it on the plan instead of falling back.
      parsed = Celerite::StaticGemspec.from_gem(gem_file)
      parsed.status.static?.should be_true
      parsed.plan.not_nil!.original_platform.should eq("ruby")
      parsed.plan.not_nil!.checksum.should be_nil

      install_root = File.join(dir, "install")
      m9_with_recording_client(log_path, server) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer.install("origplat", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
        installer.last_install_plan.not_nil!.original_platform.should eq("ruby")
      end

      requests = m9_logged_requests(log_path)
      write_requests = requests.select { |request| request["op"].as_s == "write_installed_spec" }
      write_requests.size.should eq(1)
      payload = write_requests.first["payload"]
      payload["metadata_yaml"]?.try(&.as_s?).should_not be_nil
      payload["metadata_yaml"].as_s.should contain("original_platform: ruby")

      spec_path = File.join(install_root, "specifications", "origplat-1.0.0.gemspec")
      File.exists?(spec_path).should be_true
      File.read(spec_path).should contain("origplat")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "install path records the downloader-verified checksum in the plan" do
    pending! "ruby not available" unless m9_ruby_available?
    dir = File.tempname("m9-install-checksum", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9_write_recording_bridge(dir)

      index_root = File.join(dir, "index")
      Dir.mkdir_p(File.join(index_root, "gems"))
      metadata = m9_fixture_yaml
        .sub("name: json_pure", "name: download_checksum")
        .sub("version: 2.6.0", "version: 1.0.0")
      source = File.join(index_root, "gems", "download_checksum-1.0.0.gem")
      m9_write_gem(source, "download_checksum", metadata)
      expected = Digest::SHA256.hexdigest(File.read(source))

      # No gem_file: install must call fetch_with_checksum, verify the file:
      # artifact, and hand the returned hex to the plan.
      downloader = Celerite::Downloader.new(file_source_url(index_root), File.join(dir, "downloads"), 0)
      install_root = File.join(dir, "install")
      m9_with_recording_client(log_path, server) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client, downloader, IO::Memory.new)
        installer.install("download_checksum", "1.0.0", "ruby", expected).should be_true
        plan = installer.last_install_plan || fail("expected an install plan")
        plan.name.should eq("download_checksum")
        plan.checksum.should eq(expected)
        plan.original_platform.should be_nil

        # A second call is a no-op (already installed) and must not expose the
        # stale plan from the first call.
        installer.install("download_checksum", "1.0.0", "ruby", expected).should be_false
        installer.last_install_plan.should be_nil
      end

      requests = m9_logged_requests(log_path)
      requests.select { |request| request["op"].as_s == "read_gem_spec" }.should be_empty
      File.exists?(File.join(install_root, "specifications", "download_checksum-1.0.0.gemspec")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "Fallback (anchor) omits metadata_yaml and keeps old bridge behavior" do
    pending! "ruby not available" unless m9_ruby_available?
    dir = File.tempname("m9-meta-yaml-anchor", "spec")
    Dir.mkdir_p(dir)
    begin
      log_path = File.join(dir, "bridge.log")
      server = m9_write_recording_bridge(dir)
      gem_file = m9_build_anchor_gem(dir)

      parsed = Celerite::StaticGemspec.from_gem(gem_file)
      parsed.status.fallback?.should be_true

      install_root = File.join(dir, "install")
      m9_with_recording_client(log_path, server) do |client|
        installer = Celerite::Installer.new(install_root, "4.0.0", client,
          Celerite::Downloader.new("https://example.test", File.join(dir, "cache")), IO::Memory.new)
        installer.install("anchorgem", "1.0.0", "ruby", nil, gem_file: gem_file).should be_true
      end

      requests = m9_logged_requests(log_path)
      write_requests = requests.select { |request| request["op"].as_s == "write_installed_spec" }
      write_requests.size.should eq(1)
      write_requests.first["payload"]["metadata_yaml"]?.should be_nil
      File.exists?(File.join(install_root, "specifications", "anchorgem-1.0.0.gemspec")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "real bridge accepts metadata_yaml and falls back on hostile YAML" do
    pending! "ruby not available" unless m9_ruby_available?
    dir = File.tempname("m9-meta-yaml-real", "spec")
    Dir.mkdir_p(dir)
    begin
      server = File.expand_path("../assets/bridge/server.rb", __DIR__)
      gem_file = File.join(__DIR__, "..", "fixtures", "gem-index", "gems", "json_pure-2.6.0.gem")
      File.exists?(gem_file).should be_true

      client = Celerite::Bridge::Client.new(server_path: server)
      begin
        # Valid metadata_yaml path: should produce a spec identical in key
        # fields to the package path.
        yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml.not_nil!
        dest_a = File.join(dir, "from_yaml.gemspec")
        result_a = client.write_installed_spec(gem_file, dest_a, dir, metadata_yaml: yaml)
        result_a["name"].as_s.should eq("json_pure")
        result_a["full_name"].as_s.should eq("json_pure-2.6.0")
        File.exists?(dest_a).should be_true

        # No metadata_yaml: old path (reference bytes).
        dest_ref = File.join(dir, "old.gemspec")
        result_ref = client.write_installed_spec(gem_file, dest_ref, dir)
        result_ref["full_name"].as_s.should eq("json_pure-2.6.0")

        # Hostile payloads the bridge must rescue and fall back from without
        # changing the resulting bytes: malformed YAML and a certificate-class
        # YAML (Psych raises DisallowedClass, a StandardError). Non-UTF-8 and
        # Marshal payloads cannot cross the JSON/UTF-8 protocol boundary; the
        # one-shot Ruby evidence script exercises them against
        # `Gem::Specification.from_yaml` directly.
        {
          "malformed"   => "not: [valid: yaml",
          "certificate" => "--- !ruby/object:OpenSSL::X509::Certificate\nversion: 2\n",
        }.each do |label, hostile|
          destination = File.join(dir, "#{label}.gemspec")
          result = client.write_installed_spec(gem_file, destination, dir, metadata_yaml: hostile)
          result["full_name"].as_s.should eq("json_pure-2.6.0")
          File.exists?(destination).should be_true
          File.read(destination).should eq(File.read(dest_ref)), "fallback bytes for #{label}"
        end

        File.read(dest_a).should eq(File.read(dest_ref))
      ensure
        client.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
