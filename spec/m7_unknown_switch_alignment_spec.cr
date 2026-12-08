require "./spec_helper"
require "../src/celerite"

# task-606 (L106 S1-S3): switch/subcommand messages that the 4.0.24 reference
# produces before any command body runs. Measured on the pinned reference:
#
#   bundle version --zzz-unknown             => Unknown switches "--zzz-unknown"  (15)
#   bundle version --local                   => Unknown switches "--local"        (15)
#   bundle plugin --zzz-unknown              => Could not find command "__zzz_unknown". (15)
#   bundle install_or_cli_help --zzz-unknown => Unknown switches "--zzz-unknown"  (15)
#   bundle install_or_cli_help --local       => Unknown switches "--local"        (15)
#
# The last two must NOT print the three-line deprecation notice: Thor validates
# the command's (empty) method-option surface before `install_or_cli_help` runs.
private def with_alignment_profile(version : String, & : ->) : Nil
  previous = ENV["CELERITE_PROFILE_BUNDLER_VERSION"]?
  ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = version
  begin
    yield
  ensure
    previous ? (ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = previous) : ENV.delete("CELERITE_PROFILE_BUNDLER_VERSION")
  end
end

private def with_plugin_home(& : ->) : Nil
  home = File.tempname("celerite-plugin-home", "home")
  Dir.mkdir_p(home)
  names = %w[HOME USERPROFILE BUNDLE_USER_HOME BUNDLE_USER_CONFIG]
  previous = {} of String => String?
  names.each { |name| previous[name] = ENV[name]? }
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  names[2..].each { |name| ENV.delete(name) }
  begin
    yield
  ensure
    previous.each do |name, value|
      value ? (ENV[name] = value) : ENV.delete(name)
    end
    FileUtils.rm_rf(home)
  end
end

describe "L106 unknown switch and subcommand alignment" do
  it "rejects unknown switches on version before the argument error" do
    with_alignment_profile("4.0.24") do
      with_project({} of String => String) do
        code, out, err = run_cli(["version", "--zzz-unknown"])
        code.should eq(15)
        out.should eq("")
        err.should eq(%(Unknown switches "--zzz-unknown"\n))
      end
    end
  end

  it "rejects install switches on version as unknown switches" do
    # `version` declares no method options, so `--local` is a switch error and
    # never reaches the positional-argument branch.
    with_alignment_profile("4.0.24") do
      with_project({} of String => String) do
        code, out, err = run_cli(["version", "--local"])
        code.should eq(15)
        out.should eq("")
        err.should eq(%(Unknown switches "--local"\n))
      end
    end
  end

  it "normalizes an unknown plugin subcommand the way Thor does" do
    with_alignment_profile("4.0.24") do
      with_project({} of String => String) do
        code, out, err = run_cli(["plugin", "--zzz-unknown"])
        code.should eq(15)
        out.should eq("")
        err.should eq(%(Could not find command "__zzz_unknown".\n))
      end
    end
  end

  it "keeps known plugin subcommands unaffected" do
    with_alignment_profile("4.0.24") do
      with_project({} of String => String) do
        with_plugin_home do
          code, out, err = run_cli(["plugin", "list"])
          code.should eq(0)
          out.should eq("No plugins installed\n")
          err.should eq("")
        end
      end
    end
  end

  it "rejects unknown switches on install_or_cli_help before the deprecation notice" do
    with_alignment_profile("4.0.24") do
      with_project({} of String => String) do
        code, out, err = run_cli(["install_or_cli_help", "--zzz-unknown"])
        code.should eq(15)
        out.should eq("")
        err.should eq(%(Unknown switches "--zzz-unknown"\n))
      end
    end
  end

  it "rejects install switches on install_or_cli_help as unknown switches" do
    # The alias declares no install method options in the reference, so
    # `--local` is rejected instead of being forwarded to `install`.
    with_alignment_profile("4.0.24") do
      with_project({} of String => String) do
        code, out, err = run_cli(["install_or_cli_help", "--local"])
        code.should eq(15)
        out.should eq("")
        err.should eq(%(Unknown switches "--local"\n))
      end
    end
  end
end
