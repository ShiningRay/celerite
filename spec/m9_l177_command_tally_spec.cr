require "./spec_helper"
require "file_utils"
require "json"

# task-458 (`M9 L177` command-level gate), tightened by task-463: one `install`
# command must read the same `.gem` payload once, counted by the gem's *content*
# and not by the path the payload happens to sit at. A gem is the same content
# whether it sits in `vendor/cache/<full>.gem` or in RubyGems'
# `.bundle/cache/downloads/<16hex>-<full>.gem`; the hex prefix is a download id.
# This is the whole-command counterpart of the op-level slices:
#   * `spec/m9_l177_single_read_spec.cr`   (bin stubs / plugins / extensions)
#   * `spec/m9_l177_plugin_unpack_spec.cr` (plugin-source unpack)
#   * `spec/m9_l177_spec_memo_spec.cr`     (read_gem_spec memoization)
# Every case runs `Celerite::CLI.run` -- the entry behind
# the built CLI's `install --local` / `install` -- and never calls a bridge
# `op_*` directly. The tally is recorded inside the spawned Ruby bridge by
# `spec/fixtures/bridge/gem_read_probe.rb`, injected through `RUBYOPT`; there is
# no mock and no in-process stub.
private T458_PROBE     = File.expand_path("fixtures/bridge/gem_read_probe.rb", __DIR__)
private T458_SERVER    = File.expand_path("../assets/bridge/server.rb", __DIR__)
private T458_INDEX     = File.expand_path("../fixtures/gem-index", __DIR__)
private T458_PLAIN_GEM = File.expand_path(
  "../fixtures/gem-index/gems/json_pure-2.6.0.gem", __DIR__
)
private T458_PLUGIN_FIXTURE = File.expand_path(
  "../fixtures/differential/plugin-source-install", __DIR__
)
private T458_PLUGIN_INDEX     = File.expand_path("../fixtures/gem-index-plugin-source", __DIR__)
private T458_PLUGIN_FULL_NAME = "bundler-source-mpath-1.0.0"

# task-465: 2.7.2 keeps the unpacked plugin gem under `.bundle/plugin/gems`
# (4.0.24 does not), and its bridge oracle is a host Ruby install rather than a
# vendored checkout, so the 2.7.2 case below must drive the real 2.7.2 library.
private T465_BUNDLER_272_LIB = "C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib"

# RubyGems 4.0.24 names a gem it downloaded for a plugin-source install
# `<16hex>-<full_name>.gem`; the prefix is a download id, not gem identity.
private T463_DOWNLOAD_PATTERN = /\A[0-9a-f]{16}-(.+)\z/
# Events the content tally may count. `probe-loaded` is the positive control and
# must never be mistaken for a gem read.
private T463_EVENT_KINDS = ["open", "verify"]

private def t458_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def t458_index_url : String
  "file:///" + T458_INDEX.tr("\\", "/")
end

# `--local` examples: isolated HOME/bundle/gem view so no host gem can satisfy
# the dependency, and the 4.0.24 oracle the fixtures were generated against.
private def t458_with_local_env(project : String, &)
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
  ENV["CELERITE_BRIDGE_SERVER"] = T458_SERVER
  ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = "4.0.24"
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# Plugin-source example: the same sandbox `spec/m9_l177_plugin_unpack_spec.cr`
# measured 1 open / 0 verify with (task-456).
private def t458_with_plugin_env(project : String, &)
  keys = ["HOME", "USERPROFILE", "CELERITE_BRIDGE_SERVER", "BUNDLE_PATH"]
  previous = keys.to_h { |key| {key, ENV[key]?} }
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["CELERITE_BRIDGE_SERVER"] = T458_SERVER
  ENV["BUNDLE_PATH"] = File.join(project, "vendor", "bundle")
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# 2.7.2 plugin sandbox: the same fixture placeholders as the 4.0.24 case, plus
# the pinned 2.7.2 profile and its host reference library.
private def t465_with_plugin_272_env(project : String, &)
  keys = ["HOME", "USERPROFILE", "CELERITE_BRIDGE_SERVER", "BUNDLE_PATH",
          "CELERITE_PROFILE_BUNDLER_VERSION", "CELERITE_REFERENCE_BUNDLER_VERSION",
          "CELERITE_REFERENCE_BUNDLER_LIB"]
  previous = keys.to_h { |key| {key, ENV[key]?} }
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["CELERITE_BRIDGE_SERVER"] = T458_SERVER
  ENV["BUNDLE_PATH"] = File.join(project, "vendor", "bundle")
  ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = "2.7.2"
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = "2.7.2"
  ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = T465_BUNDLER_272_LIB
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# The bridge is a separate Ruby process: only env reaches it. RUBYOPT loads a
# small wrapper that `require`s the probe first and only then appends a
# `probe-loaded` heartbeat to the very same log; a missing/broken probe aborts
# Ruby before the heartbeat, so the marker proves the probe loaded rather than
# merely proving that some log path was configured.
private def t458_with_probe(log_path : String, &)
  previous = {
    "RUBYOPT"               => ENV["RUBYOPT"]?,
    "CELERITE_GEM_READ_LOG" => ENV["CELERITE_GEM_READ_LOG"]?,
  }
  heartbeat = File.join(File.dirname(log_path), "t466_probe_heartbeat.rb")
  File.write(heartbeat, <<-RUBY)
    require #{T458_PROBE.tr("\\", "/").inspect}
    begin
      log = ENV["CELERITE_GEM_READ_LOG"]
      if log && !log.empty?
        File.open(log, "a") do |file|
          file.puts(JSON.generate({"kind" => "probe-loaded", "pid" => Process.pid}))
        end
      end
    rescue StandardError
      nil
    end
    RUBY
  ENV["RUBYOPT"] = "-r#{heartbeat.tr("\\", "/")}"
  ENV["CELERITE_GEM_READ_LOG"] = log_path
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# Every probe line, heartbeat included. Malformed JSON is a probe bug, so it
# must raise instead of being skipped.
private def t463_probe_lines(log_path : String) : Array(JSON::Any)
  return [] of JSON::Any unless File.exists?(log_path)
  File.read_lines(log_path).reject(&.empty?).map { |line| JSON.parse(line) }
end

private def t463_raw_events(log_path : String) : Array(JSON::Any)
  t463_probe_lines(log_path).select { |event| T463_EVENT_KINDS.includes?(event["kind"].as_s) }
end

# A green zero tally is only meaningful if the probe that measures it was loaded:
# without this heartbeat "no gem read" is indistinguishable from "no probe". A
# missing heartbeat is a hard spec failure (never pending/skip).
private def t463_assert_probe_loaded(log_path : String) : Nil
  beats = t463_probe_lines(log_path).select { |event| event["kind"].as_s == "probe-loaded" }
  beats.empty?.should be_false,
    "probe heartbeat missing at #{log_path}: RUBYOPT probe never loaded, so any gem-read tally (including 0/0) is unmeasured"
  beats.each do |beat|
    beat["pid"].as_i64?.should_not be_nil, "probe heartbeat carries no pid: #{beat}"
  end
end

# Normalize a probe event path back to the gem's content name, but only for the
# names the case whitelists: an arbitrary 16hex-looking prefix is never stripped
# from an unrecognized gem. Events for any other `.gem` keep their basename and
# are rejected by the whitelist, so they count towards the raw total instead of
# disappearing.
private def t463_content_name(path : String, whitelist : Array(String)) : String?
  name = File.basename(path.tr("\\", "/"))
  if match = T463_DOWNLOAD_PATTERN.match(name)
    name = match[1]
  end
  whitelist.includes?(name) ? name : nil
end

# Sums every event whose path resolves to one of `whitelist`, by content name:
# the downloads copy and the vendor copy of the same gem land in one bucket.
private def t463_tally(log_path : String, whitelist : Array(String)) : Hash(String, Hash(String, Int32))
  counts = {} of String => Hash(String, Int32)
  whitelist.each { |name| counts[name] = {"open" => 0, "verify" => 0} }
  t463_raw_events(log_path).each do |event|
    name = t463_content_name(event["path"].as_s, whitelist)
    next unless name
    kind = event["kind"].as_s
    per = counts[name]
    per[kind] = per[kind] + 1 if per.has_key?(kind)
  end
  if ENV["T458_DUMP"]?
    STDERR.puts "[t463] content #{counts.inspect}"
    t463_raw_events(log_path).each { |event| STDERR.puts "[t463] raw #{event}" }
  end
  counts
end

# Content gate for one gem plus the anti-false-green check: every raw probe line
# must be accounted for by the content normalization (a prefix-stripped event
# cannot be silently dropped), and the counted total must be the raw total.
private def t463_assert_content(log_path : String, name : String, open : Int32, verify : Int32)
  t463_assert_probe_loaded(log_path)
  raw = t463_raw_events(log_path)
  counted = raw.count { |event| !t463_content_name(event["path"].as_s, [name]).nil? }
  counted.should eq(raw.size),
    "raw probe lines and content-normalized events disagree: #{raw.map { |event| event["path"].as_s }}"
  reads = t463_tally(log_path, [name])[name]
  reads.should eq({"open" => open, "verify" => verify}),
    "#{name} content tally must be open=#{open} verify=#{verify}, got #{reads.inspect} from #{raw.map { |event| event["path"].as_s }}"
  reads
end

# Kept for the negative control: with no probe injected there is no log at all.
private def t458_tally(log_path : String, basename : String) : Hash(String, Int32)
  counts = {"open" => 0, "verify" => 0}
  return counts unless File.exists?(log_path)
  File.read_lines(log_path).each do |line|
    next if line.empty?
    event = JSON.parse(line)
    next unless File.basename(event["path"].as_s.tr("\\", "/")) == basename
    kind = event["kind"].as_s
    counts[kind] = counts[kind] + 1 if counts.has_key?(kind)
  end
  counts
end

# The gate is a predicate as well as an assertion so the negative control can
# show that the very same predicate fails when the probe is not injected.
private def t458_gate_ok?(reads : Hash(String, Int32), open : Int32, verify : Int32) : Bool
  reads["open"] == open && reads["verify"] == verify
end

private def t458_find(project : String, pattern : String) : String?
  base = project.tr("\\", "/").rstrip("/")
  Dir.glob("#{base}/#{pattern}").first?
end

private def t458_local_project_files(gem_name : String, requirement : String) : Hash(String, String)
  {"Gemfile" => %(source "#{t458_index_url}"\n\ngem "#{gem_name}", "#{requirement}"\n)}
end

private def t458_vendor_gem(project : String, gem_file : String) : String
  cache = File.join(project, "vendor", "cache")
  Dir.mkdir_p(cache)
  destination = File.join(cache, File.basename(gem_file))
  FileUtils.cp(gem_file, destination)
  destination
end

# A gem with one executable, built with `Gem::Package.build` exactly like the
# task-426 fixture: the executable is what forces the real `install` command to
# run its binstub site, so the tally covers that site too.
private def t458_build_binstub_gem(dir : String) : String
  script = <<-RUBY
    require "rubygems/package"
    require "fileutils"
    dir = ARGV[0]
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "bin", "tally-stub"), "#!/usr/bin/env ruby\\nputs 'tally-stub'\\n")
    File.write(File.join(dir, "lib", "tally_stub.rb"), "module TallyStub\\nend\\n")
    spec = Gem::Specification.new do |s|
      s.name = "celerite-tally-stub"
      s.version = "1.0.0"
      s.summary = "command-level binstub fixture"
      s.authors = ["celerite"]
      s.files = ["bin/tally-stub", "lib/tally_stub.rb"]
      s.executables = ["tally-stub"]
      s.bindir = "bin"
    end
    Dir.chdir(dir) { Gem::Package.build(spec) }
  RUBY
  status = Process.run("ruby", ["-e", script, dir],
    output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  status.success?.should be_true, "could not build the binstub fixture gem"
  File.join(dir, "celerite-tally-stub-1.0.0.gem")
end

private def t458_collect_files(dir : String, prefix : String, files : Hash(String, String))
  Dir.children(dir).each do |child|
    path = File.join(dir, child)
    relative = prefix.empty? ? child : "#{prefix}/#{child}"
    if File.directory?(path)
      t458_collect_files(path, relative, files)
    else
      files[relative] = File.read(path)
    end
  end
end

# The plugin-source fixture as checked in; only its `file://` placeholders are
# substituted (same as task-456).
private def t458_plugin_files(bundler_version : String) : Hash(String, String)
  index = T458_PLUGIN_INDEX.tr("\\", "/")
  files = {} of String => String
  t458_collect_files(File.join(T458_PLUGIN_FIXTURE, "extra"), "", files)
  files["Gemfile"] = File.read(File.join(T458_PLUGIN_FIXTURE, "Gemfile"))
    .gsub("@PLUGIN_SOURCE_INDEX_DIR@", index)
  files["Gemfile.lock"] = File.read(File.join(T458_PLUGIN_FIXTURE, "Gemfile.lock"))
    .gsub("@PLUGIN_SOURCE_INDEX_DIR@", index)
    .gsub("@BUNDLER_VERSION@", bundler_version)
  # The differential fixture locks the Windows host; use this host's platform
  # so the existing lock covers it and the install path stays the same.
  files["Gemfile.lock"] = files["Gemfile.lock"].sub(/PLATFORMS\n(?:[ \t]+\S+\n)+/) do
    "PLATFORMS\n  #{host_lock_platform}\n"
  end
  files
end

describe "task-458 command-level single gem read (M9 L177)" do
  it "installs a plain gem with a whole-command tally of open=1 verify=1" do
    pending! "ruby not available" unless t458_ruby_available?
    gem_file = T458_PLAIN_GEM
    File.exists?(gem_file).should be_true
    with_project(t458_local_project_files("json_pure", "2.6.0")) do |project|
      t458_vendor_gem(project, gem_file)
      t458_with_local_env(project) do
        log = File.join(project, "reads.log")
        code, stdout, stderr = t458_with_probe(log) { run_cli(["install", "--local"]) }
        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        t458_find(project, "vendor/bundle/**/specifications/json_pure-2.6.0.gemspec")
          .should_not be_nil, "the command never installed the gem: #{stdout}"

        t463_assert_content(log, File.basename(gem_file), open: 1, verify: 1)
      end
    end
  end

  it "installs a binstub gem with a whole-command tally of open=1 verify=1" do
    pending! "ruby not available" unless t458_ruby_available?
    with_project(t458_local_project_files("celerite-tally-stub", "1.0.0")) do |project|
      gem_file = t458_build_binstub_gem(project)
      t458_vendor_gem(project, gem_file)
      t458_with_local_env(project) do
        log = File.join(project, "reads.log")
        code, stdout, stderr = t458_with_probe(log) { run_cli(["install", "--local"]) }
        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        t458_find(project, "vendor/bundle/**/bin/tally-stub")
          .should_not be_nil, "the command never generated the binstub: #{stdout}"

        t463_assert_content(log, File.basename(gem_file), open: 1, verify: 1)
      end
    end
  end

  # task-463: with `write_installed_spec(..., unpack: false)` the 4.0.24 plugin
  # path no longer extracts the payload just to `rm_rf` it (task-458 logged that
  # extraction as `server.rb:1307`), and the install line now reuses the staged
  # plan's native boolean instead of asking the bridge for the package again
  # (`commands_install.cr` native_suffix). Both reads of the plugin payload are
  # therefore gone: the plan already carries the metadata the command needs, so
  # the bridge opens neither the vendor copy nor the downloads copy. The tally is
  # exact -- zero is a measured number, not ">=".
  it "installs a plugin-source gem without the bridge opening its payload again" do
    pending! "ruby not available" unless t458_ruby_available?
    pending! "plugin-source install does not materialize the inferred plugin gem on POSIX" unless host_lock_platform == "x64-mingw-ucrt"
    with_project(t458_plugin_files("4.0.24")) do |project|
      t458_with_plugin_env(project) do
        log = File.join(project, "reads.log")
        code, stdout, stderr = t458_with_probe(log) { run_cli(["install"]) }
        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        stderr.should eq("")
        t458_find(project, ".bundle/plugin/specifications/#{T458_PLUGIN_FULL_NAME}.gemspec")
          .should_not be_nil, "the plugin gem was never installed: #{stdout}"
        File.exists?(File.join(project, ".bundle", "plugin", "cache", "#{T458_PLUGIN_FULL_NAME}.gem"))
          .should be_true, "the plugin path never cached the package: #{stdout}"

        t463_assert_content(log, "#{T458_PLUGIN_FULL_NAME}.gem", open: 0, verify: 0)

        # 4.0.24 keeps no unpacked plugin tree (task-463 S1): the only reason the
        # vendor `.gem` used to be read was an extraction that was deleted again.
        Dir.exists?(File.join(project, ".bundle", "plugin", "gems", T458_PLUGIN_FULL_NAME))
          .should be_false, "the 4.0.24 plugin path kept an unpacked gem directory"

        # A vendor-cache path means the extract_files read came back.
        raw = t463_raw_events(log)
        raw.select { |event| event["path"].as_s.tr("\\", "/").includes?("/vendor/bundle/") }
          .should be_empty, "the plugin gem was read from the vendor cache again: #{raw.map { |event| event["path"].as_s }}"
      end
    end
  end

  # task-465: the 2.7.2 plugin path used to unpack the same cached payload twice
  # (task-464 measured open=2, verify=0 on f3f39aa): once when the 2.7.2 pre-pass
  # walked the cached gems, then again in the inferred-plugin pass, which deleted
  # and re-extracted the very directory the pre-pass had just produced. The
  # staged plan already carries the gem's metadata (`metadata_yaml`), so a single
  # unpack is exactly one `Gem::Package#extract_files` read of the cached payload
  # -- one open, no `verify` -- provided the second pass reuses that directory.
  it "installs a 2.7.2 plugin-source gem with one payload unpack read" do
    pending! "ruby not available" unless t458_ruby_available?
    # The 2.7.2 oracle is a host Ruby install, not a vendored checkout. On the
    # reference host its absence is a real failure; other platforms cannot host
    # this path, so they must say so instead of passing quietly.
    unless File.directory?(T465_BUNDLER_272_LIB)
      {% if flag?(:win32) %}
        fail "bundler 2.7.2 reference lib missing at #{T465_BUNDLER_272_LIB}: cannot measure the 2.7.2 plugin path"
      {% else %}
        pending! "the 2.7.2 plugin case needs the Windows reference host (#{T465_BUNDLER_272_LIB})"
      {% end %}
    end
    with_project(t458_plugin_files("2.7.2")) do |project|
      t465_with_plugin_272_env(project) do
        log = File.join(project, "reads.log")
        code, stdout, stderr = t458_with_probe(log) { run_cli(["install"]) }
        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        t458_find(project, ".bundle/plugin/specifications/#{T458_PLUGIN_FULL_NAME}.gemspec")
          .should_not be_nil, "the plugin gem was never installed: #{stdout}"
        File.exists?(File.join(project, ".bundle", "plugin", "cache", "#{T458_PLUGIN_FULL_NAME}.gem"))
          .should be_true, "the plugin path never cached the package: #{stdout}"

        # 2.7.2 keeps the unpacked plugin gem under the plugin root, unlike 4.0.24.
        unpacked = File.join(project, ".bundle", "plugin", "gems", T458_PLUGIN_FULL_NAME)
        Dir.exists?(unpacked).should be_true,
          "the 2.7.2 plugin path did not keep the unpacked gem directory"
        File.exists?(File.join(unpacked, "plugins.rb")).should be_true,
          "the unpacked 2.7.2 plugin gem is incomplete"

        # One open = one payload unpack read (`server.rb:1307`, `extract_files`);
        # zero verify = the staged plan's metadata was used instead of asking the
        # package for its spec. f3f39aa measured two opens here.
        t463_assert_content(log, "#{T458_PLUGIN_FULL_NAME}.gem", open: 1, verify: 0)
      end
    end
  end

  # The blind spot task-458 left: a plugin-source download sits at
  # `.bundle/cache/downloads/<16hex>-<full>.gem`, and a basename tally dropped it.
  # This pins the content normalization itself (the real command-level numbers
  # before/after are recorded in docs/compat-evidence/2026-12-03.md, from the
  # parent/child binaries), including that an unrecognized prefixed name is not
  # silently stripped.
  it "counts a 16hex-prefixed downloads copy and a vendor copy as one content" do
    name = "#{T458_PLUGIN_FULL_NAME}.gem"
    prefixes = "C:/p/.bundle/cache/downloads/c42acf8eb4acce00-#{name}"
    vendor = "C:/p/vendor/bundle/ruby/4.0.0/cache/#{name}"
    foreign = "C:/p/.bundle/cache/downloads/0123456789abcdef-other-9.9.9.gem"
    with_project({} of String => String) do |project|
      log = File.join(project, "synthetic.log")
      File.write(log, [
        {"kind" => "verify", "path" => prefixes},
        {"kind" => "open", "path" => prefixes},
        {"kind" => "open", "path" => vendor},
        {"kind" => "open", "path" => foreign},
      ].map(&.to_json).join("\n") + "\n")

      t463_content_name(foreign, [name]).should be_nil,
        "an unlisted prefixed gem name must not be stripped into a whitelisted name"
      t463_tally(log, [name]).should eq({name => {"open" => 2, "verify" => 1}}),
        "downloads and vendor copies of one gem must share a content bucket"
    end
  end

  # Anti-false-green: with the probe removed the exact same install command emits
  # no event, so the gate predicate is false. A green tally therefore cannot be
  # a static artifact of the log path or of the command's own output.
  it "fails the same gate when RUBYOPT is not injected (negative control)" do
    pending! "ruby not available" unless t458_ruby_available?
    gem_file = T458_PLAIN_GEM
    with_project(t458_local_project_files("json_pure", "2.6.0")) do |project|
      t458_vendor_gem(project, gem_file)
      t458_with_local_env(project) do
        log = File.join(project, "no-probe.log")
        ENV.delete("RUBYOPT")
        ENV.delete("CELERITE_GEM_READ_LOG")
        code, stdout, stderr = run_cli(["install", "--local"])
        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        File.exists?(log).should be_false, "a tally log appeared without RUBYOPT"

        reads = t458_tally(log, File.basename(gem_file))
        reads.should eq({"open" => 0, "verify" => 0})
        t458_gate_ok?(reads, 1, 1).should be_false,
          "the open=1 verify=1 gate passed without the probe: #{reads.inspect}"
      end
    end
  end

  # task-466 reverse self-check: task-463's 0/0 plugin assertion could not tell
  # "zero reads" from "zero probe". The very same `t463_assert_content(..., 0, 0)`
  # call must now fail when RUBYOPT is gone; the failure text is printed so the
  # gate log shows the proof instead of trusting a green example count.
  it "rejects a zero tally when the probe never loaded (reverse self-check)" do
    pending! "ruby not available" unless t458_ruby_available?
    gem_file = T458_PLAIN_GEM
    with_project(t458_local_project_files("json_pure", "2.6.0")) do |project|
      t458_vendor_gem(project, gem_file)
      t458_with_local_env(project) do
        log = File.join(project, "no-probe-466.log")
        previous = {
          "RUBYOPT"               => ENV["RUBYOPT"]?,
          "CELERITE_GEM_READ_LOG" => ENV["CELERITE_GEM_READ_LOG"]?,
        }
        ENV.delete("RUBYOPT")
        ENV.delete("CELERITE_GEM_READ_LOG")
        begin
          code, stdout, stderr = run_cli(["install", "--local"])
          code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        ensure
          previous.each do |key, value|
            value ? (ENV[key] = value) : ENV.delete(key)
          end
        end
        File.exists?(log).should be_false, "a tally log appeared without RUBYOPT"

        failure = begin
          t463_assert_content(log, File.basename(gem_file), open: 0, verify: 0)
          nil
        rescue ex : Spec::AssertionFailed
          ex.message
        end
        failure.should_not be_nil,
          "the 0/0 content gate passed without a probe heartbeat: the false green is back"
        failure.not_nil!.should contain("probe heartbeat")
        puts "[task-466] no-probe 0/0 gate failed as required: #{failure}"
      end
    end
  end
end
