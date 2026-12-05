require "./spec_helper"
require "file_utils"

# L180 final slice: `disable_exec_load` differential case.
#
# Reference semantics (bundler 4.0.24):
#   `lib/bundler/cli/exec.rb:22-28` loads a Ruby wrapper with `Kernel.load`
#   unless `Bundler.settings[:disable_exec_load]` is set; with the setting it
#   falls through to `Kernel.exec` and starts a fresh process.
#   `lib/bundler/settings.rb:16` registers the boolean key; the man page
#   (`lib/bundler/man/bundle-config.1.ronn:179`) pins the
#   `BUNDLE_DISABLE_EXEC_LOAD` env var, `bundle-exec.1.ronn:78` the semantics.
#
# Both sides run the same staged copy of
# `spec/fixtures/differential/disable-exec-load-app`, with the app's `bin`
# directory prepended to PATH so `dlprobe` resolves through `dlprobe.bat`:
#   reference: `ruby <bundler-4.0.24>/exe/bundle exec dlprobe`
#   celerite:  `celerite exec dlprobe`
# The fixture is offline: its only gem comes from a path source.
private DISABLE_EXEC_LOAD_FIXTURE           = File.expand_path("fixtures/differential/disable-exec-load-app", __DIR__)
private DISABLE_EXEC_LOAD_REFERENCE_VERSION = "4.0.24"

private DISABLE_EXEC_LOAD_ISOLATED_KEYS = %w[
  HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
  BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG
  BUNDLE_CONFIG BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN
  BUNDLE_DEPLOYMENT BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
  BUNDLE_DISABLE_EXEC_LOAD
  RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
  CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB
  CELERITE_REFERENCE_BUNDLER_VERSION CELERITE_PROFILE_BUNDLER_VERSION
  CELERITE_RUNTIME CELERITE_RUNTIME_ROOT CELERITE_RUNTIME_MANIFEST
  CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
  CELERITE_RUNTIME_ADAPTER
]

record DisableExecLoadRun, code : Int32, stdout : String, stderr : String, root : String

private def disable_exec_load_binary : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
  if candidate && File.file?(candidate)
    return candidate
  end
  fallback = File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(fallback) ? fallback : nil
end

private def disable_exec_load_reference_lib : String
  candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
  if candidate && File.directory?(candidate)
    return candidate
  end
  fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
  unless File.directory?(fallback)
    raise "reference Bundler #{DISABLE_EXEC_LOAD_REFERENCE_VERSION} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end
  fallback
end

private def disable_exec_load_stage(label : String) : String
  root = File.expand_path("../.tmp-m9-disable-exec-load-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  Dir.children(DISABLE_EXEC_LOAD_FIXTURE).each do |entry|
    FileUtils.cp_r(File.join(DISABLE_EXEC_LOAD_FIXTURE, entry), File.join(root, entry))
  end
  %w[home gem_home bundle tmp].each { |dir| Dir.mkdir_p(File.join(root, dir)) }
  root
end

private def disable_exec_load_with_environment(app : String, reference_lib : String, switch_on : Bool, &)
  saved = {} of String => String?
  (DISABLE_EXEC_LOAD_ISOLATED_KEYS + ["PATH"]).each do |key|
    saved[key] = ENV[key]?
    ENV.delete(key)
  end

  home = File.join(app, "home")
  gem_home = File.join(app, "gem_home")
  tmp = File.join(app, "tmp")
  path_delimiter = {{ flag?(:windows) }} ? ";" : ":"
  ENV["PATH"] = "#{File.join(app, "bin")}#{path_delimiter}#{saved["PATH"]? || ""}"
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = gem_home
  ENV["BUNDLE_PATH"] = File.join(app, "bundle")
  ENV["BUNDLE_USER_HOME"] = home
  ENV["TMP"] = tmp
  ENV["TEMP"] = tmp
  ENV["TMPDIR"] = tmp
  ENV["BUNDLE_DISABLE_EXEC_LOAD"] = switch_on ? "true" : "false"
  ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_lib
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = DISABLE_EXEC_LOAD_REFERENCE_VERSION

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

private def disable_exec_load_run(command : String, args : Array(String), app : String) : {Int32, String, String}
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, chdir: app, output: stdout, error: stderr)
  {status.exit_code, stdout.to_s, stderr.to_s}
end

private def disable_exec_load_side_run(side : String, switch_on : Bool, reference : Bool) : DisableExecLoadRun
  binary = disable_exec_load_binary
  unless binary
    raise "bin/celerite.exe is missing; run `shards build` before this spec"
  end
  reference_lib = disable_exec_load_reference_lib
  app = disable_exec_load_stage(side)
  begin
    code, stdout, stderr = disable_exec_load_with_environment(app, reference_lib, switch_on) do
      if reference
        disable_exec_load_run("ruby", [File.expand_path("../exe/bundle", reference_lib), "exec", "dlprobe"], app)
      else
        disable_exec_load_run(binary, ["exec", "dlprobe"], app)
      end
    end
    DisableExecLoadRun.new(code, stdout, stderr, app)
  ensure
    FileUtils.rm_rf(app)
  end
end

# The harness convention: strip absolute sandbox roots, CRLF noise and the
# progress-dot lines the reference Bundler may emit.
private def disable_exec_load_normalize(text : String, root : String, reference_lib : String) : String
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

describe "disable_exec_load differential" do
  it "matches the reference when the switch is off (the default load path)" do
    reference_lib = disable_exec_load_reference_lib
    reference = disable_exec_load_side_run("ref-off", switch_on: false, reference: true)
    celerite = disable_exec_load_side_run("cel-off", switch_on: false, reference: false)

    reference.code.should eq(0),
      "reference exit code expected 0, got #{reference.code}\nstderr:\n#{reference.stderr}"
    celerite.code.should eq(reference.code),
      "switch off: exit codes differ: reference=#{reference.code} celerite=#{celerite.code}\n" \
      "reference stderr:\n#{reference.stderr}\ncelerite stderr:\n#{celerite.stderr}"

    reference_out = disable_exec_load_normalize(reference.stdout, reference.root, reference_lib)
    celerite_out = disable_exec_load_normalize(celerite.stdout, celerite.root, reference_lib)
    reference_err = disable_exec_load_normalize(reference.stderr, reference.root, reference_lib)
    celerite_err = disable_exec_load_normalize(celerite.stderr, celerite.root, reference_lib)

    celerite_out.should eq(reference_out),
      "switch off: normalized stdout differs\nreference:\n#{reference_out}\ncelerite:\n#{celerite_out}"
    celerite_err.should eq(reference_err),
      "switch off: normalized stderr differs\nreference:\n#{reference_err}\ncelerite:\n#{celerite_err}"

    # With the switch off both sides keep the `Kernel.load` optimization: the
    # probe runs on the caller's stack, inside the already-running Bundler.
    [reference_out, celerite_out].each do |output|
      output.should contain("loaded=disable_exec_load_probe")
      output.should contain("exec_load=load")
      output.should contain("caller_empty=no")
      output.should contain("rubyopt_has_setup=yes")
      output.should contain("bundle_bin_path=set")
    end

    puts "\ntask-449 disable_exec_load switch=off (normalized):"
    puts "  exit ref=#{reference.code} cel=#{celerite.code} stdout=equal stderr=equal exec_load=load/load"
  end

  it "records the switch-on divergence: the reference execs, celerite cannot launch the wrapper" do
    reference_lib = disable_exec_load_reference_lib
    reference = disable_exec_load_side_run("ref-on", switch_on: true, reference: true)
    celerite = disable_exec_load_side_run("cel-on", switch_on: true, reference: false)

    reference.code.should eq(0),
      "reference exit code expected 0 with the switch on, got #{reference.code}\nstderr:\n#{reference.stderr}"
    reference_out = disable_exec_load_normalize(reference.stdout, reference.root, reference_lib)
    reference_out.should contain("exec_load=exec"),
      "the reference must stop loading in-process when disable_exec_load is set:\n#{reference_out}"
    reference_out.should contain("caller_empty=yes")
    reference_out.should contain("rubyopt_has_setup=yes")
    reference_out.should contain("bundle_bin_path=set")

    # Known product gap, recorded on purpose instead of asserted as a pass:
    # celerite reads the setting (`commands_install.cr:2351-2352`) and skips
    # the load branch, but its PATH lookup tries the bare name before `.bat`
    # (`commands_install.cr:2599`), so it resolves `dlprobe` to the extensionless
    # Ruby script and tries to spawn it as a native executable. The default
    # load path hides this because `directly_loadable?` looks at `<resolved>.bat`.
    celerite.code.should_not eq(reference.code),
      "switch on: expected the recorded celerite divergence, but exit codes match " \
      "(#{celerite.code}); if the gap is fixed, update docs/compat-evidence/2026-12-03.md\n" \
      "reference stdout:\n#{reference.stdout}\ncelerite stdout:\n#{celerite.stdout}\n" \
      "celerite stderr:\n#{celerite.stderr}"
    celerite.code.should_not eq(0),
      "switch on: celerite exited 0 without running the probe (stdout=#{celerite.stdout.inspect})"
    celerite.stdout.should be_empty
    celerite.stderr.should contain("celerite internal error")
    celerite.stderr.should contain("dlprobe")

    puts "\ntask-449 disable_exec_load switch=on (raw):"
    puts "  reference exit=#{reference.code} stdout=#{reference.stdout.inspect}"
    puts "  celerite  exit=#{celerite.code} stdout=#{celerite.stdout.inspect}"
    puts "  celerite  stderr=#{celerite.stderr.inspect}"
  end
end
