require "./spec_helper"
require "file_utils"

# L180 second slice: nested `exec` differential case.
#
# Both sides run the same staged copy of `spec/fixtures/differential/nested-exec-app`:
#   reference: `ruby <bundler-4.0.24>/exe/bundle exec ruby outer.rb`
#   celerite:  `celerite exec ruby outer.rb`
# `outer.rb` replaces itself with `exec(ruby, inner.rb)`, so `inner.rb` sees the
# environment that a nested exec inherits. The fixture declares a path-source gem,
# so no network and no gem index are needed.
private NESTED_EXEC_FIXTURE           = File.expand_path("fixtures/differential/nested-exec-app", __DIR__)
private NESTED_EXEC_REFERENCE_VERSION = "4.0.24"
private NESTED_EXEC_ENV_FILE          = "inner-env.txt"

private NESTED_EXEC_ISOLATED_KEYS = %w[
  HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
  BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG
  BUNDLE_CONFIG BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN
  BUNDLE_DEPLOYMENT BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
  RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
  CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB
  CELERITE_REFERENCE_BUNDLER_VERSION CELERITE_PROFILE_BUNDLER_VERSION
  CELERITE_RUNTIME CELERITE_RUNTIME_ROOT CELERITE_RUNTIME_MANIFEST
  CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
  CELERITE_RUNTIME_ADAPTER NESTED_EXEC_ENV_OUT
]

record NestedExecRun, code : Int32, stdout : String, stderr : String, root : String, inner_env : String

private def nested_exec_binary : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
  if candidate && File.file?(candidate)
    return candidate
  end
  fallback = File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(fallback) ? fallback : nil
end

private def nested_exec_reference_lib : String
  candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
  if candidate && File.directory?(candidate)
    return candidate
  end
  fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
  unless File.directory?(fallback)
    raise "reference Bundler #{NESTED_EXEC_REFERENCE_VERSION} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end
  fallback
end

private def nested_exec_stage(label : String) : String
  root = File.expand_path("../.tmp-m9-nested-exec-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  Dir.children(NESTED_EXEC_FIXTURE).each do |entry|
    FileUtils.cp_r(File.join(NESTED_EXEC_FIXTURE, entry), File.join(root, entry))
  end
  %w[home gem_home bundle tmp].each { |dir| Dir.mkdir_p(File.join(root, dir)) }
  root
end

private def nested_exec_with_environment(app : String, reference_lib : String, &)
  saved = {} of String => String?
  NESTED_EXEC_ISOLATED_KEYS.each do |key|
    saved[key] = ENV[key]?
    ENV.delete(key)
  end

  home = File.join(app, "home")
  gem_home = File.join(app, "gem_home")
  tmp = File.join(app, "tmp")
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = gem_home
  ENV["BUNDLE_PATH"] = File.join(app, "bundle")
  ENV["BUNDLE_USER_HOME"] = home
  ENV["TMP"] = tmp
  ENV["TEMP"] = tmp
  ENV["TMPDIR"] = tmp
  ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_lib
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = NESTED_EXEC_REFERENCE_VERSION
  ENV["NESTED_EXEC_ENV_OUT"] = File.join(tmp, NESTED_EXEC_ENV_FILE)

  begin
    yield
  ensure
    saved.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def nested_exec_run(command : String, args : Array(String), app : String) : {Int32, String, String}
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, chdir: app, output: stdout, error: stderr)
  {status.exit_code, stdout.to_s, stderr.to_s}
end

private def nested_exec_side_run(side : String, reference : Bool, runtime_setting : String? = nil) : NestedExecRun
  binary = nested_exec_binary
  unless binary
    raise "bin/celerite.exe is missing; run `shards build` before this spec"
  end
  reference_lib = nested_exec_reference_lib
  app = nested_exec_stage(side)
  begin
    code, stdout, stderr = nested_exec_with_environment(app, reference_lib) do
      if reference
        nested_exec_run("ruby", [File.expand_path("../exe/bundle", reference_lib), "exec", "ruby", "outer.rb"], app)
      else
        ENV["CELERITE_RUNTIME"] = runtime_setting if runtime_setting
        nested_exec_run(binary, ["exec", "ruby", "outer.rb"], app)
      end
    end
    env_path = File.join(app, "tmp", NESTED_EXEC_ENV_FILE)
    inner_env = File.file?(env_path) ? File.read(env_path) : ""
    NestedExecRun.new(code, stdout, stderr, app, inner_env)
  ensure
    FileUtils.rm_rf(app)
  end
end

# Minimal normalization: the harness convention removes absolute sandbox roots,
# CRLF noise and progress dots before comparing the two sides byte for byte.
private def nested_exec_normalize(text : String, root : String, reference_lib : String) : String
  gem_home = File.join(root, "gem_home")
  normalized = text.gsub("\r\n", "\n")
  normalized = normalized.gsub(root.gsub('\\', "/"), "<APP>")
  normalized = normalized.gsub(root, "<APP>")
  normalized = normalized.gsub(gem_home.gsub('\\', "/"), "<GEM_HOME>")
  normalized = normalized.gsub(gem_home, "<GEM_HOME>")
  bundler_root = File.dirname(reference_lib)
  normalized = normalized.gsub(bundler_root.gsub('\\', "/"), "<BUNDLER_ROOT>")
  normalized = normalized.gsub(bundler_root, "<BUNDLER_ROOT>")
  normalized = normalized.gsub(/\d+\.\d+ ?s/, "<TIME>")
  normalized.lines.reject { |line| line.strip.matches?(/\A\.{2,}\z/) }.join("\n")
end

private def nested_exec_env_map(inner_env : String, root : String, reference_lib : String) : Hash(String, String)
  nested_exec_normalize(inner_env, root, reference_lib).lines.each_with_object({} of String => String) do |line, acc|
    key, _, value = line.partition('=')
    acc[key] = value
  end
end

describe "nested exec differential" do
  it "runs the inner script with the same exit code and normalized stdout" do
    reference = nested_exec_side_run("ref", reference: true)
    celerite = nested_exec_side_run("cel", reference: false)

    celerite.code.should eq(reference.code),
      "exit codes differ: reference=#{reference.code} celerite=#{celerite.code}\n" \
      "reference stderr:\n#{reference.stderr}\ncelerite stderr:\n#{celerite.stderr}"

    [reference, celerite].each do |run|
      run.stdout.should contain("outer=loaded")
      run.stdout.should contain("outer_probe=0.2.0")
      run.stdout.should contain("inner=loaded")
      run.stdout.should contain("inner_probe=0.2.0")
      run.stdout.should contain("inner_bundler=#{NESTED_EXEC_REFERENCE_VERSION}")
      run.stdout.should contain("inner_activated=nested_probe:0.2.0")
    end

    reference_lib = nested_exec_reference_lib
    reference_normalized = nested_exec_normalize(reference.stdout, reference.root, reference_lib)
    celerite_normalized = nested_exec_normalize(celerite.stdout, celerite.root, reference_lib)
    celerite_normalized.should eq(reference_normalized),
      "normalized stdout differs\nreference:\n#{reference_normalized}\ncelerite:\n#{celerite_normalized}"

    reference.stderr.should eq(""),
      "reference unexpectedly wrote to stderr:\n#{reference.stderr}"
    celerite.stderr.should eq(""),
      "celerite unexpectedly wrote to stderr:\n#{celerite.stderr}"
  end

  it "passes the bundle environment through the nested exec" do
    reference = nested_exec_side_run("ref-env", reference: true)
    celerite = nested_exec_side_run("cel-env", reference: false)
    reference_lib = nested_exec_reference_lib

    reference.inner_env.should_not eq(""), "reference inner script did not write the environment probe"
    celerite.inner_env.should_not eq(""), "celerite inner script did not write the environment probe"

    reference_env = nested_exec_env_map(reference.inner_env, reference.root, reference_lib)
    celerite_env = nested_exec_env_map(celerite.inner_env, celerite.root, reference_lib)

    reference_env["RUBYOPT"].should contain("bundler/setup")
    # `nested-exec-app` declares a path gem and ships no Gemfile.lock, so the
    # default runtime path falls back to the reference injection here. The
    # explicit escape hatch must therefore produce the same environment.
    celerite_env["RUBYOPT"].should contain("bundler/setup")
    celerite_env["RUBYOPT"].should eq(reference_env["RUBYOPT"]),
      "nested exec RUBYOPT differs\nreference: #{reference_env["RUBYOPT"]}\ncelerite: #{celerite_env["RUBYOPT"]}"

    escape = nested_exec_side_run("cel-env-ref", reference: false, runtime_setting: "reference")
    escape.inner_env.should_not eq(""), "CELERITE_RUNTIME=reference inner script did not write the environment probe"
    escape_env = nested_exec_env_map(escape.inner_env, escape.root, reference_lib)
    escape_env["RUBYOPT"].should contain("bundler/setup")
    escape_env["RUBYOPT"].should eq(celerite_env["RUBYOPT"]),
      "CELERITE_RUNTIME=reference must return to the reference injection\n" \
      "default: #{celerite_env["RUBYOPT"]}\nreference: #{escape_env["RUBYOPT"]}"

    reference_env["BUNDLE_GEMFILE"].should eq("<APP>/Gemfile")
    celerite_env["BUNDLE_GEMFILE"].should eq("<APP>/Gemfile")

    reference_env["BUNDLE_BIN_PATH"].should eq("<BUNDLER_ROOT>/exe/bundle")
    celerite_env["BUNDLE_BIN_PATH"].should eq("<BUNDLER_ROOT>/exe/bundle")

    # Both sides must expose the reference bundle library on RUBYLIB; the number
    # of entries is not asserted because celerite still prepends a second
    # native-separator copy of the same directory (documented divergence).
    reference_env["RUBYLIB"].should contain("<BUNDLER_ROOT>/lib")
    celerite_env["RUBYLIB"].should contain("<BUNDLER_ROOT>/lib")
  end
end
