require "./spec_helper"
require "../src/celerite/bridge/client"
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
