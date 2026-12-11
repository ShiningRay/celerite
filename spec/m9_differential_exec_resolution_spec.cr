require "./spec_helper"
require "file_utils"

# L180 final slice (task-470 A/B/C): `bundle exec <cmd>` resolution when the
# command has no Ruby wrapper.
#
# Reference semantics (bundler 4.0.24):
#   `Bundler.which` (`lib/bundler.rb:477-497`) appends
#   `RbConfig::CONFIG["EXECUTABLE_EXTS"]` (".exe .com .cmd .bat" on Windows)
#   and never returns an extensionless script. When nothing matches,
#   `lib/bundler/cli/exec.rb:18-33` falls through to `kernel_exec(cmd)`, whose
#   ENOENT branch prints "bundler: command not found" plus the
#   "Install missing gem executables" hint and exits 127. When a non-Ruby
#   `.bat` is what `which` finds, `directly_loadable?` is false and the
#   reference execs that wrapper, so the wrapper's own exit code decides.
#
# Both sides run the same staged copy of
# `fixtures/differential/exec-resolution-app`, whose `bin` directory is
# prepended to PATH:
#   reference: `ruby <bundler-4.0.24>/exe/bundle exec <cmd>`
#   celerite:  `celerite exec <cmd>`
# The fixture is offline: its only gem comes from a path source.
private EXEC_RESOLUTION_FIXTURE           = File.expand_path("../fixtures/differential/exec-resolution-app", __DIR__)
private EXEC_RESOLUTION_REFERENCE_VERSION = "4.0.24"
private EXEC_RESOLUTION_SHEBANG_BODY      = "STDOUT.sync = true\nputs \"BODY-RAN\"\nputs \"ARGV=\" + ARGV.join(\",\")\n"

private EXEC_RESOLUTION_ISOLATED_KEYS = %w[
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

record ExecResolutionRun, code : Int32, stdout : String, stderr : String, root : String

private def exec_resolution_binary : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
  if candidate && File.file?(candidate)
    return candidate
  end
  fallback = CeleriteSpec.binary_path
  File.file?(fallback) ? fallback : nil
end

private def exec_resolution_reference_lib : String
  candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
  if candidate && File.directory?(candidate)
    return candidate
  end
  fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
  unless File.directory?(fallback)
    raise "reference Bundler #{EXEC_RESOLUTION_REFERENCE_VERSION} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end
  fallback
end

private def exec_resolution_stage(label : String) : String
  root = File.expand_path("../.tmp-m9-exec-resolution-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  Dir.children(EXEC_RESOLUTION_FIXTURE).each do |entry|
    FileUtils.cp_r(File.join(EXEC_RESOLUTION_FIXTURE, entry), File.join(root, entry))
  end
  make_bin_executable(root)
  %w[home gem_home tmp].each { |dir| Dir.mkdir_p(File.join(root, dir)) }
  root
end

private def exec_resolution_with_environment(app : String, reference_lib : String, &)
  saved = {} of String => String?
  (EXEC_RESOLUTION_ISOLATED_KEYS + ["PATH"]).each do |key|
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
  ENV["BUNDLE_DISABLE_EXEC_LOAD"] = "false"
  ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_lib
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = EXEC_RESOLUTION_REFERENCE_VERSION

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

private def exec_resolution_run(command : String, args : Array(String), app : String) : {Int32, String, String}
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, chdir: app, output: stdout, error: stderr)
  {status.exit_code, stdout.to_s, stderr.to_s}
end

# Stages a fresh fixture copy, applies the case mutation, then runs one side.
private def exec_resolution_side(label : String, reference : Bool, command_name : String,
                                 setup : Proc(String, Nil)) : ExecResolutionRun
  binary = exec_resolution_binary
  unless binary
    raise "#{CeleriteSpec.binary_path} is missing; run `shards build` before this spec"
  end
  reference_lib = exec_resolution_reference_lib
  app = exec_resolution_stage(label)
  begin
    setup.call(app)
    code, stdout, stderr = exec_resolution_with_environment(app, reference_lib) do
      if reference
        exec_resolution_run("ruby", [File.expand_path("../exe/bundle", reference_lib), "exec", command_name], app)
      else
        exec_resolution_run(binary, ["exec", command_name], app)
      end
    end
    ExecResolutionRun.new(code, stdout, stderr, app)
  ensure
    FileUtils.rm_rf(app)
  end
end

# The harness convention: strip absolute sandbox roots, CRLF noise and the
# progress-dot lines the reference Bundler may emit.
private def exec_resolution_normalize(text : String, root : String, reference_lib : String) : String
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

private def exec_resolution_compare(reference : ExecResolutionRun, celerite : ExecResolutionRun,
                                    reference_lib : String, label : String) : {String, String, String, String}
  reference_out = exec_resolution_normalize(reference.stdout, reference.root, reference_lib)
  celerite_out = exec_resolution_normalize(celerite.stdout, celerite.root, reference_lib)
  reference_err = exec_resolution_normalize(reference.stderr, reference.root, reference_lib)
  celerite_err = exec_resolution_normalize(celerite.stderr, celerite.root, reference_lib)

  celerite.code.should eq(reference.code),
    "#{label}: exit codes differ: reference=#{reference.code} celerite=#{celerite.code}\n" \
    "reference stderr:\n#{reference_err}\ncelerite stderr:\n#{celerite_err}"
  celerite_out.should eq(reference_out),
    "#{label}: normalized stdout differs\nreference:\n#{reference_out}\ncelerite:\n#{celerite_out}"
  celerite_err.should eq(reference_err),
    "#{label}: normalized stderr differs\nreference:\n#{reference_err}\ncelerite:\n#{celerite_err}"
  {reference_out, celerite_out, reference_err, celerite_err}
end

describe "exec resolution differential" do
  before_each do
    pending! "the fixture exercises Windows command-wrapper resolution (.bat, no shebang)" unless host_lock_platform == "x64-mingw-ucrt"
  end

  it "A: reports 127 when the command has no wrapper (reference parity)" do
    reference_lib = exec_resolution_reference_lib
    reference = exec_resolution_side("ref-a", true, "plainprobe", ->(_app : String) { })
    celerite = exec_resolution_side("cel-a", false, "plainprobe", ->(_app : String) { })

    reference.code.should eq(127),
      "reference exit code expected 127, got #{reference.code}\nstderr:\n#{reference.stderr}"
    _ref_out, _cel_out, ref_err, cel_err = exec_resolution_compare(reference, celerite, reference_lib, "A")
    ref_err.should contain("bundler: command not found: plainprobe")
    ref_err.should contain("Install missing gem executables with `bundle install`")

    puts "\ntask-470 A no-wrapper (normalized): exit ref=#{reference.code} cel=#{celerite.code} " \
         "stdout=#{_ref_out.inspect} stderr=equal"
  end

  it "B: runs a non-Ruby .bat companion instead of failing with the internal Win32 error" do
    reference_lib = exec_resolution_reference_lib
    non_ruby_bat = "@echo off\r\necho WRAPPER-NONRUBY\r\n"
    write_wrapper = ->(app : String) { File.write(File.join(app, "bin", "resprobe.bat"), non_ruby_bat) }
    reference = exec_resolution_side("ref-b", true, "resprobe", write_wrapper)
    celerite = exec_resolution_side("cel-b", false, "resprobe", write_wrapper)

    reference.code.should eq(0),
      "reference exit code expected 0, got #{reference.code}\nstderr:\n#{reference.stderr}"
    ref_out, cel_out, _ref_err, _cel_err = exec_resolution_compare(reference, celerite, reference_lib, "B")
    [ref_out, cel_out].each do |output|
      output.should contain("WRAPPER-NONRUBY")
      output.should_not contain("internal error")
    end

    puts "\ntask-470 B non-Ruby .bat (normalized): exit ref=#{reference.code} cel=#{celerite.code} " \
         "stdout=#{cel_out.inspect}"
  end

  it "C: runs Ruby shebang variants through the wrapper identically" do
    reference_lib = exec_resolution_reference_lib
    variants = {
      "C1 env ruby"            => "#!/usr/bin/env ruby",
      "C2 missing interpreter" => "#!/usr/bin/env ruby-does-not-exist",
      "C3 shebang arguments"   => "#!/usr/bin/env ruby -w",
    }
    outputs = [] of String
    variants.each do |label, shebang|
      rewrite = ->(app : String) { File.write(File.join(app, "bin", "resprobe"), "#{shebang}\n#{EXEC_RESOLUTION_SHEBANG_BODY}") }
      reference = exec_resolution_side("ref-#{label[0..1]}", true, "resprobe", rewrite)
      celerite = exec_resolution_side("cel-#{label[0..1]}", false, "resprobe", rewrite)

      reference.code.should eq(0),
        "#{label}: reference exit code expected 0, got #{reference.code}\nstderr:\n#{reference.stderr}"
      ref_out, cel_out, _ref_err, _cel_err = exec_resolution_compare(reference, celerite, reference_lib, label)
      [ref_out, cel_out].each do |output|
        output.should contain("BODY-RAN")
      end
      outputs << cel_out
      puts "\ntask-470 #{label}: exit ref=#{reference.code} cel=#{celerite.code} stdout=#{cel_out.inspect}"
    end

    # On Windows the reference loads the script through the `.bat` wrapper, so
    # the shebang line is never interpreted: all three variants are equivalent.
    outputs.uniq.size.should eq(1),
      "shebang variants produced different output on the Windows load path: #{outputs.inspect}"
  end

  it "C4: refuses a bare shebang script with no wrapper, like the reference" do
    reference_lib = exec_resolution_reference_lib
    drop_wrapper = ->(app : String) { File.delete(File.join(app, "bin", "resprobe.bat")) }
    reference = exec_resolution_side("ref-c4", true, "resprobe", drop_wrapper)
    celerite = exec_resolution_side("cel-c4", false, "resprobe", drop_wrapper)

    reference.code.should eq(127),
      "reference exit code expected 127, got #{reference.code}\nstderr:\n#{reference.stderr}"
    _ref_out, _cel_out, ref_err, _cel_err = exec_resolution_compare(reference, celerite, reference_lib, "C4")
    ref_err.should contain("bundler: command not found: resprobe")

    puts "\ntask-470 C4 no-wrapper shebang (normalized): exit ref=#{reference.code} cel=#{celerite.code} " \
         "stdout=#{_ref_out.inspect} stderr=equal"
  end
end
