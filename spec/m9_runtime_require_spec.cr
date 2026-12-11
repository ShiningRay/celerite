require "./spec_helper"

# M9 / task-485: the manifest path's minimal `Bundler.setup`/`Bundler.require`.
#
# The contract spans a process boundary (`celerite exec` swaps RUBYOPT for
# assets/runtime/setup.rb), so every assertion drives the real CLI, the real
# Ruby, and a real install tree written by `celerite install`.
private REQUIRE_SPEC_ROOT = File.expand_path("../.tmp-t485", __DIR__)
private REQUIRE_FIXTURE   = File.expand_path("../fixtures/differential/runtime-require-app", __DIR__)

private REQUIRE_DEFAULT_PROBE = <<-RUBY
  def feature?(suffix)
    $LOADED_FEATURES.any? { |path| path.tr("\\\\", "/").end_with?("/\#{suffix}") }
  end
  Bundler.require
  puts "plain=\#{feature?("lib/plain.rb")}"
  puts "mapped=\#{feature?("lib/mapped/deep.rb")}"
  puts "off=\#{feature?("lib/off.rb")}"
  puts "bool=\#{feature?("lib/bool.rb")}"
  puts "testonly=\#{feature?("lib/testonly.rb")}"
  puts "hyphen=\#{feature?("lib/foo/bar.rb")}"
  puts "hyphen_literal=\#{feature?("lib/foo-bar.rb")}"
  puts "broken=\#{feature?("lib/broken.rb")}"
  plain_path = $LOADED_FEATURES.find { |path| path.tr("\\\\", "/").end_with?("/lib/plain.rb") }
  puts "plain_feature=\#{plain_path}"
  puts "plain_full_name=\#{Gem.loaded_specs["plain"]&.full_name}"
  RUBY

private REQUIRE_TEST_PROBE = <<-RUBY
  def feature?(suffix)
    $LOADED_FEATURES.any? { |path| path.tr("\\\\", "/").end_with?("/\#{suffix}") }
  end
  Bundler.require(:test)
  puts "testonly=\#{feature?("lib/testonly.rb")}"
  puts "plain=\#{feature?("lib/plain.rb")}"
  puts "mapped=\#{feature?("lib/mapped/deep.rb")}"
  puts "off=\#{feature?("lib/off.rb")}"
  RUBY

private REQUIRE_SETUP_PROBE = <<-RUBY
  first = Bundler.setup
  second = Bundler.setup
  puts "setup_self=\#{first.equal?(Bundler) && second.equal?(Bundler)}"
  before = $LOAD_PATH.dup
  Bundler.setup
  puts "setup_idempotent=\#{$LOAD_PATH == before}"
  puts "group_setup_self=\#{Bundler.setup(:test).equal?(Bundler)}"
  puts "definition=\#{begin; Bundler.definition; "returned"; rescue NotImplementedError; "not_implemented"; rescue StandardError; "error"; end}"
  RUBY

private def require_spec_bin : String
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]? || CeleriteSpec.binary_path
  unless File.file?(candidate)
    fail("m9 runtime require needs #{CeleriteSpec.binary_path}: build it with `shards build` (or point CELERITE_RUNTIME_TEST_BINARY at an existing build)")
  end
  candidate
end

private def require_spec_reference_lib : String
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

private def require_spec_reference_bundle : String?
  bundler_lib = require_spec_reference_lib
  return nil if bundler_lib.empty?
  candidate = File.expand_path("../exe/bundle", bundler_lib)
  File.file?(candidate) ? candidate : nil
end

private def require_spec_run(bin : String, args : Array(String), app : String) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: app, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

private def require_spec_environment(app : String, &) : Nil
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
    reference = require_spec_reference_lib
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

private def require_spec_manifest_path(root : String) : String
  ruby_root = File.join(root, "bundle", "ruby")
  if File.directory?(ruby_root)
    Dir.children(ruby_root).each do |entry|
      candidate = File.join(ruby_root, entry, Celerite::RuntimeManifest::FILENAME)
      return candidate if File.file?(candidate)
    end
  end
  File.join(ruby_root, "missing", Celerite::RuntimeManifest::FILENAME)
end

private def require_spec_install(label : String, &) : Nil
  bin = require_spec_bin
  root = File.join(REQUIRE_SPEC_ROOT, "#{label}-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(root)
  begin
    FileUtils.cp_r(File.join(REQUIRE_FIXTURE, "gem-repo"), File.join(root, "gem-repo"))
    File.write(File.join(root, "app.rb"), File.read(File.join(REQUIRE_FIXTURE, "app.rb")))
    gemfile = File.read(File.join(REQUIRE_FIXTURE, "Gemfile"))
    File.write(File.join(root, "Gemfile"), gemfile.gsub("file:///__INDEX__", file_source_url(File.join(root, "gem-repo"))))

    require_spec_environment(root) do
      code, stdout, stderr = require_spec_run(bin, ["install"], root)
      code.should eq(0), "celerite install failed: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      manifest = require_spec_manifest_path(root)
      File.file?(manifest).should be_true,
        "celerite install wrote no #{Celerite::RuntimeManifest::FILENAME} below #{root}; " \
        "stdout=#{stdout.inspect} stderr=#{stderr.inspect} entries=#{Dir.children(root)}"
      yield bin, root, manifest
    end
  ensure
    FileUtils.rm_rf(root)
  end
end

private def require_spec_lines(stdout : String) : Hash(String, String)
  stdout.lines.each_with_object({} of String => String) do |line, values|
    key, value = line.split("=", 2)
    values[key] = value.to_s unless key.nil? || value.nil?
  end
end

private def require_spec_gems(manifest : String) : Hash(String, JSON::Any)
  JSON.parse(File.read(manifest))["gems"].as_a.each_with_object({} of String => JSON::Any) do |gem, values|
    values[gem["name"].as_s] = gem
  end
end

describe "M9 runtime Bundler.require shim (task-485)" do
  it "honours Gemfile groups and :require options, and fails like Bundler on a missing feature" do
    require_spec_install("require") do |bin, app, manifest|
      gems = require_spec_gems(manifest)

      # Manifest schema v2: nil (no :require option) / [] (require: false) /
      # declared feature / normalized `require: true` stay distinguishable.
      gems["plain"]["autorequire"].raw.should be_nil
      gems["plain"]["groups"].as_a.map(&.as_s).should eq(["default"])
      gems["mapped"]["autorequire"].as_a.map(&.as_s).should eq(["mapped/deep"])
      gems["off"]["autorequire"].as_a.should be_empty
      gems["bool"]["autorequire"].as_a.map(&.as_s).should eq(["bool"])
      gems["testonly"]["groups"].as_a.map(&.as_s).should eq(["test"])
      gems["testonly"]["autorequire"].raw.should be_nil
      gems["foo-bar"]["autorequire"].raw.should be_nil
      gems["broken"]["groups"].as_a.map(&.as_s).should eq(["broken"])
      gems["broken"]["autorequire"].as_a.map(&.as_s).should eq(["broken/missing"])
      gems.values.map(&.["metadata_source"]).compact.uniq.should eq(["plan"])

      ENV["CELERITE_RUNTIME"] = "manifest"

      # No-argument `Bundler.require` selects exactly :default.
      code, stdout, stderr = require_spec_run(bin, ["exec", "ruby", "-e", REQUIRE_DEFAULT_PROBE], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "default Bundler.require failed: #{evidence}"
      default_evidence = evidence
      default_lines = require_spec_lines(stdout)
      default_lines["plain"].should eq("true"), "plain was not required by default: #{evidence}"
      default_lines["mapped"].should eq("true"), "mapped/deep was not required: #{evidence}"
      default_lines["bool"].should eq("true"), "require: true did not require the gem name: #{evidence}"
      default_lines["off"].should eq("false"), "require: false gem was required: #{evidence}"
      default_lines["testonly"].should eq("false"), "the :test group leaked into default require: #{evidence}"
      default_lines["broken"].should eq("false"), "the :broken group leaked into default require: #{evidence}"
      default_lines["hyphen"].should eq("true"), "hyphen fallback did not load foo/bar: #{evidence}"
      default_lines["hyphen_literal"].should eq("false"), "the literal foo-bar feature was loaded: #{evidence}"

      # The loaded feature and loaded spec must come from this manifest entry,
      # not from an ambient gem with the same name (anti false-green).
      # `gem_dir` is relative to the manifest's install root (the directory that
      # holds the manifest), which is `bundle/ruby/<abi>` for a celerite install.
      expected_feature = File.join(File.dirname(manifest), gems["plain"]["gem_dir"].as_s, "lib", "plain.rb").tr("\\", "/")
      default_lines["plain_feature"].tr("\\", "/").should eq(expected_feature)
      default_lines["plain_full_name"].should eq(gems["plain"]["full_name"].as_s)

      # `Bundler.require(:test)` selects only the test group, even though the
      # setup call above activated every manifest spec at load-path level.
      code, stdout, stderr = require_spec_run(bin, ["exec", "ruby", "-e", REQUIRE_TEST_PROBE], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "Bundler.require(:test) failed: #{evidence}"
      lines = require_spec_lines(stdout)
      lines["testonly"].should eq("true"), "the :test gem was not required: #{evidence}"
      lines["plain"].should eq("false"), "Bundler.require(:test) loaded a :default gem: #{evidence}"
      lines["mapped"].should eq("false"), "Bundler.require(:test) loaded mapped/deep: #{evidence}"
      lines["off"].should eq("false"), "Bundler.require(:test) loaded the off gem: #{evidence}"

      # `Bundler.setup` returns self, is idempotent for the no-argument form,
      # and `Bundler.definition` is an explicit S8-registered difference.
      code, stdout, stderr = require_spec_run(bin, ["exec", "ruby", "-e", REQUIRE_SETUP_PROBE], app)
      evidence = "status=#{code} stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      code.should eq(0), "Bundler.setup probe failed: #{evidence}"
      lines = require_spec_lines(stdout)
      lines["setup_self"].should eq("true"), "Bundler.setup did not return self: #{evidence}"
      lines["setup_idempotent"].should eq("true"), "Bundler.setup repeated activation: #{evidence}"
      lines["group_setup_self"].should eq("true"), "group-qualified Bundler.setup did not return self: #{evidence}"
      # task-523 replaced the old `NotImplementedError` stub with a read-only
      # definition projection, so the probe must report a successful return.
      lines["definition"].should eq("returned"), "Bundler.definition did not return the read-only projection: #{evidence}"

      # A missing feature must surface as Bundler::GemRequireError with the
      # reference wording and a non-zero exit, not silently disappear.
      code, _, stderr = require_spec_run(bin, ["exec", "ruby", "-e", "Bundler.require(:broken)"], app)
      code.should_not eq(0), "a missing autorequire feature did not fail the process"
      stderr.should contain("Bundler::GemRequireError"), "the failure is not a GemRequireError: #{stderr.inspect}"
      stderr.should contain("while trying to load the gem 'broken/missing'"),
        "the failure wording differs from Bundler: #{stderr.inspect}"

      # Differential against the pinned 4.0.24 checkout when present.
      if bundle_exe = require_spec_reference_bundle
        reference_code, reference_stdout, reference_stderr =
          require_spec_run("ruby", [bundle_exe, "exec", "ruby", "-e", REQUIRE_DEFAULT_PROBE], app)
        reference_evidence = "status=#{reference_code} stdout=#{reference_stdout.inspect} stderr=#{reference_stderr.inspect}"
        reference_code.should eq(0), "reference bundle exec failed: #{reference_evidence}"
        reference_lines = require_spec_lines(reference_stdout)
        %w[plain mapped off bool testonly hyphen hyphen_literal broken plain_full_name].each do |key|
          default_lines[key].should eq(reference_lines[key]),
            "manifest #{key} differs from bundle exec: #{default_evidence} vs #{reference_evidence}"
        end
      end
    end
  end
end
