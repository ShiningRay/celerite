require "./spec_helper"
require "../src/celerite/runtime_manifest"
require "file_utils"
require "digest/sha256"

# task-487: a no-change `celerite install` must not rewrite the runtime
# manifest. `RuntimeManifest.record_lockfile_digest` is called at the end of
# every install (task-440) and used to write unconditionally, which moved
# `generated_at` (and the file mtime) even when the recorded lockfile digest was
# unchanged. The bench `script/bench_m9.rb` S5/S8 assertions caught that
# (`docs/roadmap-evidence/M9-l181-bench.md`), so this file is the red/green gate:
#
#   * case A drives the real CLI twice (`celerite install --local`) and compares
#     the manifest bytes and mtime of the two runs;
#   * case B is the anti-false-green control: a digest that really differs must
#     still rewrite the file (and land the new digest);
#   * case C keeps the pre-existing "no manifest, no file" contract;
#   * case D pins the nil-digest half of the comparison (`nil == nil` skips,
#     `nil` vs a recorded digest still clears it).
#
# The install fixture is the same offline shape as
# `spec/m9_l177_command_tally_spec.cr`: a `file://` index under
# `fixtures/gem-index` plus the gem copied into `vendor/cache`.
private T487_INDEX  = File.expand_path("../fixtures/gem-index", __DIR__)
private T487_GEM    = File.expand_path("../fixtures/gem-index/gems/json_pure-2.6.0.gem", __DIR__)
private T487_SERVER = File.expand_path("../assets/bridge/server.rb", __DIR__)

private def t487_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def t487_index_url : String
  "file:///" + T487_INDEX.tr("\\", "/")
end

# Same isolated HOME/bundle/gem view as the command-tally fixture, plus the
# pinned 4.0.24 profile the checked-in index was generated against.
private def t487_with_local_env(project : String, &)
  keys = ["HOME", "USERPROFILE", "BUNDLE_PATH", "BUNDLE_APP_CONFIG", "GEM_HOME",
          "GEM_PATH", "CELERITE_BRIDGE_SERVER", "CELERITE_PROFILE_BUNDLER_VERSION"]
  previous = keys.to_h { |key| {key, ENV[key]?} }
  gem_home = File.join(project, "gemhome")
  Dir.mkdir_p(gem_home)
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["BUNDLE_PATH"] = File.join(project, "vendor", "bundle")
  ENV["BUNDLE_APP_CONFIG"] = File.join(project, ".bundle")
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = gem_home
  ENV["CELERITE_BRIDGE_SERVER"] = T487_SERVER
  ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = "4.0.24"
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

private def t487_project_files : Hash(String, String)
  {"Gemfile" => %(source "#{t487_index_url}"\n\ngem "json_pure", "2.6.0"\n)}
end

private def t487_vendor_gem(project : String) : String
  cache = File.join(project, "vendor", "cache")
  Dir.mkdir_p(cache)
  destination = File.join(cache, File.basename(T487_GEM))
  FileUtils.cp(T487_GEM, destination)
  destination
end

# The install root is `vendor/bundle/ruby/<abi>`; the ABI suffix is whatever the
# profile resolved to, so find it instead of hardcoding it.
private def t487_manifest_path(project : String) : String
  # `Dir.glob` treats `\` as an escape on Windows, so the pattern must be built
  # from plain forward slashes (same trick as the tally spec).
  base = "#{project.tr("\\", "/").rstrip("/")}/vendor/bundle/ruby"
  Dir.glob("#{base}/*/#{Celerite::RuntimeManifest::FILENAME}").first? ||
    raise "no runtime manifest under #{base}"
end

private def t487_sha(path : String) : String
  Digest::SHA256.hexdigest(File.read(path))
end

private def t487_mtime(path : String) : Time
  File.info(path).modification_time
end

# A structurally loadable manifest for cases B/C/D: `record_lockfile_digest`
# only reads, checks the install root and (maybe) re-serializes, so no real gem
# tree is needed. `generated_at` is a fixed old stamp so a rewrite is visible.
private def t487_write_manifest(root : String, digest : String?) : String
  Dir.mkdir_p(root)
  path = Celerite::RuntimeManifest.path_for(root)
  Celerite::RuntimeManifest.new(
    generator: "celerite spec",
    ruby_abi: "4.0.0",
    platform: "x64-mingw-ucrt",
    install_root: root,
    generated_at: "2020-01-01T00:00:00Z",
    lockfile_digest: digest,
  ).write_atomic(path)
  path
end

describe "task-487 no-change install keeps the runtime manifest" do
  it "leaves the manifest byte-identical and keeps its mtime across two identical installs" do
    pending! "ruby not available" unless t487_ruby_available?
    File.exists?(T487_GEM).should be_true, "missing fixture gem #{T487_GEM}"

    with_project(t487_project_files) do |project|
      t487_vendor_gem(project)
      t487_with_local_env(project) do
        first_code, first_out, first_err = run_cli(["install", "--local"])
        first_code.should eq(0),
          "first install failed: stdout=#{first_out.inspect} stderr=#{first_err.inspect}"

        path = t487_manifest_path(project)
        recorded, reason = Celerite::RuntimeManifest.load(path)
        reason.should be_nil, "the first install wrote an unreadable manifest: #{reason}"
        # Without a real digest the no-write assertion below would be vacuous
        # (`nil == nil` would skip for the wrong reason).
        recorded.not_nil!.lockfile_digest.should_not be_nil,
          "the first install recorded no lockfile digest at #{path}"

        first_sha = t487_sha(path)
        first_mtime = t487_mtime(path)

        second_code, second_out, second_err = run_cli(["install", "--local"])
        second_code.should eq(0),
          "no-change install failed: stdout=#{second_out.inspect} stderr=#{second_err.inspect}"

        File.exists?(path).should be_true, "the no-change install deleted the manifest"
        t487_sha(path).should eq(first_sha),
          "no-change install rewrote the manifest bytes (#{path})"
        t487_mtime(path).should eq(first_mtime),
          "no-change install touched the manifest mtime (#{path})"
      end
    end
  end

  it "still rewrites the manifest when the incoming digest differs" do
    dir = File.tempname("celerite-t487-digest", "root")
    begin
      root = File.join(dir, "vendor", "bundle", "ruby", "4.0.0")
      path = t487_write_manifest(root, "aaaa")
      before = File.read(path)

      # The control for case A: the same digest must not rewrite...
      Celerite::RuntimeManifest.record_lockfile_digest(root, "aaaa").should be_true
      File.read(path).should eq(before)

      # ...while a different digest must, and the new digest must land on disk.
      Celerite::RuntimeManifest.record_lockfile_digest(root, "bbbb").should be_true
      after = File.read(path)
      after.should_not eq(before),
        "record_lockfile_digest did not rewrite the manifest for a new digest"
      loaded, _ = Celerite::RuntimeManifest.load(path)
      loaded.not_nil!.lockfile_digest.should eq("bbbb")
      loaded.not_nil!.generated_at.should_not eq("2020-01-01T00:00:00Z")
      Dir.glob("#{path}.tmp.*").should be_empty,
        "the rewrite left a temp file behind"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps the missing-manifest contract: false and no file created" do
    dir = File.tempname("celerite-t487-missing", "root")
    begin
      root = File.join(dir, "vendor", "bundle", "ruby", "4.0.0")
      Dir.mkdir_p(root)
      Celerite::RuntimeManifest.record_lockfile_digest(root, "deadbeef").should be_false
      File.file?(Celerite::RuntimeManifest.path_for(root)).should be_false,
        "record_lockfile_digest created a manifest that did not exist"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "treats a nil digest like any other value: nil==nil skips, nil clears a recorded digest" do
    dir = File.tempname("celerite-t487-nil", "root")
    begin
      # nil == nil: already "no lockfile", so the file must stay untouched.
      nil_root = File.join(dir, "nil-root", "vendor", "bundle", "ruby", "4.0.0")
      nil_path = t487_write_manifest(nil_root, nil)
      nil_before = File.read(nil_path)
      Celerite::RuntimeManifest.record_lockfile_digest(nil_root, nil).should be_true
      File.read(nil_path).should eq(nil_before),
        "a nil-to-nil record rewrote the manifest"

      # nil vs a recorded digest: the recorded digest is cleared (existing
      # semantics), so the file is rewritten with a null `lockfile_digest`.
      cleared_root = File.join(dir, "cleared-root", "vendor", "bundle", "ruby", "4.0.0")
      cleared_path = t487_write_manifest(cleared_root, "aaaa")
      cleared_before = File.read(cleared_path)
      Celerite::RuntimeManifest.record_lockfile_digest(cleared_root, nil).should be_true
      File.read(cleared_path).should_not eq(cleared_before),
        "a nil record did not clear the recorded digest"
      cleared, _ = Celerite::RuntimeManifest.load(cleared_path)
      cleared.not_nil!.lockfile_digest.should be_nil
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
