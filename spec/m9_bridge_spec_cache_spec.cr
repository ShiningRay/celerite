require "./spec_helper"
require "../src/celerite/bridge/client"
require "file_utils"
require "json"
require "compress/gzip"

# task-450 (`M9 L177`): one `install` command must not read the same `.gem`
# twice. When `StaticGemspec.from_gem` returns `Fallback` the plan carries no
# `metadata_yaml`, so every bridge op used to verify the whole package on its
# own: `op_read_gem_spec` (`server.rb:1153`), `op_write_installed_spec`
# (`:1228`, plus a second `Gem::Package.new` in its `unpack` branch `:1240`),
# `op_generate_bin_stubs` (`:1275`), `op_generate_plugins` (`:1334`) and
# `op_build_extension` (`:1414`).
#
# These cases spawn the real bridge (`assets/bridge/server.rb`) with `RUBYOPT`
# pointing at `spec/fixtures/bridge/gem_read_probe.rb`, which counts
# `Gem::Package#verify` and `File.open("*.gem")` inside that process. One op per
# RPC: no mocks, and the tally is grouped by the `.gem` the op touched. The
# fixture is a synthetic Fallback `.gem`: valid RubyGems package whose metadata
# carries `rubyforge_project`, a root key outside the static parser's whitelist.
private T450_PROBE     = File.expand_path("fixtures/bridge/gem_read_probe.rb", __DIR__)
private T450_SERVER    = File.expand_path("../assets/bridge/server.rb", __DIR__)
private T450_METADATA  = File.expand_path("../fixtures/gem-index/gems/json_pure-2.6.0.gem", __DIR__)
private T450_GEM_NAME  = "t450demo"
private T450_FULL_NAME = "#{T450_GEM_NAME}-1.0.0"

private def t450_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

# `CELERITE_BRIDGE_SERVER` lets the same spec run against the pre-task bridge:
# `CELERITE_BRIDGE_SERVER=<git show 918fbe1:assets/bridge/server.rb> crystal spec
# spec/m9_bridge_spec_cache_spec.cr` is the red side of the task-450 pair.
private def t450_server_path : String
  ENV["CELERITE_BRIDGE_SERVER"]? || T450_SERVER
end

private def t450_with_probe(log_path : String, & : Celerite::Bridge::Client ->)
  old_rubyopt = ENV["RUBYOPT"]?
  old_log = ENV["CELERITE_GEM_READ_LOG"]?
  ENV["RUBYOPT"] = "-r#{T450_PROBE}"
  ENV["CELERITE_GEM_READ_LOG"] = log_path
  client = Celerite::Bridge::Client.new(server_path: t450_server_path)
  begin
    yield client
  ensure
    client.close
    old_rubyopt ? (ENV["RUBYOPT"] = old_rubyopt) : ENV.delete("RUBYOPT")
    old_log ? (ENV["CELERITE_GEM_READ_LOG"] = old_log) : ENV.delete("CELERITE_GEM_READ_LOG")
  end
end

private def t450_reads(log_path : String, gem_file : String) : Hash(String, Int32)
  counts = {"open" => 0, "verify" => 0}
  return counts unless File.exists?(log_path)
  File.read_lines(log_path).each do |line|
    next if line.empty?
    event = JSON.parse(line)
    next unless event["path"].as_s == gem_file
    kind = event["kind"].as_s
    counts[kind] = counts[kind] + 1 if counts.has_key?(kind)
  end
  counts
end

private def t450_delta(before : Hash(String, Int32), after : Hash(String, Int32)) : Hash(String, Int32)
  {"open" => after["open"] - before["open"], "verify" => after["verify"] - before["verify"]}
end

# Real gemspec YAML of a checked-in fixture is the base: RubyGems still loads
# the document (unknown root keys are ignored), while `StaticGemspec` refuses
# `rubyforge_project` and falls back to the package read.
private def t450_fixture_yaml : String
  Celerite::GemPackage.read_metadata(T450_METADATA).metadata_yaml ||
    fail("expected metadata_yaml for #{T450_METADATA}")
end

private def t450_fallback_metadata : String
  t450_fixture_yaml
    .sub("name: json_pure", "name: #{T450_GEM_NAME}")
    .sub("version: 2.6.0", "version: 1.0.0")
    .sub("platform: ruby\n", "platform: ruby\nrubyforge_project: t450-demo\n")
    .sub("executables: []\n", "executables:\n- #{T450_GEM_NAME}\n")
end

private def t450_tar_header(name : String, size : Int64) : Bytes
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

private def t450_gzip(data : String | Bytes) : Bytes
  bytes = data.is_a?(String) ? data.to_slice : data
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
  io.to_slice
end

private def t450_tar(entries : Array(Tuple(String, String))) : Bytes
  io = IO::Memory.new
  entries.each do |entry_name, content|
    payload = content.to_slice
    io.write(t450_tar_header(entry_name, payload.bytesize.to_i64))
    io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    io.write(Bytes.new(padding)) if padding > 0
  end
  io.write(Bytes.new(1024))
  io.to_slice
end

private def t450_write_gem(path : String, metadata_yaml : String) : Nil
  data = t450_tar([
    {"lib/#{T450_GEM_NAME}.rb", "module T450demo\nend\n"},
    {"bin/#{T450_GEM_NAME}", "puts :t450demo\n"},
  ])
  File.open(path, "wb") do |io|
    [{"metadata.gz", t450_gzip(metadata_yaml)}, {"data.tar.gz", t450_gzip(data)}].each do |entry_name, content|
      io.write(t450_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

private def t450_build_fallback_gem(dir : String) : String
  metadata = t450_fallback_metadata
  metadata.should contain("rubyforge_project: t450-demo")
  gem_path = File.join(dir, "#{T450_FULL_NAME}.gem")
  t450_write_gem(gem_path, metadata)
  gem_path
end

describe "task-450 bridge spec cache (M9 L177)" do
  it "verifies a fallback package once for the whole install op sequence" do
    pending! "ruby not available" unless t450_ruby_available?
    dir = File.tempname("m9-t450-cache", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t450_build_fallback_gem(dir)
      log = File.join(dir, "reads.log")
      root = File.join(dir, "install")
      gem_dir = File.join(root, "gems", T450_FULL_NAME)
      reads = {} of String => Hash(String, Int32)
      totals = {"open" => 0, "verify" => 0}

      t450_with_probe(log) do |client|
        # The five ops one `install` command issues for a Fallback gem, in the
        # order `Installer` issues them. Each `before`/`after` pair is one RPC.
        before = t450_reads(log, gem_file)
        client.read_gem_spec(gem_file)["name"].as_s.should eq(T450_GEM_NAME)
        after = t450_reads(log, gem_file)
        reads["read_gem_spec"] = t450_delta(before, after)

        before = after
        client.write_installed_spec(
          gem_file,
          File.join(root, "specifications", "#{T450_FULL_NAME}.gemspec"),
          gem_dir,
          unpack: true,
        )["executables"].as_a.map(&.as_s).should eq([T450_GEM_NAME])
        after = t450_reads(log, gem_file)
        reads["write_installed_spec"] = t450_delta(before, after)

        before = after
        client.generate_bin_stubs(gem_file, File.join(root, "bin"), gem_dir)["executables"]
          .as_a.map(&.as_s).should eq([T450_GEM_NAME])
        after = t450_reads(log, gem_file)
        reads["generate_bin_stubs"] = t450_delta(before, after)

        before = after
        client.generate_plugins(gem_file, root, gem_dir)["plugins"].as_a.should be_empty
        after = t450_reads(log, gem_file)
        reads["generate_plugins"] = t450_delta(before, after)

        before = after
        client.build_extension(gem_dir, File.join(root, "extensions", "x86_64-linux", T450_FULL_NAME),
          T450_GEM_NAME, gem_file)["built"].as_a.should be_empty
        after = t450_reads(log, gem_file)
        reads["build_extension"] = t450_delta(before, after)

        after.each { |kind, count| totals[kind] = count }
      end

      # Site level: only the metadata RPC reads the package; the four ops that
      # follow are served from the process cache and must not verify again.
      reads["read_gem_spec"]["verify"].should eq(1),
        "op_read_gem_spec verified #{reads["read_gem_spec"]["verify"]} times: #{reads.inspect}"
      {"write_installed_spec", "generate_bin_stubs", "generate_plugins", "build_extension"}.each do |site|
        reads[site]["verify"].should eq(0),
          "#{site} verified the cached package again: #{reads.inspect}"
      end
      # `write_installed_spec(unpack: true)` still opens the archive once to
      # extract it (the package is reused, so no second `verify`).
      reads["write_installed_spec"]["open"].should be <= 1,
        "unpack branch reopened the package: #{reads.inspect}"
      {"generate_bin_stubs", "generate_plugins", "build_extension"}.each do |site|
        reads[site]["open"].should eq(0),
          "#{site} opened the package after the cache was warm: #{reads.inspect}"
      end

      # Whole-package tally for the five-op sequence: the parent bridge read the
      # same `.gem` 7 times and verified it 6 times (read 1/1, write 3/2,
      # bin_stubs 1/1, plugins 1/1, build_extension 1/1).
      totals["verify"].should eq(1), "expected one verify per `.gem`, got #{totals.inspect}"
      totals["open"].should be <= 5, "expected at most five opens per `.gem`, got #{totals.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps the metadata_yaml branch ahead of the cached spec" do
    pending! "ruby not available" unless t450_ruby_available?
    dir = File.tempname("m9-t450-yaml", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t450_build_fallback_gem(dir)
      log = File.join(dir, "reads.log")
      root = File.join(dir, "install")
      # The plan's YAML claims a different version; only the branch that runs
      # can decide which version the installed specification carries.
      yaml = t450_fallback_metadata.sub("version: 1.0.0", "version: 9.9.9")

      t450_with_probe(log) do |client|
        # Warm the cache with the package's own metadata (version 1.0.0)...
        client.read_gem_spec(gem_file)["version"].as_s.should eq("1.0.0")
        before = t450_reads(log, gem_file)
        # ...then the plan-supplied YAML must still win, without any package read.
        written = client.write_installed_spec(gem_file,
          File.join(root, "specifications", "t450demo-9.9.9.gemspec"),
          File.join(root, "gems", "t450demo-9.9.9"), metadata_yaml: yaml)
        written["full_name"].as_s.should eq("t450demo-9.9.9")
        t450_delta(before, t450_reads(log, gem_file))["open"].should eq(0),
          "metadata_yaml branch fell back to the package: #{t450_reads(log, gem_file).inspect}"
      end
      File.exists?(File.join(root, "specifications", "t450demo-9.9.9.gemspec")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "bounds the cache and canonicalizes the path" do
    pending! "ruby not available" unless t450_ruby_available?
    dir = File.tempname("m9-t450-bound", "spec")
    Dir.mkdir_p(dir)
    begin
      built = t450_build_fallback_gem(dir)
      # 65 distinct keys, one over `BRIDGE_SPEC_CACHE_LIMIT` (64).
      packages = (0...65).map do |index|
        path = File.join(dir, "pkg-#{index.to_s.rjust(2, '0')}.gem")
        FileUtils.cp(built, path)
        path
      end
      log = File.join(dir, "reads.log")

      t450_with_probe(log) do |client|
        packages.each_with_index do |path, index|
          client.write_installed_spec(path, File.join(dir, "specifications", "pkg-#{index}.gemspec"),
            File.join(dir, "unpacked", "pkg-#{index}"))
          t450_reads(log, path)["verify"].should eq(1)
        end

        # The first entry was evicted: re-using it verifies once more.
        before = t450_reads(log, packages[0])
        client.write_installed_spec(packages[0], File.join(dir, "specifications", "pkg-0b.gemspec"),
          File.join(dir, "unpacked", "pkg-0b"))
        t450_delta(before, t450_reads(log, packages[0]))["verify"].should eq(1),
          "cache did not evict the least recently used entry"

        # The most recent entry is still cached, also through an unnormalized
        # spelling of the same path.
        before = t450_reads(log, packages[64])
        client.write_installed_spec(File.join(dir, ".", "pkg-64.gem"),
          File.join(dir, "specifications", "pkg-64b.gemspec"), File.join(dir, "unpacked", "pkg-64b"))
        t450_delta(before, t450_reads(log, packages[64]))["verify"].should eq(0),
          "cache missed an equivalent absolute path"
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
