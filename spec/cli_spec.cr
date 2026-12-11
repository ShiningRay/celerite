require "./spec_helper"
require "../src/celerite"

describe Celerite::CLI do
  it "prints its version" do
    code, out, err = run_cli(["version"])
    code.should eq(0)
    # `bundle version` reports the Bundler compatibility profile and that
    # release's baked build metadata, not this project's own version constant.
    out.should eq("4.0.24 (2026-11-05 commit 3b396e4)\n")
    err.should be_empty
  end

  it "runs the default command without arguments (cli.rb:133-148)" do
    # A bare `bundle` resolves to `default_command`, which here is still
    # `install`: the reference prints the five-line migration notice first, then
    # runs install. With no Gemfile that install rescues `GemfileNotFound`,
    # renders `cli_help` and re-raises, so the exit status is still 10.
    with_project({} of String => String) do
      code, out, err = run_cli([] of String)
      code.should eq(10)
      out.should contain("In a future version of Bundler, running `bundle` without argument will no longer run `bundle install`.")
      out.should contain("Bundler commands:")
      out.should contain("  Primary commands:")
      err.should contain("Could not locate Gemfile")
    end
  end

  it "runs install (M3) through the full path" do
    # install without a Gemfile reports the missing Gemfile like the reference
    with_project({} of String => String) do
      code, out, err = run_cli(["install"])
      code.should eq(10)
      err.should contain("Could not locate Gemfile")
    end
  end

  it "rejects unknown commands like the reference" do
    code, out, err = run_cli(["bogus-cmd"])
    code.should eq(15)
    err.should contain("Could not find command \"bogus-cmd\".")
    out.should be_empty
  end

  describe "check" do
    it "reports satisfied when all locked gems are installed" do
      with_project({
        "Gemfile"                                                         => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock"                                                    => FIXTURE_LOCKFILE,
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/.keep"             => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new",
        ".bundle/config"                                                  => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
      }) do
        code, out, err = run_cli(["check"])
        code.should eq(0)
        err.should be_empty
        out.should eq("The Gemfile's dependencies are satisfied\n")
      end
    end

    it "reports missing locked gems with the reference format" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => FIXTURE_LOCKFILE,
      }) do
        code, out, err = run_cli(["check"])
        code.should eq(1)
        out.should be_empty
        err.should eq("The following gems are missing
" +
                      " * json_pure (2.8.1)
" +
                      "Install missing gems with `bundle install`
")
      end
    end

    it "dry-run suppresses the resolving line" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => FIXTURE_LOCKFILE,
      }) do
        code, out, err = run_cli(["check", "--dry-run"])
        code.should eq(1)
        out.should be_empty
        err.should contain("The following gems are missing")
      end
    end

    it "fails for a dependency without a locked spec" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"nosuchgem\"\n",
        "Gemfile.lock" => <<-LOCK
        GEM
          remote: https://rubygems.org/
          specs:

        PLATFORMS
          ruby

        DEPENDENCIES
          nosuchgem

        BUNDLED WITH
          4.0.24
        LOCK
      }) do
        code, out, err = run_cli(["check"])
        code.should eq(1)
        err.should contain("Bundler can't satisfy your Gemfile's dependencies.")
      end
    end

    it "reports frozen mode without a lockfile" do
      with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
        ENV["BUNDLE_FROZEN"] = "true"
        begin
          code, out, err = run_cli(["check"])
          code.should eq(16)
          err.should contain("Frozen mode is set, but there's no lockfile")
        ensure
          ENV.delete("BUNDLE_FROZEN")
        end
      end
    end

    it "does not write the lockfile (read-only path)" do
      lockfile = FIXTURE_LOCKFILE
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => lockfile,
      }) do |dir|
        run_cli(["check"])
        File.read(File.join(dir, "Gemfile.lock")).should eq(lockfile)
      end
    end
  end

  describe "list/show/info" do
    it "lists installed gems when present in bundle path" do
      with_project({
        "Gemfile"                                                         => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock"                                                    => FIXTURE_LOCKFILE,
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/.keep"             => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new",
        ".bundle/config"                                                  => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
      }) do
        code, out, err = run_cli(["list"])
        code.should eq(0)
        err.should be_empty
        out.should eq("Gems included by the bundle:\n  * json_pure (2.8.1)\nUse `bundle info` to print more detailed information about a gem\n")
      end
    end

    it "lists installed gem paths with --paths" do
      with_project({
        "Gemfile"                                                         => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock"                                                    => FIXTURE_LOCKFILE,
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/.keep"             => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new",
        ".bundle/config"                                                  => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
      }) do
        code, out, err = run_cli(["list", "--paths"])
        code.should eq(0)
        err.should be_empty
        out.gsub('\\', '/').should contain("vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1")
      end
    end

    it "shows installed gems and info for installed gem" do
      with_project({
        "Gemfile"                                                         => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock"                                                    => FIXTURE_LOCKFILE,
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/.keep"             => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new",
        ".bundle/config"                                                  => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
      }) do
        code, out, err = run_cli(["show"])
        code.should eq(0)
        err.should be_empty
        out.should contain("Gems included by the bundle:")
        out.should contain("  * json_pure (2.8.1)")

        code, out, err = run_cli(["show", "json_pure"])
        code.should eq(0)
        err.should be_empty
        out.should contain("vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1")
        out.should_not contain("Summary:")

        code, out, err = run_cli(["info", "json_pure"])
        code.should eq(0)
        err.should be_empty
        out.should contain("  * json_pure (2.8.1)")
        out.should contain("\tPath:")
        out.should contain("json_pure-2.8.1")
      end
    end

    it "lists missing gems with full names" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => FIXTURE_LOCKFILE,
      }) do
        code, out, err = run_cli(["list"])
        code.should eq(1)
        out.should be_empty
        err.should eq("Could not find json_pure-2.8.1 in locally installed gems
" +
                      "Install missing gems with `bundle install`.
")
      end
    end

    it "reports an empty bundle" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n",
        "Gemfile.lock" => EMPTY_LOCKFILE,
      }) do
        code, out, err = run_cli(["list"])
        code.should eq(0)
        out.should eq("No gems in the Gemfile\n")
        err.should be_empty
      end
    end

    it "show without arguments prints the bundle header then fails on missing gems" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => FIXTURE_LOCKFILE,
      }) do
        code, out, err = run_cli(["show"])
        code.should eq(7)
        out.should eq("Gems included by the bundle:\n")
        err.should contain("Could not find json_pure-2.8.1 in locally installed gems")
      end
    end

    it "show <gem> and info <gem> fail for missing gems" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => FIXTURE_LOCKFILE,
      }) do
        code, out, err = run_cli(["show", "json_pure"])
        code.should eq(7)
        out.should be_empty
        err.should contain("Could not find json_pure-2.8.1 in locally installed gems")

        code, out, err = run_cli(["info", "json_pure"])
        code.should eq(7)
      end
    end
  end

  describe "platform" do
    it "prints local and locked platforms with the reference format" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\", \">= 2.0\"\n",
        "Gemfile.lock" => FIXTURE_LOCKFILE,
      }) do
        code, out, err = run_cli(["platform"])
        code.should eq(0)
        err.should be_empty
        out.should eq <<-TEXT
        Your platform is: #{Celerite::Gem::Platform.local}

        Your app has gems that work on these platforms:
        * #{Celerite::Gem::Platform.local}

        Your Gemfile does not specify a Ruby version requirement.

        TEXT
      end
    end

    it "reports the locked ruby version with --ruby" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n",
        "Gemfile.lock" => RUBY_VERSION_LOCKFILE,
      }) do
        code, out, err = run_cli(["platform", "--ruby"])
        code.should eq(0)
        out.should eq("ruby 3.2.0\n")
      end
    end
  end

  describe "lock" do
    it "manages platforms natively" do
      local_platform = Celerite::Gem::Platform.local.to_s
      index_url = file_source_url(File.expand_path(File.join(__DIR__, "..", "fixtures", "gem-index")))
      with_project({
        "Gemfile" => "source \"#{index_url}\"\n\ngem \"json_pure\", \">= 2.0\"\n",
      }) do |dir|
        ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
        begin
          # Resolve once against the offline fixture index: the platform
          # round-trip below must not depend on a warm compact-index cache in
          # the user's HOME (it used to fetch https://rubygems.org).
          code, out, err = run_cli(["lock"])
          code.should eq(0)

          code, out, err = run_cli(["lock", "--add-platform", "java"])
          code.should eq(0)
          File.read(File.join(dir, "Gemfile.lock")).should contain("java")

          # Removing one of several platforms keeps the lockfile usable.
          code, out, err = run_cli(["lock", "--remove-platform", local_platform])
          code.should eq(0)
          lock_after_remove = File.read(File.join(dir, "Gemfile.lock"))
          lock_after_remove.should contain("java")
          lock_after_remove.should_not contain(local_platform)

          # Removing the last platform is rejected (cli/lock.rb L65-67).
          # POSIX locks also carry the generic `ruby` row; drop it first so
          # removing `java` really is the last removal.
          {% unless flag?(:win32) %}
            run_cli(["lock", "--remove-platform", "ruby"]).first.should eq(0)
          {% end %}
          code, out, err = run_cli(["lock", "--remove-platform", "java"])
          code.should eq(15)
          err.should eq("Removing all platforms from the bundle is not allowed\n")

          code, out, err = run_cli(["lock", "--add-platform", local_platform])
          code.should eq(0)
          lock_after_readd = File.read(File.join(dir, "Gemfile.lock"))
          lock_after_readd.should contain("java")
          lock_after_readd.scan(local_platform).size.should eq(1)
        ensure
          ENV.delete("CELERITE_BRIDGE_SERVER")
        end
      end
    end
  end

  describe "config get" do
    it "reports unset values" do
      with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
        # Pinned reference behavior: `retry` has a default (3), so the value is
        # not nil and the command exits 0 even though nothing is configured.
        code, out, err = run_cli(["config", "get", "retry"])
        code.should eq(0)
        out.should eq <<-TEXT
        Settings for `retry` in order of priority. The top value will be used
        You have not configured a value for `retry`

        TEXT

        # A key without a default (and no configured value) exits 1.
        code, _out, _err = run_cli(["config", "get", "jobs"])
        code.should eq(1)
      end
    end

    it "reports env values" do
      with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
        ENV["BUNDLE_JOBS"] = "4"
        begin
          code, out, err = run_cli(["config", "get", "jobs"])
          code.should eq(0)
          out.should contain("Set via BUNDLE_JOBS: 4")
        ensure
          ENV.delete("BUNDLE_JOBS")
        end
      end
    end
  end

  describe "negative paths" do
    it "reports a missing Gemfile with the reference code" do
      with_project({} of String => String) do
        code, out, err = run_cli(["check"])
        code.should eq(10)
        err.should contain("Could not locate Gemfile")
      end
    end

    it "reports malformed lockfiles as unreadable" do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"json_pure\"\n",
        "Gemfile.lock" => "GEM\n  remote: https://rubygems.org/\n  specs:\n    bad (x.y.z)\n",
      }) do
        code, out, err = run_cli(["check"])
        code.should eq(20) # Bundler::LockfileError status code
        err.should contain("unreadable")
      end
    end
  end
end

FIXTURE_LOCKFILE = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    json_pure (2.8.1)

PLATFORMS
  #{Celerite::Gem::Platform.local}

DEPENDENCIES
  json_pure (>= 2.0)

BUNDLED WITH
  4.0.24
LOCK

EMPTY_LOCKFILE = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:

PLATFORMS
  ruby

DEPENDENCIES

BUNDLED WITH
  4.0.24
LOCK

RUBY_VERSION_LOCKFILE = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:

PLATFORMS
  ruby

DEPENDENCIES

RUBY VERSION
   ruby 3.2.0p0

BUNDLED WITH
  4.0.24
LOCK
