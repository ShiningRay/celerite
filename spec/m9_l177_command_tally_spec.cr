require "./spec_helper"
require "file_utils"
require "json"

# task-458 (`M9 L177` command-level gate): one `install` command must read the
# same `.gem` exactly once, whatever shape its payload has. This is the
# whole-command counterpart of the op-level slices:
#   * `spec/m9_l177_single_read_spec.cr`   (bin stubs / plugins / extensions)
#   * `spec/m9_l177_plugin_unpack_spec.cr` (plugin-source unpack)
#   * `spec/m9_l177_spec_memo_spec.cr`     (read_gem_spec memoization)
# Every case runs `Celerite::CLI.run` -- the entry behind
# `bin/celerite.exe install --local` / `install` -- and never calls a bridge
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

# The bridge is a separate Ruby process: only env reaches it.
private def t458_with_probe(log_path : String, &)
  previous = {
    "RUBYOPT"               => ENV["RUBYOPT"]?,
    "CELERITE_GEM_READ_LOG" => ENV["CELERITE_GEM_READ_LOG"]?,
  }
  ENV["RUBYOPT"] = "-r#{T458_PROBE}"
  ENV["CELERITE_GEM_READ_LOG"] = log_path
  begin
    yield
  ensure
    previous.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# One command may spawn several bridge processes, each appending to the same
# log: sum every event whose path basename is the installed `.gem`.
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
  # `T458_DUMP=1` prints the untouched probe lines, so the numbers in the
  # evidence file (and in the failure messages) can always be re-derived.
  if ENV["T458_DUMP"]?
    STDERR.puts "[t458] #{basename}: #{counts.inspect}"
    File.read_lines(log_path).each { |line| STDERR.puts "[t458] raw #{line}" }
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

        reads = t458_tally(log, File.basename(gem_file))
        reads.should eq({"open" => 1, "verify" => 1}),
          "plain install must open once and verify once, got #{reads.inspect}"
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

        reads = t458_tally(log, File.basename(gem_file))
        reads.should eq({"open" => 1, "verify" => 1}),
          "binstub install must open once and verify once, got #{reads.inspect}"
      end
    end
  end

  it "installs a plugin-source gem with a whole-command tally of open=1 verify=0" do
    pending! "ruby not available" unless t458_ruby_available?
    with_project(t458_plugin_files("4.0.24")) do |project|
      t458_with_plugin_env(project) do
        log = File.join(project, "reads.log")
        code, stdout, stderr = t458_with_probe(log) { run_cli(["install"]) }
        code.should eq(0), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
        stderr.should eq("")
        t458_find(project, ".bundle/plugin/specifications/#{T458_PLUGIN_FULL_NAME}.gemspec")
          .should_not be_nil, "the plugin gem was never unpacked: #{stdout}"

        reads = t458_tally(log, "#{T458_PLUGIN_FULL_NAME}.gem")
        reads.should eq({"open" => 1, "verify" => 0}),
          "plugin install must open once and never verify, got #{reads.inspect}"
      end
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
end
