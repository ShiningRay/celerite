require "./spec_helper"
require "../src/celerite/bridge/client"
require "digest/sha256"
require "file_utils"
require "json"

# task-456 (`M9 L177` slice S4): the plugin-source unpack path
# (`commands_install.cr:965`) repeated the Ruby-side read of the same `.gem`
# that the ordinary install publish had already planned. The bridge's
# `op_write_installed_spec` unpack branch re-verified the package whenever the
# spec came from the plan (`metadata_yaml`), and the plugin call site did not
# hand the plan over at all, so the spec read came from `Gem::Package#spec` and
# the extraction opened the archive a second time.
#
# These cases use the real probe (`spec/fixtures/bridge/gem_read_probe.rb`) and
# the real bridge (`assets/bridge/server.rb`). The e2e case installs the
# checked-in `plugin-source-install` fixture, which resolves a `PLUGIN SOURCE`
# and an inferred `bundler-source-mpath` gem; under the pinned 4.0.24 oracle the
# hidden plugin gem is unpacked through `commands_install.cr:965`.

private T456_PROBE   = File.expand_path("fixtures/bridge/gem_read_probe.rb", __DIR__)
private T456_SERVER  = File.expand_path("../assets/bridge/server.rb", __DIR__)
private T456_FIXTURE = File.expand_path(
  "../fixtures/differential/plugin-source-install", __DIR__
)
private T456_INDEX      = File.expand_path("../fixtures/gem-index-plugin-source", __DIR__)
private T456_PLUGIN_GEM = File.expand_path(
  "../fixtures/gem-index-plugin-source/gems/bundler-source-mpath-1.0.0.gem", __DIR__
)
private T456_FULL_NAME = "bundler-source-mpath-1.0.0"

private def t456_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def t456_collect_files(dir : String, prefix : String, files : Hash(String, String))
  Dir.children(dir).each do |child|
    path = File.join(dir, child)
    relative = prefix.empty? ? child : "#{prefix}/#{child}"
    if File.directory?(path)
      t456_collect_files(path, relative, files)
    else
      files[relative] = File.read(path)
    end
  end
end

# Same substitution the M7 install case performs (`m7_plugin_source_typed_spec`):
# the plugin index is a `file://` source inside the project, so it stays local.
private def t456_install_files(bundler_version : String) : Hash(String, String)
  index = T456_INDEX.gsub("\\", "/")
  files = {} of String => String
  t456_collect_files(File.join(T456_FIXTURE, "extra"), "", files)
  files["Gemfile"] = File.read(File.join(T456_FIXTURE, "Gemfile"))
    .gsub("@PLUGIN_SOURCE_INDEX_DIR@", index)
  files["Gemfile.lock"] = File.read(File.join(T456_FIXTURE, "Gemfile.lock"))
    .gsub("@PLUGIN_SOURCE_INDEX_DIR@", index)
    .gsub("@BUNDLER_VERSION@", bundler_version)
  # The differential fixture locks the Windows host; use this host's platform
  # so the existing lock covers it and the install path stays the same.
  files["Gemfile.lock"] = files["Gemfile.lock"].sub(/PLATFORMS\n(?:[ \t]+\S+\n)+/) do
    "PLATFORMS\n  #{host_lock_platform}\n"
  end
  files
end

# `run_cli` executes in this process, but the bridge is a separate Ruby process:
# the probe arrives through `RUBYOPT`/`CELERITE_GEM_READ_LOG` in the CLI's env.
private def t456_with_probe(log_path : String, &)
  previous = {
    "RUBYOPT"               => ENV["RUBYOPT"]?,
    "CELERITE_GEM_READ_LOG" => ENV["CELERITE_GEM_READ_LOG"]?,
  }
  ENV["RUBYOPT"] = "-r#{T456_PROBE}"
  ENV["CELERITE_GEM_READ_LOG"] = log_path
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

private def t456_with_sandbox_env(project : String, &)
  previous = {
    "HOME"                   => ENV["HOME"]?,
    "USERPROFILE"            => ENV["USERPROFILE"]?,
    "CELERITE_BRIDGE_SERVER" => ENV["CELERITE_BRIDGE_SERVER"]?,
    "BUNDLE_PATH"            => ENV["BUNDLE_PATH"]?,
  }
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["CELERITE_BRIDGE_SERVER"] = T456_SERVER
  ENV["BUNDLE_PATH"] = File.join(project, "vendor", "bundle")
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# Every probe event whose path ends in `basename`, counted per kind. The e2e
# process installs one plugin gem, so the basename is unambiguous.
private def t456_reads(log_path : String, basename : String) : Hash(String, Int32)
  counts = {"open" => 0, "verify" => 0}
  return counts unless File.exists?(log_path)
  File.read_lines(log_path).each do |line|
    next if line.empty?
    event = JSON.parse(line)
    next unless event["path"].as_s.tr("\\", "/").ends_with?("/#{basename}")
    kind = event["kind"].as_s
    counts[kind] = counts[kind] + 1 if counts.has_key?(kind)
  end
  counts
end

private def t456_glob(base : String, pattern : String) : String?
  # `Dir.glob` on Windows matches "\" only, and `File.join` reintroduces it.
  Dir.glob("#{base.tr("\\", "/")}/#{pattern}").first?
end

private def t456_sha256_tree(root : String) : Hash(String, String)
  digests = {} of String => String
  base = root.tr("\\", "/").rstrip("/")
  Dir.glob("#{base}/**/*").each do |path|
    next unless File.file?(path)
    relative = path.tr("\\", "/").sub(base + "/", "")
    digests[relative] = Digest::SHA256.hexdigest(File.read(path))
  end
  digests
end

private def t456_snapshot(root : String, gem_dir : String, destination : String) : Hash(String, String)
  snapshot = t456_sha256_tree(gem_dir)
  snapshot["specifications/#{File.basename(destination)}"] = Digest::SHA256.hexdigest(File.read(destination))
  snapshot
end

describe "task-456 plugin unpack reuses the install plan (M9 L177 S4)" do
  it "installs the plugin source gem with a single package open and no verify" do
    pending! "ruby not available" unless t456_ruby_available?
    pending! "plugin-source install does not materialize the inferred plugin gem on POSIX" unless host_lock_platform == "x64-mingw-ucrt"
    with_project(t456_install_files("4.0.24")) do |project|
      t456_with_sandbox_env(project) do
        log = File.join(project, "reads.log")
        code, stdout, stderr = t456_with_probe(log) { run_cli(["install"]) }

        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        stderr.should eq("")

        cache_gem = t456_glob(project, "vendor/bundle/**/cache/#{T456_FULL_NAME}.gem")
        cache_gem.should_not be_nil, "the inferred plugin gem was never cached: #{stdout}"

        # task-463: the 4.0.24 plugin path now calls
        # `write_installed_spec(..., unpack: keep_unpacked)` with
        # `keep_unpacked == false` (`commands_install.cr:979-993`), and the
        # install line reuses the staged plan's native boolean instead of
        # re-reading the package. The specification and the metadata already
        # come from the plan, so neither task-456's extraction open nor a
        # verify happens: the plugin payload is not opened by the bridge.
        reads = t456_reads(log, "#{T456_FULL_NAME}.gem")
        reads["verify"].should eq(0), "plugin unpack verified the package: #{reads.inspect}"
        reads["open"].should eq(0), "the 4.0.24 plugin path opened the package: #{reads.inspect}"

        plugin_spec = t456_glob(project, ".bundle/plugin/specifications/#{T456_FULL_NAME}.gemspec")
        plugin_spec.should_not be_nil
        File.read(plugin_spec.not_nil!).should contain("s.name = \"bundler-source-mpath\"")
        cached_copy = t456_glob(project, ".bundle/plugin/cache/#{T456_FULL_NAME}.gem")
        cached_copy.should_not be_nil
        # 4.0.24 keeps only the cache and the generated specification
        # (`commands_install.cr:966-970`).
        t456_glob(project, ".bundle/plugin/gems/#{T456_FULL_NAME}").should be_nil
      end
    end
  end

  it "keeps the package fallback and produces byte-identical output" do
    pending! "ruby not available" unless t456_ruby_available?
    dir = File.tempname("m9-l177-s4", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = T456_PLUGIN_GEM
      File.exists?(gem_file).should be_true
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      root = File.join(dir, "install")
      gem_dir = File.join(root, "gems", T456_FULL_NAME)
      destination = File.join(root, "specifications", "#{T456_FULL_NAME}.gemspec")

      plan_log = File.join(dir, "plan.log")
      plan_result = nil
      t456_with_probe(plan_log) do
        client = Celerite::Bridge::Client.new(server_path: T456_SERVER)
        begin
          plan_result = client.write_installed_spec(gem_file, destination, gem_dir,
            unpack: true, metadata_yaml: yaml)
        ensure
          client.close
        end
      end
      plan_result.not_nil!["error"]?.should be_nil
      planned = t456_snapshot(root, gem_dir, destination)
      planned.size.should be > 2
      planned_reads = t456_reads(plan_log, "#{T456_FULL_NAME}.gem")
      planned_reads["verify"].should eq(0), "metadata_yaml path verified the package: #{planned_reads.inspect}"
      planned_reads["open"].should eq(1), "metadata_yaml path opened the package more than once: #{planned_reads.inspect}"

      # Fallback control: no plan, a fresh bridge process (empty spec cache), so
      # the package is verified once for the spec and opened again to extract.
      FileUtils.rm_rf(root)
      fallback_log = File.join(dir, "fallback.log")
      fallback_result = nil
      t456_with_probe(fallback_log) do
        client = Celerite::Bridge::Client.new(server_path: T456_SERVER)
        begin
          fallback_result = client.write_installed_spec(gem_file, destination, gem_dir, unpack: true)
        ensure
          client.close
        end
      end
      fallback_result.not_nil!["error"]?.should be_nil
      fallback = t456_snapshot(root, gem_dir, destination)
      fallback_reads = t456_reads(fallback_log, "#{T456_FULL_NAME}.gem")
      fallback_reads["verify"].should eq(1), "fallback path must verify once: #{fallback_reads.inspect}"
      fallback_reads["open"].should eq(2), "fallback path must open twice: #{fallback_reads.inspect}"

      planned.should eq(fallback)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
