require "digest/sha256"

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
  puts "bundler_definition=\#{begin; Bundler.definition; "returned"; rescue NotImplementedError; "not_implemented"; rescue StandardError; "error"; end}"
  puts "loaded=\#{Gem.loaded_specs.key?("foo") ? "yes" : "no"}"
  puts "loadpath=\#{$LOAD_PATH.any? { |p| p.tr("\\\\", "/").end_with?("/gems/foo-0.1.0/lib") } ? "yes" : "no"}"
  puts "bundler_setup=\#{ENV["BUNDLER_SETUP"] ? "set" : "nil"}"
  puts "celerite_root=\#{ENV["CELERITE_RUNTIME_ROOT"] ? "set" : "nil"}"
  RUBY

# task-523: identical probe for reference Bundler 4.0.24 and the manifest
# adapter. It prints one `key=value` line per definition field so
# `runtime_probe_lines` can compare both runs field by field. Differences the
# adapter deliberately registers (D-def-*) are asserted as such in the example.
private DEFINITION_PROBE = <<-RUBY
  def probe_raise
    yield
    "no-raise"
  rescue Exception => error
    "raised:" + error.class.to_s
  end

  def caught_as_bundler_error
    yield
    "no-raise"
  rescue Bundler::BundlerError => error
    "caught:" + error.class.to_s
  rescue Exception => error
    "other:" + error.class.to_s
  end

  definition = Bundler.definition
  puts "klass=" + definition.class.to_s
  puts "dep_names=" + definition.dependencies.map(&:name).join(",")
  first = definition.dependencies.first
  puts "dep_first_class=" + first.class.to_s
  puts "dep_requirement=" + first.requirement.to_s
  puts "dep_groups=" + first.groups.map(&:to_s).join(",")
  puts "dep_autorequire=" + first.autorequire.inspect
  puts "dep_source_nil=" + first.source.nil?.to_s
  puts "dep_source_class=" + (first.source.nil? ? "nil" : first.source.class.to_s)
  puts "dep_platforms=" + first.platforms.map(&:to_s).join(",")
  puts "dep_should_include=" + first.should_include?.to_s
  puts "dep_current_env=" + first.current_env?.to_s
  puts "dep_current_platform=" + first.current_platform?.to_s
  puts "groups=" + definition.groups.map(&:to_s).join(",")
  puts "specs=" + definition.specs.map(&:full_name).join(",")
  puts "specs_for_empty=" + definition.specs_for([]).map(&:full_name).join(",")
  puts "specs_for_default=" + definition.specs_for([:default]).map(&:full_name).join(",")
  puts "specs_for_nope=" + definition.specs_for([:nope]).map(&:full_name).join(",")
  puts "specs_for_nope_array=" + (definition.specs_for([:nope]) == []).to_s
  puts "requested_groups=" + definition.send(:requested_groups).map(&:to_s).join(",")
  puts "no_resolve_needed=" + definition.no_resolve_needed?.to_s
  puts "validate_runtime=" + definition.validate_runtime!.inspect
  puts "ensure_equivalent=" + definition.ensure_equivalent_gemfile_and_lockfile.inspect
  puts "resolve=" + probe_raise { definition.resolve }
  puts "to_lock=" + probe_raise { definition.to_lock }
  puts "resolve_caught=" + caught_as_bundler_error { definition.resolve }
  puts "to_lock_caught=" + caught_as_bundler_error { definition.to_lock }
  puts "definition_equal=" + Bundler.definition.equal?(definition).to_s
  puts "unlock_true=" + probe_raise { Bundler.definition(unlock: true) }
  puts "other_lockfile=" + probe_raise { Bundler.definition(nil, File.expand_path("other.lock")) }
  puts "lockfile=" + File.basename(definition.lockfile.to_s)
  puts "lockfile_class=" + definition.lockfile.class.to_s
  puts "gemfiles=" + definition.gemfiles.map { |file| File.basename(file.to_s) }.join(",")
  puts "gemfiles_class=" + definition.gemfiles.first.class.to_s
  puts "sources=" + definition.sources.class.to_s
  puts "platforms=" + definition.platforms.map(&:to_s).sort.join(",")
  RUBY

# task-523: `Definition#requested_groups` is private in reference Bundler
# (definition.rb:1251-1255); `send` reaches it in both runtimes. Kept separate
# because BUNDLE_WITHOUT/BUNDLE_ONLY legitimately leave the reference process
# without a materializable gem set, which this probe never touches.
private DEFINITION_GROUPS_PROBE = <<-RUBY
  definition = Bundler.definition
  puts "requested_groups=" + definition.send(:requested_groups).map(&:to_s).join(",")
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

# task-437: the stub gemspec written by `celerite install` never carries a
# platform, so the adapter has to copy it from the manifest. This probe reports
# what the activated spec ended up with, plus whether the unrelated gem stayed
# activatable when the platform correction fails.
private RUNTIME_PLATFORM_PROBE = <<-RUBY
  spec = Gem.loaded_specs["foo"]
  paths = $LOAD_PATH.map { |path| path.tr("\\\\", "/") }.select { |path| path.include?("/gems/foo-") }
  puts "full_name=\#{spec ? spec.full_name : "missing"}"
  puts "platform=\#{spec ? spec.platform.to_s : "missing"}"
  puts "loadpath=\#{paths.join(",")}"
  puts "bar=\#{Gem.loaded_specs.key?("bar") ? "yes" : "no"}"
  RUBY

# task-439: a native gem keeps its compiled artifacts outside `lib`, in the
# manifest's `extension_dir`. This probe loads the gem through `Kernel.require`,
# so success proves the extension dir reached `$LOAD_PATH`, and reports the
# relative order of the gem's `lib` entry and its extension dir (RubyGems'
# `full_require_paths` puts the extension dir after `lib`).
private RUNTIME_EXTENSION_PROBE = <<-RUBY
  require "native_demo"
  paths = $LOAD_PATH.map { |path| path.tr("\\\\", "/") }
  lib_index = paths.index { |path| path.end_with?("/gems/foo-0.1.0/lib") }
  ext_index = paths.index { |path| path.include?("/extensions/task439/") }
  puts "native_demo=loaded"
  puts "lib_index=\#{lib_index || -1}"
  puts "ext_index=\#{ext_index || -1}"
  puts "order=\#{lib_index && ext_index ? (lib_index < ext_index ? "lib-first" : "ext-first") : "absent"}"
  puts "bar=\#{Gem.loaded_specs.key?("bar") ? "yes" : "no"}"
  RUBY

# task-439: the negative case must not require the missing feature, otherwise
# the example cannot tell an adapter abort from an expected LoadError.
private RUNTIME_LOADPATH_PROBE = <<-RUBY
  paths = $LOAD_PATH.map { |path| path.tr("\\\\", "/") }
  puts "ext=\#{paths.any? { |path| path.include?("/extensions/task439/") } ? "yes" : "no"}"
  puts "bar=\#{Gem.loaded_specs.key?("bar") ? "yes" : "no"}"
  RUBY

# task-527: the adapter used to declare `GemRequireError < StandardError` above
# `BundlerError`, so any host or script that loaded the real Bundler afterwards
# died while reopening `bundler/errors.rb`:
#   superclass mismatch for class GemRequireError (TypeError)
# The probe loads the reference Bundler 4.0.24 explicitly, then asserts the
# reopened hierarchy and the status codes. It exits 1 on the TypeError instead
# of reporting a half-loaded Bundler as success.
private RUNTIME_ERROR_CHAIN_REQUIRE_PROBE = <<-RUBY
  puts "adapter_loaded=\#{defined?(CeleriteRuntime) ? "yes" : "no"}"
  puts "bundler_before=\#{defined?(Bundler) ? "defined" : "nil"}"
  begin
    require "bundler"
  rescue TypeError => error
    puts "bundler_loaded=no"
    puts "typeerror=\#{error.message}"
    exit 1
  end
  puts "bundler_loaded=yes"
  # The reference constructor dereferences the original exception, so the probe
  # must pass a real raised exception rather than nil.
  inner = begin
    raise "inner"
  rescue => error
    error
  end
  chain = Bundler::GemRequireError.ancestors.include?(Bundler::BundlerError)
  codes = [Bundler::GemfileError, Bundler::GemfileNotFound, Bundler::InvalidOption].map { |klass| klass.new.status_code }
  gem_require_code = begin
    Bundler::GemRequireError.new(inner, "outer").status_code
  rescue NoMethodError
    "none"
  end
  ok = chain && codes == [4, 10, 15] && gem_require_code == 24
  puts "errors_ok=\#{ok ? "yes" : "no"}"
  puts "codes=\#{codes.join(",")}"
  puts "gem_require_error_status=\#{gem_require_code}"
  puts "ancestors=\#{Bundler::GemRequireError.ancestors.take(3).join(",")}"
  RUBY

# The same facts without the reference Bundler: this is what the adapter alone
# must already provide, and what the red control below must fail to provide.
private RUNTIME_ERROR_CHAIN_ADAPTER_PROBE = <<-RUBY
  puts "adapter_loaded=" + (defined?(CeleriteRuntime) ? "yes" : "no")
  puts "bundler_before=" + (defined?(Bundler) ? "defined" : "nil")
  inner = begin
    raise "inner"
  rescue => error
    error
  end
  gem_require = Bundler::GemRequireError.new(inner, "outer")
  puts "gem_require_error_superclass=" + Bundler::GemRequireError.superclass.to_s
  puts "ancestors=" + Bundler::GemRequireError.ancestors.take(3).join(",")
  puts "gemfile_error_status=" + Bundler::GemfileError.new.status_code.to_s
  puts "gemfile_not_found_status=" + Bundler::GemfileNotFound.new.status_code.to_s
  puts "invalid_option_status=" + Bundler::InvalidOption.new.status_code.to_s
  puts "gem_require_error_status=" + gem_require.status_code.to_s
  puts "gem_require_error_orig=" + gem_require.orig_exception.message
  RUBY

private def runtime_bin : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]? || CeleriteSpec.binary_path
  File.file?(candidate) ? candidate : nil
end

# task-433: the red control runs the *parent commit's* binary. `CELERITE_BASELINE_BINARY`
# is the documented override; `CELERITE_RUNTIME_BASELINE_BINARY` stays because it was
# already in use. Both names resolve through this single candidate.
private def runtime_baseline_candidate : String
  ENV["CELERITE_BASELINE_BINARY"]? || ENV["CELERITE_RUNTIME_BASELINE_BINARY"]? ||
    File.expand_path("../bin/celerite.baseline.exe", __DIR__)
end

private def runtime_baseline_bin : String?
  candidate = runtime_baseline_candidate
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

# task-433: this suite depends on three machine-local artefacts that are not tracked:
#
#   1. the `bin/` CLI build                 — the build driven by `celerite install`/`exec`
#   2. `bin/celerite.baseline.exe`           — a build from before the adapter landed,
#                                              used by the red control
#   3. `.upstream-specs/v4.0.24/bundler/lib` — the reference Bundler 4.0.24 for `bundle exec`
#
# Before task-433 a missing item degraded to `pending!` inside the example, so a
# checkout without the parent binary still reported `0 failures` although the red
# control had never run. Missing prerequisites now *fail*; the only skip hatch is an
# explicit `CELERITE_SKIP_ADAPTER_PREREQ_CHECK=1`, which downgrades to `pending!`
# and prints the same diagnostics (which item is missing, how to rebuild it).
# task-433: the red control needs a build that predates the runtime adapter. The
# adapter landed in bb93b38 (task-420), so its parent ef00d60 is the newest commit
# that is still red here; cbbedf6 is already adapter-era and a cbbedf6 build fails
# this control with "already avoided Bundler" (measured 2026-12-05).
private ADAPTER_PARENT_REV    = "ef00d60"
private ADAPTER_SKIP_ENV      = "CELERITE_SKIP_ADAPTER_PREREQ_CHECK"
private ADAPTER_UPSTREAM_HINT = "script/upstream-specs:9-20 and docs/upstream-spec-spike.md"

private def adapter_prerequisite_diagnostics : Array(String)
  missing = [] of String

  unless runtime_bin
    missing << [
      "[1/3] #{CeleriteSpec.binary_path} is missing: the spec drives `celerite install` and",
      "      `celerite exec` through this build.",
      "      Build it: shards build",
      "      (or point CELERITE_RUNTIME_TEST_BINARY at an existing build)",
    ].join("\n")
  end

  unless runtime_baseline_bin
    missing << [
      "[2/3] #{runtime_baseline_candidate} is missing: the red control needs a build",
      "      from before the runtime adapter landed (#{ADAPTER_PARENT_REV}). Later commits",
      "      already avoid Bundler, so they cannot serve as the red control.",
      "      Rebuild it, then copy it into place:",
      "        git archive #{ADAPTER_PARENT_REV} | tar -x -C <tmp-dir>",
      "        (cd <tmp-dir> && shards build) && cp <tmp-dir>/bin/#{File.basename(CeleriteSpec.binary_path)} bin/celerite.baseline.exe",
      "      (or point CELERITE_BASELINE_BINARY at an existing pre-adapter build)",
    ].join("\n")
  end

  unless runtime_reference_bundle
    missing << [
      "[3/3] .upstream-specs/v4.0.24/bundler/lib (with its exe/bundle) is missing:",
      "      the differential examples compare against the reference Bundler 4.0.24.",
      "      Prepare that checkout with the committed harness:",
      "        bash script/upstream-specs",
      "      The sparse-checkout steps are documented in #{ADAPTER_UPSTREAM_HINT}",
      "      (or point CELERITE_REFERENCE_BUNDLER_LIB at an existing bundler/lib)",
    ].join("\n")
  end

  missing
end

private def adapter_prerequisite_report : String
  diagnostics = adapter_prerequisite_diagnostics
  return "" if diagnostics.empty?
  [
    "m9 runtime adapter prerequisites are missing (task-433). Failing closed on purpose:",
    "a silently skipped red control used to leave this suite green with no red evidence.",
    "",
    diagnostics.join("\n"),
    "",
    "Fix the items above. The only skip hatch is an explicit #{ADAPTER_SKIP_ENV}=1,",
    "which downgrades this failure to pending! after printing this same diagnostic.",
  ].join("\n")
end

private def adapter_require_prerequisites! : Nil
  report = adapter_prerequisite_report
  return if report.empty?
  if ENV[ADAPTER_SKIP_ENV]? == "1"
    # The default Crystal formatter prints only the description of a pending
    # example, so echo the diagnostic to keep the skip reason visible.
    STDERR.puts(report)
    pending!("adapter prerequisites missing (skipped by #{ADAPTER_SKIP_ENV}=1): #{report}")
  else
    fail(report)
  end
end

private def runtime_run(bin : String, args : Array(String), app : String) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: app, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

# task-527: materialises a committed `assets/runtime/setup.rb` inside the staged
# app so the red control can drive `celerite exec` with the pre-fix adapter
# through `CELERITE_RUNTIME_ADAPTER`. `git show` keeps the control independent of
# a second checkout, a stash, or an old binary build.
private def runtime_parent_adapter_file(rev : String, app : String) : String
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(
    "git",
    ["-C", __DIR__, "show", "#{rev}:assets/runtime/setup.rb"],
    output: output,
    error: errors,
  )
  unless status.success?
    fail("git show #{rev}:assets/runtime/setup.rb failed: exit=#{status.exit_code} stderr=#{errors.to_s.inspect}")
  end
  path = File.join(app, "parent-adapter.rb")
  File.write(path, output.to_s)
  path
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
private def runtime_install_app(label : String, gemfile_contents : String? = nil,
                                install_args : Array(String) = ["install"], &) : Nil
  # `adapter_require_prerequisites!` (before_each) already failed or pended when
  # any of the three prerequisites is missing.
  bin = runtime_bin.not_nil!

  root = File.join(RUNTIME_SPEC_ROOT, "#{label}-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  begin
    FileUtils.cp_r(File.join(RUNTIME_FIXTURE, "gem-repo"), File.join(root, "gem-repo"))
    File.write(File.join(root, "app.rb"), File.read(File.join(RUNTIME_FIXTURE, "app.rb")))
    gemfile = gemfile_contents || File.read(File.join(RUNTIME_FIXTURE, "Gemfile"))
    File.write(File.join(root, "Gemfile"), gemfile.gsub("file:///__INDEX__", file_source_url(File.join(root, "gem-repo"))))
    File.write(File.join(root, "probe.rb"), RUNTIME_PROBE)

    runtime_with_environment(root) do
      code, stdout, stderr = runtime_run(bin, install_args, root)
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

# Rewrites the `foo` entry of the manifest below `app` (task-437): the native
# variant is a real gem dir plus a real gemspec, exactly like a native install.
private def runtime_manifest_foo_variant(
  app : String,
  platform : String,
  full_name : String,
  gem_dir : String,
  spec_path : String,
) : Nil
  path = runtime_manifest_path(app)
  data = JSON.parse(File.read(path)).as_h
  entries = data["gems"].as_a.map do |entry|
    hash = entry.as_h
    if hash["name"].as_s == "foo"
      hash["platform"] = JSON::Any.new(platform)
      hash["full_name"] = JSON::Any.new(full_name)
      hash["gem_dir"] = JSON::Any.new(gem_dir)
      hash["spec_path"] = JSON::Any.new(spec_path)
    end
    JSON::Any.new(hash)
  end
  data["gems"] = JSON::Any.new(entries)
  File.write(path, data.to_json)
end

# Rewrites only the `foo` entry's `extension_dir` (task-439); `nil` restores the
# installer's null, which must keep the historical no-op.
private def runtime_manifest_foo_extension(app : String, extension_dir : String?) : Nil
  path = runtime_manifest_path(app)
  data = JSON.parse(File.read(path)).as_h
  entries = data["gems"].as_a.map do |entry|
    hash = entry.as_h
    if hash["name"].as_s == "foo"
      hash["extension_dir"] = extension_dir ? JSON::Any.new(extension_dir) : JSON::Any.new(nil)
    end
    JSON::Any.new(hash)
  end
  data["gems"] = JSON::Any.new(entries)
  File.write(path, data.to_json)
end

private def runtime_sha256(path : String) : String
  Digest::SHA256.hexdigest(File.read(path))
end

# Replaces only the lock's `foo` spec row (4-space indent, end of line); the
# CHECKSUMS row has a different shape and keeps its ruby key in these fixtures.
private def runtime_lock_foo(app : String, spec : String) : Nil
  path = File.join(app, "Gemfile.lock")
  body = File.read(path)
  File.write(path, body.gsub(/^    foo \(0\.1\.0(?:-[^)]*)?\)$/m, "    foo (#{spec})"))
  # task-440: the install stamped the lockfile digest, so a rewritten lock must
  # re-stamp it exactly as a reinstall would; otherwise every exec below fails
  # closed on the digest before it can exercise the platform behaviour.
  manifest_path = runtime_manifest_path(app)
  if File.file?(manifest_path)
    data = JSON.parse(File.read(manifest_path)).as_h
    data["lockfile_digest"] = JSON::Any.new(runtime_sha256(path))
    File.write(manifest_path, data.to_json)
  end
end

describe "M9 runtime adapter (task-420)" do
  # task-433: fail closed on all three machine-local prerequisites for every
  # example, instead of letting the affected example silently degrade to pending.
  before_each { adapter_require_prerequisites! }

  it "activates manifest gems without loading bundler/setup, and the control run does load Bundler" do
    runtime_install_app("positive") do |bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "manifest-mode exec failed: #{evidence}"
      lines = runtime_probe_lines(stdout)
      # task-523: the manifest path defines the minimal `Bundler` shim and now
      # answers `Bundler.definition` with the manifest-backed Definition; it
      # still must not load `bundler/setup` (or any other reference Bundler
      # feature). This assertion replaces task-485's expected NotImplementedError:
      # implementing task-523 necessarily overturns it, and the dedicated
      # differential example below asserts the returned object field by field.
      lines["bundler"].should eq("defined"), "the minimal Bundler shim is missing: #{evidence}"
      lines["bundler_features"].should eq("no"), "a /bundler feature was loaded: #{evidence}"
      lines["bundler_definition"].should eq("returned"),
        "Bundler.definition did not return a Definition: #{evidence}"
      lines["loaded"].should eq("yes"), "Gem.loaded_specs lacks the manifest gem: #{evidence}"
      lines["loadpath"].should eq("yes"), "$LOAD_PATH lacks the manifest gem require_path: #{evidence}"
      lines["bundler_setup"].should eq("nil"), "BUNDLER_SETUP leaked into the manifest run: #{evidence}"
      lines["celerite_root"].should eq("set"), "CELERITE_RUNTIME_ROOT was not injected: #{evidence}"

      # task-525: the default path now uses the adapter when the gates pass, so
      # the escape hatch (`CELERITE_RUNTIME=reference`) is what proves Bundler
      # still wins on the same install tree.
      ENV["CELERITE_RUNTIME"] = "reference"
      control_code, control_stdout, control_stderr = runtime_run(bin, ["exec", "ruby", "probe.rb"], app)
      control_evidence = "status=#{control_code} stdout=#{control_stdout.inspect} stderr=#{control_stderr.inspect}"
      control_code.should eq(0), "control exec failed: #{control_evidence}"
      control = runtime_probe_lines(control_stdout)
      (control["bundler"] == "defined" || control["bundler_features"] == "yes").should be_true,
        "the control run proves nothing: it also avoided Bundler: #{control_evidence}"
      control["bundler_setup"].should eq("set"), "reference mode did not inject BUNDLER_SETUP: #{control_evidence}"

      # Default path (unset) now takes the adapter: RUBYOPT no longer carries
      # the reference setup entry.
      ENV.delete("CELERITE_RUNTIME")
      default_code, default_stdout, default_stderr = runtime_run(bin, ["exec", "ruby", "-e", "print ENV['RUBYOPT']"], app)
      default_evidence = "status=#{default_code} stdout=#{default_stdout.inspect} stderr=#{default_stderr.inspect}"
      default_code.should eq(0), "default exec failed: #{default_evidence}"
      default_stdout.should_not contain("/bundler/setup"), "default RUBYOPT still carries the bundler/setup entry: #{default_evidence}"
      default_stdout.should contain("assets/runtime/setup.rb"), "default RUBYOPT lacks the adapter: #{default_evidence}"

      # `CELERITE_RUNTIME=reference` is the D20 escape hatch back to the
      # reference runtime, unconditionally and without running the gates.
      ENV["CELERITE_RUNTIME"] = "reference"
      reference_code, reference_stdout, reference_stderr = runtime_run(bin, ["exec", "ruby", "-e", "print ENV['RUBYOPT']"], app)
      reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
      reference_code.should eq(0), "reference-mode RUBYOPT probe failed: #{reference_evidence}"
      reference_stdout.should contain("/bundler/setup"), "reference RUBYOPT lost the bundler/setup entry: #{reference_evidence}"
      reference_stdout.should_not contain("assets/runtime/setup.rb"), "reference RUBYOPT kept the adapter: #{reference_evidence}"

      # Manifest mode swaps exactly that entry for the adapter.
      ENV["CELERITE_RUNTIME"] = "manifest"
      manifest_code, manifest_stdout, manifest_stderr = runtime_run(bin, ["exec", "ruby", "-e", "print ENV['RUBYOPT']"], app)
      manifest_evidence = "status=#{manifest_code} stdout=#{manifest_stdout.inspect} stderr=#{manifest_stderr.inspect}"
      manifest_code.should eq(0), "manifest-mode RUBYOPT probe failed: #{manifest_evidence}"
      manifest_stdout.should contain("assets/runtime/setup.rb"), "RUBYOPT lacks the adapter: #{manifest_evidence}"
      manifest_stdout.should_not contain("/bundler/setup"), "RUBYOPT still references bundler/setup: #{manifest_evidence}"
    end
  end

  # task-523: the definition matrix from hanlin-t521, measured against the real
  # Bundler 4.0.24 on the same staged app. Every row compares a probe line from
  # the reference run with the adapter run; rows the adapter deliberately
  # changes carry the registered D-def number.
  it "matches Bundler 4.0.24's definition semantics except for the registered differences" do
    runtime_install_app("definition") do |bin, app|
      File.write(File.join(app, "definition_probe.rb"), DEFINITION_PROBE)
      reference_lib = runtime_reference_lib.gsub('\\', '/')
      reference_code, reference_stdout, reference_stderr =
        runtime_run("ruby", ["-I#{reference_lib}", "-rbundler/setup", "definition_probe.rb"], app)
      reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
      reference_code.should eq(0), "reference definition probe failed: #{reference_evidence}"
      reference = runtime_probe_lines(reference_stdout)

      ENV["CELERITE_RUNTIME"] = "manifest"
      adapter_code, adapter_stdout, adapter_stderr = runtime_run(bin, ["exec", "ruby", "definition_probe.rb"], app)
      adapter_evidence = "status=#{adapter_code} stdout=#{adapter_stdout.inspect} stderr=#{adapter_stderr.inspect}"
      adapter_code.should eq(0), "manifest-mode definition probe failed: #{adapter_evidence}"
      adapter = runtime_probe_lines(adapter_stdout)

      adapter["klass"].should eq("Bundler::Definition")
      reference["klass"].should eq("Bundler::Definition")
      adapter["dep_names"].should eq("foo")
      reference["dep_names"].should eq(adapter["dep_names"])
      adapter["dep_first_class"].should eq("Bundler::Dependency")
      reference["dep_first_class"].should eq(adapter["dep_first_class"])
      adapter["dep_requirement"].should eq("= 0.1.0") # D-def-1
      reference["dep_requirement"].should eq(adapter["dep_requirement"])
      adapter["dep_groups"].should eq("default")
      reference["dep_groups"].should eq(adapter["dep_groups"])
      adapter["dep_autorequire"].should eq("nil")
      reference["dep_autorequire"].should eq(adapter["dep_autorequire"])
      adapter["dep_source_nil"].should eq("true")
      reference["dep_source_nil"].should eq("true") # same as reference for this fixture
      adapter["dep_source_class"].should eq("nil")
      reference["dep_source_class"].should eq("nil")
      adapter["dep_platforms"].should eq("")
      reference["dep_platforms"].should eq("")
      adapter["dep_should_include"].should eq("true")
      reference["dep_should_include"].should eq("true")
      adapter["dep_current_env"].should eq("true")
      reference["dep_current_env"].should eq("true")
      adapter["dep_current_platform"].should eq("true")
      reference["dep_current_platform"].should eq("true")
      adapter["groups"].should eq("default")
      reference["groups"].should eq(adapter["groups"])

      bundler_spec = "bundler-#{ENV["CELERITE_REFERENCE_BUNDLER_VERSION"]}"
      # D-def-7: reference Definition#materialize appends the running Bundler
      # spec (definition.rb:776-777); the adapter only materializes manifest
      # entries that `activate` already wrote to Gem.loaded_specs.
      reference["specs"].should eq("#{bundler_spec},foo-0.1.0")
      adapter["specs"].should eq("foo-0.1.0")
      reference["specs_for_empty"].should eq("#{bundler_spec},foo-0.1.0")
      adapter["specs_for_empty"].should eq("foo-0.1.0")
      reference["specs_for_default"].should eq("#{bundler_spec},foo-0.1.0")
      adapter["specs_for_default"].should eq("foo-0.1.0")
      reference["specs_for_nope"].should eq(bundler_spec)
      reference["specs_for_nope_array"].should eq("false")
      adapter["specs_for_nope"].should eq("")
      adapter["specs_for_nope_array"].should eq("true")
      adapter["requested_groups"].should eq("default") # D-def-6
      reference["requested_groups"].should eq(adapter["requested_groups"])
      adapter["no_resolve_needed"].should eq("true") # D-def-3
      reference["no_resolve_needed"].should eq("true")
      adapter["validate_runtime"].should eq("nil")
      reference["validate_runtime"].should eq("nil")
      adapter["ensure_equivalent"].should eq("nil")
      reference["ensure_equivalent"].should eq("nil")

      # D-def-2: resolve/to_lock are not available on the runtime path.
      reference["resolve"].should eq("no-raise")
      adapter["resolve"].should eq("raised:Bundler::GemfileError")
      reference["resolve_caught"].should eq("no-raise")
      adapter["resolve_caught"].should eq("caught:Bundler::GemfileError")
      reference["to_lock"].should eq("no-raise")
      adapter["to_lock"].should eq("raised:Bundler::GemfileError")
      reference["to_lock_caught"].should eq("no-raise")
      adapter["to_lock_caught"].should eq("caught:Bundler::GemfileError")

      # D-def-4: memoization matches; unlock/different lockfile fail closed.
      adapter["definition_equal"].should eq("true")
      reference["definition_equal"].should eq("true")
      reference["unlock_true"].should eq("no-raise")
      adapter["unlock_true"].should eq("raised:Bundler::InvalidOption")
      reference["other_lockfile"].should eq("no-raise")
      adapter["other_lockfile"].should eq("raised:Bundler::InvalidOption")

      adapter["lockfile"].should eq("Gemfile.lock")
      reference["lockfile"].should eq(adapter["lockfile"])
      adapter["gemfiles"].should eq("Gemfile")
      reference["gemfiles"].should eq(adapter["gemfiles"])
      # D-def-8: reference keeps Pathname objects; the adapter exposes the
      # absolute-path String it was given (callers that only read the filename
      # or `to_s` see the same value).
      reference["lockfile_class"].should eq("Pathname")
      adapter["lockfile_class"].should eq("String")
      reference["gemfiles_class"].should eq("Pathname")
      adapter["gemfiles_class"].should eq("String")
      adapter["platforms"].should eq(reference["platforms"])
      adapter["platforms"].should_not be_empty
      # D-def-5: the container is an Array on the adapter, a SourceList in
      # reference Bundler; `Dependency#source` is nil on both (measured above).
      reference["sources"].should eq("Bundler::SourceList")
      adapter["sources"].should eq("Array")
    end
  end

  it "derives requested_groups from BUNDLE_WITHOUT/BUNDLE_WITH/BUNDLE_ONLY like Bundler 4.0.24" do
    runtime_install_app("definition-groups") do |bin, app|
      File.write(File.join(app, "definition_groups_probe.rb"), DEFINITION_GROUPS_PROBE)
      reference_lib = runtime_reference_lib.gsub('\\', '/')
      cases = [
        {"default", {} of String => String, "default"},
        {"without=default", {"BUNDLE_WITHOUT" => "default"}, ""},
        {"with=test", {"BUNDLE_WITH" => "test"}, "default,test"},
        {"only=nope", {"BUNDLE_ONLY" => "nope"}, ""},
        {"only=default", {"BUNDLE_ONLY" => "default"}, "default"},
        {"without=default+with=test+only=test", {"BUNDLE_WITHOUT" => "default", "BUNDLE_WITH" => "test", "BUNDLE_ONLY" => "test"}, "test"},
      ] of Tuple(String, Hash(String, String), String)

      cases.each do |(label, env, expected)|
        %w(BUNDLE_WITHOUT BUNDLE_WITH BUNDLE_ONLY).each { |key| ENV.delete(key) }
        env.each { |key, value| ENV[key] = value }
        ENV.delete("CELERITE_RUNTIME")

        reference_code, reference_stdout, reference_stderr =
          runtime_run("ruby", ["-I#{reference_lib}", "-rbundler/setup", "definition_groups_probe.rb"], app)
        reference_evidence = "#{label}: status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
        reference_code.should eq(0), "reference groups probe failed: #{reference_evidence}"
        reference = runtime_probe_lines(reference_stdout)["requested_groups"]

        ENV["CELERITE_RUNTIME"] = "manifest"
        adapter_code, adapter_stdout, adapter_stderr = runtime_run(bin, ["exec", "ruby", "definition_groups_probe.rb"], app)
        adapter_evidence = "#{label}: status=#{adapter_code} stdout=#{adapter_stdout.inspect} stderr=#{adapter_stderr.inspect}"
        adapter_code.should eq(0), "manifest-mode groups probe failed: #{adapter_evidence}"
        adapter = runtime_probe_lines(adapter_stdout)["requested_groups"]

        reference.should eq(expected), "#{label}: reference requested_groups drifted: #{reference_evidence}"
        adapter.should eq(expected), "#{label}: adapter requested_groups differs: #{adapter_evidence}" # D-def-6
      end
    end
  end

  # task-523: requirement 3 of the definition slice. Reference `bundler.rb:316`
  # reports the same message when it is invoked outside a project.
  it "raises Bundler::GemfileNotFound outside a project, like Bundler 4.0.24" do
    runtime_install_app("definition-no-gemfile") do |bin, app|
      # Bundler 4 searches upwards for a Gemfile, so the probe must run outside
      # the checkout tree; the checkout's parent has no Gemfile ancestor.
      outside = File.expand_path("..", File.expand_path("..", __DIR__))
      empty = File.join(outside, ".celerite-definition-no-gemfile-#{Process.pid}-#{Time.utc.to_unix_ms}")
      Dir.mkdir(empty)
      begin
        probe = <<-RUBY
          puts "cwd=" + Dir.pwd
          puts "bundle_gemfile=" + ENV["BUNDLE_GEMFILE"].inspect
          outcome = begin
            Bundler.definition
            "returned"
          rescue Exception => error
            "raised:" + error.class.to_s + ":" + error.message
          end
          puts "definition_outcome=" + outcome
          RUBY

        reference_lib = runtime_reference_lib.gsub('\\', '/')
        ENV.delete("BUNDLE_GEMFILE")
        reference_code, reference_stdout, reference_stderr =
          runtime_run("ruby", ["-I#{reference_lib}", "-rbundler", "-e", probe], empty)
        reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
        reference_code.should eq(0), "reference no-Gemfile probe failed: #{reference_evidence}"
        reference = runtime_probe_lines(reference_stdout)

        manifest = runtime_manifest_path(app)
        ENV["CELERITE_RUNTIME_ROOT"] = File.dirname(manifest)
        ENV["CELERITE_RUNTIME_MANIFEST"] = manifest
        ENV["CELERITE_RUNTIME_LOCK_DIGEST"] = runtime_sha256(File.join(app, "Gemfile.lock"))
        ENV.delete("BUNDLE_GEMFILE")
        adapter = File.expand_path("../assets/runtime/setup.rb", __DIR__).gsub('\\', '/')
        adapter_code, adapter_stdout, adapter_stderr =
          runtime_run("ruby", ["-r#{adapter}", "-e", probe], empty)
        adapter_evidence = "status=#{adapter_code} stdout=#{adapter_stdout.inspect} stderr=#{adapter_stderr.inspect}"
        adapter_code.should eq(0), "manifest-mode no-Gemfile probe failed: #{adapter_evidence}"
        lines = runtime_probe_lines(adapter_stdout)

        reference["definition_outcome"].should eq("raised:Bundler::GemfileNotFound:Could not locate Gemfile"), "reference probe: #{reference_evidence}"
        lines["definition_outcome"].should eq("raised:Bundler::GemfileNotFound:Could not locate Gemfile"), "manifest probe: #{adapter_evidence}"
      ensure
        ENV.delete("CELERITE_RUNTIME_ROOT")
        ENV.delete("CELERITE_RUNTIME_MANIFEST")
        ENV.delete("CELERITE_RUNTIME_LOCK_DIGEST")
        FileUtils.rm_rf(empty)
      end
    end
  end

  # task-691: D-def-9 (registered in docs/roadmap.md:179 from task-530, until
  # now code-inspected only). Reference Bundler 4.0.24 searches upwards for
  # the Gemfile and derives the lockfile in
  # `bundler/shared_helpers.rb:25-35` (`BUNDLE_LOCKFILE` wins, `gems.rb`
  # maps to `gems.locked`); the adapter's `default_gemfile`/
  # `default_lockfile` (`assets/runtime/setup.rb:618-627`) does neither.
  # The adapter side is direct-loaded (`-rassets/runtime/setup.rb`) exactly
  # like the example above, because `celerite exec` always exports
  # BUNDLE_GEMFILE/BUNDLE_LOCKFILE and would mask all three differences.
  it "registers D-def-9 definition path differences from Bundler 4.0.24" do
    runtime_install_app("definition-ddef9") do |_bin, app|
      probe_path = File.join(app, "definition_path_probe.rb").gsub('\\', '/')
      File.write(probe_path, <<-RUBY)
        outcome = nil
        lockfile = ""
        gemfiles = ""
        begin
          definition = Bundler.definition
          outcome = "returned"
          lockfile = File.basename(definition.lockfile.to_s)
          gemfiles = definition.gemfiles.map { |file| File.basename(file.to_s) }.join(",")
        rescue Exception => error
          outcome = "raised:" + error.class.to_s + ":" + error.message
        end
        puts "outcome=" + outcome
        puts "lockfile=" + lockfile
        puts "gemfiles=" + gemfiles
        RUBY
      reference_lib = runtime_reference_lib.gsub('\\', '/')
      adapter_path = File.expand_path("../assets/runtime/setup.rb", __DIR__).gsub('\\', '/')
      manifest = runtime_manifest_path(app)
      lock_digest = runtime_sha256(File.join(app, "Gemfile.lock"))
      env_keys = %w(BUNDLE_GEMFILE BUNDLE_LOCKFILE CELERITE_RUNTIME_ROOT CELERITE_RUNTIME_MANIFEST CELERITE_RUNTIME_LOCK_DIGEST CELERITE_RUNTIME)
      previous_env = env_keys.to_h { |key| {key, ENV[key]?} }
      begin
        # A: upward Gemfile search from a subdirectory of the app.
        subdir = File.join(app, "sub", "deeper")
        Dir.mkdir_p(subdir)
        ENV.delete("BUNDLE_GEMFILE")
        ENV.delete("BUNDLE_LOCKFILE")
        a_ref_code, a_ref_stdout, a_ref_stderr =
          runtime_run("ruby", ["-I#{reference_lib}", "-rbundler/setup", probe_path], subdir)
        a_ref_evidence = "status=#{a_ref_code} stdout=#{a_ref_stdout.inspect} stderr=#{a_ref_stderr.inspect}"
        a_ref_code.should eq(0), "reference upward-search probe failed: #{a_ref_evidence}"
        a_ref = runtime_probe_lines(a_ref_stdout)
        a_ref["outcome"].should eq("returned"), "reference upward probe: #{a_ref_evidence}"
        a_ref["lockfile"].should eq("Gemfile.lock"), "reference upward probe: #{a_ref_evidence}"
        a_ref["gemfiles"].should eq("Gemfile"), "reference upward probe: #{a_ref_evidence}"

        ENV["CELERITE_RUNTIME_ROOT"] = File.dirname(manifest)
        ENV["CELERITE_RUNTIME_MANIFEST"] = manifest
        ENV["CELERITE_RUNTIME_LOCK_DIGEST"] = lock_digest
        a_ad_code, a_ad_stdout, a_ad_stderr =
          runtime_run("ruby", ["-r#{adapter_path}", probe_path], subdir)
        a_ad_evidence = "status=#{a_ad_code} stdout=#{a_ad_stdout.inspect} stderr=#{a_ad_stderr.inspect}"
        a_ad_code.should eq(0), "adapter upward-search probe failed: #{a_ad_evidence}"
        a_ad = runtime_probe_lines(a_ad_stdout)
        a_ad["outcome"].should eq("raised:Bundler::GemfileNotFound:Could not locate Gemfile"), "adapter upward probe: #{a_ad_evidence}"

        # B: BUNDLE_LOCKFILE is honoured by the reference, ignored by
        # the adapter. The reference side uses plain `-rbundler` (not
        # `-rbundler/setup`): custom.lock does not exist, so setup would
        # fail while materializing before the probe could read
        # `definition.lockfile`; the probe only reads definition paths.
        ENV.delete("BUNDLE_GEMFILE")
        ENV["BUNDLE_LOCKFILE"] = File.join(app, "custom.lock")
        b_ref_code, b_ref_stdout, b_ref_stderr =
          runtime_run("ruby", ["-I#{reference_lib}", "-rbundler", probe_path], app)
        b_ref_evidence = "status=#{b_ref_code} stdout=#{b_ref_stdout.inspect} stderr=#{b_ref_stderr.inspect}"
        b_ref_code.should eq(0), "reference BUNDLE_LOCKFILE probe failed: #{b_ref_evidence}"
        b_ref = runtime_probe_lines(b_ref_stdout)
        b_ref["outcome"].should eq("returned"), "reference BUNDLE_LOCKFILE probe: #{b_ref_evidence}"
        b_ref["lockfile"].should eq("custom.lock"), "reference BUNDLE_LOCKFILE probe: #{b_ref_evidence}"
        b_ref["gemfiles"].should eq("Gemfile"), "reference BUNDLE_LOCKFILE probe: #{b_ref_evidence}"

        b_ad_code, b_ad_stdout, b_ad_stderr =
          runtime_run("ruby", ["-r#{adapter_path}", probe_path], app)
        b_ad_evidence = "status=#{b_ad_code} stdout=#{b_ad_stdout.inspect} stderr=#{b_ad_stderr.inspect}"
        b_ad_code.should eq(0), "adapter BUNDLE_LOCKFILE probe failed: #{b_ad_evidence}"
        b_ad = runtime_probe_lines(b_ad_stdout)
        b_ad["outcome"].should eq("returned"), "adapter BUNDLE_LOCKFILE probe: #{b_ad_evidence}"
        b_ad["lockfile"].should eq("Gemfile.lock"), "adapter BUNDLE_LOCKFILE probe: #{b_ad_evidence}"
        b_ad["gemfiles"].should eq("Gemfile"), "adapter BUNDLE_LOCKFILE probe: #{b_ad_evidence}"

        # C: a gems.rb project maps to gems.locked in the reference but
        # to gems.rb.lock in the adapter (Gemfile.lock stays untouched).
        # The reference side again uses `-rbundler` only, because
        # gems.locked does not exist and `-rbundler/setup` would fail
        # while materializing; the probe only reads definition paths.
        File.rename(File.join(app, "Gemfile"), File.join(app, "gems.rb"))
        ENV["BUNDLE_GEMFILE"] = File.join(app, "gems.rb")
        ENV.delete("BUNDLE_LOCKFILE")
        c_ref_code, c_ref_stdout, c_ref_stderr =
          runtime_run("ruby", ["-I#{reference_lib}", "-rbundler", probe_path], app)
        c_ref_evidence = "status=#{c_ref_code} stdout=#{c_ref_stdout.inspect} stderr=#{c_ref_stderr.inspect}"
        c_ref_code.should eq(0), "reference gems.rb probe failed: #{c_ref_evidence}"
        c_ref = runtime_probe_lines(c_ref_stdout)
        c_ref["outcome"].should eq("returned"), "reference gems.rb probe: #{c_ref_evidence}"
        c_ref["lockfile"].should eq("gems.locked"), "reference gems.rb probe: #{c_ref_evidence}"
        c_ref["gemfiles"].should eq("gems.rb"), "reference gems.rb probe: #{c_ref_evidence}"

        c_ad_code, c_ad_stdout, c_ad_stderr =
          runtime_run("ruby", ["-r#{adapter_path}", probe_path], app)
        c_ad_evidence = "status=#{c_ad_code} stdout=#{c_ad_stdout.inspect} stderr=#{c_ad_stderr.inspect}"
        c_ad_code.should eq(0), "adapter gems.rb probe failed: #{c_ad_evidence}"
        c_ad = runtime_probe_lines(c_ad_stdout)
        c_ad["outcome"].should eq("returned"), "adapter gems.rb probe: #{c_ad_evidence}"
        c_ad["lockfile"].should eq("gems.rb.lock"), "adapter gems.rb probe: #{c_ad_evidence}"
        c_ad["gemfiles"].should eq("gems.rb"), "adapter gems.rb probe: #{c_ad_evidence}"
      ensure
        env_keys.each do |key|
          if value = previous_env[key]?
            ENV[key] = value
          else
            ENV.delete(key)
          end
        end
      end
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

  it "fails closed when the lockfile no longer matches the recorded digest (task-440)" do
    runtime_install_app("t440-lock-digest") do |bin, app|
      ENV["CELERITE_RUNTIME"] = "manifest"
      manifest_path = runtime_manifest_path(app)
      recorded = JSON.parse(File.read(manifest_path)).as_h["lockfile_digest"].as_s?
      lock_path = File.join(app, "Gemfile.lock")
      original = runtime_sha256(lock_path)

      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "-e", "puts :ok"], app)
      positive = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "a manifest with the recorded digest was rejected: #{positive}"

      # The install is untouched; only the lockfile bytes change.
      File.write(lock_path, "#{File.read(lock_path)}\n")
      current = runtime_sha256(lock_path)
      current.should_not eq(original)

      drift_code, drift_stdout, drift_stderr = runtime_run(
        bin, ["exec", "ruby", "-e", "puts :should_not_run"], app
      )
      evidence = "status=#{drift_code} stdout=#{drift_stdout.inspect} stderr=#{drift_stderr.inspect}"
      drift_code.should eq(1), "a stale manifest digest was accepted: #{evidence}"
      drift_stdout.should_not contain("should_not_run"), "user code ran after the digest mismatch: #{evidence}"
      drift_stderr.should contain(
        "celerite-runtime: runtime manifest was built from a different Gemfile.lock " \
        "(manifest #{recorded}, current #{current})"
      ), "digest mismatch message is wrong: #{evidence}"

      # The install recorded the bytes it shipped; a parent build records null.
      recorded.should eq(original)
    end
  end

  # task-442: `install --no-lock` leaves the project without a Gemfile.lock.
  # The manifest still exists (with a null digest), so the old path reached
  # `Definition#lockfile!` and surfaced exit 20 "Could not find ... for
  # resolution". The manifest prerequisite must now be reported directly and
  # the user command must never start.
  it "fails closed with exit 5 when the manifest exists but the project has no lockfile (task-442)" do
    runtime_install_app("no-lock", install_args: ["install", "--no-lock"]) do |bin, app|
      lock_path = File.join(app, "Gemfile.lock")
      File.file?(lock_path).should be_false, "install --no-lock wrote a lockfile"
      manifest_path = runtime_manifest_path(app)
      File.file?(manifest_path).should be_true, "install --no-lock wrote no manifest"
      JSON.parse(File.read(manifest_path)).as_h["lockfile_digest"].as_s?.should be_nil,
        "a no-lock manifest recorded a digest"

      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "-e", "puts :should_not_run"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(5), "the no-lock manifest path did not fail closed with 5: #{evidence}"
      stdout.should be_empty, "the user command ran without a lockfile: #{evidence}"
      stderr.should eq("celerite-runtime: runtime manifest requires a Gemfile.lock\n"),
        "the fail-closed message is wrong: #{evidence}"
    end
  end

  # task-442 positive control: adding the lock back keeps the manifest path
  # working and still hands the adapter the digest task-440 introduced. A no-op
  # successful run would prove nothing, so the child prints the digest it saw.
  it "keeps the manifest path working after a lockfile is added (task-442)" do
    runtime_install_app("no-lock-then-lock", install_args: ["install", "--no-lock"]) do |bin, app|
      lock_path = File.join(app, "Gemfile.lock")
      File.file?(lock_path).should be_false, "install --no-lock wrote a lockfile"

      install_code, install_stdout, install_stderr = runtime_run(bin, ["install"], app)
      install_evidence = "status=#{install_code} stdout=#{install_stdout.inspect} stderr=#{install_stderr.inspect}"
      install_code.should eq(0), "the locking install failed: #{install_evidence}"
      File.file?(lock_path).should be_true, "the locking install wrote no lockfile"

      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(
        bin, ["exec", "ruby", "-e", "print ENV['CELERITE_RUNTIME_LOCK_DIGEST']"], app
      )
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "the locked manifest path failed: #{evidence}"
      stdout.should eq(runtime_sha256(lock_path)),
        "the adapter did not receive the current lockfile digest: #{evidence}"
    end
  end

  it "matches `bundle exec ruby app.rb` byte for byte when the manifest path is active" do
    runtime_install_app("differential") do |bin, app|
      bundle_exe = runtime_reference_bundle.not_nil!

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
      bundle_exe = runtime_reference_bundle.not_nil!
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

  # task-437: measured in task-435, the installed stub gemspec does not encode
  # the platform, so `Gem.loaded_specs["foo"].full_name` stayed `foo-0.1.0` even
  # when the manifest published `foo-0.1.0-<platform>`. The adapter must copy the
  # manifest platform onto the loaded spec, leave `ruby`/empty rows untouched,
  # and contain a malformed platform to a single stderr line.
  it "gives activated specs the platform recorded in the manifest (task-437)" do
    gemfile = "source \"file:///__INDEX__\"\n\ngem \"foo\", \"0.1.0\"\ngem \"bar\", \"0.1.0\"\n"
    runtime_install_app("platform", gemfile) do |bin, app|
      local = Celerite::Gem::Platform.local.to_s
      install_root = File.dirname(runtime_manifest_path(app))
      File.write(File.join(app, "platform_probe.rb"), RUNTIME_PLATFORM_PROBE)
      ENV["CELERITE_RUNTIME"] = "manifest"

      # (a) publish the native variant and select it from the lock.
      native_dir = "gems/foo-0.1.0-#{local}"
      native_spec = "specifications/foo-0.1.0-#{local}.gemspec"
      FileUtils.cp_r(File.join(install_root, "gems/foo-0.1.0"), File.join(install_root, native_dir))
      FileUtils.cp(File.join(install_root, "specifications/foo-0.1.0.gemspec"), File.join(install_root, native_spec))
      runtime_manifest_foo_variant(app, local, "foo-0.1.0-#{local}", native_dir, native_spec)
      runtime_lock_foo(app, "0.1.0-#{local}")

      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "platform_probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "native manifest exec failed: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["full_name"].should eq("foo-0.1.0-#{local}"),
        "the activated spec kept the ruby full_name instead of the manifest variant: #{evidence}"
      lines["platform"].should eq(local),
        "Gem.loaded_specs[\"foo\"].platform is not the manifest platform: #{evidence}"
      lines["loadpath"].should contain("/gems/foo-0.1.0-#{local}/lib"),
        "the native variant lib is not on $LOAD_PATH: #{evidence}"
      lines["bar"].should eq("yes"), "the platform correction broke activation of the other gems: #{evidence}"

      # (b) `ruby` and "" rows carry no platform: the loaded spec stays ruby.
      runtime_lock_foo(app, "0.1.0")
      {"ruby", ""}.each do |row_platform|
        runtime_manifest_foo_variant(app, row_platform, "foo-0.1.0", "gems/foo-0.1.0", "specifications/foo-0.1.0.gemspec")
        ruby_code, ruby_stdout, ruby_stderr = runtime_run(bin, ["exec", "ruby", "platform_probe.rb"], app)
        ruby_evidence = "platform=#{row_platform.inspect} status=#{ruby_code} stdout=#{ruby_stdout.inspect} stderr=#{ruby_stderr.inspect}"
        ruby_code.should eq(0), "ruby-row exec failed: #{ruby_evidence}"
        ruby_lines = runtime_probe_lines(ruby_stdout)
        ruby_lines["full_name"].should eq("foo-0.1.0"), "the ruby row was rewritten: #{ruby_evidence}"
        ruby_lines["platform"].should eq("ruby"), "the ruby row gained a platform: #{ruby_evidence}"
        ruby_stderr.should_not contain("cannot apply manifest platform"),
          "a #{row_platform.inspect} row was reported as a correction failure: #{ruby_evidence}"
      end

      # (c) malformed platform: keep the ruby spec, warn once, keep activating.
      runtime_manifest_foo_variant(app, "not a platform", "foo-0.1.0", "gems/foo-0.1.0", "specifications/foo-0.1.0.gemspec")
      invalid_code, invalid_stdout, invalid_stderr = runtime_run(bin, ["exec", "ruby", "platform_probe.rb"], app)
      invalid_evidence = "status=#{invalid_code} stdout=#{invalid_stdout.inspect} stderr=#{invalid_stderr.inspect}"
      invalid_code.should eq(0), "a malformed manifest platform aborted activation: #{invalid_evidence}"
      invalid_lines = runtime_probe_lines(invalid_stdout)
      invalid_lines["full_name"].should eq("foo-0.1.0"), "the failed correction left a half-applied platform: #{invalid_evidence}"
      invalid_lines["platform"].should eq("ruby"), "the failed correction did not restore the original platform: #{invalid_evidence}"
      invalid_lines["bar"].should eq("yes"), "the failed correction skipped the other gems: #{invalid_evidence}"
      warnings = invalid_stderr.lines.select { |line| line.includes?("cannot apply manifest platform") }
      warnings.size.should eq(1), "expected exactly one correction warning: #{invalid_evidence}"
      invalid_stderr.should contain("\"not a platform\""), "the warning does not name the bad platform: #{invalid_evidence}"
    end
  end

  # task-439: the installer records a native gem's compiled-artifact dir in
  # `extension_dir`, but the adapter aborted the whole activation when that dir
  # was gone, and put the dir *before* the gem's `lib`. RubyGems'
  # `full_require_paths` orders `require_paths` first and the extension dir
  # after, so `Kernel.require` must see the same layout here as under
  # `bundle exec`.
  it "puts the manifest extension dir after the gem's lib on $LOAD_PATH (task-439)" do
    gemfile = "source \"file:///__INDEX__\"\n\ngem \"foo\", \"0.1.0\"\ngem \"bar\", \"0.1.0\"\n"
    runtime_install_app("extension", gemfile) do |bin, app|
      install_root = File.dirname(runtime_manifest_path(app))
      foo_lib = File.join(install_root, "gems", "foo-0.1.0", "lib")
      # Stand-ins for a compiled feature: the wrapper in `lib` requires the
      # artifact that only exists in the side directory.
      File.write(File.join(foo_lib, "native_demo.rb"),
        "require \"native_demo_ext\"\nputs \"native_demo=loaded\"\n")
      extension_rel = "extensions/task439/foo-0.1.0"
      extension_dir = File.join(install_root, extension_rel)
      Dir.mkdir_p(extension_dir)
      File.write(File.join(extension_dir, "native_demo_ext.rb"), "puts \"native_demo_ext=loaded\"\n")
      File.write(File.join(app, "extension_probe.rb"), RUNTIME_EXTENSION_PROBE)
      File.write(File.join(app, "loadpath_probe.rb"), RUNTIME_LOADPATH_PROBE)
      ENV["CELERITE_RUNTIME"] = "manifest"

      # (a) recorded dir: require succeeds and the dir follows the gem's lib.
      runtime_manifest_foo_extension(app, extension_rel)
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "extension_probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "the extension dir did not reach $LOAD_PATH: #{evidence}"
      stdout.should contain("native_demo_ext=loaded"), "Kernel.require missed the extension artifact: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["native_demo"].should eq("loaded"), "the wrapper gem did not load: #{evidence}"
      lines["lib_index"].to_i.should be >= 0, "the gem lib is not on $LOAD_PATH: #{evidence}"
      lines["ext_index"].to_i.should be >= 0, "the extension dir is not on $LOAD_PATH: #{evidence}"
      lines["order"].should eq("lib-first"),
        "RubyGems puts extension_dir after require_paths, the adapter did not: #{evidence}"
      lines["bar"].should eq("yes"), "the extension unshift disturbed the other gems: #{evidence}"
      stderr.should_not contain("extension_dir missing"), "the present dir was reported missing: #{evidence}"

      # (b) null: unchanged behaviour, the artifact stays unreachable.
      runtime_manifest_foo_extension(app, nil)
      null_code, _null_stdout, null_stderr = runtime_run(bin, ["exec", "ruby", "extension_probe.rb"], app)
      null_evidence = "status=#{null_code} stderr=#{null_stderr.inspect}"
      null_code.should_not eq(0), "a null extension_dir still activated the feature: #{null_evidence}"
      null_stderr.should contain("LoadError"), "the missing extension feature did not raise LoadError: #{null_evidence}"
      null_stderr.should_not contain("extension_dir missing"), "a null extension_dir produced a warning: #{null_evidence}"

      # (c) recorded but gone: skip with one warning, keep the rest activated.
      missing_rel = "extensions/task439/missing-#{Process.pid}"
      runtime_manifest_foo_extension(app, missing_rel)
      missing_code, missing_stdout, missing_stderr = runtime_run(bin, ["exec", "ruby", "loadpath_probe.rb"], app)
      missing_evidence = "status=#{missing_code} stdout=#{missing_stdout.inspect} stderr=#{missing_stderr.inspect}"
      missing_code.should eq(0), "a missing extension_dir aborted the activation: #{missing_evidence}"
      missing_lines = runtime_probe_lines(missing_stdout)
      missing_lines["ext"].should eq("no"), "the missing dir was added to $LOAD_PATH: #{missing_evidence}"
      missing_lines["bar"].should eq("yes"), "the missing dir skipped the remaining gems: #{missing_evidence}"
      warnings = missing_stderr.lines.select { |line| line.includes?("extension_dir missing") }
      warnings.size.should eq(1), "expected exactly one missing-extension warning: #{missing_evidence}"
      missing_stderr.should contain(missing_rel), "the warning does not name the missing dir: #{missing_evidence}"
    end
  end

  it "turns red when the adapter injection is absent (parent-commit binary control)" do
    baseline = runtime_baseline_bin.not_nil!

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

  # task-527: live in this file rather than in a new
  # `spec/m9_runtime_error_chain_spec.cr` because every helper the examples need
  # (`runtime_install_app`, `runtime_with_environment`, `runtime_run`,
  # `runtime_reference_lib`, `adapter_require_prerequisites!`) is file-private
  # here; a second file would duplicate the gating and drift from it.
  #
  # E2: adapter alone. The hierarchy and the status codes must already match
  # `errors.rb` before the reference Bundler ever shows up.
  it "declares the reference error hierarchy and status codes (task-527)" do
    runtime_install_app("error-chain-adapter") do |bin, app|
      File.write(File.join(app, "error_chain_probe.rb"), RUNTIME_ERROR_CHAIN_ADAPTER_PROBE)
      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "error_chain_probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "adapter error-chain probe failed: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["adapter_loaded"].should eq("yes"), "the adapter did not load: #{evidence}"
      lines["gem_require_error_superclass"].should eq("Bundler::BundlerError"),
        "GemRequireError does not inherit BundlerError: #{evidence}"
      lines["ancestors"].should eq("Bundler::GemRequireError,Bundler::BundlerError,StandardError"),
        "the adapter hierarchy differs from the reference: #{evidence}"
      lines["gemfile_error_status"].should eq("4"), "GemfileError status_code changed: #{evidence}"
      lines["gemfile_not_found_status"].should eq("10"), "GemfileNotFound status_code changed: #{evidence}"
      lines["invalid_option_status"].should eq("15"), "InvalidOption status_code changed: #{evidence}"
      # The pinned 4.0.24 does declare `status_code(24)` (errors.rb:142), so the
      # adapter mirrors it instead of leaving the code absent.
      lines["gem_require_error_status"].should eq("24"), "GemRequireError status_code is not 24: #{evidence}"
      lines["gem_require_error_orig"].should eq("inner"),
        "GemRequireError lost its (orig_exception, msg) constructor contract: #{evidence}"
    end
  end

  # E1: the defect itself. After the adapter is loaded, requiring the real
  # Bundler 4.0.24 must reopen the classes instead of raising TypeError.
  it "lets Bundler 4.0.24 reopen the adapter's error classes (task-527)" do
    runtime_install_app("error-chain-require") do |bin, app|
      File.write(File.join(app, "error_chain_require_probe.rb"), RUNTIME_ERROR_CHAIN_REQUIRE_PROBE)
      reference_lib = runtime_reference_lib.gsub('\\', '/')
      ENV["CELERITE_RUNTIME"] = "manifest"
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "-I#{reference_lib}", "error_chain_require_probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "requiring the reference Bundler after the adapter failed: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["adapter_loaded"].should eq("yes"), "the adapter did not load: #{evidence}"
      lines["bundler_before"].should eq("defined"), "the adapter did not define Bundler first: #{evidence}"
      lines["bundler_loaded"].should eq("yes"), "require \"bundler\" aborted: #{evidence}"
      lines["errors_ok"].should eq("yes"), "the reopened error classes are inconsistent: #{evidence}"
      lines["codes"].should eq("4,10,15"), "status codes changed across the reopen: #{evidence}"
      lines["gem_require_error_status"].should eq("24"),
        "GemRequireError.status_code changed across the reopen: #{evidence}"
      lines["ancestors"].should eq("Bundler::GemRequireError,Bundler::BundlerError,StandardError"),
        "the reopened hierarchy differs from the reference: #{evidence}"
      (stdout + stderr).should_not contain("superclass mismatch"),
        "the superclass mismatch survived: #{evidence}"
    end
  end

  # E3: red control. `b7948e2` is the commit this task starts from and its
  # adapter still declared `GemRequireError < StandardError`. If
  # `CELERITE_RUNTIME_ADAPTER` were ignored, this example would run the fixed
  # in-tree adapter and pass; going red proves the pre-fix file was executed.
  it "turns red on the parent adapter's GemRequireError superclass (task-527)" do
    runtime_install_app("error-chain-parent") do |bin, app|
      parent_adapter = runtime_parent_adapter_file("b7948e2", app)
      File.write(File.join(app, "error_chain_require_probe.rb"), RUNTIME_ERROR_CHAIN_REQUIRE_PROBE)
      reference_lib = runtime_reference_lib.gsub('\\', '/')
      ENV["CELERITE_RUNTIME"] = "manifest"
      ENV["CELERITE_RUNTIME_ADAPTER"] = parent_adapter
      code, stdout, stderr = runtime_run(bin, ["exec", "ruby", "-I#{reference_lib}", "error_chain_require_probe.rb"], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should_not eq(0), "the parent adapter already survived the reopen: #{evidence}"
      lines = runtime_probe_lines(stdout)
      lines["adapter_loaded"].should eq("yes"), "the parent adapter did not load: #{evidence}"
      lines["bundler_loaded"].should eq("no"), "require \"bundler\" did not abort: #{evidence}"
      lines["typeerror"].should eq("superclass mismatch for class GemRequireError"),
        "the parent adapter failed for another reason: #{evidence}"
      (stdout + stderr).should contain("superclass mismatch for class GemRequireError"),
        "the failure does not name the mismatch: #{evidence}"
    end
  end
end

# task-435: `runtime_scope_full_names` used to key manifest entries by
# name+version, so a cumulative manifest holding both `foo-0.1.0` (ruby) and
# `foo-0.1.0-<platform>` collapsed onto whichever row came first, usually the
# ruby one. These examples call the function directly, so they need neither an
# install tree nor the machine-local Bundler checkout above.
private def with_runtime_scope_definition(lock_body : String, &) : Nil
  root = File.join(RUNTIME_SPEC_ROOT, "platform-scope-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  previous = ENV["BUNDLE_GEMFILE"]?
  begin
    gemfile = File.join(root, "Gemfile")
    File.write(gemfile, "source \"https://rubygems.org\"\n")
    File.write("#{gemfile}.lock", lock_body)
    ENV["BUNDLE_GEMFILE"] = gemfile
    yield Celerite::Definition.new
  ensure
    if previous
      ENV["BUNDLE_GEMFILE"] = previous
    else
      ENV.delete("BUNDLE_GEMFILE")
    end
    FileUtils.rm_rf(root)
  end
end

private def runtime_scope_lock(platform : String?) : String
  lines = [
    "GEM",
    "  remote: https://rubygems.org/",
    "  specs:",
    "    foo (0.1.0)",
  ]
  lines << "    foo (0.1.0-#{platform})" if platform
  lines << ""
  lines << "PLATFORMS"
  lines << "  ruby"
  lines << "  #{platform}" if platform
  lines << ""
  lines << "DEPENDENCIES"
  lines << "  foo"
  lines << ""
  lines << "BUNDLED WITH"
  lines << "   4.0.24"
  lines.join("\n") + "\n"
end

private def runtime_scope_gem(platform : String, full_name : String) : Celerite::RuntimeManifest::RuntimeGem
  Celerite::RuntimeManifest::RuntimeGem.new(
    name: "foo",
    version: "0.1.0",
    platform: platform,
    full_name: full_name,
    bindir: "bin",
    gem_dir: "gems/#{full_name}",
    spec_path: "specifications/#{full_name}.gemspec",
    build_complete: true,
  )
end

private def runtime_scope_manifest(gems : Array(Celerite::RuntimeManifest::RuntimeGem)) : Celerite::RuntimeManifest
  Celerite::RuntimeManifest.new(
    generator: "celerite spec",
    ruby_abi: "4.0.0",
    platform: Celerite::Gem::Platform.local.to_s,
    install_root: File.join(RUNTIME_SPEC_ROOT, "unused"),
    generated_at: "2026-12-05T00:00:00Z",
    gems: gems,
  )
end

# task-436: the new examples reproduce the measured Windows divergence, where
# the lock's platform string (`x64-mingw`) matches the host while the manifest
# native row is `x64-mingw-ucrt`. On any other host those two Windows-shaped
# examples skip instead of reporting a false red.
private def require_mingw_ucrt(example : String) : Nil
  local = Celerite::Gem::Platform.local.to_s
  return if local == "x64-mingw-ucrt"
  pending! "#{example} is Windows-shaped (x64-mingw vs x64-mingw-ucrt); local platform is #{local}"
end

describe "M9 runtime scope platform matching (task-435)" do
  it "keeps the lock's platform variant when the manifest also lists the ruby row" do
    local = Celerite::Gem::Platform.local.to_s
    with_runtime_scope_definition(runtime_scope_lock(local)) do |definition|
      # The ruby row is listed first: the pre-task-435 name+version lookup
      # kept this one and scoped the wrong variant.
      manifest = runtime_scope_manifest([
        runtime_scope_gem("ruby", "foo-0.1.0"),
        runtime_scope_gem(local, "foo-0.1.0-#{local}"),
      ])
      Celerite::Commands.runtime_scope_full_names(definition, manifest).should eq(["foo-0.1.0-#{local}"])
    end
  end

  it "uses the ruby row when the lock and the manifest only have ruby" do
    with_runtime_scope_definition(runtime_scope_lock(nil)) do |definition|
      manifest = runtime_scope_manifest([runtime_scope_gem("ruby", "foo-0.1.0")])
      Celerite::Commands.runtime_scope_full_names(definition, manifest).should eq(["foo-0.1.0"])
    end
  end

  # task-436: the ruby row is a fallback, not a priority. Before the fix the
  # exact-string check missed and the ruby row won before native matching ran.
  it "prefers a matching native row over ruby when the lock's platform string differs (task-436)" do
    require_mingw_ucrt("the x64-mingw lock scenario")
    with_runtime_scope_definition(runtime_scope_lock("x64-mingw")) do |definition|
      manifest = runtime_scope_manifest([
        runtime_scope_gem("ruby", "foo-0.1.0"),
        runtime_scope_gem("x64-mingw-ucrt", "foo-0.1.0-x64-mingw-ucrt"),
      ])
      Celerite::Commands.runtime_scope_full_names(definition, manifest).should eq(["foo-0.1.0-x64-mingw-ucrt"])
    end
  end

  it "picks the smallest native specificity when several native rows match (task-436)" do
    require_mingw_ucrt("the x64-mingw lock scenario")
    with_runtime_scope_definition(runtime_scope_lock("x64-mingw")) do |definition|
      manifest = runtime_scope_manifest([
        runtime_scope_gem("universal-mingw", "foo-0.1.0-universal-mingw"),
        runtime_scope_gem("x64-mingw-ucrt", "foo-0.1.0-x64-mingw-ucrt"),
      ])
      Celerite::Commands.runtime_scope_full_names(definition, manifest).should eq(["foo-0.1.0-x64-mingw-ucrt"])
    end
  end

  it "falls back to the lock full_name when every manifest row is for another platform (task-436)" do
    with_runtime_scope_definition(runtime_scope_lock(nil)) do |definition|
      manifest = runtime_scope_manifest([
        runtime_scope_gem("sparc-solaris-2.8", "foo-0.1.0-sparc-solaris-2.8"),
      ])
      Celerite::Commands.runtime_scope_full_names(definition, manifest).should eq(["foo-0.1.0"])
    end
  end

  it "takes the first row when every manifest platform is empty (task-436)" do
    with_runtime_scope_definition(runtime_scope_lock(nil)) do |definition|
      manifest = runtime_scope_manifest([
        runtime_scope_gem("", "foo-0.1.0"),
        runtime_scope_gem("", "foo-0.1.0-second"),
      ])
      Celerite::Commands.runtime_scope_full_names(definition, manifest).should eq(["foo-0.1.0"])
    end
  end
end
