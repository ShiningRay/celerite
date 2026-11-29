#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"
require "open3"
require "rbconfig"
require "timeout"
require "tmpdir"

require_relative "../script/bench_m8_bridge_probe"

PROBE = File.expand_path("../script/bench_m8_bridge_probe.rb", __dir__)
FAKE_SERVER = <<~'RUBY'
  # frozen_string_literal: true

  require "digest"
  require "json"

  STDIN.binmode
  STDOUT.binmode
  STDERR.binmode
  File.binwrite(ENV.fetch("M8_FAKE_PID_FILE"), Process.pid.to_s)

  STDIN.each_line do |line|
    request = JSON.parse(line)
    payload = request["payload"]
    payload = {} unless payload.is_a?(Hash)
    op = request["op"]
    proto = request["proto"]
    id = request["id"]

    if op == "raw_echo"
      STDOUT.write("raw-\x00\xFF\n".b)
      STDOUT.flush
      next
    end

    response = case op
               when "hello"
                 STDERR.write("fake-stderr\n")
                 STDERR.flush
                 {
                   "proto" => proto, "id" => id, "ok" => true,
                   "result" => {
                     "kind" => "hello",
                     "echo" => payload["secret"],
                     "request_bytes" => line.bytesize,
                     "request_sha256" => Digest::SHA256.hexdigest(line)
                   }
                 }
               when "evaluate_batch"
                 if payload["error"]
                   {
                     "proto" => proto, "id" => id, "ok" => false,
                     "error" => { "class" => "ArgumentError", "message" => payload["secret"] }
                   }
                 else
                   {
                     "proto" => proto, "id" => id, "ok" => true,
                     "result" => {
                       "gemfile_sha256" => Digest::SHA256.hexdigest(line),
                       "echo" => payload["secret"]
                     }
                   }
                 end
               when "solve_batch"
                 if payload["dispatch_error"]
                   {
                     "proto" => proto, "id" => id, "ok" => false,
                     "error" => { "class" => "BatchTooLarge", "message" => payload["secret"] }
                   }
                 else
                   failed = payload["fail"] == true
                   schema = payload["wrong_schema"] ? "celerite.solve_batch/2" : "celerite.solve_batch/3"
                   result = if failed
                              {
                                "failure" => {
                                  "class" => "RequirementsConflict",
                                  "category" => "requirements_conflict",
                                  "message" => payload["secret"]
                                }
                              }
                            else
                              { "chosen" => [{ "name" => "candidate-secret" }] }
                            end
                   {
                     "proto" => proto, "id" => id, "ok" => true,
                     "result" => { "schema" => schema, "ok" => !failed, "result" => result }
                   }
                 end
               else
                 {
                   "proto" => proto, "id" => id, "ok" => false,
                   "error" => { "class" => "UnknownOp", "message" => op }
                 }
               end

    STDOUT.write(JSON.generate(response) + "\n")
    STDOUT.flush
  end

  exit Integer(ENV.fetch("M8_FAKE_EXIT", "0"))
RUBY

$passed = 0
$failures = 0

def assert(condition, message)
  raise message unless condition
end

def check(name)
  yield
  $passed += 1
  puts "ok - #{name}"
rescue StandardError => error
  $failures += 1
  warn "not ok - #{name}: #{error.class}: #{error.message}"
end

def fake_paths(dir)
  fake = File.join(dir, "fake_server.rb")
  pid_file = File.join(dir, "fake.pid")
  trace = File.join(dir, "bridge-ops.jsonl")
  File.write(fake, FAKE_SERVER)
  [fake, pid_file, trace]
end

def fake_env(fake, pid_file, trace: nil, exit_status: "0")
  {
    "M8_BRIDGE_PROBE_REAL_SERVER" => fake,
    "M8_FAKE_PID_FILE" => pid_file,
    "M8_FAKE_EXIT" => exit_status,
    "M8_SOLVER_TRACE" => trace
  }
end

def request(id, op, payload = {})
  { "proto" => 2, "id" => id, "op" => op, "payload" => payload }
end

def process_alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
rescue Errno::EPERM
  true
end

def kill_process(pid)
  Process.kill("KILL", pid)
rescue Errno::ESRCH
  nil
end

def wait_for_pid_file(path)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
  until File.file?(path) && File.size(path).positive?
    if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      raise "fake server did not start"
    end
    sleep 0.02
  end
  Integer(File.read(path))
end

check "transparent bytes, safe metadata, append, and operation classification" do
  Dir.mktmpdir("m8-bridge-probe") do |dir|
    fake, pid_file, trace = fake_paths(dir)
    prelude = "{\"preexisting\":true}\n"
    File.binwrite(trace, prelude)
    secrets = [
      "gemfile-secret",
      "https://alice:password@example.invalid",
      "candidate-secret"
    ]
    payload = {
      "secret" => secrets[0],
      "uri" => secrets[1],
      "candidate" => secrets[2],
      "schema" => "celerite.solve_batch/3"
    }
    requests = [
      request(1, "hello", payload),
      request(2, "evaluate_batch", payload),
      request(3, "solve_batch", payload),
      request(4, "raw_echo")
    ]
    request_lines = requests.map { |item| JSON.generate(item) + "\n" }
    stdout, stderr, status = Open3.capture3(
      fake_env(fake, pid_file, trace: trace),
      RbConfig.ruby, PROBE,
      stdin_data: request_lines.join, chdir: dir
    )

    assert(status.success?, "probe failed: #{stderr}")
    assert(stderr == "fake-stderr\n", "stderr bytes changed: #{stderr.inspect}")
    response_lines = stdout.lines.map(&:b)
    assert(response_lines.length == 4, "expected four response lines")
    assert(response_lines[3] == "raw-\x00\xFF\n".b, "raw stdout bytes changed")

    trace_lines = File.binread(trace).lines
    assert(trace_lines.first == prelude, "trace was not appended")
    rows = trace_lines.drop(1).map { |line| JSON.parse(line) }
    assert(rows.length == 4, "expected four trace rows")
    assert(rows.map { |row| row["op"] } == %w[hello evaluate_batch solve_batch raw_echo],
           "operation classification changed")
    assert(rows.all? { |row| row.keys.sort == M8BridgeProbe::TRACE_KEYS.sort },
           "trace contains keys outside the safe metadata contract")
    assert(rows[0]["ok"] == true, "hello was not classified as successful")
    assert(rows[1]["ok"] == true, "evaluate_batch was not classified as successful")
    assert(rows[2]["ok"] == true, "solve_batch success did not come from the nested envelope")
    assert(rows[2]["schema"] == "celerite.solve_batch/3", "solve schema was not recorded")
    assert(rows[3]["ok"] == false && rows[3]["error_category"] == "invalid_response",
           "non-JSON stdout was not classified as an invalid response")

    rows.each_with_index do |row, index|
      assert(row["id"] == index + 1, "request id mismatch at row #{index}")
      assert(row["request_bytes"] == request_lines[index].bytesize,
             "request byte count mismatch at row #{index}")
      assert(row["request_sha256"] == Digest::SHA256.hexdigest(request_lines[index]),
             "request SHA mismatch at row #{index}")
      assert(row["response_bytes"] == response_lines[index].bytesize,
             "response byte count mismatch at row #{index}")
      assert(row["response_sha256"] == Digest::SHA256.hexdigest(response_lines[index]),
             "response SHA mismatch at row #{index}")
    end

    trace_text = File.binread(trace)
    secrets.each { |secret| assert(!trace_text.include?(secret), "trace leaked #{secret.inspect}") }
    assert(!trace_text.include?("message"), "trace leaked an error message field")
  end
end

check "solve domain, dispatch, evaluation, and invalid-schema error categories" do
  Dir.mktmpdir("m8-bridge-probe") do |dir|
    fake, pid_file, trace = fake_paths(dir)
    requests = [
      request(1, "solve_batch", "fail" => true, "secret" => "domain-secret",
              "schema" => "celerite.solve_batch/3"),
      request(2, "solve_batch", "dispatch_error" => true, "secret" => "dispatch-secret",
              "schema" => "celerite.solve_batch/3"),
      request(3, "evaluate_batch", "error" => true, "secret" => "evaluate-secret"),
      request(4, "solve_batch", "wrong_schema" => true, "schema" => "celerite.solve_batch/3")
    ]
    input = requests.map { |item| JSON.generate(item) + "\n" }.join
    stdout, stderr, status = Open3.capture3(
      fake_env(fake, pid_file, trace: trace),
      RbConfig.ruby, PROBE,
      stdin_data: input, chdir: dir
    )

    assert(status.success?, "probe failed: #{stderr}")
    assert(stderr.empty?, "unexpected stderr: #{stderr.inspect}")
    assert(stdout.lines.length == 4, "response lines were dropped")
    rows = File.readlines(trace).map { |line| JSON.parse(line) }
    assert(rows.length == 4, "trace rows were dropped")
    assert(rows[0]["ok"] == false && rows[0]["error_category"] == "requirements_conflict",
           "nested solve failure category was lost")
    assert(rows[0]["schema"] == "celerite.solve_batch/3", "nested solve schema was lost")
    assert(rows[1]["ok"] == false && rows[1]["error_category"] == "BatchTooLarge",
           "outer solve dispatch error category was lost")
    assert(rows[2]["ok"] == false && rows[2]["error_category"] == "ArgumentError",
           "evaluate error category was lost")
    assert(rows[3]["ok"] == false && rows[3]["error_category"] == "invalid_solve_response",
           "invalid solve schema was counted as success")
    assert(rows[3]["schema"] == "celerite.solve_batch/2", "response schema was not retained")

    trace_text = File.read(trace)
    %w[domain-secret dispatch-secret evaluate-secret].each do |secret|
      assert(!trace_text.include?(secret), "trace leaked #{secret.inspect}")
    end
  end
end

check "EOF closes child stdin and propagates the child exit status" do
  Dir.mktmpdir("m8-bridge-probe") do |dir|
    fake, pid_file, trace = fake_paths(dir)
    input = JSON.generate(request(7, "hello", "secret" => "eof-secret")) + "\n"
    stdout, stderr, status = Open3.capture3(
      fake_env(fake, pid_file, trace: trace, exit_status: "23"),
      RbConfig.ruby, PROBE,
      stdin_data: input, chdir: dir
    )

    assert(status.exitstatus == 23, "expected child exit 23, got #{status.exitstatus.inspect}")
    assert(stderr == "fake-stderr\n", "stderr changed on EOF path")
    assert(stdout.lines.length == 1, "EOF response was dropped")
    assert(File.file?(pid_file), "fake server did not run")
  end
end

check "trace path failure is fail-closed before spawning the server" do
  Dir.mktmpdir("m8-bridge-probe") do |dir|
    fake, pid_file, _trace = fake_paths(dir)
    invalid_trace = File.join(dir, "missing", "bridge-ops.jsonl")
    stdout, stderr, status = Open3.capture3(
      fake_env(fake, pid_file, trace: invalid_trace),
      RbConfig.ruby, PROBE,
      stdin_data: "", chdir: dir
    )

    assert(!status.success?, "trace path failure returned success")
    assert(status.exitstatus == M8BridgeProbe::EXIT_SOFTWARE,
           "trace path failure returned #{status.exitstatus.inspect}")
    assert(stdout.empty?, "trace path failure produced stdout")
    assert(stderr.include?("m8 bridge probe:"), "trace path failure was not reported")
    assert(!File.exist?(pid_file), "server spawned despite trace open failure")
  end
end

check "TERM terminates and reaps the bridge child" do
  Dir.mktmpdir("m8-bridge-probe") do |dir|
    fake, pid_file, _trace = fake_paths(dir)
    child_pid = nil
    wait_thread = nil
    original_kill = nil
    kill_calls = []

    if Gem.win_platform?
      # Windows Ruby cannot deliver TERM to another process (Errno::EINVAL).
      # Drive the same received-signal branch directly instead of skipping it.
      input_read, input_write = IO.pipe
      output_read, output_write = IO.pipe
      env = fake_env(fake, pid_file)
      env_keys = env.keys
      previous_env = env_keys.to_h { |key| [key, ENV[key]] }
      env.each { |key, value| ENV[key] = value }
      runner = M8BridgeProbe::Runner.new(
        env: env, stdin: input_read, stdout: output_write, stderr: $stderr
      )
      wait_thread = Thread.new { runner.run }
      child_pid = wait_for_pid_file(pid_file)
      original_kill = Process.method(:kill)
      Process.define_singleton_method(:kill) do |signal, pid|
        kill_calls << [signal, pid]
        original_kill.call(signal, pid)
      end
      runner.instance_variable_set(:@received_signal, "TERM")
      code = Timeout.timeout(5) { wait_thread.value }
      Process.define_singleton_method(:kill, original_kill)
      original_kill = nil
      assert(code == 143, "TERM path returned #{code.inspect}")
      assert(kill_calls.any? { |signal, pid| signal == "TERM" && pid == child_pid },
             "TERM fallback did not attempt TERM")
      assert(kill_calls.any? { |signal, pid| signal == "KILL" && pid == child_pid },
             "Windows TERM EINVAL did not fall back to KILL")
      assert(!runner.instance_variable_get(:@child_waiter).alive?, "child waiter was not joined")
      assert(!runner.instance_variable_get(:@child_status).nil?, "child exit status was not reaped")
      assert(runner.instance_variable_get(:@child_pid).nil?, "child pid was not cleared")
      assert(!process_alive?(child_pid), "bridge child survived parent TERM")
    else
      Open3.popen3(fake_env(fake, pid_file), RbConfig.ruby, PROBE, chdir: dir) do |stdin, stdout, stderr, waiter|
        wait_thread = waiter
        child_pid = wait_for_pid_file(pid_file)
        Process.kill("TERM", waiter.pid)
        status = Timeout.timeout(5) { waiter.value }
        assert(!status.success?, "TERM path returned success")
        assert(!process_alive?(child_pid), "bridge child survived parent TERM")
        assert(stderr.read.empty?, "TERM path emitted unexpected stderr")
        stdin.close
        stdout.close
      end
    end
  ensure
    Process.define_singleton_method(:kill, original_kill) if original_kill
    kill_process(child_pid) if child_pid && process_alive?(child_pid)
    if wait_thread&.alive?
      kill_process(wait_thread.pid)
      wait_thread.join
    end
    [input_read, input_write, output_read, output_write].compact.each do |pipe|
      pipe.close unless pipe.closed?
    end
    previous_env&.each { |key, value| ENV[key] = value }
  end
end

check "relay write errors surface and line buffering is bounded" do
  reader, writer = IO.pipe
  reader.close
  relay = M8BridgeProbe::Relay.new(nil, writer)
  relay.append("x")
  error = nil
  begin
    relay.flush
  rescue StandardError => caught
    error = caught
  end
  assert(error.is_a?(Errno::EPIPE), "expected EPIPE, got #{error.class}")
  writer.close unless writer.closed?

  observer = M8BridgeProbe::LineObserver.new(max_line_bytes: 4) { |_line, _digest| nil }
  error = nil
  begin
    observer.feed("12345")
  rescue StandardError => caught
    error = caught
  end
  assert(error.is_a?(M8BridgeProbe::ProbeError), "bounded line error was swallowed")
end

puts "#{$passed} checks, #{$failures} failures"
exit($failures.zero? ? 0 : 1)
