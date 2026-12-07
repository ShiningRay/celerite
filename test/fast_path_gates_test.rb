#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "tmpdir"
load File.expand_path("../script/fast-path-gates", __dir__)

$passed = 0
$failures = []

def assert(condition, message)
  raise message unless condition
end

def check(name)
  yield
  $passed += 1
  puts "ok - #{name}"
rescue StandardError => error
  $failures << [name, error]
  warn "not ok - #{name}: #{error.class}: #{error.message}"
end

check("stats parser accepts the exact four-counter line") do
  assert(FastPathGates.parse_stats("bridge: procs=0 rpc=0 req_bytes=0 resp_bytes=0\n") == [0, 0, 0, 0],
         "zero stats did not parse")
  assert(FastPathGates.parse_stats("bridge: procs=2 rpc=3 req_bytes=4 resp_bytes=5\r\n") == [2, 3, 4, 5],
         "CRLF stats did not parse")
end

check("stats parser fails closed for missing, duplicate, or malformed lines") do
  ["", "bridge: procs=0 rpc=0 req_bytes=0\n",
   "bridge: procs=0 rpc=0 req_bytes=0 resp_bytes=0\nbridge: procs=0 rpc=0 req_bytes=0 resp_bytes=0\n"].each do |stderr|
    begin
      FastPathGates.parse_stats(stderr)
    rescue FastPathGates::GateFailure
      next
    end
    raise "accepted invalid stats: #{stderr.inspect}"
  end
end

check("compatibility stderr removes only the stats line") do
  stderr = "warning: keep me\nbridge: procs=1 rpc=2 req_bytes=3 resp_bytes=4\nfast-path: text stays\n"
  assert(FastPathGates.strip_stats(stderr) == "warning: keep me\nfast-path: text stays\n",
         "strip_stats removed user stderr")
end

check("command construction selects native executable suffixes") do
  root = "C:/repo"
  assert(FastPathGates.default_binary(root, windows: true) == File.join(root, "bin", "celerite.exe"),
         "Windows default binary mismatch")
  assert(FastPathGates.default_binary(root, windows: false) == File.join(root, "bin", "celerite"),
         "Unix default binary mismatch")
  binary = File.join(root, "bin", "celerite.exe")
  assert(FastPathGates.command(binary, ["install", "--verbose"]) == [File.expand_path(binary), "install", "--verbose"],
         "argument array was not preserved")
end

check("file URLs and output normalization are path portable") do
  ["C:\\Temp\\celerite index", "C:/Temp/celerite index"].each do |path|
    assert(FastPathGates.normalized_path(path) == "C:/Temp/celerite index",
           "Windows drive path was expanded on the host platform")
    url = FastPathGates.file_source_url(path)
    assert(url == "file://C:/Temp/celerite%20index", "unexpected Windows file URL: #{url}")
  end
  project = "C:\\Temp\\celerite project"
  text = "Writing lockfile to C:/Temp/celerite project/Gemfile.lock\nC:\\Temp\\celerite project\\bundle\n"
  assert(FastPathGates.normalize_output(text, project) ==
         "Writing lockfile to {PROJECT}/Gemfile.lock\n{PROJECT}/bundle\n", "path normalization mismatch")
end

check("file source URLs expand Unix absolute and relative paths") do
  absolute = "/tmp/celerite index"
  if Gem.win_platform?
    expanded = File.expand_path(absolute).tr("\\", "/")
    escaped = URI::DEFAULT_PARSER.escape(expanded, %r{[^A-Za-z0-9._~:/-]})
    assert(FastPathGates.file_source_url(absolute) == "file://#{escaped}",
           "Windows absolute path was not expanded")
  else
    assert(FastPathGates.file_source_url(absolute) == "file:///tmp/celerite%20index",
           "Unix absolute path did not keep its root")
  end

  relative = "relative path/index"
  expanded = File.expand_path(relative).tr("\\", "/")
  assert(FastPathGates.normalized_path(relative) == expanded, "relative path was not expanded")
  escaped = URI::DEFAULT_PARSER.escape(expanded, %r{[^A-Za-z0-9._~:/-]})
  assert(FastPathGates.file_source_url(relative) == "file://#{escaped}",
         "relative path was not expanded")
end

check("environment fixes switches once and isolates Bundler state") do
  project = File.join(Dir.tmpdir, "celerite-gate-project")
  previous = ENV["BUNDLE_PATH"]
  begin
    ENV["BUNDLE_PATH"] = "polluted"
    env = FastPathGates.environment(project: project, root: File.join(Dir.tmpdir, "repo"), profile: "4.0.24",
      reference_lib: File.join(Dir.tmpdir, "bundler", "lib"), fast_path: true)
    assert(env["CELERITE_FAST_PATH"] == "1" && env["CELERITE_EVAL_CACHE"] == "1" &&
           env["CELERITE_BRIDGE_STATS"] == "1", "fast-path switches missing")
    assert(env["BUNDLE_PATH"] == File.join(project, "bundle"), "inherited BUNDLE_PATH leaked")
    assert(env["BUNDLE_USER_PLUGIN"] == File.join(project, "global-plugin"), "plugin root is not isolated")
    compat = FastPathGates.environment(project: project, root: File.join(Dir.tmpdir, "repo"), profile: "2.7.2",
      reference_lib: File.join(Dir.tmpdir, "bundler", "lib"), fast_path: false)
    assert(compat["CELERITE_FAST_PATH"] == "0" && compat["CELERITE_PROFILE_BUNDLER_VERSION"] == "2.7.2",
           "compatibility profile mismatch")
  ensure
    ENV["BUNDLE_PATH"] = previous
  end
end

check("stats-off control disables the product observer") do
  previous = ENV["CELERITE_GATE_FORCE_STATS_OFF"]
  begin
    ENV["CELERITE_GATE_FORCE_STATS_OFF"] = "1"
    env = FastPathGates.environment(project: Dir.tmpdir, root: Dir.tmpdir, profile: "4.0.24",
      reference_lib: File.join(Dir.tmpdir, "bundler", "lib"), fast_path: true)
    assert(env["CELERITE_BRIDGE_STATS"] == "0", "stats-off control did not reach the product")
  ensure
    ENV["CELERITE_GATE_FORCE_STATS_OFF"] = previous
  end
end

check("tree manifest ignores cache/log/temp but hashes installed content") do
  Dir.mktmpdir("celerite-gate-tree") do |project|
    installed = File.join(project, "bundle", "ruby", "4.0.0", "gems", "json_pure-2.6.0", "lib", "json_pure.rb")
    FileUtils.mkdir_p(File.dirname(installed))
    File.write(installed, "original\n")
    File.write(File.join(project, "Gemfile.lock"), "lock\n")
    noise = [File.join(project, ".celerite", "cache", "noise"), File.join(project, "tmp", "noise"),
             File.join(project, "log", "noise"), File.join(project, "vendor", "cache", "noise"),
             File.join(project, "bundle", "ruby", "4.0.0", "cache", "noise")]
    noise.each { |path| FileUtils.mkdir_p(File.dirname(path)); File.write(path, "ignored") }
    before = FastPathGates.tree_manifest(project)
    manifest = JSON.parse(before)
    assert(manifest.keys.none? { |key| key.match?(%r{\A(?:/|[A-Za-z]:/)}) },
      "tree manifest keys must be project-relative on Windows and Unix")
    noise.each { |path| File.write(path, "changed") }
    assert(FastPathGates.tree_manifest(project) == before, "excluded cache/log/temp changed the manifest")
    File.write(installed, "tampered\n")
    assert(FastPathGates.tree_manifest(project) != before, "installed content change was not detected")
  end
end

check("runtime manifest parity ignores only the install root and write time") do
  Dir.mktmpdir("celerite-gate-manifest") do |root|
    fast = File.join(root, "lock-fast")
    compat = File.join(root, "lock-compat")
    relative = File.join("bundle", "ruby", "4.0.0", ".celerite-runtime-manifest.json")
    gems = [{ "name" => "json_pure", "version" => "2.6.0", "full_name" => "json_pure-2.6.0" }]
    write = lambda do |project, generated_at, entries|
      path = File.join(project, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate(
        "format" => "celerite-runtime-manifest/1",
        "schema_version" => 2,
        "generator" => "celerite 0.1.0",
        "ruby_abi" => "4.0.0",
        "platform" => Gem::Platform.local.to_s,
        "install_root" => File.join(project, "bundle", "ruby", "4.0.0"),
        "lockfile_digest" => "d" * 64,
        "generated_at" => generated_at,
        "gems" => entries
      ))
    end
    write.call(fast, "2026-12-07T00:00:00Z", gems)
    write.call(compat, "2026-12-07T00:00:01Z", gems)

    assert(FastPathGates.tree_manifest(fast) == FastPathGates.tree_manifest(compat),
      "byte tree must not hash the volatile runtime manifest")
    assert(FastPathGates.manifest_snapshot(fast) == FastPathGates.manifest_snapshot(compat),
      "normalized manifests of two identical installs must match")

    write.call(compat, "2026-12-07T00:00:01Z", gems + [{ "name" => "rake", "version" => "13.0.0", "full_name" => "rake-13.0.0" }])
    assert(FastPathGates.manifest_snapshot(fast) != FastPathGates.manifest_snapshot(compat),
      "gem set change in the manifest was not detected")

    write.call(compat, "2026-12-07T00:00:01Z", gems)
    path = File.join(compat, relative)
    record = JSON.parse(File.read(path))
    record["install_root"] = File.join(root, "other", "bundle", "ruby", "4.0.0")
    File.write(path, JSON.generate(record))
    assert(FastPathGates.manifest_snapshot(fast) != FastPathGates.manifest_snapshot(compat),
      "install root outside the project must not be normalized away")
  end
end

check("malformed runtime manifest stays raw and fails parity as a gate failure") do
  Dir.mktmpdir("celerite-gate-malformed") do |root|
    fast = File.join(root, "lock-fast")
    compat = File.join(root, "lock-compat")
    relative = File.join("bundle", "ruby", "4.0.0", ".celerite-runtime-manifest.json")
    [fast, compat].each do |project|
      FileUtils.mkdir_p(File.dirname(File.join(project, relative)))
      File.write(File.join(project, "Gemfile.lock"), "lock\n")
    end
    File.write(File.join(fast, relative), JSON.generate("schema_version" => 2))
    File.write(File.join(compat, relative), "{not json")

    assert(FastPathGates.normalize_manifest("{not json", compat) == "{not json",
      "malformed manifest was not returned verbatim")

    status = Struct.new(:exitstatus, :termsig).new(0, nil)
    result = FastPathGates::Result.new(stdout: "", stderr: "", status: status, stats: [0, 0, 0, 0])
    begin
      FastPathGates.assert_parity("malformed", fast: result, compat: result,
        fast_project: fast, compat_project: compat, artifacts: root)
    rescue FastPathGates::GateFailure => error
      assert(error.message.include?("manifest differs"),
        "parity failed for an unrelated field: #{error.message}")
    else
      raise "assert_parity accepted a manifest that differs"
    end
  end
end

check("runtime manifest snapshot includes hidden directories") do
  Dir.mktmpdir("celerite-gate-hidden") do |project|
    hidden = File.join(project, ".bundle", "hidden", ".celerite-runtime-manifest.json")
    FileUtils.mkdir_p(File.dirname(hidden))
    File.write(hidden, JSON.generate(
      "install_root" => File.join(project, "bundle"),
      "generated_at" => "2026-12-07T00:00:00Z"
    ))
    snapshot = FastPathGates.manifest_snapshot(project)
    key = ".bundle/hidden/.celerite-runtime-manifest.json"
    assert(snapshot.key?(key), "hidden manifest missing from snapshot: #{snapshot.keys.inspect}")
    normalized = JSON.parse(snapshot.fetch(key))
    assert(normalized["install_root"] == "{PROJECT}/bundle", "hidden manifest install root was not normalized")
    assert(normalized["generated_at"] == "{GENERATED_AT}", "hidden manifest timestamp was not normalized")
  end
end

check("lock byte and comment mutations change raw bytes") do
  Dir.mktmpdir("celerite-gate-lock") do |project|
    path = File.join(project, "Gemfile.lock")
    File.binwrite(path, "GEM\n  specs:\n\nBUNDLED WITH\n   4.0.24\n")
    before = File.binread(path)
    FastPathGates.mutate_lock_bytes(project)
    assert(File.binread(path) != before, "byte mutation was a no-op")
    FastPathGates.mutate_lock_comment(project)
    assert(File.binread(path).include?("# task-275 lock comment tamper"), "comment mutation missing")
  end
end

check("plugin index mutation writes nonempty valid YAML") do
  Dir.mktmpdir("celerite-gate-plugin") do |project|
    FastPathGates.mutate_plugin_index(project)
    index = File.join(project, ".bundle", "plugin", "index")
    assert(File.size(index).positive?, "plugin index is empty")
    assert(File.read(index) == "---\nplugins: []\n", "plugin index shape mismatch")
  end
end

check("snapshot restore preserves the exact pre-hot project state") do
  Dir.mktmpdir("celerite-gate-snapshot") do |root|
    project = File.join(root, "project")
    snapshot = File.join(root, "snapshot")
    installed = File.join(project, "bundle", "ruby", "4.0.0", "gems", "json_pure-2.6.0", "lib", "json_pure.rb")
    FileUtils.mkdir_p(File.dirname(installed))
    File.write(installed, "original\n")
    FastPathGates.snapshot_project(project, snapshot)
    File.write(installed, "mutated by failed hot run\n")
    File.write(File.join(project, "unexpected"), "side effect\n")
    FastPathGates.restore_project(project, snapshot)
    assert(File.read(installed) == "original\n", "snapshot did not restore installed bytes")
    assert(!File.exist?(File.join(project, "unexpected")), "snapshot restore kept a hot-run side effect")
  end
end

puts "fast_path_gates_test: #{$passed} checks, #{$failures.length} failures"
exit($failures.empty? ? 0 : 1)
