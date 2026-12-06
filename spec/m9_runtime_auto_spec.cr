require "./spec_helper"

# task-500: `CELERITE_RUNTIME=auto` is a fail-closed gate in front of the
# task-420 manifest adapter. It may only take the manifest path when the lock,
# the scope, the manifest digest and every manifest entry agree; anything else
# must behave exactly like the unset default path and report why through
# `CELERITE_RUNTIME_DEBUG=1`.
private AUTO_SPEC_ROOT = File.expand_path("../.tmp-t500-spec", __DIR__)
private AUTO_FIXTURE   = File.expand_path("../fixtures/differential/runtime-manifest-app", __DIR__)

private AUTO_PROBE = <<-RUBY
  puts "runtime=\#{ENV["CELERITE_RUNTIME"].inspect}"
  puts "rubyopt=\#{ENV["RUBYOPT"].inspect}"
  puts "rubylib=\#{ENV["RUBYLIB"].inspect}"
  puts "bundler_setup=\#{ENV["BUNDLER_SETUP"].inspect}"
  puts "bundle_bin_path=\#{ENV["BUNDLE_BIN_PATH"].inspect}"
  puts "scope=\#{ENV["CELERITE_RUNTIME_SCOPE"].inspect}"
  puts "root=\#{ENV["CELERITE_RUNTIME_ROOT"].inspect}"
  require "foo"
  puts "foo=\#{Foo::VERSION}"
  RUBY

private def auto_bin : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]? || File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(candidate) ? candidate : nil
end

private def auto_reference_lib : String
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

private def auto_with_environment(app : String, &) : Nil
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
    reference = auto_reference_lib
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

private def auto_run(bin : String, args : Array(String), app : String) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: app, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

private def auto_manifest_path(root : String) : String
  ruby_root = File.join(root, "bundle", "ruby")
  if File.directory?(ruby_root)
    Dir.children(ruby_root).each do |entry|
      candidate = File.join(ruby_root, entry, ".celerite-runtime-manifest.json")
      return candidate if File.file?(candidate)
    end
  end
  File.join(ruby_root, "missing", ".celerite-runtime-manifest.json")
end

private def auto_stage(label : String, gemfile : String? = nil,
                       install_args : Array(String) = ["install"], &) : Nil
  bin = auto_bin
  fail("m9 runtime auto spec needs bin/celerite.exe or CELERITE_RUNTIME_TEST_BINARY") unless bin

  root = File.join(AUTO_SPEC_ROOT, "#{label}-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  begin
    FileUtils.cp_r(File.join(AUTO_FIXTURE, "."), root)
    body = gemfile || File.read(File.join(AUTO_FIXTURE, "Gemfile"))
    File.write(File.join(root, "Gemfile"), body.gsub("file:///__INDEX__", file_source_url(File.join(root, "gem-repo"))))
    File.write(File.join(root, "probe.rb"), AUTO_PROBE)

    auto_with_environment(root) do
      code, stdout, stderr = auto_run(bin, install_args, root)
      code.should eq(0), "celerite install failed: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      File.file?(auto_manifest_path(root)).should be_true,
        "celerite install wrote no runtime manifest: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      yield bin, root
    end
  ensure
    FileUtils.rm_rf(root)
  end
end

private def auto_probe_lines(stdout : String) : Hash(String, String)
  stdout.lines.compact_map do |line|
    key, separator, value = line.partition('=')
    next unless separator == "="
    {key, value}
  end.to_h
end

private def auto_exec(bin : String, app : String, setting : String?,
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
  auto_run(bin, ["exec", "ruby", "probe.rb"], app)
end

private AUTO_ENV_KEYS = %w(runtime rubyopt rubylib bundler_setup bundle_bin_path scope root)

private def auto_env(lines : Hash(String, String)) : Hash(String, String)
  AUTO_ENV_KEYS.to_h { |key| {key, lines[key]? || ""} }
end

# task-525: the default (unset) path is now `auto`, so a child must receive
# exactly one of the two runtimes — the reference (`BUNDLER_SETUP` plus the
# `-rbundler/setup` require) or the manifest adapter — never both and never
# neither. `both`/`none` mean the environment is internally inconsistent.
private def auto_runtime_kind(lines : Hash(String, String)) : String
  rubyopt = lines["rubyopt"]? || ""
  reference = lines["bundler_setup"]? != "nil" && rubyopt.includes?("bundler/setup")
  adapter = rubyopt.includes?("assets/runtime/setup.rb")
  return "both" if reference && adapter
  return "reference" if reference
  return "adapter" if adapter
  "none"
end

describe "CELERITE_RUNTIME=auto" do
  it "enables the manifest path on a GEM-only project and matches manifest mode exactly" do
    auto_stage("gem") do |bin, app|
      manifest_code, manifest_stdout, manifest_stderr = auto_exec(bin, app, "manifest")
      manifest_evidence = "status=#{manifest_code} stdout=#{manifest_stdout.inspect} stderr=#{manifest_stderr.inspect}"
      manifest_code.should eq(0), "manifest control failed: #{manifest_evidence}"
      manifest_env = auto_env(auto_probe_lines(manifest_stdout))
      manifest_env["runtime"].should eq("\"manifest\""), "manifest control did not see its switch: #{manifest_evidence}"

      auto_code, auto_stdout, auto_stderr = auto_exec(bin, app, "auto")
      auto_evidence = "status=#{auto_code} stdout=#{auto_stdout.inspect} stderr=#{auto_stderr.inspect}"
      auto_code.should eq(0), "auto did not enable the manifest path: #{auto_evidence}"
      auto_lines = auto_probe_lines(auto_stdout)
      auto_env(auto_lines).should eq(manifest_env),
        "auto environment differs from manifest mode: auto=#{auto_env(auto_lines)} manifest=#{manifest_env}"
      auto_lines["foo"].should eq("0.1.0"), "auto did not load the gem: #{auto_evidence}"
      auto_stderr.should be_empty, "auto printed a fallback while it was enabled: #{auto_evidence}"

      unset_code, unset_stdout, unset_stderr = auto_exec(bin, app, nil)
      unset_evidence = "status=#{unset_code} stdout=#{unset_stdout.inspect} stderr=#{unset_stderr.inspect}"
      unset_code.should eq(0), "default path failed: #{unset_evidence}"
      auto_env(auto_lines).should eq(auto_env(auto_probe_lines(unset_stdout))),
        "the default (unset) path no longer matches auto: auto=#{auto_evidence} unset=#{unset_evidence}"
      auto_runtime_kind(auto_probe_lines(unset_stdout)).should eq("adapter"),
        "the default path did not take the adapter: #{unset_evidence}"
    end
  end

  it "falls back on a PATH source and stays byte-identical to the default path" do
    auto_stage("path") do |bin, app|
      # A first GEM install materializes the manifest; switching the Gemfile to
      # a path source then makes the lock non-GEM while `celerite install`
      # still refreshes the manifest's lockfile digest.
      path_gemfile = <<-GEMFILE
        source "file:///__INDEX__"

        gem "foo", "0.1.0", path: "foo"
        GEMFILE
      File.write(File.join(app, "Gemfile"),
        path_gemfile.gsub("file:///__INDEX__", file_source_url(File.join(app, "gem-repo"))))
      path_code, path_stdout, path_stderr = auto_run(bin, ["install"], app)
      path_evidence = "status=#{path_code} stdout=#{path_stdout.inspect} stderr=#{path_stderr.inspect}"
      path_code.should eq(0), "path-source install failed: #{path_evidence}"

      auto_code, auto_stdout, auto_stderr = auto_exec(bin, app, "auto")
      auto_evidence = "status=#{auto_code} stdout=#{auto_stdout.inspect} stderr=#{auto_stderr.inspect}"
      auto_code.should eq(0), "auto fallback failed: #{auto_evidence}"
      auto_stderr.should be_empty, "auto fallback was not silent without CELERITE_RUNTIME_DEBUG: #{auto_evidence}"

      debug_code, debug_stdout, debug_stderr = auto_exec(bin, app, "auto", debug: true)
      debug_evidence = "status=#{debug_code} stdout=#{debug_stdout.inspect} stderr=#{debug_stderr.inspect}"
      debug_code.should eq(0), "auto fallback failed with debug: #{debug_evidence}"
      debug_stderr.should contain("celerite-runtime: auto fallback (non-GEM source: PATH)"),
        "auto fallback reason is wrong: #{debug_evidence}"

      unset_code, unset_stdout, unset_stderr = auto_exec(bin, app, nil)
      unset_evidence = "status=#{unset_code} stdout=#{unset_stdout.inspect} stderr=#{unset_stderr.inspect}"
      unset_code.should eq(0), "default path failed: #{unset_evidence}"
      debug_stdout.should eq(unset_stdout), "fallback stdout differs from default: #{debug_evidence} vs #{unset_evidence}"
      auto_env(auto_probe_lines(debug_stdout)).should eq(auto_env(auto_probe_lines(unset_stdout))),
        "fallback environment differs from default: #{debug_evidence} vs #{unset_evidence}"
    end
  end

  it "falls back on a project without a Gemfile.lock" do
    auto_stage("no-lock", install_args: ["install", "--no-lock"]) do |bin, app|
      File.file?(File.join(app, "Gemfile.lock")).should be_false, "install --no-lock wrote a lockfile"
      code, stdout, stderr = auto_exec(bin, app, "auto", debug: true)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "auto no-lock fallback failed: #{evidence}"
      stderr.should contain("celerite-runtime: auto fallback (no Gemfile.lock)"),
        "auto no-lock reason is wrong: #{evidence}"
      lines = auto_probe_lines(stdout)
      lines["runtime"].should eq("nil"), "the auto switch leaked into the child: #{evidence}"
      # task-525: a fallback must land on exactly one runtime; for a project
      # without a lock that runtime is the reference (`BUNDLER_SETUP` plus
      # `-rbundler/setup`), never the adapter.
      auto_runtime_kind(lines).should eq("reference"), "the fallback did not take the reference runtime: #{evidence}"
      lines["foo"].should eq("0.1.0"), "the fallback did not run the command: #{evidence}"
    end
  end

  it "falls back when the manifest lockfile digest is tampered" do
    auto_stage("tampered") do |bin, app|
      manifest = auto_manifest_path(app)
      body = File.read(manifest)
      body = body.sub(/"lockfile_digest"\s*:\s*(?:"[0-9a-f]*"|null)/, %("lockfile_digest": "#{"0" * 64}"))
      File.write(manifest, body)

      code, stdout, stderr = auto_exec(bin, app, "auto", debug: true)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "auto tampered-manifest fallback failed: #{evidence}"
      stderr.should contain("celerite-runtime: auto fallback (lockfile digest mismatch)"),
        "auto did not reject the tampered digest: #{evidence}"
      lines = auto_probe_lines(stdout)
      lines["runtime"].should eq("nil"), "the auto switch leaked into the child: #{evidence}"
      lines["bundler_setup"].should_not eq("nil"), "the tampered manifest still took the manifest path: #{evidence}"
      lines["foo"].should eq("0.1.0"), "the fallback did not run the command: #{evidence}"
    end
  end
end
