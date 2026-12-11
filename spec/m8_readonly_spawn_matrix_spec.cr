require "./spec_helper"

# task-305: focused whole-command matrix for the read-only paths that still use
# the Ruby bridge. The expected process/RPC pairs were measured through the real
# CLI.run path in the task-305 isolated gate and are exact regression assertions.
# A mismatch is evidence to investigate, never a reason to relax the assertion or
# change product code in this test-only slice.
#
# task-342: after `Resolution` stopped querying the Bundler cache path eagerly
# (the path is only consumed when a lockfile is generated), a locked, installed
# `check` issues exactly `evaluate_batch` + `ruby_environment`; the third RPC it
# used to count was the eager cache-path lookup, which a read-only command never
# needs. Measured through CLI.run with a bridge op trace on 2026-12-02; the
# check expectations below changed 3 -> 2 for the lock-present, satisfied cases
# only, and every command output assertion is unchanged.

record M8ReadonlyRun, status : Int32, stdout : String, stderr : String, procs : Int32, rpc : Int32

private def m8ro_gemspec(name : String, version : String) : String
  <<-SPEC
  Gem::Specification.new do |s|
    s.name = "#{name}"
    s.version = "#{version}"
    s.summary = "task-305 readonly matrix fixture"
    s.authors = ["celerite"]
    s.files = []
  end
  SPEC
end

private def m8ro_install_gem(root : String, name : String, version : String, default : Bool = false) : String
  full_name = "#{name}-#{version}"
  specifications = File.join(root, "specifications")
  specifications = File.join(specifications, "default") if default
  Dir.mkdir_p(specifications)
  Dir.mkdir_p(File.join(root, "gems", full_name))
  spec_path = File.join(specifications, "#{full_name}.gemspec")
  File.write(spec_path, m8ro_gemspec(name, version))
  spec_path
end

private def m8ro_install_bundle_gem(project : String, name : String, version : String) : String
  facts = Celerite::RuntimeFacts.detect.not_nil!
  abi = Celerite::InstallPaths.ruby_abi_for(facts.ruby_version.value.not_nil!)
  root = File.join(project, "vendor", "bundle", "ruby", abi)
  m8ro_install_gem(root, name, version)
end

private def m8ro_lock(specs : String, dependencies : String) : String
  "GEM\n  remote: https://rubygems.org/\n  specs:\n#{specs}\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n#{dependencies}\n\nBUNDLED WITH\n   4.0.24\n"
end

private def m8ro_locked_project(name : String, version : String, bundle_path : Bool = true) : Hash(String, String)
  files = {
    "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"#{name}\"\n",
    "Gemfile.lock" => m8ro_lock("    #{name} (#{version})", "  #{name}"),
  }
  files[".bundle/config"] = "---\nBUNDLE_PATH: \"vendor/bundle\"\n" if bundle_path
  files
end

private def m8ro_with_environment(& : String ->) : Nil
  root = File.tempname("celerite-m8-readonly", "home")
  Dir.mkdir_p(root)
  keys = %w(
    GEM_HOME GEM_PATH HOME USERPROFILE TMP TEMP TMPDIR
    CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB CELERITE_BRIDGE_STATS
    CELERITE_PROFILE_BUNDLER_VERSION RUBYOPT RUBYLIB THOR_COLUMNS
    BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_PATH BUNDLE_PATH__SYSTEM BUNDLE_WITHOUT
    BUNDLE_WITH BUNDLE_ONLY BUNDLE_FROZEN BUNDLE_DEPLOYMENT BUNDLE_USER_HOME BUNDLE_APP_CONFIG
  )
  previous = keys.to_h { |key| {key, ENV[key]?} }
  begin
    gem_home = File.join(root, "gem_home")
    home = File.join(root, "home")
    tmp = File.join(root, "tmp")
    ENV["GEM_HOME"] = gem_home
    ENV["GEM_PATH"] = gem_home
    ENV["HOME"] = home
    ENV["USERPROFILE"] = home
    ENV["TMP"] = tmp
    ENV["TEMP"] = tmp
    ENV["TMPDIR"] = tmp
    Dir.mkdir_p(gem_home)
    Dir.mkdir_p(home)
    Dir.mkdir_p(tmp)
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
    # Keep the pinned reference visible even with an isolated GEM_HOME; without
    # it the bridge cannot activate 4.0.24 and the RPC matrix gains a fallback.
    ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_bundler_lib_path("4.0.24") || ""
    ENV.delete("CELERITE_PROFILE_BUNDLER_VERSION")
    ENV.delete("RUBYOPT")
    ENV.delete("RUBYLIB")
    ENV["CELERITE_BRIDGE_STATS"] = "1"
    # Keep diagnostic text on one line: the matrix asserts bridge traffic, not
    # the separate 80-column word-wrap behavior.
    ENV["THOR_COLUMNS"] = "200"
    keys.each { |key| ENV.delete(key) if key.starts_with?("BUNDLE_") }
    yield ENV["GEM_HOME"].not_nil!
  ensure
    previous.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
    FileUtils.rm_rf(root)
  end
end

private def m8ro_run(args : Array(String)) : M8ReadonlyRun
  status, stdout, stderr = run_cli(args)
  lines = stderr.lines
  stats = lines.select { |line| line.starts_with?("bridge: procs=") }
  stats.size.should eq(1), "expected exactly one bridge stats line, got #{stats.size}"
  match = stats[0].match(/^bridge: procs=(\d+) rpc=(\d+) req_bytes=(\d+) resp_bytes=(\d+)$/)
  match.should_not be_nil
  match = match.not_nil!
  clean_stderr = lines.reject { |line| line.starts_with?("bridge: procs=") }.join
  M8ReadonlyRun.new(status, stdout, clean_stderr, match[1].not_nil!.to_i, match[2].not_nil!.to_i)
end

private def m8ro_assert(run : M8ReadonlyRun, status : Int32, procs : Int32, rpc : Int32) : Nil
  evidence = "status=#{run.status} procs=#{run.procs} rpc=#{run.rpc}\nstdout=#{run.stdout.inspect}\nstderr=#{run.stderr.inspect}"
  run.status.should eq(status), "status mismatch (expected status=#{status}): #{evidence}"
  run.procs.should eq(procs), "process count mismatch (expected procs=#{procs}): #{evidence}"
  run.rpc.should eq(rpc), "RPC count mismatch (expected rpc=#{rpc}): #{evidence}"
end

describe "M8 readonly command bridge matrix" do
  before_each do
    pending!("needs a reachable Ruby for RuntimeFacts") unless Celerite::RuntimeFacts.detect
  end

  it "records locked installed check/show/info calls through the batch bridge" do
    m8ro_with_environment do
      with_project(m8ro_locked_project("plainprobe", "2.0.0")) do |project|
        m8ro_install_bundle_gem(project, "plainprobe", "2.0.0")

        check = m8ro_run(["check"])
        m8ro_assert(check, 0, 1, 2)
        check.stdout.should contain("dependencies are satisfied")

        show = m8ro_run(["show", "plainprobe"])
        m8ro_assert(show, 0, 1, 2)
        show.stdout.should contain("plainprobe-2.0.0")

        info = m8ro_run(["info", "plainprobe"])
        m8ro_assert(info, 0, 1, 4)
        info.stdout.should contain("plainprobe (2.0.0)")
      end
    end
  end

  it "records locked missing check/show/info calls through the batch bridge" do
    m8ro_with_environment do
      with_project(m8ro_locked_project("plainprobe", "2.0.0")) do
        check = m8ro_run(["check"])
        m8ro_assert(check, 1, 1, 3)
        check.stderr.should contain("The following gems are missing")
        check.stderr.should contain("plainprobe (2.0.0)")

        show = m8ro_run(["show", "plainprobe"])
        m8ro_assert(show, 7, 1, 3)
        show.stderr.should contain("Could not find plainprobe-2.0.0 in locally installed gems")

        info = m8ro_run(["info", "plainprobe"])
        m8ro_assert(info, 7, 1, 3)
        info.stderr.should contain("Could not find plainprobe-2.0.0 in locally installed gems")
      end
    end
  end

  it "records locked default-gem check/show/info calls through the batch bridge" do
    m8ro_with_environment do |gem_home|
      with_project(m8ro_locked_project("grapefruitprobe", "1.0.0", false)) do
        m8ro_install_gem(gem_home, "grapefruitprobe", "1.0.0", true)

        check = m8ro_run(["check"])
        m8ro_assert(check, 0, 1, 2)
        check.stdout.should contain("dependencies are satisfied")

        show = m8ro_run(["show", "grapefruitprobe"])
        m8ro_assert(show, 0, 1, 2)
        show.stdout.should contain("grapefruitprobe-1.0.0")

        info = m8ro_run(["info", "grapefruitprobe"])
        m8ro_assert(info, 0, 1, 3)
        info.stdout.should contain("grapefruitprobe (1.0.0)")
      end
    end
  end

  it "records bundler show/info calls through the batch bridge" do
    m8ro_with_environment do
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n",
        "Gemfile.lock" => m8ro_lock("", ""),
      }) do
        show = m8ro_run(["show", "bundler"])
        m8ro_assert(show, 0, 1, 3)
        show.stdout.should contain("bundler")

        info = m8ro_run(["info", "bundler"])
        m8ro_assert(info, 0, 1, 4)
        info.stdout.should contain("bundler")
      end
    end
  end

  it "records no-lockfile show/info calls through the batch bridge" do
    m8ro_with_environment do |gem_home|
      index = File.expand_path("../fixtures/gem-index", __DIR__)
      gemfile = "source \"#{file_source_url(index)}\"\n\ngem \"json_pure\"\n"
      with_project({"Gemfile" => gemfile}) do
        m8ro_install_gem(gem_home, "json_pure", "2.8.1")

        show = m8ro_run(["show", "json_pure"])
        m8ro_assert(show, 0, 1, 4)
        show.stdout.should contain("json_pure-2.8.1")

        info = m8ro_run(["info", "json_pure"])
        m8ro_assert(info, 0, 1, 6)
        info.stdout.should contain("json_pure (2.8.1)")
      end
    end
  end

  it "records group-filtered check/show/info calls through the batch bridge" do
    m8ro_with_environment do
      gemfile = <<-GEMFILE
      source "https://rubygems.org"

      gem "json_pure"
      group :development do
        gem "thor"
      end
      GEMFILE
      lockfile = m8ro_lock("    json_pure (2.8.1)\n    thor (1.3.2)", "  json_pure\n  thor")
      with_project({
        "Gemfile"        => gemfile,
        "Gemfile.lock"   => lockfile,
        ".bundle/config" => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
      }) do |project|
        m8ro_install_bundle_gem(project, "json_pure", "2.8.1")
        m8ro_install_bundle_gem(project, "thor", "1.3.2")
        ENV["BUNDLE_WITHOUT"] = "development"

        check = m8ro_run(["check"])
        m8ro_assert(check, 0, 1, 2)
        check.stdout.should contain("dependencies are satisfied")

        show = m8ro_run(["show", "thor"])
        m8ro_assert(show, 7, 1, 3)
        show.stderr.should contain("configured to be ignored")
        show.stderr.should contain("development")

        info = m8ro_run(["info", "thor"])
        m8ro_assert(info, 7, 1, 3)
        info.stderr.should contain("configured to be ignored")
        info.stderr.should contain("development")

        visible = m8ro_run(["show", "json_pure"])
        m8ro_assert(visible, 0, 1, 2)
        visible.stdout.should contain("json_pure-2.8.1")
      end
    end
  end

  it "records system fallback check/show/info calls through the batch bridge" do
    m8ro_with_environment do |gem_home|
      with_project(m8ro_locked_project("plainprobe", "2.0.0", false)) do
        m8ro_install_gem(gem_home, "plainprobe", "2.0.0")
        ENV["BUNDLE_PATH__SYSTEM"] = "true"

        check = m8ro_run(["check"])
        m8ro_assert(check, 0, 1, 2)
        check.stdout.should contain("dependencies are satisfied")

        show = m8ro_run(["show", "plainprobe"])
        m8ro_assert(show, 0, 1, 2)
        show.stdout.should contain("plainprobe-2.0.0")

        info = m8ro_run(["info", "plainprobe"])
        m8ro_assert(info, 0, 1, 4)
        info.stdout.should contain("plainprobe (2.0.0)")
      end
    end
  end
end
