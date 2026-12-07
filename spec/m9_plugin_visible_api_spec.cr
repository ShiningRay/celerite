require "./spec_helper"
require "file_utils"

# L109 (task-546) — plugin-visible Bundler objects contract, reference-diffed.
#
# A plugin hook runs inside a real Bundler execution context on BOTH sides:
# the reference fires it in-process (`bundler/plugin.rb` + `plugin/api.rb`),
# celerite fires it through the Ruby bridge (`assets/bridge/server.rb:1673-1763`,
# `op_exec_plugin_hook`). `Bundler::Plugin::API#method_missing` forwards unknown
# reads to `Bundler` and `SharedHelpers` (`plugin/api.rb:67-78`), and the API
# exposes `Source`/`.command`/`.source`/`.hook`/`#cache_dir`/`#tmp`
# (`plugin/api.rb:26,33-65`). This spec pins that contract to the reference by
# recording the objects a hook can see, not by re-stating the implementation.
#
# Fixture: `fixtures/differential/plugin-visible-api/` — path-sourced local gem
# (no network), a path plugin that registers an `after-install-all` hook, and the
# hook writes a sorted `key=value` marker to `ENV["VISIBLE_API_MARKER"]` with no
# absolute paths. Both sides stage the same fixture and run the same commands;
# the two markers must be byte-identical and the reference marker must name the
# pinned reference version (4.0.24).
private VISIBLE_API_FIXTURE           = File.expand_path("../fixtures/differential/plugin-visible-api", __DIR__)
private VISIBLE_API_REFERENCE_VERSION = "4.0.24"

private VISIBLE_API_ISOLATED_KEYS = %w[
  HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
  BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG
  BUNDLE_CONFIG BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN
  BUNDLE_DEPLOYMENT BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
  RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
  CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB
  CELERITE_REFERENCE_BUNDLER_VERSION CELERITE_PROFILE_BUNDLER_VERSION
  CELERITE_RUNTIME CELERITE_RUNTIME_ROOT CELERITE_RUNTIME_MANIFEST
  CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
  CELERITE_RUNTIME_ADAPTER
]

record VisibleApiRun, code : Int32, stdout : String, stderr : String, root : String, marker : String?

private def visible_api_binary : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
  if candidate && File.file?(candidate)
    return candidate
  end
  fallback = File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(fallback) ? fallback : nil
end

private def visible_api_reference_lib : String
  candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
  if candidate && File.directory?(candidate)
    return candidate
  end
  fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
  unless File.directory?(fallback)
    raise "reference Bundler #{VISIBLE_API_REFERENCE_VERSION} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end
  fallback
end

private def visible_api_stage(label : String) : String
  root = File.expand_path("../.tmp-m9-visible-api-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
  FileUtils.rm_rf(root)
  # Both sides keep the app at <root>/app so `Bundler.root`'s basename is the
  # same on both sides without any path normalization.
  app = File.join(root, "app")
  Dir.mkdir_p(app)
  FileUtils.cp(File.join(VISIBLE_API_FIXTURE, "Gemfile"), File.join(app, "Gemfile"))
  # The fixture keeps local path gems and the hook plugin under `extra/`, which
  # the differential harness copies into the app root; the Gemfile and the
  # `plugin install` command both address them relative to the app root.
  Dir.children(File.join(VISIBLE_API_FIXTURE, "extra")).each do |entry|
    FileUtils.cp_r(File.join(VISIBLE_API_FIXTURE, "extra", entry), File.join(app, entry))
  end
  app
end

private def visible_api_with_environment(app : String, reference_lib : String, marker : String, &)
  saved = {} of String => String?
  VISIBLE_API_ISOLATED_KEYS.each do |key|
    saved[key] = ENV[key]?
    ENV.delete(key)
  end

  home = File.join(app, "home")
  gem_home = File.join(app, "gem_home")
  tmp = File.join(app, "tmp")
  bundle = File.join(app, "bundle")
  # `Dir.tmpdir` only accepts an existing directory; a missing TMP would make
  # the probe fall back to the machine-wide temp and diverge for a reason this
  # spec is not about. Create every isolated root up front.
  [home, gem_home, tmp, bundle].each { |dir| Dir.mkdir_p(dir) }
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = gem_home
  ENV["BUNDLE_PATH"] = bundle
  ENV["BUNDLE_USER_HOME"] = home
  ENV["TMP"] = tmp
  ENV["TEMP"] = tmp
  ENV["TMPDIR"] = tmp
  ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_lib
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = VISIBLE_API_REFERENCE_VERSION
  ENV["VISIBLE_API_MARKER"] = marker

  begin
    yield
  ensure
    saved.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def visible_api_run(command : String, args : Array(String), app : String) : Tuple(Int32, String, String)
  stdout_io = IO::Memory.new
  stderr_io = IO::Memory.new
  status = Process.run(command, args, chdir: app, output: stdout_io, error: stderr_io)
  {status.exit_code, stdout_io.to_s, stderr_io.to_s}
end

private def visible_api_marker_text(app : String) : String?
  marker = File.join(app, "marker.txt")
  File.exists?(marker) ? File.read(marker) : nil
end

# `settings_path` records the configured install path. The sides stage the app
# in different roots and the value may be an absolute path or a relative default
# like "bundle"/"vendor/bundle", so compare the last path segment only; the
# marker contract is "a path value the hook can read", not "the same root".
# The tmp name is normalized by the hook itself (pid/timestamp stripped) but the
# normalizer is idempotent here too for defensive comparison.
private def visible_api_normalize_marker(text : String) : String
  lines = text.gsub("\r\n", "\n").lines.map(&.chomp)
  lines = lines.map do |line|
    if line.starts_with?("settings_path=")
      raw = line.sub("settings_path=", "")
      value = raw.starts_with?("\"") && raw.ends_with?("\"") && raw.size >= 2 ? raw[1..-2] : raw
      "settings_path=#{File.basename(value)}"
    elsif line.starts_with?("api_tmp_basename=")
      # `Bundler::Plugin::API#tmp` is `Dir.mktmpdir(["bundler", "plugin-probe"])`
      # in the reference (`bundler.rb:345-347`), so the basename embeds a
      # per-process date/pid/random prefix before the literal "plugin-probe"
      # suffix. Only that prefix is process-unique; collapse it and keep the
      # suffix that proves the argument round-trip.
      value = line.sub("api_tmp_basename=", "")
      value = "bundler-TMP-plugin-probe" if value.ends_with?("plugin-probe")
      "api_tmp_basename=#{value}"
    else
      line
    end
  end
  lines.sort.join("\n") + "\n"
end

# Runs the fixture on one side: `plugin install` registers the path plugin (and
# its after-install-all hook) in the project-local index, then `install` loads
# that plugin and fires the hook under a real Bundler context.
private def visible_api_side_run(side : String, reference : Bool) : VisibleApiRun
  binary = visible_api_binary
  unless binary
    raise "bin/celerite.exe is missing; run `shards build` before this spec"
  end
  reference_lib = visible_api_reference_lib
  app = visible_api_stage(side)
  marker = File.join(app, "marker.txt")
  begin
    code = 0
    out_text = ""
    err_text = ""
    visible_api_with_environment(app, reference_lib, marker) do
      if reference
        code, out_text, err_text = visible_api_run("ruby",
          ["-I", reference_lib, File.expand_path("../exe/bundle", reference_lib), "plugin", "install", "visible_api_plugin", "--path", "./visible_api_plugin"],
          app)
        if code == 0
          code2, out2, err2 = visible_api_run("ruby",
            ["-I", reference_lib, File.expand_path("../exe/bundle", reference_lib), "install"],
            app)
          code = code2
          out_text = out_text + "\n" + out2
          err_text = err_text + err2
        end
      else
        code, out_text, err_text = visible_api_run(binary,
          ["plugin", "install", "visible_api_plugin", "--path", "./visible_api_plugin"],
          app)
        if code == 0
          code2, out2, err2 = visible_api_run(binary, ["install"], app)
          code = code2
          out_text = out_text + "\n" + out2
          err_text = err_text + err2
        end
      end
    end
    VisibleApiRun.new(code, out_text, err_text, app, visible_api_marker_text(app))
  ensure
    FileUtils.rm_rf(app)
  end
end

describe "plugin-visible Bundler object contract" do
  it "records the same hook-visible Bundler objects as the reference" do
    reference = visible_api_side_run("ref", reference: true)
    celerite = visible_api_side_run("cel", reference: false)

    reference.code.should eq(0),
      "reference exited #{reference.code}\nstdout:\n#{reference.stdout}\nstderr:\n#{reference.stderr}"
    celerite.code.should eq(0),
      "celerite exited #{celerite.code}\nstdout:\n#{celerite.stdout}\nstderr:\n#{celerite.stderr}"

    reference.marker.should_not be_nil,
      "reference produced no marker; the after-install-all hook did not run\nstdout:\n#{reference.stdout}\nstderr:\n#{reference.stderr}"
    celerite.marker.should_not be_nil,
      "celerite produced no marker; the after-install-all hook did not run\nstdout:\n#{celerite.stdout}\nstderr:\n#{celerite.stderr}"

    ref_text = visible_api_normalize_marker(reference.marker.not_nil!)
    cel_text = visible_api_normalize_marker(celerite.marker.not_nil!)

    # Anchor: the probe really observed the pinned reference, not some ambient
    # Bundler on PATH. The version comes from the marker the reference wrote.
    ref_text.should contain("bundler_version=#{VISIBLE_API_REFERENCE_VERSION}")

    cel_text.should eq(ref_text),
      "plugin-visible marker differs\nreference (normalized):\n#{ref_text}\ncelerite (normalized):\n#{cel_text}\n" \
      "reference (raw):\n#{reference.marker}\ncelerite (raw):\n#{celerite.marker}"

    # The hook contract is silent: it writes the marker file, never stdout.
    reference.stdout.should_not contain("bundler_version=")
    celerite.stdout.should_not contain("bundler_version=")
  end
end
