require "./spec_helper"
require "file_utils"

# L180 third slice: exit code matrix differential case.
#
# Both sides run the same staged copy of `spec/fixtures/differential/exit-code-app`:
#   reference: `ruby <bundler-4.0.24>/exe/bundle exec ruby run.rb <args>`
#   celerite:  `celerite exec ruby run.rb <args>`
# The fixture declares a path-source gem, so no network and no gem index are
# needed; `run.rb` selects one row of the matrix from its command line.
private EXIT_CODE_FIXTURE           = File.expand_path("fixtures/differential/exit-code-app", __DIR__)
private EXIT_CODE_REFERENCE_VERSION = "4.0.24"

private EXIT_CODE_ISOLATED_KEYS = %w[
  HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
  BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG
  BUNDLE_CONFIG BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN
  BUNDLE_DEPLOYMENT BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
  RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
  CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB
  CELERITE_REFERENCE_BUNDLER_VERSION CELERITE_PROFILE_BUNDLER_VERSION
  CELERITE_RUNTIME CELERITE_RUNTIME_ROOT CELERITE_RUNTIME_MANIFEST
  CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
  CELERITE_RUNTIME_ADAPTER
]

# label, argv, expected exit code. Code 0 and the ordinary non-zero codes are
# terminated by `exit`; `--raise` is an uncaught exception (Ruby reports 1);
# `--exit-bang` is `exit!(3)`. On Windows a self-directed SIGTERM is not
# catchable: Ruby terminates immediately with status 3, the same status the
# reference side propagates.
private EXIT_CODE_MATRIX = [
  {"code-0", ["--code", "0"], 0},
  {"code-1", ["--code", "1"], 1},
  {"code-2", ["--code", "2"], 2},
  {"code-7", ["--code", "7"], 7},
  {"code-17", ["--code", "17"], 17},
  {"raise", ["--raise"], 1},
  {"exit-bang", ["--exit-bang"], 3},
  # A signal-terminated child is 128+signal on POSIX; Windows reports its own
  # status mapping for the same probe.
  {"signal", ["--signal"], {% if flag?(:win32) %} 3 {% else %} 143 {% end %}},
] of Tuple(String, Array(String), Int32)

record ExitCodeRun, code : Int32, stdout : String, stderr : String, root : String

private def exit_code_binary : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
  if candidate && File.file?(candidate)
    return candidate
  end
  fallback = CeleriteSpec.binary_path
  File.file?(fallback) ? fallback : nil
end

private def exit_code_reference_lib : String
  candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
  if candidate && File.directory?(candidate)
    return candidate
  end
  fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
  unless File.directory?(fallback)
    raise "reference Bundler #{EXIT_CODE_REFERENCE_VERSION} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end
  fallback
end

private def exit_code_stage(label : String) : String
  root = File.expand_path("../.tmp-m9-exit-code-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  Dir.children(EXIT_CODE_FIXTURE).each do |entry|
    FileUtils.cp_r(File.join(EXIT_CODE_FIXTURE, entry), File.join(root, entry))
  end
  %w[home gem_home bundle tmp].each { |dir| Dir.mkdir_p(File.join(root, dir)) }
  root
end

private def exit_code_with_environment(app : String, reference_lib : String, &)
  saved = {} of String => String?
  EXIT_CODE_ISOLATED_KEYS.each do |key|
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
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = EXIT_CODE_REFERENCE_VERSION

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

private def exit_code_run(command : String, args : Array(String), app : String) : {Int32, String, String}
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, chdir: app, output: stdout, error: stderr)
  # A signal-terminated reference (timeout, crash) has no exit code; report the
  # shell convention instead of raising inside the comparison.
  code = status.exit_code? || 128 + (status.exit_signal?.try(&.value) || 0)
  {code, stdout.to_s, stderr.to_s}
end

private def exit_code_side_run(side : String, args : Array(String), reference : Bool) : ExitCodeRun
  binary = exit_code_binary
  unless binary
    raise "#{CeleriteSpec.binary_path} is missing; run `shards build` before this spec"
  end
  reference_lib = exit_code_reference_lib
  app = exit_code_stage(side)
  begin
    code, stdout, stderr = exit_code_with_environment(app, reference_lib) do
      if reference
        exit_code_run("ruby", [File.expand_path("../exe/bundle", reference_lib), "exec", "ruby", "run.rb"] + args, app)
      else
        exit_code_run(binary, ["exec", "ruby", "run.rb"] + args, app)
      end
    end
    ExitCodeRun.new(code, stdout, stderr, app)
  ensure
    FileUtils.rm_rf(app)
  end
end

# The harness convention: strip absolute sandbox roots, CRLF noise and the
# progress-dot lines the reference Bundler may emit.
private def exit_code_normalize(text : String, root : String, reference_lib : String) : String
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

describe "exit code differential" do
  it "matches the reference status and normalized streams across the matrix" do
    reference_lib = exit_code_reference_lib
    rows = [] of String

    EXIT_CODE_MATRIX.each do |(label, args, expected)|
      reference = exit_code_side_run("ref-#{label}", args, reference: true)
      celerite = exit_code_side_run("cel-#{label}", args, reference: false)

      reference_out = exit_code_normalize(reference.stdout, reference.root, reference_lib)
      celerite_out = exit_code_normalize(celerite.stdout, celerite.root, reference_lib)
      reference_err = exit_code_normalize(reference.stderr, reference.root, reference_lib)
      celerite_err = exit_code_normalize(celerite.stderr, celerite.root, reference_lib)

      reference.code.should eq(expected),
        "#{label}: reference exit code expected #{expected}, got #{reference.code}\nstderr:\n#{reference.stderr}"
      celerite.code.should eq(expected),
        "#{label}: celerite exit code expected #{expected}, got #{celerite.code}\nstderr:\n#{celerite.stderr}"

      celerite.code.should eq(reference.code),
        "#{label}: exit codes differ: reference=#{reference.code} celerite=#{celerite.code}\n" \
        "reference stderr:\n#{reference.stderr}\ncelerite stderr:\n#{celerite.stderr}"

      celerite_out.should eq(reference_out),
        "#{label}: normalized stdout differs\nreference:\n#{reference_out}\ncelerite:\n#{celerite_out}"
      celerite_err.should eq(reference_err),
        "#{label}: normalized stderr differs\nreference:\n#{reference_err}\ncelerite:\n#{celerite_err}"

      stdout_state = celerite_out == reference_out ? "equal" : "DIFF"
      stderr_state = celerite_err == reference_err ? "equal" : "DIFF"
      rows << "#{label.ljust(9)} exit ref=#{reference.code} cel=#{celerite.code} " \
              "stdout=#{stdout_state} stderr=#{stderr_state}"
    end

    puts "\ntask-448 exit code matrix (normalized):"
    rows.each { |row| puts "  #{row}" }
  end

  it "keeps the uncaught exception traceback on the same relative path" do
    reference = exit_code_side_run("ref-raise-contract", ["--raise"], reference: true)
    celerite = exit_code_side_run("cel-raise-contract", ["--raise"], reference: false)

    [reference, celerite].each do |run|
      run.code.should eq(1)
      run.stderr.should match(/\Arun\.rb:\d+:in '<main>': exit-code probe raised \(RuntimeError\)\r?\n\z/),
        "unexpected traceback shape:\n#{run.stderr}"
      run.stderr.should_not contain(run.root),
        "traceback leaked the absolute sandbox root:\n#{run.stderr}"
    end
  end
end
