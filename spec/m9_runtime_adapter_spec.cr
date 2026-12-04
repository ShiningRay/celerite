require "./spec_helper"

# M9 / task-420: `CELERITE_RUNTIME=manifest` opt-in runtime path.
#
# Everything here drives the real CLI binary, the real Ruby, and a real install
# tree written by `celerite install`: no fake bridge and no in-process
# `CLI.run` shortcut, because the contract under test is the child environment
# (`RUBYOPT`/`RUBYLIB`/`BUNDLER_SETUP`) that only exists across a process
# boundary.
private RUNTIME_SPEC_ROOT = File.expand_path("../.tmp-t420", __DIR__)
private RUNTIME_FIXTURE   = File.expand_path("../fixtures/differential/runtime-manifest-app", __DIR__)

# Same probe for the manifest path and the Bundler control: the contrast
# between the two runs is what proves the positive case is not a no-op.
private RUNTIME_PROBE = <<-RUBY
  puts "bundler=\#{defined?(Bundler) ? "defined" : "nil"}"
  puts "bundler_features=\#{$LOADED_FEATURES.any? { |f| f.tr("\\\\", "/").include?("/bundler") } ? "yes" : "no"}"
  puts "loaded=\#{Gem.loaded_specs.key?("foo") ? "yes" : "no"}"
  puts "loadpath=\#{$LOAD_PATH.any? { |p| p.tr("\\\\", "/").end_with?("/gems/foo-0.1.0/lib") } ? "yes" : "no"}"
  puts "bundler_setup=\#{ENV["BUNDLER_SETUP"] ? "set" : "nil"}"
  puts "celerite_root=\#{ENV["CELERITE_RUNTIME_ROOT"] ? "set" : "nil"}"
  RUBY

# Scope probe (task-432): `bundle exec` and the manifest adapter must agree on
# the lock-covered gem set and on the installed `$LOAD_PATH` entries, while the
# gem dropped from the Gemfile stays unavailable to both. `ARGV[0]` is the
# install root so both runs filter the same prefix.
private RUNTIME_SCOPE_PROBE = <<-RUBY
  root = File.expand_path(ARGV[0].to_s).tr("\\\\", "/")
  begin
    require "bar"
    bar = "present"
  rescue LoadError
    bar = "absent"
  end
  lock = []
  File.foreach(File.expand_path("Gemfile.lock", __dir__)) do |line|
    next unless line.start_with?("    ") && line.strip.include?("(")
    lock << line.strip.split(" ", 2).first.to_s
  end
  lock.uniq!
  lock.sort!
  loaded = lock.select { |name| Gem.loaded_specs.key?(name) }
  paths = $LOAD_PATH.select do |path|
    path.tr("\\\\", "/").start_with?("\#{root}/") && path.tr("\\\\", "/").include?("/gems/")
  end
  puts "bar=\#{bar}"
  puts "loaded=\#{loaded.join(",")}"
  puts "loadpath=\#{paths.map { |path| path.tr("\\\\", "/") }.uniq.sort.join(",")}"
  RUBY

private def runtime_bin : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]? || File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(candidate) ? candidate : nil
end

private def runtime_baseline_bin : String?
  candidate = ENV["CELERITE_RUNTIME_BASELINE_BINARY"]? || File.expand_path("../bin/celerite.baseline.exe", __DIR__)
  File.file?(candidate) ? candidate : nil
end

# `.upstream-specs/` is machine-local, so the checkout level is the first
# candidate; a worktree falls back to the common git dir. Never guess with the
# machine's own Bundler.
private def runtime_reference_lib : String
  if value = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
    return value unless value.empty?
  end

  candidates = [File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)]
  output = IO::Memory.new
  status = Process.run(
    "git",
    ["-C", __DIR__, "rev-parse", "--path-format=absolute", "--git-common-dir"],
    output: output,
    error: Process::Redirect::Close,
  )
  if status.success?
    common = output.to_s.strip
    candidates << File.join(File.dirname(common), ".upstream-specs", "v4.0.24", "bundler", "lib") unless common.empty?
  end

  candidates.each do |candidate|
    return candidate if File.directory?(candidate)
  end
  ""
end

private def runtime_reference_bundle : String?
  bundler_lib = runtime_reference_lib
  return nil if bundler_lib.empty?
  candidate = File.expand_path("../exe/bundle", bundler_lib)
  File.file?(candidate) ? candidate : nil
end

private def runtime_run(bin : String, args : Array(String), app : String) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: app, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

# Isolates every variable the CLI or Bundler could inherit from the developer
# shell; the suite's `around_each` restores them afterwards.
private def runtime_with_environment(app : String, &) : Nil
  keys = %w(
    HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
    BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG BUNDLE_CONFIG
    BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN BUNDLE_DEPLOYMENT
    BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
    RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
    CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB CELERITE_REFERENCE_BUNDLER_VERSION
    CELERITE_PROFILE_BUNDLER_VERSION CELERITE_RUNTIME CELERITE_RUNTIME_ROOT
    CELERITE_RUNTIME_MANIFEST CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
    CELERITE_RUNTIME_ADAPTER
  )
  previous = keys.to_h { |key| {key, ENV[key]?} }
  begin
    keys.each { |key| ENV.delete(key) }
    home = File.join(app, "home")
    gem_home = File.join(app, "gem_home")
    tmp = File.join(app, "tmp")
    Dir.mkdir_p(home)
    Dir.mkdir_p(gem_home)
    Dir.mkdir_p(tmp)
    ENV["HOME"] = home
    ENV["USERPROFILE"] = home
    ENV["GEM_HOME"] = gem_home
    ENV["GEM_PATH"] = gem_home
    ENV["TMP"] = tmp
    ENV["TEMP"] = tmp
    ENV["TMPDIR"] = tmp
    ENV["BUNDLE_PATH"] = File.join(app, "bundle")
    ENV["BUNDLE_USER_HOME"] = home
    ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = "4.0.24"
    reference = runtime_reference_lib
    ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference unless reference.empty?
    yield app
  ensure
    keys.each do |key|
      if value = previous[key]?
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def runtime_manifest_path(root : String) : String
  ruby_root = File.join(root, "bundle", "ruby")
  # `Dir.glob` skips path components that begin with a dot, and the staged app
  # lives under `.tmp-t420`, so enumerate explicitly instead.
  if File.directory?(ruby_root)
    Dir.children(ruby_root).each do |entry|
      candidate = File.join(ruby_root, entry, Celerite::RuntimeManifest::FILENAME)
      return candidate if File.file?(candidate)
    end
  end
  File.join(ruby_root, "missing", Celerite::RuntimeManifest::FILENAME)
end

# Stages the fixture once per example under a repository-relative directory
# (the sandboxed child process may not be able to write the OS temp directory),
# substitutes the local gem-index URL, and runs `celerite install`.
private def runtime_install_app(label : String, gemfile_contents : String? = nil, &) : Nil
  bin = runtime_bin
  pending!("bin/celerite.exe is not built (shards build)") unless bin

  root = File.join(RUNTIME_SPEC_ROOT, "#{label}-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  begin
    FileUtils.cp_r(File.join(RUNTIME_FIXTURE, "gem-repo"), File.join(root, "gem-repo"))
    File.write(File.join(root, "app.rb"), File.read(File.join(RUNTIME_FIXTURE, "app.rb")))
    gemfile = gemfile_contents || File.read(File.join(RUNTIME_FIXTURE, "Gemfile"))
    File.write(File.join(root, "Gemfile"), gemfile.gsub("file:///__INDEX__", file_source_url(File.join(root, "gem-repo"))))
    File.write(File.join(root, "probe.rb"), RUNTIME_PROBE)

    runtime_with_environment(root) do
      code, stdout, stderr = runtime_run(bin, ["install"], root)
      code.should eq(0), "celerite install failed: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      manifest = runtime_manifest_path(root)
      File.file?(manifest).should be_true,
        "celerite install wrote no #{Celerite::RuntimeManifest::FILENAME} below #{root}; " \
        "stdout=#{stdout.inspect} stderr=#{stderr.inspect} entries=#{Dir.children(root)}"
      yield bin, root
    end
  ensure
    FileUtils.rm_rf(root)
  end
end

# `full_name`s recorded by the manifest below `app`.
private def runtime_manifest_full_names(app : String) : Array(String)
  data = JSON.parse(File.read(runtime_manifest_path(app)))
  data["gems"].as_a.map { |gem| gem["full_name"].as_s }
end

private def runtime_probe_lines(stdout : String) : Hash(String, String)
  stdout.lines.each_with_object({} of String => String) do |line, values|
    key, value = line.split("=", 2)
    values[key] = value.to_s unless key.nil? || value.nil?
  end
end

describe "M9 runtime adapter (task-420)" do
  it "activates manifest gems without loading bundler/setup, and the control run does load Bundler" do
    runtime_install_app("positive") do |bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "manifest-mode exec failed: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["bundler"].should eq("nil"), "Bundler was defined under CELERITE_RUNTIME=manifest: #{evidence}"
      lines["bundler_features"].should eq("no"), "a /bundler feature was loaded: #{evidence}"
      lines["loaded"].should eq("yes"), "Gem.loaded_specs lacks the manifest gem: #{evidence}"
      lines["loadpath"].should eq("yes"), "$LOAD_PATH lacks the manifest gem require_path: #{evidence}"
      lines["bundler_setup"].should eq("nil"), "BUNDLER_SETUP leaked into the manifest run: #{evidence}"
      lines["celerite_root"].should eq("set"), "CELERITE_RUNTIME_ROOT was not injected: #{evidence}"

      # Same install tree and probe, historical environment: Bundler must win.
      ENV.delete("CELERITE_RUNTIME")
      control_code, control_stdout, control_stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      control_evidence = "status=#{control_code} stdout=#{control_stdout.inspect} stderr=#{control_stderr.inspect}"
      control_code.should eq(0), "control exec failed: #{control_evidence}"
      control = runtime_probe_lines(control_stdout)
      (control["bundler"] == "defined" || control["bundler_features"] == "yes").should be_true,
        "the control run proves nothing: it also avoided Bundler: #{control_evidence}"

      # Default path is unchanged: RUBYOPT still carries the reference setup.
      default_code, default_stdout, default_stderr = runtime_run(bin, ["exec", "ruby", "-e", "print ENV['RUBYOPT']"], app)
      default_evidence = "status=#{default_code} stdout=#{default_stdout.inspect} stderr=#{default_stderr.inspect}"
      default_code.should eq(0), "default exec failed: #{default_evidence}"
      default_stdout.should contain("/bundler/setup"), "default RUBYOPT lost the bundler/setup entry: #{default_evidence}"
      default_stdout.should_not contain("assets/runtime/setup.rb"), "default RUBYOPT gained the adapter: #{default_evidence}"

      # Manifest mode swaps exactly that entry for the adapter.
      ENV["CELERITE_RUNTIME"] = "manifest"
      manifest_code, manifest_stdout, manifest_stderr = runtime_run(bin, ["exec", "ruby", "-e", "print ENV['RUBYOPT']"], app)
      manifest_evidence = "status=#{manifest_code} stdout=#{manifest_stdout.inspect} stderr=#{manifest_stderr.inspect}"
      manifest_code.should eq(0), "manifest-mode RUBYOPT probe failed: #{manifest_evidence}"
      manifest_stdout.should contain("assets/runtime/setup.rb"), "RUBYOPT lacks the adapter: #{manifest_evidence}"
      manifest_stdout.should_not contain("/bundler/setup"), "RUBYOPT still references bundler/setup: #{manifest_evidence}"
    end
  end

  it "rejects missing, corrupt, and mismatched manifests and failed requires without falling back to Bundler" do
    runtime_install_app("reject") do |bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"
      manifest_path = runtime_manifest_path(app)
      original = File.read(manifest_path)

      missing_code, missing_stdout, missing_stderr = begin
        File.delete(manifest_path)
        runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      end
      missing_code.should_not eq(0), "a missing manifest was accepted: stdout=#{missing_stdout.inspect}"
      missing_stderr.should contain("celerite runtime"), "missing manifest error is missing its prefix: #{missing_stderr.inspect}"
      missing_stderr.should contain("cannot read runtime manifest"), "missing manifest error lacks the reason: #{missing_stderr.inspect}"

      File.write(manifest_path, "{not json")
      corrupt_code, _, corrupt_stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      corrupt_code.should_not eq(0), "a corrupt manifest was accepted"
      corrupt_stderr.should contain("invalid runtime manifest JSON"), "corrupt manifest error lacks the parse reason: #{corrupt_stderr.inspect}"

      data = JSON.parse(original).as_h
      data["install_root"] = JSON::Any.new(File.expand_path(File.join(app, "other-root")))
      File.write(manifest_path, data.to_json)
      mismatch_code, _, mismatch_stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      mismatch_code.should_not eq(0), "an install_root mismatch was accepted"
      mismatch_stderr.should contain("install_root mismatch"), "mismatch error lacks the reason: #{mismatch_stderr.inspect}"

      File.write(manifest_path, original)
      ENV["CELERITE_RUNTIME_REQUIRE"] = "no_such_feature_task_420"
      require_code, _, require_stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      require_code.should_not eq(0), "CELERITE_RUNTIME_REQUIRE ignored a missing feature"
      require_stderr.should contain("cannot require no_such_feature_task_420"),
        "require failure lacks the reason: #{require_stderr.inspect}"
    end
  end

  it "matches `bundle exec ruby app.rb` byte for byte when the manifest path is active" do
    runtime_install_app("differential") do |bin, app|
      bundle_exe = runtime_reference_bundle
      pending!("reference bundle 4.0.24 executable is not available") if bundle_exe.nil?

      reference_code, reference_stdout, reference_stderr =
        runtime_run("ruby", [bundle_exe.not_nil!, "exec", "ruby", "app.rb"], app)
      reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
      reference_code.should eq(0), "reference bundle exec failed: #{reference_evidence}"
      reference_stdout.strip.should eq("0.1.0"), "fixture app output changed: #{reference_evidence}"

      ENV["CELERITE_RUNTIME"] = "manifest"
      manifest_code, manifest_stdout, manifest_stderr = runtime_run(bin, ["exec", "ruby", "app.rb"], app)
      manifest_evidence = "status=#{manifest_code} stdout=#{manifest_stdout.inspect} stderr=#{manifest_stderr.inspect}"
      manifest_code.should eq(reference_code), "exit code differs from bundle exec: #{manifest_evidence} vs #{reference_evidence}"
      manifest_stdout.should eq(reference_stdout), "stdout differs from bundle exec: #{manifest_evidence} vs #{reference_evidence}"
    end
  end

  # task-432: the adapter must activate exactly the gems the *current* lock
  # covers. Step (b) drops `bar` from the Gemfile but keeps it in the
  # cumulative manifest, so only an implementation that honours the lock scope
  # can keep `require "bar"` failing.
  it "activates only the current lock's gems and ignores manifest leftovers from earlier installs" do
    foo_and_bar = "source \"file:///__INDEX__\"\n\ngem \"foo\", \"0.1.0\"\ngem \"bar\", \"0.1.0\"\n"
    runtime_install_app("scope", foo_and_bar) do |bin, app|
      lock_path = File.join(app, "Gemfile.lock")
      manifest_path = runtime_manifest_path(app)
      install_root = File.dirname(manifest_path)
      File.write(File.join(app, "scope_probe.rb"), RUNTIME_SCOPE_PROBE)

      # (a) the first install locks and publishes both fixtures.
      first_lock = File.read(lock_path)
      first_lock.should contain("bar (0.1.0)"), "first install did not lock bar: #{first_lock}"
      runtime_manifest_full_names(app).should contain("bar-0.1.0"),
        "first install did not publish bar to the manifest"

      # (b) dropping bar from the Gemfile must shrink the lock, not the manifest.
      only_foo = "source \"#{file_source_url(File.join(app, "gem-repo"))}\"\n\ngem \"foo\", \"0.1.0\"\n"
      File.write(File.join(app, "Gemfile"), only_foo)
      reinstall_code, reinstall_stdout, reinstall_stderr = runtime_run(bin, ["install"], app)
      reinstall_evidence = "status=#{reinstall_code} stdout=#{reinstall_stdout.inspect} stderr=#{reinstall_stderr.inspect}"
      reinstall_code.should eq(0), "second install failed: #{reinstall_evidence}"
      File.read(lock_path).should_not contain("bar"), "the lock still lists bar: #{File.read(lock_path)}"
      runtime_manifest_full_names(app).should contain("bar-0.1.0"),
        "the manifest lost bar, so the scope assertion below would be vacuous"

      # (c) the Bundler reference cannot require the unlocked gem.
      bundle_exe = runtime_reference_bundle
      pending!("reference bundle 4.0.24 executable is not available") if bundle_exe.nil?
      reference_code, reference_stdout, reference_stderr =
        runtime_run("ruby", [bundle_exe.not_nil!, "exec", "ruby", "scope_probe.rb", install_root], app)
      reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
      reference_code.should eq(0), "reference bundle exec failed: #{reference_evidence}"
      reference_lines = runtime_probe_lines(reference_stdout)
      reference_lines["bar"].should eq("absent"), "the reference activated bar: #{reference_evidence}"
      reference_lines["loaded"].should eq("foo"), "unexpected lock gems loaded by the reference: #{reference_evidence}"
      reference_lines["loadpath"].should contain("/gems/foo-0.1.0/lib"),
        "the reference loaded no installed foo require path: #{reference_evidence}"

      # (d) the manifest adapter must match that exactly (stdout byte for byte).
      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "scope_probe.rb", install_root], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(reference_code), "exit code differs from bundle exec: #{evidence} vs #{reference_evidence}"
      stdout.should eq(reference_stdout), "stdout differs from bundle exec: #{evidence} vs #{reference_evidence}"
      lines = runtime_probe_lines(stdout)
      lines["bar"].should eq("absent"), "the adapter activated a gem outside the lock: #{evidence}"
      lines["loaded"].should eq(reference_lines["loaded"]),
        "loaded lock-gem set differs from the reference: #{evidence} vs #{reference_evidence}"
      lines["loadpath"].should eq(reference_lines["loadpath"]),
        "installed $LOAD_PATH set differs from the reference: #{evidence} vs #{reference_evidence}"
      lines["loadpath"].should contain("/gems/foo-0.1.0/lib"),
        "the adapter loaded no installed foo require path: #{evidence}"
    end
  end

  it "turns red when the adapter injection is absent (parent-commit binary control)" do
    baseline = runtime_baseline_bin
    pending!("bin/celerite.baseline.exe is not available for the red control") if baseline.nil?

    runtime_install_app("red-control") do |_bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(baseline.not_nil!, ["exec", "ruby", "probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "baseline exec failed: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["bundler"].should eq("defined"), "the parent-commit binary already avoided Bundler (stale control binary?): #{evidence}"
      lines["bundler_features"].should eq("yes"), "the parent-commit binary loaded no /bundler feature: #{evidence}"
    end
  end
end
