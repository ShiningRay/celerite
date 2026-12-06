require "./spec_helper"

# task-525: the default (unset) `CELERITE_RUNTIME` path now prefers the
# manifest adapter and falls back to the reference `-rbundler/setup` injection
# whenever any gate vetoes the adapter. `CELERITE_RUNTIME=reference` is the
# unconditional escape hatch (D20).
#
# These four examples pin the externally visible contract end to end: the real
# CLI binary, a real install tree written by `celerite install`, and a real Ruby
# child. E1/E2 identify the active runtime by RUBYOPT and by `$LOADED_FEATURES`
# (the adapter can define a `Bundler` shim, so the feature list is the proof);
# E3 is the R5 space guard (`-r<path with a space>` is split by Ruby into
# `invalid switch in RUBYOPT: -s`); E4 keeps the no-lock fallback and the forced
# mode's exit 5 unchanged.
private DEFAULT_PATH_ROOT    = File.expand_path("../.tmp-t525", __DIR__)
private DEFAULT_PATH_FIXTURE = File.expand_path("../fixtures/differential/runtime-manifest-app", __DIR__)
private DEFAULT_PATH_ADAPTER = File.expand_path("../assets/runtime/setup.rb", __DIR__)

private DEFAULT_PATH_PROBE = <<-RUBY
  puts "runtime=\#{ENV["CELERITE_RUNTIME"].inspect}"
  puts "rubyopt=\#{ENV["RUBYOPT"].inspect}"
  puts "rubylib=\#{ENV["RUBYLIB"].inspect}"
  puts "bundler_setup=\#{ENV["BUNDLER_SETUP"] ? "set" : "nil"}"
  puts "setup_loaded=\#{$LOADED_FEATURES.any? { |f| f.tr("\\\\", "/").end_with?("/bundler/setup.rb") } ? "yes" : "no"}"
  puts "adapter_loaded=\#{$LOADED_FEATURES.any? { |f| f.tr("\\\\", "/").include?("assets/runtime/setup.rb") } ? "yes" : "no"}"
  require "foo"
  puts "foo=\#{Foo::VERSION}"
  RUBY

private def default_path_bin : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]? || File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(candidate) ? candidate : nil
end

# `.upstream-specs/` is machine-local, so the checkout level is the first
# candidate; a worktree falls back to the common git dir. Never guess with the
# machine's own Bundler.
private def default_path_reference_lib : String
  if value = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
    return value unless value.empty?
  end

  candidates = [File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)]
  output = IO::Memory.new
  status = Process.run("git", ["-C", __DIR__, "rev-parse", "--path-format=absolute", "--git-common-dir"],
    output: output, error: Process::Redirect::Close)
  if status.success?
    common = output.to_s.strip
    candidates << File.join(File.dirname(common), ".upstream-specs", "v4.0.24", "bundler", "lib") unless common.empty?
  end

  candidates.each do |candidate|
    return candidate if File.directory?(candidate)
  end
  ""
end

private def default_path_with_environment(app : String, bundle_subdir : String = "bundle", &) : Nil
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
    ENV["BUNDLE_PATH"] = File.join(app, bundle_subdir)
    ENV["BUNDLE_USER_HOME"] = home
    ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = "4.0.24"
    reference = default_path_reference_lib
    ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference unless reference.empty?
    yield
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

private def default_path_run(bin : String, args : Array(String), app : String) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: app, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

private def default_path_manifest_path(bundle_path : String) : String
  ruby_root = File.join(bundle_path, "ruby")
  # `Dir.glob` skips path components that begin with a dot, and the staged app
  # lives under `.tmp-t525`, so enumerate explicitly instead.
  if File.directory?(ruby_root)
    Dir.children(ruby_root).each do |entry|
      candidate = File.join(ruby_root, entry, Celerite::RuntimeManifest::FILENAME)
      return candidate if File.file?(candidate)
    end
  end
  File.join(ruby_root, "missing", Celerite::RuntimeManifest::FILENAME)
end

# Stages the fixture once per example under a repository-relative directory
# (the sandboxed child may not be able to write the OS temp directory), then
# runs `celerite install`. `root_name` lets E3 place the whole install root at a
# path containing a space.
private def default_path_stage(label : String, root_name : String? = nil,
                               install_args : Array(String) = ["install"],
                               bundle_subdir : String = "bundle",
                               spaced_bundle_path : Bool = false, &) : Nil
  bin = default_path_bin
  fail("m9 default path spec needs bin/celerite.exe or CELERITE_RUNTIME_TEST_BINARY") unless bin

  root = File.join(DEFAULT_PATH_ROOT, root_name || "#{label}-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  begin
    FileUtils.cp_r(File.join(DEFAULT_PATH_FIXTURE, "."), root)
    # E3 needs a spaced install root and a spaced BUNDLE_PATH, but the local
    # `file://` gem index URL is parsed by the reference Bundler stack and a
    # space in it is rejected (`bad Gem::URI ...`). Keep the gem-repo copy at a
    # space-free path in that case and point the Gemfile at it.
    gem_repo = if spaced_bundle_path
                 File.join(DEFAULT_PATH_ROOT, "#{label}-gem-repo-#{Process.pid}-#{Random.rand(1_000_000)}")
               else
                 File.join(root, "gem-repo")
               end
    FileUtils.cp_r(File.join(DEFAULT_PATH_FIXTURE, "gem-repo"), gem_repo) if spaced_bundle_path
    body = File.read(File.join(root, "Gemfile"))
    File.write(File.join(root, "Gemfile"),
      body.gsub("file:///__INDEX__", file_source_url(gem_repo)))
    File.write(File.join(root, "probe.rb"), DEFAULT_PATH_PROBE)

    default_path_with_environment(root, bundle_subdir) do
      code, stdout, stderr = default_path_run(bin, install_args, root)
      code.should eq(0), "celerite install failed: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      manifest = default_path_manifest_path(ENV["BUNDLE_PATH"]? || File.join(root, "bundle"))
      File.file?(manifest).should be_true,
        "celerite install wrote no runtime manifest: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      yield bin, root
    end
  ensure
    FileUtils.rm_rf(root)
  end
end

private def default_path_lines(stdout : String) : Hash(String, String)
  stdout.lines.compact_map do |line|
    key, separator, value = line.partition('=')
    next unless separator == "="
    {key, value}
  end.to_h
end

private def default_path_exec(bin : String, app : String, setting : String?,
                              debug : Bool = false) : {Int32, String, String}
  if setting
    ENV["CELERITE_RUNTIME"] = setting
  else
    ENV.delete("CELERITE_RUNTIME")
  end
  if debug
    ENV["CELERITE_RUNTIME_DEBUG"] = "1"
  else
    ENV.delete("CELERITE_RUNTIME_DEBUG")
  end
  default_path_run(bin, ["exec", "ruby", "probe.rb"], app)
end

private def default_path_evidence(code : Int32, stdout : String, stderr : String) : String
  "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
end

describe "M9 default runtime path (task-525)" do
  it "E1: uses the adapter when the project has a lock and a matching manifest" do
    default_path_stage("e1") do |bin, app|
      ENV.delete("CELERITE_RUNTIME")
      code, stdout, stderr = default_path_run(bin, ["exec", "ruby", "probe.rb"], app)
      evidence = default_path_evidence(code, stdout, stderr)
      code.should eq(0), "default exec failed: #{evidence}"
      stderr.should eq(""), "default adapter run wrote to stderr: #{evidence}"

      lines = default_path_lines(stdout)
      # auto-enabled forwards the switch of the runtime it actually activated.
      lines["runtime"].should eq("\"manifest\""), "the default path did not report the active mode: #{evidence}"
      lines["rubyopt"].should contain("assets/runtime/setup.rb"), "default RUBYOPT lacks the adapter: #{evidence}"
      lines["rubyopt"].should_not contain("bundler/setup"), "default RUBYOPT still carries bundler/setup: #{evidence}"
      lines["bundler_setup"].should eq("nil"), "BUNDLER_SETUP leaked into the adapter run: #{evidence}"
      lines["setup_loaded"].should eq("no"), "the adapter run loaded bundler/setup.rb anyway: #{evidence}"
      lines["adapter_loaded"].should eq("yes"), "the adapter was not the feature that bootstrapped the child: #{evidence}"
      lines["foo"].should eq("0.1.0"), "the adapter did not load the manifest gem: #{evidence}"
    end
  end

  it "E2: CELERITE_RUNTIME=reference restores bundler/setup unconditionally" do
    default_path_stage("e2") do |bin, app|
      code, stdout, stderr = default_path_exec(bin, app, "reference")
      evidence = default_path_evidence(code, stdout, stderr)
      code.should eq(0), "reference-mode exec failed: #{evidence}"
      stderr.should eq(""), "reference mode wrote to stderr: #{evidence}"

      lines = default_path_lines(stdout)
      lines["runtime"].should eq("\"reference\""), "reference mode did not reach the child: #{evidence}"
      lines["rubyopt"].should contain("bundler/setup"), "reference RUBYOPT lost bundler/setup: #{evidence}"
      lines["rubyopt"].should_not contain("assets/runtime/setup.rb"), "reference RUBYOPT kept the adapter: #{evidence}"
      lines["bundler_setup"].should eq("set"), "reference mode did not inject BUNDLER_SETUP: #{evidence}"
      lines["setup_loaded"].should eq("yes"), "reference mode did not load bundler/setup.rb: #{evidence}"
      lines["adapter_loaded"].should eq("no"), "reference mode loaded the adapter: #{evidence}"
      lines["foo"].should eq("0.1.0"), "reference mode did not load the manifest gem: #{evidence}"
    end
  end

  it "E3: falls back when the adapter path contains a space, and manifest fails closed" do
    # `file://` URI parsing in the reference Bundler stack rejects a space in
    # the gem index path (`bad Gem::URI ...`), so the local gem index stays at a
    # space-free path and only the install root / BUNDLE_PATH / adapter `-r`
    # payload live under a spaced directory.
    default_path_stage("e3", root_name: "cel space probe-#{Process.pid}-#{Random.rand(1_000_000)}",
      bundle_subdir: "cel space bundle", spaced_bundle_path: true) do |bin, app|
      app.should contain("cel space probe"), "E3 did not stage the install root under a spaced path: #{app}"

      # R5 is about the `-r` argument itself, so the adapter is copied to a
      # spaced path and selected through the documented override. The install
      # root above is spaced as well, so both the tree and the `-r` payload are
      # covered by the same run.
      adapter_dir = File.join(app, "cel space adapter")
      Dir.mkdir_p(adapter_dir)
      spaced_adapter = File.join(adapter_dir, "setup.rb")
      FileUtils.cp(DEFAULT_PATH_ADAPTER, spaced_adapter)
      ENV["CELERITE_RUNTIME_ADAPTER"] = spaced_adapter

      code, stdout, stderr = default_path_exec(bin, app, nil, debug: true)
      evidence = default_path_evidence(code, stdout, stderr)
      code.should eq(0), "the spaced adapter path aborted the default path: #{evidence}"
      stderr.should contain("celerite-runtime: auto fallback (adapter-path-space)"),
        "the default path did not name the space guard's reason: #{evidence}"

      lines = default_path_lines(stdout)
      lines["runtime"].should eq("nil"), "the fallback leaked the auto switch: #{evidence}"
      lines["rubyopt"].should contain("bundler/setup"), "the fallback did not take the reference runtime: #{evidence}"
      lines["rubyopt"].should_not contain("cel space adapter"), "the fallback still passed the spaced adapter to Ruby: #{evidence}"
      lines["bundler_setup"].should eq("set"), "the fallback did not inject BUNDLER_SETUP: #{evidence}"
      lines["adapter_loaded"].should eq("no"), "the spaced adapter was loaded anyway: #{evidence}"
      lines["foo"].should eq("0.1.0"), "the fallback did not run the command: #{evidence}"

      ENV.delete("CELERITE_RUNTIME_DEBUG")
      manifest_code, manifest_stdout, manifest_stderr = default_path_exec(bin, app, "manifest")
      manifest_evidence = default_path_evidence(manifest_code, manifest_stdout, manifest_stderr)
      manifest_code.should_not eq(0), "manifest mode accepted a spaced adapter path: #{manifest_evidence}"
      manifest_stderr.should contain("adapter-path-space"),
        "manifest mode did not report the space guard's reason: #{manifest_evidence}"
      manifest_stderr.should_not contain("invalid switch in RUBYOPT"),
        "the child crashed instead of failing closed before spawn: #{manifest_evidence}"
      manifest_stdout.should eq(""), "manifest mode still spawned the child: #{manifest_evidence}"
    end
  end

  it "E4: falls back without a lock, while manifest still exits 5" do
    default_path_stage("e4", install_args: ["install", "--no-lock"]) do |bin, app|
      File.file?(File.join(app, "Gemfile.lock")).should be_false, "install --no-lock wrote a lockfile"

      # Forced mode first: an exec on the reference runtime may let Bundler
      # materialize the missing lock, which would silently heal the fixture
      # before the fallback assertion below.
      manifest_code, manifest_stdout, manifest_stderr = default_path_exec(bin, app, "manifest")
      manifest_evidence = default_path_evidence(manifest_code, manifest_stdout, manifest_stderr)
      manifest_code.should eq(5), "manifest mode without a lock must exit 5: #{manifest_evidence}"
      manifest_stderr.should contain("requires a Gemfile.lock"),
        "manifest mode without a lock reported the wrong reason: #{manifest_evidence}"

      code, stdout, stderr = default_path_exec(bin, app, nil, debug: true)
      evidence = default_path_evidence(code, stdout, stderr)
      code.should eq(0), "the no-lock default path failed: #{evidence}"
      stderr.should contain("celerite-runtime: auto fallback (no Gemfile.lock)"),
        "the no-lock default path did not name its reason: #{evidence}"

      lines = default_path_lines(stdout)
      lines["runtime"].should eq("nil"), "the fallback leaked the auto switch: #{evidence}"
      lines["rubyopt"].should contain("bundler/setup"), "the no-lock fallback did not take the reference runtime: #{evidence}"
      lines["rubyopt"].should_not contain("assets/runtime/setup.rb"), "the no-lock fallback took the adapter: #{evidence}"
      lines["bundler_setup"].should eq("set"), "the no-lock fallback did not inject BUNDLER_SETUP: #{evidence}"
      lines["setup_loaded"].should eq("yes"), "the no-lock fallback did not load bundler/setup.rb: #{evidence}"
      lines["foo"].should eq("0.1.0"), "the no-lock fallback did not run the command: #{evidence}"
    end
  end
end
