require "./spec_helper"

# task-96 A: `settings.rb:312-319` validates every setting before `doctor`
# proceeds, and the `path`/`path.system` rule (`settings/validator.rb:57-63`)
# prints `Setting `key` to nil, since path and path.system are mutually
# exclusive` for both keys before `Path#validate!` raises (exit 15).
private def doctor_settings_index : String
  file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
end

private def with_doctor_settings_env(project : String, settings : Hash(String, String?), & : String ->) : Nil
  keys = ["HOME", "USERPROFILE", "GEM_HOME", "GEM_PATH", "BUNDLE_PATH",
          "BUNDLE_PATH__SYSTEM", "BUNDLE_DISABLE_SHARED_GEMS", "BUNDLE_WITH",
          "BUNDLE_WITHOUT", "BUNDLE_DEFAULT_CLI_COMMAND", "BUNDLE_GEMFILE",
          "BUNDLE_LOCKFILE", "BUNDLE_FROZEN", "BUNDLE_DEPLOYMENT", "BUNDLE_APP_CONFIG",
          "BUNDLE_USER_CONFIG", "BUNDLE_USER_HOME", "CELERITE_BRIDGE_SERVER",
          "CELERITE_BRIDGE_STATS", "CELERITE_PROFILE_BUNDLER_VERSION",
          "CELERITE_REFERENCE_BUNDLER_VERSION", "CELERITE_REFERENCE_BUNDLER_LIB"]
  previous = {} of String => String?
  keys.each { |key| previous[key] = ENV[key]? }
  keys.each { |key| ENV.delete(key) }
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["GEM_HOME"] = File.join(project, "gems")
  ENV["GEM_PATH"] = File.join(project, "gems")
  ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
  ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = "4.0.24"
  settings.each do |key, value|
    if value
      ENV[key] = value
    else
      ENV.delete(key)
    end
  end
  begin
    yield project
  ensure
    previous.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def doctor_settings_gemfile : Hash(String, String)
  {"Gemfile" => "source \"#{doctor_settings_index}\"\n\ngem \"json_pure\"\n"}
end

private def doctor_settings_bin : String
  path = ENV["CELERITE_TEST_BINARY"]? || File.expand_path("../bin/celerite.exe", __DIR__)
  fail "test binary is not built: #{path}" unless File.exists?(path)
  path
end

private def run_doctor_settings_cli(project : String, args : Array(String)) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(doctor_settings_bin, args, chdir: project, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

describe "task-96 doctor settings conflict" do
  it "matches the real CLI oracle before any resolution progress" do
    with_project(doctor_settings_gemfile) do |project|
      with_doctor_settings_env(project, {"BUNDLE_PATH" => "./relbundle", "BUNDLE_PATH__SYSTEM" => "true"}) do |dir|
        code, out, err = run_doctor_settings_cli(dir, ["doctor"])
        expected_out = <<-OUT
        Setting `path.system` to nil, since path and path.system are mutually exclusive
        Setting `path` to nil, since path and path.system are mutually exclusive
        OUT
        expected_out += "\n"
        expected_err = <<-ERR
        Using a custom path while using system gems is unsupported.

        path:
        Set via BUNDLE_PATH: "./relbundle"

        path.system:
        Set via BUNDLE_PATH__SYSTEM: true

        disable_shared_gems:
        You have not configured a value for `disable_shared_gems`
        ERR
        expected_err += "\n"
        code.should eq(15)
        out.should eq(expected_out)
        err.should eq(expected_err)
        out.should_not contain("Fetching source index")
        out.should_not contain("Resolving dependencies")
      end
    end
  end

  it "keeps the notices silent when only the path is configured" do
    with_project(doctor_settings_gemfile) do |project|
      with_doctor_settings_env(project, {"BUNDLE_PATH" => "./relbundle", "BUNDLE_PATH__SYSTEM" => nil}) do |dir|
        code, out, _ = run_cli(["doctor"])
        code.should_not eq(15)
        out.should_not contain("mutually exclusive")
      end
    end
  end

  it "treats the legacy disable_shared_gems: false like path.system" do
    with_project(doctor_settings_gemfile) do |project|
      with_doctor_settings_env(project, {"BUNDLE_PATH" => "./relbundle", "BUNDLE_DISABLE_SHARED_GEMS" => "false"}) do |dir|
        code, out, err = run_cli(["doctor"])
        code.should_not eq(0)
        out.should contain("Setting `path.system` to nil, since path and path.system are mutually exclusive")
        out.should contain("Setting `path` to nil, since path and path.system are mutually exclusive")
        err.should contain("Using a custom path while using system gems is unsupported.")
      end
    end
  end
end

# task-98: `settings/validator.rb:65-76` (with/without) and `:78-83`
# (default_cli_command, 4.x only) run through `fail!`, which prints the header
# plus one indented line per argument on stderr and exits 15.
describe "task-98 doctor settings rules" do
  it "reports a with/without overlap before doing any work" do
    with_project(doctor_settings_gemfile) do |project|
      with_doctor_settings_env(project, {"BUNDLE_WITH" => "test", "BUNDLE_WITHOUT" => "test"}) do |dir|
        code, out, err = run_cli(["doctor"])
        code.should_not eq(0)
        out.should eq("")
        err.should contain("Setting `with` to [:test] failed:")
        err.should contain(" - a group cannot be in both `with` & `without` simultaneously")
        err.should contain(" - `without` is current set to [:test]")
        err.should contain(" - the `test` groups conflict")
      end
    end
  end

  it "keeps the group rule silent when only with is configured" do
    with_project(doctor_settings_gemfile) do |project|
      with_doctor_settings_env(project, {"BUNDLE_WITH" => "test", "BUNDLE_WITHOUT" => nil}) do |dir|
        code, out, err = run_cli(["doctor"])
        code.should_not eq(15)
        out.should_not contain("failed:")
        err.should_not contain("groups conflict")
      end
    end
  end

  it "rejects an invalid default_cli_command" do
    with_project(doctor_settings_gemfile) do |project|
      with_doctor_settings_env(project, {"BUNDLE_DEFAULT_CLI_COMMAND" => "nosuch"}) do |dir|
        code, out, err = run_cli(["doctor"])
        code.should_not eq(0)
        out.should eq("")
        err.should contain("Setting `default_cli_command` to \"nosuch\" failed:")
        err.should contain(" - default_cli_command must be either 'install' or 'cli_help'")
        err.should contain(" - must be one of: install, cli_help")
      end
    end
  end
end
