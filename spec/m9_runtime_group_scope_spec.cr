require "./spec_helper"

# M9 / task-473: the runtime manifest activation scope honours Bundler's
# group semantics. `bundle exec` activates `definition.specs_for(requested_groups)`,
# where `without` removes groups and `only` intersects them; a gem in an
# excluded group is never activated and `require` raises `LoadError`. The
# manifest path must match that contract, not merely scope "every locked gem".
#
# Everything below drives the real CLI binary against a real install tree,
# exactly like `m9_runtime_adapter_spec.cr`: the contract spans a process
# boundary and cannot be checked in-process.
private GROUP_SCOPE_ROOT    = File.expand_path("../.tmp-t473", __DIR__)
private GROUP_SCOPE_FIXTURE = File.expand_path("../fixtures/differential/runtime-groups-app", __DIR__)

# Both groups are exercised by name; printing the LoadError text (not just a
# boolean) keeps the failure evidence in the example output.
private GROUP_SCOPE_PROBE = <<-RUBY
  def probe(name)
    require name
    "loaded"
  rescue LoadError => error
    "\#{error.class}: \#{error.message}"
  end
  puts "defaultgem=\#{probe("defaultgem")}"
  puts "testgem=\#{probe("testgem")}"
  RUBY

private def group_scope_bin : String
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]? || File.expand_path("../bin/celerite.exe", __DIR__)
  unless File.file?(candidate)
    fail("m9 runtime group scope needs bin/celerite.exe: build it with `shards build` (or point CELERITE_RUNTIME_TEST_BINARY at an existing build)")
  end
  candidate
end

# The reference checkout is machine-local and optional here: the adapter
# assertions do not need it, only the parity example does.
private def group_scope_reference_lib : String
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

private def group_scope_reference_bundle : String?
  bundler_lib = group_scope_reference_lib
  return nil if bundler_lib.empty?
  candidate = File.expand_path("../exe/bundle", bundler_lib)
  File.file?(candidate) ? candidate : nil
end

private def group_scope_run(bin : String, args : Array(String), app : String) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: app, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

# Same isolation as the adapter suite: the child must not inherit the
# developer's Bundler/GEM_* environment. `around_each` restores BUNDLE_*/GEM_*
# but not RUBYOPT/RUBYLIB/BUNDLER_SETUP, so this helper saves and restores all
# keys itself.
private def group_scope_with_environment(app : String, &) : Nil
  keys = %w(
    HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
    BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG BUNDLE_CONFIG
    BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN BUNDLE_DEPLOYMENT
    BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
    RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
    CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB CELERITE_REFERENCE_BUNDLER_VERSION
    CELERITE_PROFILE_BUNDLER_VERSION CELERITE_RUNTIME CELERITE_RUNTIME_ROOT
    CELERITE_RUNTIME_MANIFEST CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
    CELERITE_RUNTIME_ADAPTER CELERITE_RUNTIME_LOCK_DIGEST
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
    reference = group_scope_reference_lib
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

private def group_scope_manifest_path(root : String) : String
  ruby_root = File.join(root, "bundle", "ruby")
  # `Dir.glob` skips path components that begin with a dot, and the staged app
  # lives under `.tmp-t473`, so enumerate explicitly instead.
  if File.directory?(ruby_root)
    Dir.children(ruby_root).each do |entry|
      candidate = File.join(ruby_root, entry, Celerite::RuntimeManifest::FILENAME)
      return candidate if File.file?(candidate)
    end
  end
  File.join(ruby_root, "missing", Celerite::RuntimeManifest::FILENAME)
end

# task-476: the fixture's dependency-edge variant mutates the installed
# defaultgem so it requires testgem; resolving it needs the ruby-version
# directory the installer picked rather than a hardcoded ABI.
private def group_scope_installed_gem(app : String, relative : String) : String
  ruby_root = File.join(app, "bundle", "ruby")
  if File.directory?(ruby_root)
    Dir.children(ruby_root).each do |entry|
      candidate = File.join(ruby_root, entry, "gems", relative)
      return candidate if File.file?(candidate)
    end
  end
  File.join(ruby_root, "missing", relative)
end

# Stages the fixture once per example under a repository-relative directory,
# substitutes the local gem-index URL, and runs `celerite install` with both
# groups requested (no `BUNDLE_WITHOUT`): the test-group gem must be installed
# so the later exclusion can only come from group filtering, never from a
# skipped install.
private def group_scope_install(label : String, &) : Nil
  bin = group_scope_bin

  root = File.join(GROUP_SCOPE_ROOT, "#{label}-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  begin
    FileUtils.cp_r(File.join(GROUP_SCOPE_FIXTURE, "gem-repo"), File.join(root, "gem-repo"))
    File.write(File.join(root, "app.rb"), File.read(File.join(GROUP_SCOPE_FIXTURE, "app.rb")))
    gemfile = File.read(File.join(GROUP_SCOPE_FIXTURE, "Gemfile"))
    File.write(File.join(root, "Gemfile"), gemfile.gsub("file:///__INDEX__", file_source_url(File.join(root, "gem-repo"))))
    File.write(File.join(root, "probe.rb"), GROUP_SCOPE_PROBE)

    group_scope_with_environment(root) do
      code, stdout, stderr = group_scope_run(bin, ["install"], root)
      code.should eq(0), "celerite install failed: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      manifest = group_scope_manifest_path(root)
      File.file?(manifest).should be_true,
        "celerite install wrote no #{Celerite::RuntimeManifest::FILENAME} below #{root}; " \
        "stdout=#{stdout.inspect} stderr=#{stderr.inspect} entries=#{Dir.children(root)}"
      yield bin, root
    end
  ensure
    FileUtils.rm_rf(root)
  end
end

private def group_scope_scope(bin : String, app : String) : String
  code, stdout, stderr = group_scope_run(bin, ["exec", "ruby", "-e", "print ENV['CELERITE_RUNTIME_SCOPE']"], app)
  code.should eq(0), "scope probe failed: status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
  stdout
end

private def group_scope_probe_run(bin : String, app : String) : {Int32, String, String}
  group_scope_run(bin, ["exec", "ruby", "probe.rb"], app)
end

private def group_scope_probe(bin : String, app : String) : {Hash(String, String), String}
  code, stdout, stderr = group_scope_probe_run(bin, app)
  evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
  code.should eq(0), "probe failed: #{evidence}"
  {group_scope_probe_lines(stdout), evidence}
end

private def group_scope_probe_lines(stdout : String) : Hash(String, String)
  stdout.lines.each_with_object({} of String => String) do |line, values|
    key, value = line.split("=", 2)
    values[key] = value.to_s unless key.nil? || value.nil?
  end
end

describe "M9 runtime group scope (task-473)" do
  it "excludes a BUNDLE_WITHOUT group from the scope and from activation" do
    group_scope_install("without") do |bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"

      # Negative control: with no selection both groups are active. Without
      # this half a filtered scope could simply be broken for every gem.
      control_scope = group_scope_scope(bin, app)
      control_scope.should eq("defaultgem-0.1.0,testgem-0.1.0"),
        "the unfiltered scope does not cover both fixture gems: #{control_scope.inspect}"
      control, control_evidence = group_scope_probe(bin, app)
      control["defaultgem"].should eq("loaded"), "the default group gem did not activate: #{control_evidence}"
      control["testgem"].should eq("loaded"), "the test group gem did not activate without BUNDLE_WITHOUT: #{control_evidence}"

      # Bundle-installed pair, group-filtered scope. The installed testgem is
      # still on disk, so LoadError can only come from the activation set.
      ENV["BUNDLE_WITHOUT"] = "test"
      filtered_scope = group_scope_scope(bin, app)
      filtered_scope.should eq("defaultgem-0.1.0"),
        "the scope does not honour BUNDLE_WITHOUT=test: #{filtered_scope.inspect}"
      filtered_scope.should_not contain("testgem"), "the removed group leaked into the scope: #{filtered_scope.inspect}"

      filtered, filtered_evidence = group_scope_probe(bin, app)
      filtered["defaultgem"].should eq("loaded"),
        "excluding the test group also deactivated the default group: #{filtered_evidence}"
      filtered["testgem"].should eq("LoadError: cannot load such file -- testgem"),
        "the excluded test group gem was still activatable: #{filtered_evidence}"
    end
  end

  # task-476 regression (the dependency-edge variant of the same fixture):
  # `spec_set.rb:241-266` materializes every dependency reachable from the
  # selected specs regardless of the dependency's own group, so a retained
  # gem's transitive dependency must stay in scope even when it is registered
  # in the group named by BUNDLE_WITHOUT. The installed defaultgem.rb now
  # requires testgem, so over-pruning turns a working exec into a LoadError.
  it "keeps a transitive dependency of a retained gem from an excluded group" do
    group_scope_install("transitive") do |bin, app|
      lock_path = File.join(app, "Gemfile.lock")
      lock = File.read(lock_path).gsub("\r\n", "\n")
      lock = lock.sub("    defaultgem (0.1.0)\n", "    defaultgem (0.1.0)\n      testgem\n")
      lock.should contain("    defaultgem (0.1.0)\n      testgem\n"),
        "could not add the defaultgem -> testgem lock edge: #{lock.inspect}"
      File.write(lock_path, lock)

      installed = group_scope_installed_gem(app, "defaultgem-0.1.0/lib/defaultgem.rb")
      File.file?(installed).should be_true, "installed defaultgem.rb is missing below #{app}"
      File.write(installed, "require \"testgem\"\n" + File.read(installed))

      # The manifest records the lock digest; re-run install so the manifest
      # describes the mutated lock. The install keeps the added lock edge, so
      # the group selection stays the only difference from the base fixture.
      code, stdout, stderr = group_scope_run(bin, ["install"], app)
      code.should eq(0),
        "celerite install after the lock edge failed: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"

      ENV["CELERITE_RUNTIME"] = "manifest"
      ENV["BUNDLE_WITHOUT"] = "test"

      scope = group_scope_scope(bin, app)
      scope.should eq("defaultgem-0.1.0,testgem-0.1.0"),
        "the retained gem's transitive dependency was pruned from the scope: #{scope.inspect}"

      manifest_code, manifest_stdout, manifest_stderr = group_scope_probe_run(bin, app)
      manifest_evidence = "status=#{manifest_code} stdout=#{manifest_stdout.inspect} stderr=#{manifest_stderr.inspect}"
      manifest_code.should eq(0), "probe failed: #{manifest_evidence}"
      lines = group_scope_probe_lines(manifest_stdout)
      lines["defaultgem"].should eq("loaded"), "the retained gem did not activate: #{manifest_evidence}"
      lines["testgem"].should eq("loaded"),
        "the excluded-group transitive dependency did not activate: #{manifest_evidence}"

      # Reference parity for the dependency-edge fixture, when the pinned
      # Bundler checkout is available (the third example pends on its absence).
      if bundle_exe = group_scope_reference_bundle
        reference_code, reference_stdout, reference_stderr =
          group_scope_run("ruby", [bundle_exe, "exec", "ruby", "probe.rb"], app)
        reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
        reference_code.should eq(0), "reference bundle exec failed: #{reference_evidence}"
        manifest_stdout.should eq(reference_stdout),
          "stdout differs from bundle exec: #{manifest_evidence} vs #{reference_evidence}"
      end
    end
  end

  # task-473 fail-closed case: when the selection excludes every group,
  # `Definition#specs_for` yields no specs. The adapter receives the empty
  # string (not "missing scope", which would activate everything) and must
  # activate nothing rather than silently falling back to the full lock.
  it "fails closed when the group selection is empty" do
    group_scope_install("empty-selection") do |bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"
      ENV["BUNDLE_WITHOUT"] = "default:test"

      scope = group_scope_scope(bin, app)
      scope.should eq(""), "an empty selection must produce an empty scope, got #{scope.inspect}"

      lines, evidence = group_scope_probe(bin, app)
      lines["defaultgem"].should eq("LoadError: cannot load such file -- defaultgem"),
        "an empty scope silently activated the default gem: #{evidence}"
      lines["testgem"].should eq("LoadError: cannot load such file -- testgem"),
        "an empty scope silently activated the test gem: #{evidence}"
    end
  end

  # task-473 differential: the same install tree, run through `bundle exec`
  # and the manifest path, for both value sources `Bundler::Settings` reads:
  # the `BUNDLE_WITHOUT` environment variable and the project-local
  # `.bundle/config`. The reference wins on exit code and stdout; the adapter
  # must not differ.
  it "matches `bundle exec` for the environment and local-config without" do
    bundle_exe = group_scope_reference_bundle
    unless bundle_exe
      pending! "reference Bundler 4.0.24 checkout is missing: run `bash script/upstream-specs` or point CELERITE_REFERENCE_BUNDLER_LIB at its bundler/lib"
    end
    bundle_exe = bundle_exe.not_nil!

    group_scope_install("reference") do |bin, app|
      local_config = File.join(app, ".bundle", "config")

      ["BUNDLE_WITHOUT=test", "local .bundle/config without=test"].each do |label|
        if label == "BUNDLE_WITHOUT=test"
          ENV["BUNDLE_WITHOUT"] = "test"
        else
          ENV.delete("BUNDLE_WITHOUT")
          Dir.mkdir_p(File.dirname(local_config))
          File.write(local_config, "---\nBUNDLE_WITHOUT: \"test\"\n")
        end

        reference_code, reference_stdout, reference_stderr =
          group_scope_run("ruby", [bundle_exe, "exec", "ruby", "probe.rb"], app)
        reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
        reference_code.should eq(0), "reference bundle exec failed (#{label}): #{reference_evidence}"

        ENV["CELERITE_RUNTIME"] = "manifest"
        manifest_code, manifest_stdout, manifest_stderr = group_scope_run(bin, ["exec", "ruby", "probe.rb"], app)
        manifest_evidence = "status=#{manifest_code} stdout=#{manifest_stdout.inspect} stderr=#{manifest_stderr.inspect}"
        manifest_code.should eq(reference_code),
          "exit code differs from bundle exec (#{label}): #{manifest_evidence} vs #{reference_evidence}"
        manifest_stdout.should eq(reference_stdout),
          "stdout differs from bundle exec (#{label}): #{manifest_evidence} vs #{reference_evidence}"
        ENV.delete("CELERITE_RUNTIME")
      end
    end
  end
end
