require "./spec_helper"
require "../src/celerite/bridge/client"
require "digest/sha256"
require "file_utils"
require "json"

# task-422 (`M9 L177` slice S1): `generate_bin_stubs` must reuse the install
# plan's metadata YAML instead of verifying the whole `.gem` again. These cases
# spawn the real bridge (`assets/bridge/server.rb`) with `RUBYOPT` pointing at
# `spec/fixtures/bridge/gem_read_probe.rb`, which counts `Gem::Package#verify`
# and `File.open("*.gem")` inside that process -- no mocks, no in-process stubs.
private T422_PROBE   = File.expand_path("fixtures/bridge/gem_read_probe.rb", __DIR__)
private T422_SERVER  = File.expand_path("../assets/bridge/server.rb", __DIR__)
private T422_BAT_GEM = File.expand_path(
  "../fixtures/differential/install-binstub-bat-crlf/extra/vendor/cache/bat-stub-gem-1.0.0.gem",
  __DIR__
)

private def t422_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def t422_with_probe(log_path : String, & : Celerite::Bridge::Client ->)
  old_rubyopt = ENV["RUBYOPT"]?
  old_log = ENV["CELERITE_GEM_READ_LOG"]?
  ENV["RUBYOPT"] = "-r#{T422_PROBE}"
  ENV["CELERITE_GEM_READ_LOG"] = log_path
  client = Celerite::Bridge::Client.new(server_path: T422_SERVER)
  begin
    yield client
  ensure
    client.close
    old_rubyopt ? (ENV["RUBYOPT"] = old_rubyopt) : ENV.delete("RUBYOPT")
    old_log ? (ENV["CELERITE_GEM_READ_LOG"] = old_log) : ENV.delete("CELERITE_GEM_READ_LOG")
  end
end

private def t422_reads(log_path : String, gem_file : String) : Hash(String, Int32)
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

# `Gem::Installer#shebang` (`installer.rb:553-555`) opens
# `<install_dir>/gems/<full_name>/<bindir>/<exe>`, so the staged gem tree has to
# exist during stub generation just as it does after a real payload extraction.
private def t422_prepare_gem_dir(install_root : String, full_name : String, executables : Array(String)) : String
  gem_dir = File.join(install_root, "gems", full_name)
  bin = File.join(gem_dir, "bin")
  FileUtils.mkdir_p(bin)
  executables.each do |exe|
    File.write(File.join(bin, exe), "#!/usr/bin/env ruby\nputs '#{exe}'\n")
  end
  gem_dir
end

private def t422_snapshot(dir : String) : Hash(String, String)
  snapshot = {} of String => String
  Dir.each_child(dir) do |entry|
    path = File.join(dir, entry)
    if File.directory?(path)
      t422_snapshot(path).each { |name, content| snapshot[File.join(entry, name)] = content }
    elsif File.file?(path)
      snapshot[entry] = File.read(path)
    end
  end
  snapshot
end

# A gem with two executables: no checked-in fixture carries more than one, and
# `Gem::Package.build` produces a real package the bridge can parse.
private def t422_build_multi_exec_gem(dir : String) : String
  script = <<-RUBY
    require "rubygems/package"
    require "fileutils"
    dir = ARGV[0]
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "lib"))
    %w[alpha beta].each do |name|
      File.write(File.join(dir, "bin", name), "#!/usr/bin/env ruby\\nputs " + name + "\\n")
    end
    File.write(File.join(dir, "lib", "multi_exec_demo.rb"), "module MultiExecDemo\\nend\\n")
    spec = Gem::Specification.new do |s|
      s.name = "multi_exec_demo"
      s.version = "1.0.0"
      s.summary = "two executables"
      s.authors = ["celerite"]
      s.files = ["bin/alpha", "bin/beta", "lib/multi_exec_demo.rb"]
      s.executables = ["alpha", "beta"]
      s.bindir = "bin"
    end
    Dir.chdir(dir) { Gem::Package.build(spec) }
  RUBY
  status = Process.run("ruby", ["-e", script, dir], output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  status.success?.should be_true, "could not build the multi-executable fixture gem"
  File.join(dir, "multi_exec_demo-1.0.0.gem")
end

# The anti-false-green replay puts this same spec back on the parent commit,
# whose Client has no `metadata_yaml` argument yet. Pick the call shape that
# compiles for the client actually present so the yaml cases still execute and
# fail on the assertions -- not fail to compile -- when the reuse is missing.

private def t422_generate(client : Celerite::Bridge::Client, gem_file : String, destination : String, gem_dir : String, metadata_yaml : String?) : JSON::Any
  {% if Celerite::Bridge::Client.methods.any? { |m| m.name == "generate_bin_stubs" && m.args.size >= 4 } %}
    client.generate_bin_stubs(gem_file, destination, gem_dir, metadata_yaml: metadata_yaml)
  {% else %}
    client.generate_bin_stubs(gem_file, destination, gem_dir)
  {% end %}
end

describe "task-422 generate_bin_stubs single read (M9 L177 S1)" do
  it "reuses metadata_yaml and performs zero package verifies" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s1", "spec")
    Dir.mkdir_p(dir)
    begin
      log = File.join(dir, "reads.log")
      gem_file = T422_BAT_GEM
      File.exists?(gem_file).should be_true
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      install_root = File.join(dir, "install")
      destination = File.join(install_root, "bin")
      gem_dir = t422_prepare_gem_dir(install_root, "bat-stub-gem-1.0.0", ["bat-stub-demo"])

      result = nil
      t422_with_probe(log) do |client|
        result = t422_generate(client, gem_file, destination, gem_dir, yaml)
      end
      result.not_nil!["error"]?.should be_nil
      File.exists?(File.join(destination, "bat-stub-demo")).should be_true

      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(0), "metadata_yaml path verified the package: #{reads.inspect}"
      reads["open"].should be <= 1, "metadata_yaml path opened the package more than once: #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "without metadata_yaml the control still verifies exactly once" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s1-control", "spec")
    Dir.mkdir_p(dir)
    begin
      log = File.join(dir, "reads.log")
      gem_file = T422_BAT_GEM
      install_root = File.join(dir, "install")
      destination = File.join(install_root, "bin")
      gem_dir = t422_prepare_gem_dir(install_root, "bat-stub-gem-1.0.0", ["bat-stub-demo"])

      result = nil
      t422_with_probe(log) do |client|
        result = client.generate_bin_stubs(gem_file, destination, gem_dir)
      end
      result.not_nil!["error"]?.should be_nil

      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(1), "control path must read the package once: #{reads.inspect}"
      reads["open"].should be >= 1, "control path never opened the package (probe not active): #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "produces byte-identical stubs on both paths (app script and .bat)" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s1-bytes", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = T422_BAT_GEM
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      install_root = File.join(dir, "install")
      destination = File.join(install_root, "bin")
      gem_dir = t422_prepare_gem_dir(install_root, "bat-stub-gem-1.0.0", ["bat-stub-demo"])

      t422_with_probe(File.join(dir, "from_yaml.log")) do |client|
        t422_generate(client, gem_file, destination, gem_dir, yaml)["error"]?.should be_nil
      end
      from_yaml = t422_snapshot(destination)

      FileUtils.rm_rf(destination)
      Dir.mkdir_p(destination)
      t422_with_probe(File.join(dir, "from_package.log")) do |client|
        client.generate_bin_stubs(gem_file, destination, gem_dir)["error"]?.should be_nil
      end
      from_package = t422_snapshot(destination)

      from_yaml.should eq(from_package)
      from_yaml.keys.should contain("bat-stub-demo")
      {% if flag?(:win32) %}
        from_yaml.keys.should contain("bat-stub-demo.bat")
      {% end %}
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps a multi-executable gem at zero verifies" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s1-multi", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t422_build_multi_exec_gem(dir)
      File.exists?(gem_file).should be_true
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      log = File.join(dir, "reads.log")
      install_root = File.join(dir, "install")
      destination = File.join(install_root, "bin")
      gem_dir = t422_prepare_gem_dir(install_root, "multi_exec_demo-1.0.0", ["alpha", "beta"])

      result = nil
      t422_with_probe(log) do |client|
        result = t422_generate(client, gem_file, destination, gem_dir, yaml)
      end
      result.not_nil!["error"]?.should be_nil
      result.not_nil!["executables"].as_a.map(&.as_s).sort.should eq(["alpha", "beta"])
      File.exists?(File.join(destination, "alpha")).should be_true
      File.exists?(File.join(destination, "beta")).should be_true

      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(0), "multi-executable gem verified the package: #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-425 (`M9 L177` slice S2): `generate_plugins` must reuse the same install
# plan metadata instead of verifying the whole `.gem` again. The fixture is the
# checked-in `plugin-gem-1.0.0.gem` from `fixtures/differential/
# install-writes-rubygems-plugin`: its payload carries `lib/rubygems_plugin.rb`,
# so RubyGems' `BasicSpecification#plugins` glob finds it under `full_gem_path`
# and `Gem::Installer#generate_plugins` writes `plugins/plugin-gem_plugin.rb`.
private T425_PLUGIN_GEM = File.expand_path(
  "../fixtures/differential/install-writes-rubygems-plugin/extra/vendor/cache/plugin-gem-1.0.0.gem",
  __DIR__
)

# The real staged tree extracts the payload under `<install_root>/gems/<full_name>`
# before `generate_plugins` runs. The generated `require_relative` body only
# depends on that path, so the file content itself is irrelevant here; the glob
# only needs the payload path to exist.
private def t425_prepare_plugin_gem_dir(install_root : String, full_name : String) : String
  gem_dir = File.join(install_root, "gems", full_name)
  lib_dir = File.join(gem_dir, "lib")
  FileUtils.mkdir_p(lib_dir)
  File.write(File.join(lib_dir, "rubygems_plugin.rb"), "Gem::Specification.new\n")
  gem_dir
end

# Same anti-false-green trick as `t422_generate`: the parent commit's Client has
# no `metadata_yaml` argument, so pick the call shape that compiles there and
# let the yaml case fail on its assertion (verify == 0 && open == 0), not on
# compilation.
private def t425_generate_plugins(client : Celerite::Bridge::Client, gem_file : String,
                                  install_root : String, gem_dir : String,
                                  metadata_yaml : String?) : JSON::Any
  {% if Celerite::Bridge::Client.methods.any? { |m| m.name == "generate_plugins" && m.args.size >= 4 } %}
    client.generate_plugins(gem_file, install_root, gem_dir, metadata_yaml: metadata_yaml)
  {% else %}
    client.generate_plugins(gem_file, install_root, gem_dir)
  {% end %}
end

# Second plugin fixture (task-426). The checked-in `plugin-gem-1.0.0.gem` has a
# plugin payload but no executable, so this one is built at run time with
# `Gem::Package.build` -- the same way `t422_build_multi_exec_gem` builds the
# multi-executable fixture -- to cover a different package shape:
#   * name `plugin-exec-gem`, version `2.0.0` -> `gems/plugin-exec-gem-2.0.0`
#   * payload `lib/rubygems_plugin.rb` (what `BasicSpecification#plugins` globs)
#   * one executable `bin/plugin-exec` declared through `s.executables`
private T425_SECOND_FULL_NAME = "plugin-exec-gem-2.0.0"

private def t425_build_second_plugin_gem(dir : String) : String
  script = <<-RUBY
    require "rubygems/package"
    require "fileutils"
    dir = ARGV[0]
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "bin", "plugin-exec"), "#!/usr/bin/env ruby\\nputs 'plugin-exec'\\n")
    File.write(File.join(dir, "lib", "rubygems_plugin.rb"), "Gem::Specification.new\\n")
    spec = Gem::Specification.new do |s|
      s.name = "plugin-exec-gem"
      s.version = "2.0.0"
      s.summary = "plugin payload with one executable"
      s.authors = ["celerite"]
      s.files = ["bin/plugin-exec", "lib/rubygems_plugin.rb"]
      s.executables = ["plugin-exec"]
      s.bindir = "bin"
      s.require_paths = ["lib"]
    end
    Dir.chdir(dir) { Gem::Package.build(spec) }
  RUBY
  status = Process.run("ruby", ["-e", script, dir], output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  status.success?.should be_true, "could not build the executable plugin fixture gem"
  File.join(dir, "plugin-exec-gem-2.0.0.gem")
end

describe "task-425 generate_plugins single read (M9 L177 S2)" do
  it "reuses metadata_yaml and performs zero package verifies" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s2", "spec")
    Dir.mkdir_p(dir)
    begin
      log = File.join(dir, "reads.log")
      gem_file = T425_PLUGIN_GEM
      File.exists?(gem_file).should be_true
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      install_root = File.join(dir, "install")
      gem_dir = t425_prepare_plugin_gem_dir(install_root, "plugin-gem-1.0.0")

      result = nil
      t422_with_probe(log) do |client|
        result = t425_generate_plugins(client, gem_file, install_root, gem_dir, yaml)
      end
      result.not_nil!["error"]?.should be_nil
      plugin_files = result.not_nil!["plugins"].as_a.map(&.as_s)
      plugin_files.size.should eq(1)
      plugin_files.first.tr("\\", "/").should end_with("gems/plugin-gem-1.0.0/lib/rubygems_plugin.rb")
      File.exists?(File.join(install_root, "plugins", "plugin-gem_plugin.rb")).should be_true

      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(0), "metadata_yaml path verified the package: #{reads.inspect}"
      # task-426: the verifier's real e2e measured `open` as 0 at this op site
      # as well, so lock both counters instead of only `verify`.
      reads["open"].should eq(0), "metadata_yaml path opened the package: #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "without metadata_yaml the control still verifies exactly once" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s2-control", "spec")
    Dir.mkdir_p(dir)
    begin
      log = File.join(dir, "reads.log")
      gem_file = T425_PLUGIN_GEM
      install_root = File.join(dir, "install")
      gem_dir = t425_prepare_plugin_gem_dir(install_root, "plugin-gem-1.0.0")

      result = nil
      t422_with_probe(log) do |client|
        result = client.generate_plugins(gem_file, install_root, gem_dir)
      end
      result.not_nil!["error"]?.should be_nil
      File.exists?(File.join(install_root, "plugins", "plugin-gem_plugin.rb")).should be_true

      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(1), "control path must read the package once: #{reads.inspect}"
      reads["open"].should be >= 1, "control path never opened the package (probe not active): #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "produces byte-identical plugin files on both paths" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s2-bytes", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = T425_PLUGIN_GEM
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      root_yaml = File.join(dir, "from_yaml")
      gem_dir_yaml = t425_prepare_plugin_gem_dir(root_yaml, "plugin-gem-1.0.0")
      t422_with_probe(File.join(dir, "from_yaml.log")) do |client|
        t425_generate_plugins(client, gem_file, root_yaml, gem_dir_yaml, yaml)["error"]?.should be_nil
      end
      from_yaml = t422_snapshot(File.join(root_yaml, "plugins"))

      root_pkg = File.join(dir, "from_package")
      gem_dir_pkg = t425_prepare_plugin_gem_dir(root_pkg, "plugin-gem-1.0.0")
      t422_with_probe(File.join(dir, "from_package.log")) do |client|
        client.generate_plugins(gem_file, root_pkg, gem_dir_pkg)["error"]?.should be_nil
      end
      from_package = t422_snapshot(File.join(root_pkg, "plugins"))

      from_yaml.should eq(from_package)
      from_yaml.keys.should eq(["plugin-gem_plugin.rb"])
      from_yaml["plugin-gem_plugin.rb"].tr("\r\n", "\n").should eq(
        "require_relative '../gems/plugin-gem-1.0.0/lib/rubygems_plugin.rb'\n"
      )
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # task-426: second fixture, different package shape (one executable plus the
  # plugin payload). Snapshot both artifact sites the e2e run observes:
  # `plugins/<name>_plugin.rb` (written by `Gem::Installer#generate_plugins`)
  # and `gems/<full_name>/lib/rubygems_plugin.rb` (the payload it points at).
  it "keeps the executable plugin artifact byte-identical on both paths" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s2-exec", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t425_build_second_plugin_gem(dir)
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      root_yaml = File.join(dir, "from_yaml")
      gem_dir_yaml = t425_prepare_plugin_gem_dir(root_yaml, T425_SECOND_FULL_NAME)
      yaml_log = File.join(dir, "exec-yaml.log")
      t422_with_probe(yaml_log) do |client|
        result = t425_generate_plugins(client, gem_file, root_yaml, gem_dir_yaml, yaml)
        result["error"]?.should be_nil
        result["plugins"].as_a.map(&.as_s).size.should eq(1)
      end
      reads = t422_reads(yaml_log, gem_file)
      reads["verify"].should eq(0), "executable plugin gem verified the package: #{reads.inspect}"
      reads["open"].should eq(0), "executable plugin gem opened the package: #{reads.inspect}"

      root_pkg = File.join(dir, "from_package")
      gem_dir_pkg = t425_prepare_plugin_gem_dir(root_pkg, T425_SECOND_FULL_NAME)
      t422_with_probe(File.join(dir, "exec-package.log")) do |client|
        client.generate_plugins(gem_file, root_pkg, gem_dir_pkg)["error"]?.should be_nil
      end

      from_yaml = t422_snapshot(File.join(root_yaml, "plugins"))
      from_package = t422_snapshot(File.join(root_pkg, "plugins"))
      from_yaml.should eq(from_package)
      from_yaml.keys.should eq(["plugin-exec-gem_plugin.rb"])
      from_yaml["plugin-exec-gem_plugin.rb"].tr("\r\n", "\n").should eq(
        "require_relative '../gems/#{T425_SECOND_FULL_NAME}/lib/rubygems_plugin.rb'\n"
      )

      payload = File.join("gems", T425_SECOND_FULL_NAME, "lib", "rubygems_plugin.rb")
      File.read(File.join(root_yaml, payload)).should eq(File.read(File.join(root_pkg, payload)))
      File.read(File.join(root_yaml, payload)).should eq("Gem::Specification.new\n")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

# task-427 (`M9 L177` slice S3): `build_extension` was the last install-side op
# that still opened the `.gem` (`server.rb` `Gem::Package.new(...).spec`). Seed
# it from the same install-plan metadata `generate_bin_stubs` (task-422) and
# `generate_plugins` (task-425) already reuse. The fixture is the checked-in
# `ext-jobs-demo-1.0.0.gem` from `fixtures/differential/install-ext-jobs`: its
# payload (`ext/ext_jobs_demo/extconf.rb` plus the C source) really compiles, so
# the two seed paths can be compared on the produced artifact, not only on the
# read counters.
private T427_EXT_GEM = File.expand_path(
  "../fixtures/differential/install-ext-jobs/extra/vendor/cache/ext-jobs-demo-1.0.0.gem",
  __DIR__
)
private T427_EXT_FULL_NAME = "ext-jobs-demo-1.0.0"

# The install pipeline publishes the extracted payload before it calls the
# bridge (`installer.cr` renames the staged gem dir into `gems/<full_name>`), so
# the op only needs the tree on disk. Staging happens outside `t422_with_probe`
# on purpose: the probe injects into the bridge process, not this one.
private def t427_stage_gem(gem_file : String, install_root : String, full_name : String) : String
  gem_dir = File.join(install_root, "gems", full_name)
  FileUtils.mkdir_p(gem_dir)
  script = "require 'rubygems/package'; require 'fileutils'; Gem::Package.new(ARGV[0]).extract_files(ARGV[1])"
  status = Process.run("ruby", ["-e", script, gem_file, gem_dir],
    output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  status.success?.should be_true, "could not stage #{gem_file}"
  gem_dir
end

# Same anti-false-green trick as `t422_generate`/`t425_generate_plugins`: the
# parent commit's `Client#build_extension` has 8 parameters, this slice adds the
# optional ninth. Pick the call shape that compiles on the client actually
# present so the yaml case reds on its assertion, not on compilation.
private def t427_build_extension(client : Celerite::Bridge::Client, gem_dir : String,
                                 destination : String, name : String, gem_file : String,
                                 metadata_yaml : String?) : JSON::Any
  {% if Celerite::Bridge::Client.methods.any? { |m| m.name == "build_extension" && m.args.size >= 9 } %}
    client.build_extension(gem_dir, destination, name, gem_file, metadata_yaml: metadata_yaml)
  {% else %}
    client.build_extension(gem_dir, destination, name, gem_file)
  {% end %}
end

# Relative path -> SHA-256 of every shared object under `destination`. The
# caller-provided destination mirrors `extensions/<platform>/<abi>/<full_name>`
# without pinning this host's platform string.
private def t427_shared_object_digests(destination : String) : Hash(String, String)
  digests = {} of String => String
  # Crystal's `Dir.glob` does not recurse across the backslash separators that
  # `File.join` produces on Windows, so normalize to "/" before globbing.
  base = destination.tr("\\", "/").rstrip("/")
  # `File.join` re-introduces "\" on Windows (and does not rewrite existing "/"
  # segments), so concatenate the pattern explicitly: a mixed pattern matches
  # nothing.
  Dir.glob("#{base}/**/*.so").each do |path|
    digests[path.tr("\\", "/").sub(base, "")] = Digest::SHA256.hexdigest(File.read(path))
  end
  digests
end

describe "task-427 build_extension single read (M9 L177 S3)" do
  it "reuses metadata_yaml and performs zero package reads" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s3", "spec")
    Dir.mkdir_p(dir)
    begin
      log = File.join(dir, "reads.log")
      gem_file = T427_EXT_GEM
      File.exists?(gem_file).should be_true
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      install_root = File.join(dir, "install")
      gem_dir = t427_stage_gem(gem_file, install_root, T427_EXT_FULL_NAME)
      destination = File.join(install_root, "extensions", "probe-platform", "probe-abi", T427_EXT_FULL_NAME)

      result = nil
      t422_with_probe(log) do |client|
        result = t427_build_extension(client, gem_dir, destination, "ext-jobs-demo", gem_file, yaml)
      end
      result.not_nil!["error"]?.should be_nil
      result.not_nil!["built"].as_a.map(&.as_s).should eq(["ext/ext_jobs_demo/extconf.rb"])
      File.exists?(File.join(destination, "gem.build_complete")).should be_true
      File.exists?(File.join(destination, "gem_make.out")).should be_true
      t427_shared_object_digests(destination).keys.size.should eq(1)

      # The bridge process answers exactly one `build_extension` request, so the
      # whole log is this op site's tally (the probe records the issuing
      # `server.rb:<line>`, never the method name, so it cannot be filtered by
      # op): the site count goes 1/1 -> 0/0 when the yaml is handed over.
      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(0), "metadata_yaml path verified the package: #{reads.inspect}"
      reads["open"].should eq(0), "metadata_yaml path opened the package: #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "without metadata_yaml the control still verifies exactly once" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s3-control", "spec")
    Dir.mkdir_p(dir)
    begin
      log = File.join(dir, "reads.log")
      gem_file = T427_EXT_GEM
      install_root = File.join(dir, "install")
      gem_dir = t427_stage_gem(gem_file, install_root, T427_EXT_FULL_NAME)
      destination = File.join(install_root, "extensions", "probe-platform", "probe-abi", T427_EXT_FULL_NAME)

      result = nil
      t422_with_probe(log) do |client|
        result = client.build_extension(gem_dir, destination, "ext-jobs-demo", gem_file)
      end
      result.not_nil!["error"]?.should be_nil
      File.exists?(File.join(destination, "gem.build_complete")).should be_true

      reads = t422_reads(log, gem_file)
      reads["verify"].should eq(1), "control path must read the package once: #{reads.inspect}"
      reads["open"].should be >= 1, "control path never opened the package (probe not active): #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "produces a byte-identical extension on both seed paths" do
    pending! "ruby not available" unless t422_ruby_available?
    dir = File.tempname("m9-l177-s3-bytes", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = T427_EXT_GEM
      yaml = Celerite::GemPackage.read_metadata(gem_file).metadata_yaml
      yaml.should_not be_nil

      root_yaml = File.join(dir, "from_yaml")
      gem_dir_yaml = t427_stage_gem(gem_file, root_yaml, T427_EXT_FULL_NAME)
      dest_yaml = File.join(root_yaml, "extensions", "probe-platform", "probe-abi", T427_EXT_FULL_NAME)
      t422_with_probe(File.join(dir, "from_yaml.log")) do |client|
        t427_build_extension(client, gem_dir_yaml, dest_yaml, "ext-jobs-demo", gem_file, yaml)["error"]?.should be_nil
      end

      root_pkg = File.join(dir, "from_package")
      gem_dir_pkg = t427_stage_gem(gem_file, root_pkg, T427_EXT_FULL_NAME)
      dest_pkg = File.join(root_pkg, "extensions", "probe-platform", "probe-abi", T427_EXT_FULL_NAME)
      t422_with_probe(File.join(dir, "from_package.log")) do |client|
        client.build_extension(gem_dir_pkg, dest_pkg, "ext-jobs-demo", gem_file)["error"]?.should be_nil
      end

      # `gem_make.out` embeds compiler output and timestamps, so byte equality is
      # asserted on the compiled object only; the markers are compared for
      # existence, exactly as the installer consumes them (`gem.build_complete`
      # gates `extension_build_needed?`).
      from_yaml = t427_shared_object_digests(dest_yaml)
      from_package = t427_shared_object_digests(dest_pkg)
      # GCC/Clang embed the build directory in the object on POSIX; the two
      # seed paths cannot be byte-identical there. The invariant is that both
      # paths compile the same artifact set from the same single read.
      {% if flag?(:win32) %}
        from_yaml.should eq(from_package)
      {% else %}
        from_yaml.keys.should eq(from_package.keys)
      {% end %}
      from_yaml.keys.size.should eq(1)
      from_yaml.keys.first.should end_with("ext_jobs_demo/ext_jobs_demo.so")
      File.exists?(File.join(dest_yaml, "gem.build_complete")).should be_true
      File.exists?(File.join(dest_pkg, "gem.build_complete")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
