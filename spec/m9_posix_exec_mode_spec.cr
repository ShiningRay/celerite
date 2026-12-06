require "./spec_helper"
require "file_utils"

# task-503: POSIX-only semantics for `bundle exec`.
#
# Reference (bundler 4.0.24):
#   `Bundler.which` (`lib/bundler.rb:477-497`) only returns a PATH candidate
#   when `File.file? && File.executable?`. When the executable bit is missing,
#   `lib/bundler/cli/exec.rb:18-33` falls through to `kernel_exec`, whose
#   ENOENT branch prints "bundler: command not found" plus the
#   "Install missing gem executables" hint and exits 127 -- for Ruby-shebang
#   scripts and non-Ruby scripts alike.
#   When the child dies of SIGINT, the reference process *is* the exec'd child
#   (or `Kernel.load`ed into `bundle`), so the shell observes signal 2 / 130.
#   Celerite spawns a child, so it must translate the signal status to 130
#   instead of raising "Abnormal exit has no exit code".
#
# The POSIX branch runs in the Docker harness documented in
# `docs/roadmap-evidence/M9-l180-exec-exit-codes.md`; on Windows this file
# reports a single pending example because the executable bit does not exist
# there (Windows exec resolution is covered by
# `m9_differential_exec_resolution_spec.cr`).

{% if flag?(:windows) %}
  describe "M9 POSIX exec-bit resolution and SIGINT exit" do
    it "runs on POSIX hosts only" do
      pending! "POSIX-only: run this spec in the Linux Docker harness (see docs/roadmap-evidence/M9-l180-exec-exit-codes.md)"
    end
  end
{% else %}
  private POSIX_EXEC_REFERENCE_VER = "4.0.24"
  private POSIX_EXEC_SHEBANG_BODY  = "#!/usr/bin/env ruby\n$stdout.sync = true\nputs \"SHEB_RAN\"\n"
  private POSIX_EXEC_PLAIN_BODY    = "#!/bin/sh\necho PLAIN_RAN\n"
  private POSIX_EXEC_SLEEPER_BODY  = "$stdout.sync = true\nputs \"sleep=start\"\nFile.write(\"sleeper.ready\", Process.pid.to_s)\nsleep 30\n"

  private def posix_exec_fixture : String
    spec_relative = File.expand_path("fixtures/differential/exit-code-app", __DIR__)
    return spec_relative if File.directory?(spec_relative)
    repo_relative = File.expand_path("../spec/fixtures/differential/exit-code-app", __DIR__)
    return repo_relative if File.directory?(repo_relative)
    spec_relative
  end

  private def posix_exec_reference_lib : String
    candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
    return candidate if candidate && File.directory?(candidate)
    fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
    return fallback if File.directory?(fallback)
    repo_fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
    return repo_fallback if File.directory?(repo_fallback)
    raise "reference Bundler #{POSIX_EXEC_REFERENCE_VER} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end

  private def posix_exec_reference_exe : String
    File.expand_path("../exe/bundle", posix_exec_reference_lib)
  end

  private POSIX_EXEC_ISOLATED_KEYS = %w[
    HOME USERPROFILE GEM_HOME GEM_PATH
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

  private def posix_exec_binary : String
    candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
    return candidate if candidate && File.file?(candidate)
    fallback = File.expand_path("../bin/celerite", __DIR__)
    raise "bin/celerite is missing; run `shards build` before this spec" unless File.file?(fallback)
    fallback
  end

  private def posix_exec_stage(label : String) : String
    root = File.expand_path("../.tmp-m9-posix-exec-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
    FileUtils.rm_rf(root)
    Dir.mkdir_p(root)
    fixture = posix_exec_fixture
    Dir.children(fixture).each do |entry|
      FileUtils.cp_r(File.join(fixture, entry), File.join(root, entry))
    end
    Dir.mkdir_p(File.join(root, "bin"))
    %w[home gem_home tmp].each { |dir| Dir.mkdir_p(File.join(root, dir)) }
    root
  end

  private def posix_exec_write(app : String, name : String, body : String, executable : Bool) : Nil
    path = File.join(app, "bin", name)
    File.write(path, body)
    File.chmod(path, executable ? 0o755 : 0o644)
  end

  private def posix_exec_with_environment(app : String, reference_lib : String, disable_exec_load : Bool = false, &)
    saved = {} of String => String?
    (POSIX_EXEC_ISOLATED_KEYS + ["PATH"]).each do |key|
      saved[key] = ENV[key]?
      ENV.delete(key)
    end

    home = File.join(app, "home")
    ENV["PATH"] = "#{File.join(app, "bin")}:#{saved["PATH"]? || ""}"
    ENV["HOME"] = home
    ENV["USERPROFILE"] = home
    ENV["GEM_HOME"] = File.join(app, "gem_home")
    ENV["GEM_PATH"] = File.join(app, "gem_home")
    ENV["BUNDLE_PATH"] = File.join(app, "bundle")
    ENV["BUNDLE_USER_HOME"] = home
    ENV["TMPDIR"] = File.join(app, "tmp")
    ENV["TMP"] = File.join(app, "tmp")
    ENV["TEMP"] = File.join(app, "tmp")
    ENV["BUNDLE_DISABLE_EXEC_LOAD"] = disable_exec_load ? "true" : "false"
    ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_lib
    ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = POSIX_EXEC_REFERENCE_VER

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

  private def posix_exec_run(app : String, reference : Bool, command : String,
                             reference_lib : String = posix_exec_reference_lib,
                             reference_exe : String = posix_exec_reference_exe,
                             disable_exec_load : Bool = false) : {Int32, String, String}
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = posix_exec_with_environment(app, reference_lib, disable_exec_load) do
      if reference
        Process.run("ruby", [reference_exe, "exec", command],
          chdir: app, output: stdout, error: stderr)
      else
        Process.run(posix_exec_binary, ["exec", command],
          chdir: app, output: stdout, error: stderr)
      end
    end
    {status.exit_code, stdout.to_s, stderr.to_s}
  end

  private def posix_exec_normalize(text : String, app : String) : String
    text.gsub("\r\n", "\n").gsub(app, "<APP>")
  end

  # task-511: readiness/orphan polling replaces the fixed `sleep 1.5` the signal
  # examples used before. On a cold 9p mount the reference needs more than 1.5s
  # to reach `sleep 30`, and the fixed wait then either fired the signal before
  # the probe existed (the reference died of the signal itself or raised
  # `ThreadError: can't be called from trap context`) or after it had already
  # exited.
  private POSIX_EXEC_READY_TIMEOUT  = 20.0
  private POSIX_EXEC_ORPHAN_TIMEOUT =  2.0
  private POSIX_EXEC_POLL_INTERVAL  = 0.05
  private POSIX_EXEC_READY_MARKER   = "sleeper.ready"

  # Readiness cannot be inferred from the process table: the launcher's own
  # argv also carries `sleeper.rb`, and the probe's argv (`ruby sleeper.rb`) is
  # visible from the instant of exec, before Ruby finishes booting. A signal
  # that lands in that boot window kills the interpreter inside rubygems
  # (`Interrupt ... rubygems.rb`) instead of exercising the forwarding path
  # these examples are about. So readiness is proven from inside the probe:
  # sleeper.rb writes `sleeper.ready` with its pid right before `sleep 30`, and
  # the spec waits until that pid is a live `ruby sleeper.rb` process.
  private def posix_exec_clear_ready_marker(app : String) : Nil
    File.delete?(File.join(app, POSIX_EXEC_READY_MARKER))
  end

  private def posix_exec_probe_running?(app : String) : Bool
    marker = File.join(app, POSIX_EXEC_READY_MARKER)
    return false unless File.file?(marker)
    pid = File.read(marker).strip.to_i?
    return false unless pid
    output = IO::Memory.new
    begin
      status = Process.run("ps", ["-o", "pid=,args=", "-p", pid.to_s],
        output: output, error: Process::Redirect::Close)
      return false unless status.success?
    rescue
      return false
    end
    output.to_s.lines.any? do |line|
      fields = line.strip.split(' ', 2)
      fields.size == 2 && fields[0] == pid.to_s && fields[1].includes?("sleeper.rb")
    end
  end

  # task-515: captured stdio must be a regular file, not `IO::Memory`. The
  # `IO::Memory` variant made `Process.run`/`Process.new` install a pipe whose
  # read end `Process#wait` drains (`src/process.cr:629-640`:
  # `@wait_count.times { channel.receive }`) before reaping. A leaked
  # `sleeper.rb` inherits that pipe, so `wait` blocked until the orphan's
  # `sleep 30` finished; by the time the orphan assertion ran the probe was
  # already gone and `orphans=0` was a false green.
  private def posix_exec_capture_files(app : String, label : String) : {String, String}
    {File.join(app, "#{label}.out"), File.join(app, "#{label}.err")}
  end

  private def posix_exec_read_capture(path : String) : String
    File.read(path)
  rescue
    ""
  end

  private def posix_exec_wait_for_probe(process : Process, app : String, label : String,
                                        stdout_path : String, stderr_path : String) : Nil
    deadline = Time.monotonic + POSIX_EXEC_READY_TIMEOUT.seconds
    loop do
      return if posix_exec_probe_running?(app)
      if process.terminated?
        raise "launcher exited before sleeper.rb reached `sleep 30` (#{label})\n" \
              "stdout:\n#{posix_exec_read_capture(stdout_path)}\n" \
              "stderr:\n#{posix_exec_read_capture(stderr_path)}"
      end
      if Time.monotonic >= deadline
        begin
          process.signal(Signal::KILL)
        rescue
        end
        raise "sleeper.rb did not reach `sleep 30` within #{POSIX_EXEC_READY_TIMEOUT.to_i}s (#{label})\n" \
              "stdout:\n#{posix_exec_read_capture(stdout_path)}\n" \
              "stderr:\n#{posix_exec_read_capture(stderr_path)}"
      end
      sleep POSIX_EXEC_POLL_INTERVAL
    end
  end

  # task-511: rows whose parent is init (`ppid=1`) and whose command line
  # contains `pattern`. An empty result proves the forwarded signal reaped the
  # probe instead of orphaning it.
  #
  # task-515: the parser is a pure function so the spec can inject a literal
  # `ps` transcript and prove it recognizes `ppid=1` rows; without that check an
  # empty result could also mean the parser never matches anything.
  private def posix_exec_parse_orphans(ps_output : String, pattern : String) : Array(String)
    ps_output.lines.compact_map do |line|
      fields = line.strip.split(/\s+/, 3)
      next nil if fields.size < 3
      pid, ppid, args = fields
      next nil unless ppid == "1"
      next nil unless args.includes?(pattern)
      "#{pid} #{ppid} #{args}"
    end
  end

  private def posix_exec_orphans(pattern : String) : Array(String)
    output = IO::Memory.new
    begin
      Process.run("ps", ["-eo", "pid=,ppid=,args="],
        output: output, error: Process::Redirect::Close)
    rescue
      return [] of String
    end
    posix_exec_parse_orphans(output.to_s, pattern)
  end

  private def posix_exec_wait_for_no_orphans(pattern : String) : Array(String)
    deadline = Time.monotonic + POSIX_EXEC_ORPHAN_TIMEOUT.seconds
    loop do
      orphans = posix_exec_orphans(pattern)
      return orphans if orphans.empty?
      return orphans if Time.monotonic >= deadline
      sleep POSIX_EXEC_POLL_INTERVAL
    end
  end

  # Removes probes leaked by a failing run (the parent-binary red-light run
  # leaves `ppid=1` sleepers) so later examples and the host are not polluted.
  # The orphan assertion has already recorded them by the time this runs.
  private def posix_exec_reap_orphans(pattern : String) : Nil
    posix_exec_orphans(pattern).each do |line|
      pid = line.split(' ', 2).first.to_i?
      next unless pid
      begin
        Process.signal(Signal::KILL, pid)
      rescue
      end
    end
  end

  describe "M9 POSIX exec-bit resolution and SIGINT exit" do
    it "A: resolves a Ruby-shebang script with the executable bit" do
      app = posix_exec_stage("sheb")
      begin
        posix_exec_write(app, "shebprobe", POSIX_EXEC_SHEBANG_BODY, executable: true)
        ref_code, ref_out, ref_err = posix_exec_run(app, true, "shebprobe")
        cel_code, cel_out, cel_err = posix_exec_run(app, false, "shebprobe")

        ref_code.should eq(0)
        cel_code.should eq(0)
        [ref_out, cel_out].each { |text| text.should contain("SHEB_RAN") }
        [ref_err, cel_err].each { |err| err.should_not contain("internal error") }
        puts "\ntask-503 A executable shebang: exit ref=#{ref_code} cel=#{cel_code}"
      ensure
        FileUtils.rm_rf(app)
      end
    end

    it "B: treats a shebang script without the executable bit as not found (127)" do
      app = posix_exec_stage("nox")
      begin
        posix_exec_write(app, "noxprobe", POSIX_EXEC_SHEBANG_BODY, executable: false)
        ref_code, _ref_out, ref_err = posix_exec_run(app, true, "noxprobe")
        cel_code, _cel_out, cel_err = posix_exec_run(app, false, "noxprobe")

        ref_code.should eq(127), "reference exit=#{ref_code}\nstderr:\n#{ref_err}"
        cel_code.should eq(127), "celerite exit=#{cel_code}\nstderr:\n#{cel_err}"
        [ref_err, cel_err].each do |err|
          err.should contain("bundler: command not found: noxprobe")
          err.should contain("Install missing gem executables with `bundle install`")
        end
        posix_exec_normalize(cel_err, app).should eq(posix_exec_normalize(ref_err, app))
        puts "\ntask-503 B shebang no exec bit: exit ref=#{ref_code} cel=#{cel_code} (not found)"
      ensure
        FileUtils.rm_rf(app)
      end
    end

    it "C: treats a non-Ruby script without the executable bit as not found (127, not 126)" do
      app = posix_exec_stage("dl")
      begin
        posix_exec_write(app, "dlprobe", "echo DL_RAN\n", executable: false)
        ref_code, _ref_out, ref_err = posix_exec_run(app, true, "dlprobe")
        cel_code, _cel_out, cel_err = posix_exec_run(app, false, "dlprobe")

        ref_code.should eq(127), "reference exit=#{ref_code}\nstderr:\n#{ref_err}"
        cel_code.should eq(127), "celerite exit=#{cel_code}\nstderr:\n#{cel_err}"
        cel_err.should contain("bundler: command not found: dlprobe")
        cel_err.should_not contain("not executable")
        posix_exec_normalize(cel_err, app).should eq(posix_exec_normalize(ref_err, app))
        puts "\ntask-503 C non-Ruby no exec bit: exit ref=#{ref_code} cel=#{cel_code} (not found)"
      ensure
        FileUtils.rm_rf(app)
      end
    end

    it "D: executes a non-Ruby script that has the executable bit" do
      app = posix_exec_stage("plain")
      begin
        posix_exec_write(app, "plainprobe", POSIX_EXEC_PLAIN_BODY, executable: true)
        ref_code, ref_out, ref_err = posix_exec_run(app, true, "plainprobe")
        cel_code, cel_out, cel_err = posix_exec_run(app, false, "plainprobe")

        ref_code.should eq(0), "reference exit=#{ref_code}\nstderr:\n#{ref_err}"
        cel_code.should eq(0), "celerite exit=#{cel_code}\nstderr:\n#{cel_err}"
        [ref_out, cel_out].each { |text| text.should contain("PLAIN_RAN") }
        puts "\ntask-503 D executable non-Ruby script: exit ref=#{ref_code} cel=#{cel_code}"
      ensure
        FileUtils.rm_rf(app)
      end
    end

    it "E: BUNDLE_DISABLE_EXEC_LOAD also requires the executable bit (127)" do
      app = posix_exec_stage("nox-load")
      begin
        posix_exec_write(app, "noxprobe", POSIX_EXEC_SHEBANG_BODY, executable: false)
        ref_code, _ref_out, ref_err = posix_exec_run(app, true, "noxprobe", disable_exec_load: true)
        cel_code, _cel_out, cel_err = posix_exec_run(app, false, "noxprobe", disable_exec_load: true)

        ref_code.should eq(127), "reference exit=#{ref_code}\nstderr:\n#{ref_err}"
        cel_code.should eq(127), "celerite exit=#{cel_code}\nstderr:\n#{cel_err}"
        cel_err.should contain("bundler: command not found: noxprobe")
        puts "\ntask-503 E disable_exec_load no exec bit: exit ref=#{ref_code} cel=#{cel_code}"
      ensure
        FileUtils.rm_rf(app)
      end
    end

    it "F: translates SIGINT child termination to exit 130 without an internal error" do
      reference_lib = posix_exec_reference_lib
      reference_exe = posix_exec_reference_exe
      app = posix_exec_stage("sig")
      begin
        File.write(File.join(app, "sleeper.rb"), POSIX_EXEC_SLEEPER_BODY)

        ref_status : Process::Status? = nil
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "ref")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new("ruby", [reference_exe, "exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "F SIGINT", out_path, err_path)
            process.signal(Signal::INT)
            ref_status = process.wait
          ensure
            out_io.close
            err_io.close
          end
          ref_status.not_nil!.signal_exit?.should be_true,
            "reference should die of signal, stderr:\n#{posix_exec_read_capture(err_path)}"
        end

        cel_status : Process::Status? = nil
        cel_err_text = ""
        wait_after = 0.0
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "cel")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new(posix_exec_binary, ["exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "F SIGINT", out_path, err_path)
            process.signal(Signal::INT)
            started = Time.monotonic
            cel_status = process.wait
            wait_after = (Time.monotonic - started).total_seconds
          ensure
            out_io.close
            err_io.close
          end
          cel_err_text = posix_exec_read_capture(err_path)
        end

        cel_status.not_nil!.exit_code.should eq(130),
          "celerite exit=#{cel_status.not_nil!.exit_code}\nstderr:\n#{cel_err_text}"
        cel_err_text.should_not contain("internal error")
        cel_err_text.should_not contain("Abnormal exit")
        puts "\ntask-503 F SIGINT: reference termsig=#{ref_status.not_nil!.exit_signal.value} " \
             "celerite exit=#{cel_status.not_nil!.exit_code} wait_after=#{wait_after.round(2)}s"
      ensure
        FileUtils.rm_rf(app)
      end
    end

    it "G: forwards TERM to the child and exits 143 without orphaning it (task-506)" do
      reference_lib = posix_exec_reference_lib
      reference_exe = posix_exec_reference_exe
      app = posix_exec_stage("term")
      begin
        File.write(File.join(app, "sleeper.rb"), POSIX_EXEC_SLEEPER_BODY)

        # task-515: inject a literal `ps` transcript so a broken matcher cannot
        # silently turn the live orphan assertion below into a false green.
        posix_exec_parse_orphans(
          "  1449       1 /usr/bin/ruby sleeper.rb\n" \
          "  1450    1449 /usr/bin/ruby sleeper.rb\n" \
          "  1451       1 /usr/bin/ruby other.rb\n",
          "sleeper.rb"
        ).should eq(["1449 1 /usr/bin/ruby sleeper.rb"])

        ref_status : Process::Status? = nil
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "ref")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new("ruby", [reference_exe, "exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "G SIGTERM reference", out_path, err_path)
            process.signal(Signal::TERM)
            ref_status = process.wait
          ensure
            out_io.close
            err_io.close
          end
          ref_status.not_nil!.signal_exit?.should be_true,
            "reference should die of TERM, stderr:\n#{posix_exec_read_capture(err_path)}"
        end

        cel_status : Process::Status? = nil
        cel_err_text = ""
        wait_after = 0.0
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "cel")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new(posix_exec_binary, ["exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "G SIGTERM celerite", out_path, err_path)
            process.signal(Signal::TERM)
            started = Time.monotonic
            cel_status = process.wait
            wait_after = (Time.monotonic - started).total_seconds
          ensure
            out_io.close
            err_io.close
          end
          cel_err_text = posix_exec_read_capture(err_path)
        end

        orphans = posix_exec_wait_for_no_orphans("sleeper.rb")
        cel_status.not_nil!.exit_code.should eq(143),
          "celerite exit=#{cel_status.not_nil!.exit_code}\nstderr:\n#{cel_err_text}"
        cel_err_text.should_not contain("internal error")
        cel_err_text.should_not contain("Abnormal exit")
        puts "\ntask-506 G TERM: reference termsig=#{ref_status.not_nil!.exit_signal.value} " \
             "celerite exit=#{cel_status.not_nil!.exit_code} wait_after=#{wait_after.round(2)}s orphans=#{orphans.size}"
        orphans.should be_empty, "orphaned sleeper.rb after SIGTERM: #{orphans.join(" | ")}"
      ensure
        posix_exec_reap_orphans("sleeper.rb")
        FileUtils.rm_rf(app)
      end
    end

    it "H: forwards HUP to the child and exits 129 without orphaning it (task-506)" do
      reference_lib = posix_exec_reference_lib
      reference_exe = posix_exec_reference_exe
      app = posix_exec_stage("hup")
      begin
        File.write(File.join(app, "sleeper.rb"), POSIX_EXEC_SLEEPER_BODY)

        ref_status : Process::Status? = nil
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "ref")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new("ruby", [reference_exe, "exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "H SIGHUP reference", out_path, err_path)
            process.signal(Signal::HUP)
            ref_status = process.wait
          ensure
            out_io.close
            err_io.close
          end
          ref_status.not_nil!.signal_exit?.should be_true,
            "reference should die of HUP, stderr:\n#{posix_exec_read_capture(err_path)}"
        end

        cel_status : Process::Status? = nil
        cel_err_text = ""
        wait_after = 0.0
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "cel")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new(posix_exec_binary, ["exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "H SIGHUP celerite", out_path, err_path)
            process.signal(Signal::HUP)
            started = Time.monotonic
            cel_status = process.wait
            wait_after = (Time.monotonic - started).total_seconds
          ensure
            out_io.close
            err_io.close
          end
          cel_err_text = posix_exec_read_capture(err_path)
        end

        orphans = posix_exec_wait_for_no_orphans("sleeper.rb")
        cel_status.not_nil!.exit_code.should eq(129),
          "celerite exit=#{cel_status.not_nil!.exit_code}\nstderr:\n#{cel_err_text}"
        cel_err_text.should_not contain("internal error")
        cel_err_text.should_not contain("Abnormal exit")
        puts "\ntask-506 H HUP: reference termsig=#{ref_status.not_nil!.exit_signal.value} " \
             "celerite exit=#{cel_status.not_nil!.exit_code} wait_after=#{wait_after.round(2)}s orphans=#{orphans.size}"
        orphans.should be_empty, "orphaned sleeper.rb after SIGHUP: #{orphans.join(" | ")}"
      ensure
        posix_exec_reap_orphans("sleeper.rb")
        FileUtils.rm_rf(app)
      end
    end

    it "I: forwards QUIT to the child and exits 131 without orphaning it (task-506)" do
      reference_lib = posix_exec_reference_lib
      reference_exe = posix_exec_reference_exe
      app = posix_exec_stage("quit")
      begin
        File.write(File.join(app, "sleeper.rb"), POSIX_EXEC_SLEEPER_BODY)

        ref_status : Process::Status? = nil
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "ref")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new("ruby", [reference_exe, "exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "I SIGQUIT reference", out_path, err_path)
            process.signal(Signal::QUIT)
            ref_status = process.wait
          ensure
            out_io.close
            err_io.close
          end
          ref_status.not_nil!.signal_exit?.should be_true,
            "reference should die of QUIT, stderr:\n#{posix_exec_read_capture(err_path)}"
        end

        cel_status : Process::Status? = nil
        cel_err_text = ""
        wait_after = 0.0
        posix_exec_with_environment(app, reference_lib) do
          out_path, err_path = posix_exec_capture_files(app, "cel")
          out_io = File.open(out_path, "w")
          err_io = File.open(err_path, "w")
          begin
            posix_exec_clear_ready_marker(app)
            process = Process.new(posix_exec_binary, ["exec", "ruby", "sleeper.rb"],
              chdir: app, input: Process::Redirect::Close, output: out_io, error: err_io)
            posix_exec_wait_for_probe(process, app, "I SIGQUIT celerite", out_path, err_path)
            process.signal(Signal::QUIT)
            started = Time.monotonic
            cel_status = process.wait
            wait_after = (Time.monotonic - started).total_seconds
          ensure
            out_io.close
            err_io.close
          end
          cel_err_text = posix_exec_read_capture(err_path)
        end

        orphans = posix_exec_wait_for_no_orphans("sleeper.rb")
        cel_status.not_nil!.exit_code.should eq(131),
          "celerite exit=#{cel_status.not_nil!.exit_code}\nstderr:\n#{cel_err_text}"
        cel_err_text.should_not contain("internal error")
        cel_err_text.should_not contain("Abnormal exit")
        puts "\ntask-506 I QUIT: reference termsig=#{ref_status.not_nil!.exit_signal.value} " \
             "celerite exit=#{cel_status.not_nil!.exit_code} wait_after=#{wait_after.round(2)}s orphans=#{orphans.size}"
        orphans.should be_empty, "orphaned sleeper.rb after SIGQUIT: #{orphans.join(" | ")}"
      ensure
        posix_exec_reap_orphans("sleeper.rb")
        FileUtils.rm_rf(app)
      end
    end
  end
{% end %}
