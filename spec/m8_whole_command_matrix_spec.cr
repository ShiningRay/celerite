require "./spec_helper"

# task-357 (L166 blocker #2): whole-command spawn/RPC matrix measured through the
# **real CLI binary** (`bin/celerite.exe`), never through `CLI.run` inside the
# spec process.
#
# Why the binary and not `run_cli`: the in-process matrix
# (`spec/m8_readonly_spawn_matrix_spec.cr`) shares one process, so its counters
# can be contaminated by fixture setup, memoised caches, or a bridge client left
# alive by an earlier example. A spawned binary starts from an empty heap, an
# empty evaluation cache and no bridge, so every number below is exactly what a
# user run would count.
#
# Why two environments:
#   * `bridge` — `CELERITE_BRIDGE_SERVER` points at `assets/bridge/server.rb`,
#     the environment the existing whole-command matrix and the differential
#     runs use. `check`/`show`/`info` take the documented "still uses the Ruby
#     bridge" path here.
#   * `plain` — neither `CELERITE_BRIDGE_SERVER` nor
#     `CELERITE_REFERENCE_BUNDLER_LIB` is set. This is the production default
#     and the only environment in which the product claims `list` starts no
#     bridge (`docs/roadmap-evidence/M8-no-ruby-fast-path.md` §8.4,
#     `spec/m8_list_no_group_zero_spawn_spec.cr`): `list` asks
#     `lock_ruby_unlock_kind`, which is gated on `bridge_available?`
#     (`src/celerite/cli/commands.cr:1396`), and `bridge_available?` only looks
#     at those two variables (`src/celerite/cli/commands.cr:2890-2896`).
#
# Distinguishing "no bridge call happened" from "a bridge call happened but was
# counted as zero": `CELERITE_BRIDGE_STATS` is always on, and every run is
# required to print exactly one `bridge: procs=N rpc=M ...` line at the CLI exit
# point (`src/celerite/cli.cr:66`). A missing line therefore fails the example
# instead of reading as 0. On top of that every example carries a positive
# control in the *same* environment — `check` with a lockfile in the bridge
# environment, `list --only-group default` in the plain environment — so a
# matrix entry of 0/0 is only accepted when the same environment is shown to
# record a spawn elsewhere.
#
# The numbers are regression assertions, not targets. A mismatch is evidence to
# investigate; this slice never relaxes an assertion or changes product code to
# make a row green.

private WC_STATS_LINE = /^bridge: procs=(\d+) rpc=(\d+) req_bytes=(\d+) resp_bytes=(\d+)$/

record M8WcRun,
  label : String,
  status : Int32,
  stdout : String,
  stderr : String,
  procs : Int32,
  rpc : Int32

# The matrix drives the real CLI binary built for this platform. Its procs/rpc
# baselines were recorded against the Windows artifact (`bin/celerite.exe`), and
# `shards build` produces `bin/celerite` on POSIX, so the matrix itself is
# Windows-only (see the guard in `before_each`).
# `CELERITE_TEST_BINARY` overrides the path: the negative control points it at a
# nonexistent executable to prove a missing artifact fails instead of pending.
private def wc_bin_path : String
  override = ENV["CELERITE_TEST_BINARY"]?
  return File.expand_path(override) if override && !override.empty?
  File.expand_path("../bin/celerite.exe", __DIR__)
end

private def wc_bin : String?
  path = wc_bin_path
  File.exists?(path) ? path : nil
end

private WC_REPO_ROOT     = File.expand_path("..", __DIR__)
private WC_HOST_PLATFORM = {{ flag?(:windows) ? "windows" : "posix" }}

private def wc_gemspec(name : String, version : String) : String
  <<-SPEC
  Gem::Specification.new do |s|
    s.name = "#{name}"
    s.version = "#{version}"
    s.summary = "task-357 whole-command matrix fixture"
    s.authors = ["celerite"]
    s.files = []
  end
  SPEC
end

private def wc_install_gem(root : String, name : String, version : String, default : Bool = false) : String
  full_name = "#{name}-#{version}"
  specifications = File.join(root, "specifications")
  specifications = File.join(specifications, "default") if default
  Dir.mkdir_p(specifications)
  Dir.mkdir_p(File.join(root, "gems", full_name))
  spec_path = File.join(specifications, "#{full_name}.gemspec")
  File.write(spec_path, wc_gemspec(name, version))
  spec_path
end

private def wc_install_bundle_gem(project : String, name : String, version : String) : String
  facts = Celerite::RuntimeFacts.detect.not_nil!
  abi = Celerite::InstallPaths.ruby_abi_for(facts.ruby_version.value.not_nil!)
  root = File.join(project, "vendor", "bundle", "ruby", abi)
  wc_install_gem(root, name, version)
end

private def wc_lock(specs : String, dependencies : String) : String
  "GEM\n  remote: https://rubygems.org/\n  specs:\n#{specs}\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n#{dependencies}\n\nBUNDLED WITH\n   4.0.24\n"
end

private def wc_locked_project(name : String, version : String, bundle_path : Bool = true) : Hash(String, String)
  files = {
    "Gemfile"      => "source \"https://rubygems.org\"\n\ngem \"#{name}\"\n",
    "Gemfile.lock" => wc_lock("    #{name} (#{version})", "  #{name}"),
  }
  files[".bundle/config"] = "---\nBUNDLE_PATH: \"vendor/bundle\"\n" if bundle_path
  files
end

# Isolated environment for every subprocess run: no ambient GEM_*/BUNDLE_* can
# leak into the binary, HOME/USERPROFILE/TMP stay inside the probe directory, and
# the stats channel is always on.
private def wc_with_environment(& : String ->) : Nil
  root = File.tempname("celerite-m8-wc", "home")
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
    Dir.mkdir_p(gem_home)
    Dir.mkdir_p(home)
    Dir.mkdir_p(tmp)
    keys.each { |key| ENV.delete(key) }
    ENV["GEM_HOME"] = gem_home
    ENV["GEM_PATH"] = gem_home
    ENV["HOME"] = home
    ENV["USERPROFILE"] = home
    ENV["TMP"] = tmp
    ENV["TEMP"] = tmp
    ENV["TMPDIR"] = tmp
    ENV["CELERITE_BRIDGE_STATS"] = "1"
    # Diagnostics stay on one line: the matrix asserts bridge traffic, not the
    # separate word-wrap behavior.
    ENV["THOR_COLUMNS"] = "200"
    yield gem_home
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

private def wc_use_bridge : Nil
  ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
end

private def wc_use_plain : Nil
  ENV.delete("CELERITE_BRIDGE_SERVER")
  ENV.delete("CELERITE_REFERENCE_BUNDLER_LIB")
end

# Runs the scenario once per environment (`bridge`, then `plain`).
private def wc_each_mode(& : String, String ->) : Nil
  {"bridge", "plain"}.each do |mode|
    wc_with_environment do |gem_home|
      mode == "bridge" ? wc_use_bridge : wc_use_plain
      yield mode, gem_home
    end
  end
end

private def wc_run(label : String, project : String, args : Array(String)) : M8WcRun
  bin = wc_bin || raise "whole-command matrix binary is missing: #{wc_bin_path} (build: shards build)"
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, args, chdir: project, output: output, error: errors)
  stderr = errors.to_s
  lines = stderr.lines
  stats = lines.select { |line| line.starts_with?("bridge: procs=") }
  stats.size.should eq(1), "#{label}: expected exactly one bridge stats line, got #{stats.size} in #{stderr.inspect}"
  match = stats[0].match(WC_STATS_LINE)
  match.should_not be_nil, "#{label}: malformed bridge stats line #{stats[0].inspect}"
  match = match.not_nil!
  clean_stderr = lines.reject { |line| line.starts_with?("bridge: procs=") }.join
  M8WcRun.new(label, status.exit_code, output.to_s, clean_stderr,
    match[1].not_nil!.to_i, match[2].not_nil!.to_i)
end

# Every matrix row is an exact regression assertion. A mismatch is gap
# evidence for task-357, not a reason to relax the number or change product
# semantics.
private def wc_assert(run : M8WcRun, status : Int32, procs : Int32, rpc : Int32) : Nil
  evidence = "#{run.label}: status=#{run.status} procs=#{run.procs} rpc=#{run.rpc}\n" \
             "stdout=#{run.stdout.inspect}\nstderr=#{run.stderr.inspect}"
  run.status.should eq(status), "status mismatch (expected status=#{status}): #{evidence}"
  run.procs.should eq(procs), "process count mismatch (expected procs=#{procs}): #{evidence}"
  run.rpc.should eq(rpc), "RPC count mismatch (expected rpc=#{rpc}): #{evidence}"
end

private def wc_assert_mode(run : M8WcRun, mode : String,
                           bridge : Tuple(Int32, Int32, Int32),
                           plain : Tuple(Int32, Int32, Int32)) : Nil
  expected = mode == "bridge" ? bridge : plain
  wc_assert(run, expected[0], expected[1], expected[2])
end

private WC_GEM_INDEX = file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))

private def wc_file_gemfile : String
  "source \"#{WC_GEM_INDEX}\"\n\ngem \"json_pure\"\n"
end

describe "M8 whole-command bridge matrix through the real CLI binary" do
  before_each do
    {% unless flag?(:windows) %}
      # Legitimate platform skip, not a masked build defect: the matrix drives the
      # Windows artifact `bin/celerite.exe` and its procs/rpc baselines were
      # recorded there. `shards build` produces `bin/celerite` on POSIX, so this
      # Windows-only matrix has no baseline to assert on other hosts.
      pending!("whole-command matrix is Windows-only: it drives bin/celerite.exe; `shards build` produces bin/celerite on this platform")
    {% end %}

    # A missing build artifact is a build defect, not a skip: `pending!` here
    # would report the whole matrix as 13 pending / 0 failures, i.e. green.
    if wc_bin.nil?
      override = ENV["CELERITE_TEST_BINARY"]?
      override_note =
        if override && !override.empty?
          "  CELERITE_TEST_BINARY=#{override.inspect} overrides the default path; unset it to use the built artifact.\n"
        else
          ""
        end
      fail "bin/celerite.exe is missing: this matrix runs every example through the real CLI binary, so an absent build artifact is a build defect, not a skip.\n" \
           "  expected artifact: #{wc_bin_path}\n" \
           "  build it first:    shards build  (from #{WC_REPO_ROOT})\n" \
           "#{override_note}" \
           "  host platform:     #{WC_HOST_PLATFORM} (Crystal #{Crystal::VERSION})"
    end

    # RuntimeFacts needs a readable Ruby install tree to resolve the gem ABI the
    # fixtures install under (`detect` reads `rbconfig.rb`; it never spawns Ruby),
    # so its absence is likewise an environment defect.
    if Celerite::RuntimeFacts.detect.nil?
      fail "Celerite::RuntimeFacts.detect returned nil: the matrix needs a Ruby install whose build files are readable (detect parses lib/ruby/<version>/<arch>/rbconfig.rb; it does not spawn Ruby).\n" \
           "  fix:             put the target `ruby` on PATH, or set CELERITE_RUBY to it; verify with `ruby -v` and check the tree has lib/ruby/*/*/rbconfig.rb\n" \
           "  host platform:   #{WC_HOST_PLATFORM} (Crystal #{Crystal::VERSION})"
    end
  end

  it "counts check on a locked, installed bundle" do
    wc_each_mode do |mode, _gem_home|
      with_project(wc_locked_project("plainprobe", "2.0.0")) do |project|
        wc_install_bundle_gem(project, "plainprobe", "2.0.0")
        run = wc_run("#{mode}/check/locked-installed", project, ["check"])
        wc_assert_mode(run, mode, {0, 1, 2}, {0, 1, 2})
        run.stdout.should contain("dependencies are satisfied")
      end
    end
  end

  it "counts check on a locked bundle with a missing gem" do
    wc_each_mode do |mode, _gem_home|
      with_project(wc_locked_project("plainprobe", "2.0.0")) do |project|
        run = wc_run("#{mode}/check/locked-missing", project, ["check"])
        wc_assert_mode(run, mode, {1, 1, 3}, {1, 1, 2})
        run.stderr.should contain("The following gems are missing")
      end
    end
  end

  it "counts check when the locked gem is a default gem" do
    wc_each_mode do |mode, gem_home|
      wc_install_gem(gem_home, "grapefruitprobe", "1.0.0", true)
      with_project(wc_locked_project("grapefruitprobe", "1.0.0", false)) do |project|
        run = wc_run("#{mode}/check/default-gem", project, ["check"])
        wc_assert_mode(run, mode, {0, 1, 2}, {0, 1, 2})
        run.stdout.should contain("dependencies are satisfied")
      end
    end
  end

  it "counts check on a bundler-only lockfile" do
    wc_each_mode do |mode, _gem_home|
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n",
        "Gemfile.lock" => wc_lock("", ""),
      }) do |project|
        run = wc_run("#{mode}/check/bundler-only-lock", project, ["check"])
        wc_assert_mode(run, mode, {0, 1, 2}, {0, 1, 2})
        run.stdout.should contain("dependencies are satisfied")
      end
    end
  end

  it "counts check with no lockfile" do
    wc_each_mode do |mode, gem_home|
      wc_install_gem(gem_home, "json_pure", "2.8.1")
      with_project({"Gemfile" => wc_file_gemfile}) do |project|
        run = wc_run("#{mode}/check/no-lockfile", project, ["check"])
        wc_assert_mode(run, mode, {0, 1, 4}, {0, 1, 4})
        run.stdout.should contain("dependencies are satisfied")
      end
    end
  end

  it "counts list with no group filter when the bundle path is complete" do
    wc_each_mode do |mode, _gem_home|
      with_project({"Gemfile" => wc_file_gemfile}) do |project|
        # The zero-spawn claim is scoped to a complete bundle path: the gems
        # live under `BUNDLE_PATH` so the lookup never asks for RubyGems'
        # system directories. Install is measured as setup evidence (not the
        # zero-spawn claim itself).
        ENV["BUNDLE_PATH"] = File.join(project, ".bundle-test")
        install = wc_run("#{mode}/list/install", project, ["install"])
        wc_assert_mode(install, mode, {0, 1, 14}, {0, 1, 14})

        # Plain+complete-bundle-path is the only zero-spawn row. Bridge mode
        # still pays 1 procs / 1 rpc because list unconditionally probes
        # lock_ruby_unlock_kind (src/celerite/cli/commands.cr:1869) and the
        # bridge env makes bridge_available? true.
        {"list", "list --paths", "list --name-only", "list --format=json"}.each do |command|
          run = wc_run("#{mode}/list/#{command}", project, command.split(" "))
          wc_assert_mode(run, mode, {0, 1, 1}, {0, 0, 0})
          run.stdout.should contain("json_pure")
        end

        # Positive control: this environment does count spawns elsewhere, so a
        # 0/0 row means "no bridge started", never "channel missing".
        run = wc_run("#{mode}/list/group-default", project, ["list", "--only-group", "default"])
        wc_assert_mode(run, mode, {0, 1, 1}, {0, 1, 1})
        run.stdout.should contain("Gems included by the bundle:")

        run = wc_run("#{mode}/list/unknown-group", project, ["list", "--only-group", "nope"])
        wc_assert_mode(run, mode, {15, 1, 1}, {15, 1, 1})
        run.stderr.should contain("`nope` group could not be found.")
      end
    end
  end

  # Gap (task-357): system-gem-home / no BUNDLE_PATH means the resolver cannot
  # prove the bundle path is complete, so list falls back to bridge
  # `ruby_environment` through `system_gem_search_dirs`
  # (src/celerite/cli/commands_surface.cr:1833-1867). We pin the real number;
  # a fix must change this assertion deliberately with evidence.
  it "counts list when the gems live in the system gem home" do
    wc_each_mode do |mode, gem_home|
      wc_install_gem(gem_home, "json_pure", "2.8.1")
      with_project({"Gemfile" => wc_file_gemfile}) do |project|
        run = wc_run("#{mode}/list/system-gem-home", project, ["list"])
        wc_assert_mode(run, mode, {0, 1, 4}, {0, 1, 4})
        run.stdout.should contain("json_pure")
      end
    end
  end

  it "counts show/info for a locked, installed gem" do
    wc_each_mode do |mode, _gem_home|
      with_project(wc_locked_project("plainprobe", "2.0.0")) do |project|
        wc_install_bundle_gem(project, "plainprobe", "2.0.0")

        show = wc_run("#{mode}/show/locked-installed", project, ["show", "plainprobe"])
        wc_assert_mode(show, mode, {0, 1, 2}, {0, 1, 2})
        show.stdout.should contain("plainprobe-2.0.0")

        info = wc_run("#{mode}/info/locked-installed", project, ["info", "plainprobe"])
        wc_assert_mode(info, mode, {0, 1, 4}, {0, 1, 2})
        info.stdout.should contain("plainprobe (2.0.0)")
      end
    end
  end

  it "counts show/info for a locked, missing gem" do
    wc_each_mode do |mode, _gem_home|
      with_project(wc_locked_project("plainprobe", "2.0.0")) do |project|
        show = wc_run("#{mode}/show/locked-missing", project, ["show", "plainprobe"])
        wc_assert_mode(show, mode, {7, 1, 3}, {7, 1, 2})
        show.stderr.should contain("Could not find plainprobe-2.0.0 in locally installed gems")

        info = wc_run("#{mode}/info/locked-missing", project, ["info", "plainprobe"])
        wc_assert_mode(info, mode, {7, 1, 3}, {7, 1, 2})
        info.stderr.should contain("Could not find plainprobe-2.0.0 in locally installed gems")
      end
    end
  end

  it "counts show/info for the bundler gem" do
    wc_each_mode do |mode, _gem_home|
      with_project({
        "Gemfile"      => "source \"https://rubygems.org\"\n",
        "Gemfile.lock" => wc_lock("", ""),
      }) do |project|
        show = wc_run("#{mode}/show/bundler", project, ["show", "bundler"])
        wc_assert_mode(show, mode, {0, 1, 3}, {0, 1, 2})
        show.stdout.should contain("bundler")

        info = wc_run("#{mode}/info/bundler", project, ["info", "bundler"])
        wc_assert_mode(info, mode, {0, 1, 4}, {0, 1, 2})
        info.stdout.should contain("bundler")
      end
    end
  end

  it "counts show/info with no lockfile" do
    wc_each_mode do |mode, gem_home|
      wc_install_gem(gem_home, "json_pure", "2.8.1")
      with_project({"Gemfile" => wc_file_gemfile}) do |project|
        show = wc_run("#{mode}/show/no-lockfile", project, ["show", "json_pure"])
        wc_assert_mode(show, mode, {0, 1, 4}, {0, 1, 4})
        show.stdout.should contain("json_pure-2.8.1")

        info = wc_run("#{mode}/info/no-lockfile", project, ["info", "json_pure"])
        wc_assert_mode(info, mode, {0, 1, 6}, {0, 1, 4})
        info.stdout.should contain("json_pure (2.8.1)")
      end
    end
  end

  it "counts show/info under a group filter" do
    wc_each_mode do |mode, _gem_home|
      gemfile = <<-GEMFILE
      source "https://rubygems.org"

      gem "json_pure"
      group :development do
        gem "thor"
      end
      GEMFILE
      lockfile = wc_lock("    json_pure (2.8.1)\n    thor (1.3.2)", "  json_pure\n  thor")
      with_project({
        "Gemfile"        => gemfile,
        "Gemfile.lock"   => lockfile,
        ".bundle/config" => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
      }) do |project|
        wc_install_bundle_gem(project, "json_pure", "2.8.1")
        wc_install_bundle_gem(project, "thor", "1.3.2")
        ENV["BUNDLE_WITHOUT"] = "development"

        show = wc_run("#{mode}/show/group-filtered", project, ["show", "thor"])
        wc_assert_mode(show, mode, {7, 1, 3}, {7, 1, 2})
        show.stderr.should contain("configured to be ignored")

        info = wc_run("#{mode}/info/group-filtered", project, ["info", "thor"])
        wc_assert_mode(info, mode, {7, 1, 3}, {7, 1, 2})
        info.stderr.should contain("configured to be ignored")

        visible = wc_run("#{mode}/show/group-visible", project, ["show", "json_pure"])
        wc_assert_mode(visible, mode, {0, 1, 2}, {0, 1, 2})
        visible.stdout.should contain("json_pure-2.8.1")
      end
    end
  end

  it "counts show/info on the system-gem fallback path" do
    wc_each_mode do |mode, gem_home|
      wc_install_gem(gem_home, "plainprobe", "2.0.0")
      with_project(wc_locked_project("plainprobe", "2.0.0", false)) do |project|
        ENV["BUNDLE_PATH__SYSTEM"] = "true"

        check = wc_run("#{mode}/check/system-fallback", project, ["check"])
        wc_assert_mode(check, mode, {0, 1, 2}, {0, 1, 2})

        show = wc_run("#{mode}/show/system-fallback", project, ["show", "plainprobe"])
        wc_assert_mode(show, mode, {0, 1, 2}, {0, 1, 2})
        show.stdout.should contain("plainprobe-2.0.0")

        info = wc_run("#{mode}/info/system-fallback", project, ["info", "plainprobe"])
        wc_assert_mode(info, mode, {0, 1, 4}, {0, 1, 2})
        info.stdout.should contain("plainprobe (2.0.0)")
      end
    end
  end
end
