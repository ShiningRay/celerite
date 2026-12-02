#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"
require "tmpdir"
require "yaml"

ROOT = File.expand_path("..", __dir__)
require_relative "../script/bench_m8"
require_relative "../script/bench_m8_collector"
require_relative "../script/bench_m8_validator"

$passed = 0
$failures = []

def assert(condition, message)
  raise message unless condition
end

def check(name)
  yield
  $passed += 1
  puts "ok - #{name}"
rescue StandardError => error
  $failures << [name, error]
  warn "not ok - #{name}: #{error.class}: #{error.message}"
end

def option_error(argv)
  BenchM8::Options.parse(argv)
  nil
rescue BenchM8::Error => error
  error
end

def sha256(text)
  Digest::SHA256.hexdigest(text)
end

def solver_trace_row(id:, op:, ok:, schema: nil, error_category: nil,
                     request_bytes: 10, response_bytes: 20,
                     request_sha256: "1" * 64, response_sha256: "2" * 64)
  {
    "error_category" => error_category, "id" => id, "op" => op,
    "request_bytes" => request_bytes, "request_sha256" => request_sha256,
    "response_bytes" => response_bytes, "response_sha256" => response_sha256,
    "schema" => schema, "ok" => ok
  }
end

def write_solver_trace(path, rows)
  FileUtils.mkdir_p(File.dirname(path))
  File.binwrite(path, rows.map { |row| JSON.generate(row) }.join("\n") + "\n")
end

def manifest_digest(rows)
  text = rows.map do |row|
    [row["relative_path"], row["basename"], row["sha256"], row["bytes"]].join("\t")
  end.join("\n")
  sha256(text)
end

def normalized_stdout_digest(text, work: nil)
  driver = nil
  if work
    options = BenchM8::Options.parse([
      "--celerite", "/tmp/celerite", "--ruby", "/tmp/ruby", "--bundle-exe", "/tmp/bundle",
      "--scratch", work, "--out", work
    ])
    driver = BenchM8::Driver.new(options)
    return Digest::SHA256.hexdigest(driver.send(:normalize_output, text, work))
  end

  normalized = BenchM8::Driver.allocate
  collapsed = normalized.send(:normalize_bundler_progress, text)
  Digest::SHA256.hexdigest(normalized.send(:sort_stdout_lines, collapsed))
end

FakeProbeStatus = Struct.new(:exitstatus) do
  def success?
    exitstatus.zero?
  end
end

def with_probe_capture3(results, calls = [])
  original_capture3 = Open3.method(:capture3)
  Open3.define_singleton_method(:capture3) do |env, *command, **_kwargs|
    calls << [env, command]
    key = if env.key?("LC_ALL")
      env["RUBY_YJIT_ENABLE"] == "1" ? "on" : "off"
    else
      "compiled"
    end
    results.fetch(key)
  end
  yield
ensure
  Open3.define_singleton_method(:capture3, original_capture3)
end

class FakeTreeSampler < BenchM8::LinuxCollector::TreeSampler
  attr_accessor :io_fixture, :children_fixture

  def initialize(clock_ticks: 100, page_size: 4096)
    super
    @io_fixture = {}
    @children_fixture = {}
  end

  private

  def read_io(pid)
    @io_fixture[pid]
  end

  def child_stats(pid)
    @children_fixture.fetch(pid, []).map do |pid, starttime, utime, stime, rss_pages|
      BenchM8::LinuxCollector::Stat.new(pid: pid, starttime: starttime, state: "S",
        utime: utime, stime: stime, rss_pages: rss_pages)
    end
  end
end

def fixture_io(offset = 0)
  BenchM8::LinuxCollector::IO_KEYS.each_with_object({}) { |key, result| result[key] = offset + 1 }
end

def stat(pid:, starttime:, utime:, stime:, rss_pages:)
  BenchM8::LinuxCollector::Stat.new(pid: pid, starttime: starttime, state: "S",
    utime: utime, stime: stime, rss_pages: rss_pages)
end

def smoke_fixture(directory)
  manifest = {
    "run_id" => "fixture-run", "run_attempt" => "1", "baseline_sha" => "b" * 40,
    "matrix_mode" => "smoke", "sides" => %w[celerite bundle], "runs" => 1,
    "warmup" => 1, "jobs" => 4,
    "reference" => { "lock_sha256" => "a" * 64, "gemfile_sha256" => "c" * 64 },
    "lock_sha256" => "a" * 64,
    "normalization" => { "oracle_spec_exclusion" => "bundler-4.0.24.gemspec" }
  }
  gemfile = "source 'https://rubygems.org'\n"
  lock = "GEM\n  specs:\n    example (1.0)\n"
  File.binwrite(File.join(directory, "Gemfile"), gemfile)
  File.binwrite(File.join(directory, "Gemfile.lock"), lock)
  manifest["ruby_modes"] = %w[off on]
  manifest["tiers"] = %w[hot noop list show]
  manifest["reference"]["gemfile_sha256"] = sha256(gemfile)
  manifest["reference"]["lock_sha256"] = sha256(lock)
  manifest["lock_sha256"] = sha256(lock)
  rows = []
  actual_order = []
  %w[hot noop list show].each do |tier|
    %w[off on].each do |ruby_mode|
      [0, 1].each do |round|
        kind = round.zero? ? "warmup" : "measured"
        sides = round.even? ? %w[celerite bundle] : %w[celerite bundle].reverse
        sides.each do |side|
          sequence = rows.length + 1
          sample_id = "#{kind}-#{side}-#{ruby_mode}-#{tier}-#{round}"
          raw = File.join("raw", side, ruby_mode, tier, round.to_s, sample_id)
          raw = File.join("warmup", raw) if kind == "warmup"
          FileUtils.mkdir_p([File.join(directory, raw), File.join(directory, raw, "lock")])
          stdout = "same normalized output\n"
          stderr = ""
          File.binwrite(File.join(directory, raw, "stdout.txt"), stdout)
          File.binwrite(File.join(directory, raw, "stderr.txt"), stderr)
          File.binwrite(File.join(directory, raw, "exit.txt"),
            "exit_status=0\nsignal=nil\ntimed_out=false\n")
          File.binwrite(File.join(directory, raw, "lock", "Gemfile"), gemfile)
          File.binwrite(File.join(directory, raw, "lock", "Gemfile.lock"), lock)
          raw_specs = [
            { "relative_path" => "specifications/bundler-4.0.24.gemspec", "basename" => "bundler-4.0.24.gemspec",
              "sha256" => "1" * 64, "bytes" => 10 },
            { "relative_path" => "specifications/example-1.0.gemspec", "basename" => "example-1.0.gemspec",
              "sha256" => "2" * 64, "bytes" => 20 }
          ]
          normalized_specs = raw_specs.reject { |entry| entry["basename"] == "bundler-4.0.24.gemspec" }
          File.write(File.join(directory, raw, "gemspecs.tsv"),
            (["relative_path\tbasename\tsha256\tbytes\tnormalized_excluded"] +
              raw_specs.map do |entry|
                marker = entry["basename"] == "bundler-4.0.24.gemspec" ? "true" : "false"
                [entry["relative_path"], entry["basename"], entry["sha256"], entry["bytes"], marker].join("\t")
              end).join("\n") + "\n")
          root_io = fixture_io
          tree_io = fixture_io(2)
          rpc = side == "bundle" ? ["N/A"] * 4 : [1, 2, 3, 4]
          row = {
            "sequence" => sequence, "sample_id" => sample_id, "kind" => kind,
            "run_id" => manifest["run_id"], "run_attempt" => manifest["run_attempt"],
            "baseline_sha" => manifest["baseline_sha"], "side" => side, "ruby_mode" => ruby_mode,
            "tier" => tier, "round" => round, "command" => [side, tier],
            "exit_status" => 0, "signal" => nil, "timed_out" => false,
            "wall_s" => 1.0, "root_cpu_user_s" => 0.1, "root_cpu_system_s" => 0.2,
            "root_rss_peak_kb" => 100, "tree_cpu_user_s" => 0.3, "tree_cpu_system_s" => 0.4,
            "tree_rss_peak_kb" => 200, "root_io" => root_io, "tree_io" => tree_io,
            "collector_complete" => true, "missing_metrics" => [],
            "collector_kind" => "linux-cgroup-v2+gnu-time", "collector_coverage" => "cgroup v2 exact",
            "collector_exact" => true, "missed_descendants" => 0, "cgroup_path" => "/sys/fs/cgroup/test", "identity_changed" => false,
            "root_pid" => 123, "root_starttime" => 456, "observed_process_count" => 2,
            "yjit_compiled" => true, "yjit_requested" => ruby_mode, "yjit_enabled" => ruby_mode == "on",
            "lock_sha256" => manifest["lock_sha256"], "gemspec_count" => 2,
            "gemspec_manifest_sha256" => manifest_digest(raw_specs),
            "normalized_gemspec_count" => 1,
            "normalized_gemspec_manifest_sha256" => manifest_digest(normalized_specs),
            "stdout_sha256" => sha256(stdout), "stderr_sha256" => sha256(stderr),
            "stdout_bytes" => stdout.bytesize, "stderr_bytes" => 0,
            "normalized_stdout_sha256" => normalized_stdout_digest(stdout),
            "rpc_procs" => rpc[0], "rpc_count" => rpc[1],
            "rpc_req_bytes" => rpc[2], "rpc_resp_bytes" => rpc[3],
            "raw_dir" => raw
          }
          File.write(File.join(directory, raw, "metrics.json"), JSON.generate(row))
          rows << row
          actual_order << row.slice("sequence", "sample_id", "side", "ruby_mode", "tier", "round", "kind")
        end
      end
    end
  end
  manifest["actual_order"] = actual_order
  File.write(File.join(directory, "manifest.json"), JSON.generate(manifest))
  File.write(File.join(directory, "samples.jsonl"), rows.map { |row| JSON.generate(row) }.join("\n") + "\n")
  manifest
end

check("options accept every required explicit path and per-tier timeout") do
  options = BenchM8::Options.parse([
    "--celerite", "/repo/bin/celerite", "--ruby", "/ruby/bin/ruby", "--bundle-exe", "/ruby/bin/bundle",
    "--scratch", "/scratch", "--out", "/out", "--jobs", "2", "--runs", "5", "--warmup", "1",
    "--baseline-sha", "a" * 40, "--run-id", "run-1", "--run-attempt", "7",
    "--cold-timeout", "1201", "--hot-timeout", "602", "--noop-timeout", "603",
    "--list-timeout", "604", "--show-timeout", "605",
    "--ruby-mode", "off", "--ruby-mode", "on"
  ])
  assert(options.celerite == "/repo/bin/celerite", "celerite override missing")
  assert(options.ruby == "/ruby/bin/ruby", "ruby override missing")
  assert(options.bundle_exe == "/ruby/bin/bundle", "bundle override missing")
  assert(options.scratch == "/scratch" && options.out == "/out", "scratch/out overrides missing")
  assert([options.cold_timeout, options.hot_timeout, options.noop_timeout, options.list_timeout, options.show_timeout] == [1201, 602, 603, 604, 605],
    "per-tier timeouts lost")
  assert(options.ruby_modes == %w[off on], "ruby modes lost")
  assert(options.jobs == 2 && options.runs == 5 && options.warmup == 1, "matrix overrides lost")
  driver = BenchM8::Driver.new(options)
  bundle_command = driver.send(:command_for, "bundle", "hot")
  assert(bundle_command == [options.bundle_exe, "_4.0.24_", "check"], "sample Bundler argv is not direct and pinned")
  assert(driver.send(:command_for, "bundle", "install") == [options.bundle_exe, "_4.0.24_", "install"],
    "bundle seed install argv is not direct")
  assert(driver.send(:command_for, "celerite", "install") == [options.celerite, "install"],
    "celerite seed install argv is not direct")
  assert(driver.send(:command_for, "bundle", "noop") == [options.bundle_exe, "_4.0.24_", "install"],
    "bundle noop no longer installs")
  assert(driver.send(:command_for, "celerite", "cold") == [options.celerite, "install"],
    "celerite cold no longer installs")
  assert(options.show_gem == "rails", "default show gem is not rails")
  assert(driver.send(:command_for, "bundle", "list") == [options.bundle_exe, "_4.0.24_", "list"],
    "bundle list argv is not direct and pinned")
  assert(driver.send(:command_for, "celerite", "list") == [options.celerite, "list"],
    "celerite list argv is not direct")
  assert(driver.send(:command_for, "bundle", "show") == [options.bundle_exe, "_4.0.24_", "show", "rails"],
    "bundle show argv does not name the default gem")
  assert(driver.send(:command_for, "celerite", "show") == [options.celerite, "show", "rails"],
    "celerite show argv does not name the default gem")
  show_options = BenchM8::Options.parse(["--show-gem", "rake"])
  assert(show_options.show_gem == "rake", "--show-gem override lost")
  assert(BenchM8::Driver.new(show_options).send(:command_for, "celerite", "show") == [show_options.celerite, "show", "rake"],
    "celerite show argv ignores --show-gem")
  assert(BenchM8::Driver.new(show_options).send(:command_for, "bundle", "show") ==
    [show_options.bundle_exe, "_4.0.24_", "show", "rake"], "bundle show argv ignores --show-gem")
  assert(driver.send(:bundler_version_ok?, "4.0.24\n"), "bare Bundler version output rejected")
  assert(driver.send(:bundler_version_ok?, "Bundler version 4.0.24\n"), "labelled Bundler version output rejected")
  ["4.0.23\n", "Bundler version 4.0.24.1\n", "4.0.24 extra\n", ""].each do |output|
    assert(!driver.send(:bundler_version_ok?, output), "invalid Bundler version accepted: #{output.inspect}")
  end

  Dir.mktmpdir("m8-reference-argv") do |directory|
    reference_options = BenchM8::Options.parse([
      "--ruby", "/ruby/bin/ruby", "--bundle-exe", "/ruby/bin/bundle",
      "--scratch", File.join(directory, "scratch"), "--out", File.join(directory, "out")
    ])
    reference_driver = BenchM8::Driver.new(reference_options)
    FileUtils.mkdir_p(File.join(reference_options.out, "logs"))
    captured = nil
    success_status = Object.new
    def success_status.success?
      true
    end
    original_capture3 = Open3.method(:capture3)
    Open3.define_singleton_method(:capture3) do |env, *command, **kwargs|
      captured = [env, command, kwargs]
      gemfile = command.fetch(command.index("--gemfile") + 1)
      File.binwrite(File.join(File.dirname(gemfile), "Gemfile.lock"), "GEM\n")
      ["", "", success_status]
    end
    begin
      reference_driver.send(:prepare_reference!)
    ensure
      Open3.define_singleton_method(:capture3, original_capture3)
    end
    assert(captured[1].first(3) == [reference_options.bundle_exe, "_4.0.24_", "lock"],
      "reference lock argv is not direct and pinned")
    assert(!captured[1].include?(reference_options.ruby), "reference lock argv contains Ruby prefix")
    assert(captured[0]["RUBYOPT"] == "" && captured[0]["RUBY_YJIT_ENABLE"] == "0",
      "reference lock environment lost RUBYOPT/YJIT isolation")
    logged = File.read(File.join(reference_options.out, "commands.txt"))
    assert(logged.include?("reference lock: #{Shellwords.join(captured[1])}"),
      "reference lock command log differs from actual argv")
  end
end

check("seed preparation installs with cold timeout and checks with hot timeout") do
  options = BenchM8::Options.new
  options.scratch = File.join(Dir.tmpdir, "m8-seed-scratch")
  options.out = File.join(Dir.tmpdir, "m8-seed-out")
  driver = BenchM8::Driver.new(options)
  calls = []
  driver.define_singleton_method(:prepare_work) do |work|
    calls << [:prepare_work, work]
  end
  driver.define_singleton_method(:command_for) do |side, tier|
    calls << [:command_for, side, tier]
    ["#{side}-#{tier}"]
  end
  driver.define_singleton_method(:run_unmeasured) do |**arguments|
    calls << [:run_unmeasured, arguments]
  end

  work = driver.send(:prepare_seed, "celerite", "hot", "off")
  expected_work = File.join(driver.instance_variable_get(:@scratch), "units", "celerite/hot/off")
  expected_out = driver.instance_variable_get(:@out)
  expected_calls = [
    [:prepare_work, expected_work],
    [:command_for, "celerite", "install"],
    [:run_unmeasured, {
      command: ["celerite-install"], mode: "off", work: expected_work,
      raw: File.join(expected_out, "seeds", "celerite/hot/off", "install"),
      tier: "cold", label: "celerite seed"
    }],
    [:command_for, "celerite", "hot"],
    [:run_unmeasured, {
      command: ["celerite-hot"], mode: "off", work: expected_work,
      raw: File.join(expected_out, "seeds", "celerite/hot/off", "check"),
      tier: "hot", label: "celerite seed check"
    }]
  ]
  assert(work == expected_work, "seed work path changed: #{work.inspect}")
  assert(calls == expected_calls, "seed calls mismatch:\n#{calls.inspect}")
end

check("YJIT probe state flows correctly into logs, manifest and sample metrics") do
  Dir.mktmpdir("m8-yjit-state") do |directory|
    options = BenchM8::Options.parse([
      "--baseline-sha", "a" * 40,
      "--scratch", File.join(directory, "scratch"), "--out", File.join(directory, "out")
    ])
    driver = BenchM8::Driver.new(options)
    probe_calls = []
    probe_results = {
      "compiled" => ["compiled\n", "", FakeProbeStatus.new(0)],
      "off" => ["disabled\n", "", FakeProbeStatus.new(0)],
      "on" => ["enabled\n", "", FakeProbeStatus.new(0)]
    }
    with_probe_capture3(probe_results, probe_calls) { driver.send(:probe_yjit!) }

    probes = driver.instance_variable_get(:@probes)
    assert(probes.keys == %w[off on], "YJIT probe modes mismatch: #{probes.keys.inspect}")
    assert(probes.fetch("off").values_at("probe_succeeded", "enabled") == [true, false],
      "successful off probe did not retain actual disabled state")
    assert(probes.fetch("on").values_at("probe_succeeded", "enabled") == [true, true],
      "successful on probe did not retain actual enabled state")
    assert(probe_calls.length == 3, "compiled/off/on probes were not all executed")
    assert(probe_calls[1][0]["RUBY_YJIT_ENABLE"] == "0" && probe_calls[2][0]["RUBY_YJIT_ENABLE"] == "1",
      "probe environment does not match requested modes")
    assert(probe_calls[1][1].last.include?("RubyVM::YJIT.enabled? == false"),
      "off probe no longer verifies actual disabled state")
    assert(probe_calls[2][1].last.include?("RubyVM::YJIT.enabled?"),
      "on probe no longer verifies actual enabled state")

    FileUtils.mkdir_p(File.join(options.out, "logs"))
    driver.send(:write_probe_log)
    probe_log = JSON.parse(File.read(File.join(options.out, "logs", "yjit-probe.txt")))
    assert(probe_log.fetch("off").values_at("probe_succeeded", "enabled") == [true, false],
      "probe log lost off success/disabled distinction")
    assert(probe_log.fetch("on").values_at("probe_succeeded", "enabled") == [true, true],
      "probe log lost on success/enabled distinction")

    driver.define_singleton_method(:ruby_manifest) { { "version" => "4.0.6" } }
    driver.define_singleton_method(:crystal_manifest) { { "version_output" => "Crystal 1.22.1" } }
    driver.define_singleton_method(:platform_manifest) { { "os" => "fixture" } }
    driver.define_singleton_method(:relative_to) { |path, _root| File.basename(path) }
    driver.instance_variable_set(:@manifest, driver.send(:base_manifest, status: "probe-passed"))
    driver.send(:write_manifest)
    manifest = JSON.parse(File.read(File.join(options.out, "manifest.json")))
    assert(manifest.fetch("yjit_probes").fetch("off").values_at("probe_succeeded", "enabled") == [true, false],
      "manifest lost off success/disabled distinction")
    assert(manifest.fetch("yjit_probes").fetch("on").values_at("probe_succeeded", "enabled") == [true, true],
      "manifest lost on success/enabled distinction")

    work = File.join(options.scratch, "work")
    project = File.join(work, "project")
    FileUtils.mkdir_p([project, File.join(work, "bundle"), File.join(work, "home"),
      File.join(work, "app-config"), File.join(work, "tmp")])
    File.binwrite(File.join(project, "Gemfile"), "source 'https://rubygems.org'\n")
    File.binwrite(File.join(project, "Gemfile.lock"), "GEM\n  specs:\n")
    File.binwrite(File.join(options.out, "commands.txt"), "")
    metrics = {
      exit_status: 0, signal: nil, timed_out: false, wall_s: 1.0,
      root_cpu_user_s: 0.1, root_cpu_system_s: 0.2,
      tree_cpu_user_s: 0.3, tree_cpu_system_s: 0.4,
      root_rss_peak_kb: 100, tree_rss_peak_kb: 200,
      root_io: fixture_io, tree_io: fixture_io(2),
      collector_complete: true, missing_metrics: [],
      collector_kind: "linux-cgroup-v2+gnu-time", collector_coverage: "cgroup v2 exact",
      collector_exact: true, missed_descendants: 0, cgroup_path: "/sys/fs/cgroup/test"
    }
    fake_collector = Object.new
    fake_collector.define_singleton_method(:run) do |_command, **kwargs|
      File.binwrite(kwargs.fetch(:stdout_path), "bundle output\n")
      File.binwrite(kwargs.fetch(:stderr_path), "")
      metrics
    end
    original_new = BenchM8::LinuxCollector.method(:new)
    BenchM8::LinuxCollector.define_singleton_method(:new) { |*_args, **_kwargs| fake_collector }
    begin
      driver.send(:execute_sample, side: "bundle", mode: "off", tier: "hot", round: 1, kind: "measured", work: work)
      driver.send(:execute_sample, side: "bundle", mode: "on", tier: "hot", round: 1, kind: "measured", work: work)
    ensure
      BenchM8::LinuxCollector.define_singleton_method(:new, original_new)
    end

    rows = driver.instance_variable_get(:@samples)
    assert(rows.map { |row| row["yjit_enabled"] } == [false, true],
      "sample metrics conflated probe success with actual enabled state")
    rows.each do |row|
      expected_enabled = row["ruby_mode"] == "on"
      assert(row["yjit_requested"] == row["ruby_mode"] && row["yjit_compiled"] == true,
        "sample metrics lost requested/compiled YJIT state")
      persisted = JSON.parse(File.read(File.join(options.out, row["raw_dir"], "metrics.json")))
      assert(persisted.values_at("yjit_requested", "yjit_compiled", "yjit_enabled") ==
        [row["ruby_mode"], true, expected_enabled], "persisted metrics lost actual YJIT state")
    end
  end
end

check("YJIT mode probes fail closed on errors and contradictory output") do
  cases = [
    ["off", 7, 0, "disabled\n", "off probe failed"],
    ["on", 7, 0, "enabled\n", "on probe failed"],
    ["off", 0, 0, "enabled\n", ""],
    ["on", 0, 0, "disabled\n", ""],
    ["off", 0, 2, "disabled\n", ""]
  ]
  cases.each do |mode, mode_exit, compiled_exit, stdout, stderr|
    options = BenchM8::Options.new
    options.ruby_modes = [mode]
    driver = BenchM8::Driver.new(options)
    results = {
      "compiled" => ["compiled\n", "", FakeProbeStatus.new(compiled_exit)],
      mode => [stdout, stderr, FakeProbeStatus.new(mode_exit)]
    }
    error = nil
    with_probe_capture3(results) do
      begin
        driver.send(:probe_yjit!)
      rescue BenchM8::Error => caught
        error = caught
      end
    end
    assert(error && error.message.include?("YJIT #{mode} probe failed closed"),
      "failed #{mode} probe did not fail closed: #{error.inspect}")
    probe = driver.instance_variable_get(:@probes).fetch(mode)
    assert(probe["probe_succeeded"] == false && probe["enabled"] == false,
      "failed #{mode} probe fabricated success or enabled state: #{probe.inspect}")
    assert(probe["compiled"] == compiled_exit.zero? && probe["exit_status"] == mode_exit,
      "failed #{mode} probe lost diagnostic status: #{probe.inspect}")
  end
end

check("options enforce mode-specific matrix and required values") do
  assert(option_error(["--baseline-sha", "abc"]), "short baseline accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--runs"]), "missing option value accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--ruby-mode", "auto"]), "invalid ruby mode accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "smoke", "--runs", "2"]), "smoke n2 accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "smoke", "--tiers", "cold,hot,noop"]), "smoke cold tier accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "smoke", "--tiers", "hot,noop"]), "smoke matrix without list/show accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "full", "--tiers", "cold,hot,noop"]), "full matrix without list/show accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "full", "--tiers", "cold,hot,noop,list,show,extra"]), "unknown tier accepted")
  accepted_smoke = BenchM8::Options.parse(["--baseline-sha", "a" * 40, "--mode", "smoke", "--tiers", "hot,noop,list,show"])
  assert(accepted_smoke.tiers == %w[hot noop list show], "smoke readonly shape rejected")
  accepted_full = BenchM8::Options.parse(["--baseline-sha", "a" * 40, "--mode", "full"])
  assert(accepted_full.tiers == %w[cold hot noop list show], "full readonly shape rejected")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "full", "--runs", "2"]), "full n2 accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--mode", "full", "--warmup", "2"]), "full warmup2 accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--side", "celerite"]), "single-side final matrix accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--ruby-mode", "off"]), "single-YJIT-mode final matrix accepted")
  assert(option_error(["--baseline-sha", "a" * 40, "--jobs", "0"]), "jobs0 accepted")
  missing = BenchM8::Options.parse([])
  driver = BenchM8::Driver.new(missing)
  error = nil
  begin
    driver.send(:verify_baseline!)
  rescue BenchM8::Error => caught
    error = caught
  end
  assert(error&.message&.include?("--baseline-sha is required"), "missing baseline did not fail in driver")
  wrong = BenchM8::Options.parse(["--baseline-sha", "0" * 40])
  error = nil
  begin
    BenchM8::Driver.new(wrong).send(:verify_baseline!)
  rescue BenchM8::Error => caught
    error = caught
  end
  assert(error&.message&.include?("does not equal HEAD"), "wrong baseline did not fail in driver")
end

check("solver probe option is valueless and independent of matrix shape") do
  options = BenchM8::Options.parse([
    "--solver-probe-only", "--mode", "smoke", "--runs", "2", "--side", "celerite",
    "--ruby-mode", "off", "--ruby-mode", "on", "--cold-timeout", "17"
  ])
  assert(options.solver_probe_only, "solver probe flag was not recorded")
  assert(options.ruby_modes == %w[off on] && options.cold_timeout == 17, "solver probe settings lost")
  driver = BenchM8::Driver.new(options)
  assert(driver.send(:command_for, "celerite", "lock") == [options.celerite, "lock"],
    "solver probe does not use direct celerite lock")
  assert(option_error(["--solver-probe-only=true"])&.message&.include?("does not take a value"),
    "inline solver probe value accepted")
  assert(option_error(["--solver-probe-only", "true"]), "separate solver probe value accepted")
  assert(option_error(["--solver-probe-only", "--probe-only"]), "conflicting operation-only flags accepted")
  assert(option_error(["--solver-probe-only", "--ruby-mode", "off"]), "single-mode solver probe accepted")
end

check("solver probe wraps only celerite and preserves the real bridge server") do
  Dir.mktmpdir("m8-solver-env") do |directory|
    options = BenchM8::Options.parse([
      "--solver-probe-only", "--out", File.join(directory, "out"),
      "--scratch", File.join(directory, "scratch")
    ])
    driver = BenchM8::Driver.new(options)
    work = File.join(directory, "work")
    trace = File.join(directory, "raw", "solver-trace.jsonl")
    original_server = ENV["CELERITE_BRIDGE_SERVER"]
    original_lib = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]
    begin
      ENV["CELERITE_BRIDGE_SERVER"] = File.join(directory, "real server.rb")
      ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = File.join(directory, "reference bundler")
      normal = driver.send(:sample_environment, work, "off")
      wrapped = driver.send(:solver_probe_environment, work, "on", side: "celerite", trace_path: trace)
      bundle = driver.send(:solver_probe_environment, work, "off", side: "bundle", trace_path: trace)
      assert(normal["CELERITE_BRIDGE_SERVER"] == ENV["CELERITE_BRIDGE_SERVER"], "normal matrix server changed")
      assert(!normal.key?("M8_SOLVER_TRACE") && !normal.key?("M8_BRIDGE_PROBE_REAL_SERVER"),
        "normal matrix inherited solver probe variables")
      assert(wrapped["CELERITE_BRIDGE_SERVER"] == File.join(ROOT, "script", "bench_m8_bridge_probe.rb"),
        "celerite was not wrapped with the repository probe")
      assert(wrapped["M8_BRIDGE_PROBE_REAL_SERVER"] == ENV["CELERITE_BRIDGE_SERVER"],
        "real bridge server was not preserved")
      assert(wrapped["M8_SOLVER_TRACE"] == trace && wrapped["RUBY_YJIT_ENABLE"] == "1",
        "solver trace or YJIT environment lost")
      assert(wrapped["CELERITE_REFERENCE_BUNDLER_LIB"] == ENV["CELERITE_REFERENCE_BUNDLER_LIB"],
        "reference Bundler library was not preserved")
      assert(bundle["CELERITE_BRIDGE_SERVER"] == ENV["CELERITE_BRIDGE_SERVER"], "bundle server was wrapped")
      assert(!bundle.key?("M8_SOLVER_TRACE") && !bundle.key?("M8_BRIDGE_PROBE_REAL_SERVER"),
        "bundle inherited solver probe variables")
      ENV.delete("CELERITE_BRIDGE_SERVER")
      fallback = driver.send(:solver_probe_environment, work, "off", side: "celerite", trace_path: trace)
      assert(fallback["M8_BRIDGE_PROBE_REAL_SERVER"] == File.join(ROOT, "assets", "bridge", "server.rb"),
        "missing real server did not use repository default")
    ensure
      ENV["CELERITE_BRIDGE_SERVER"] = original_server
      ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = original_lib
    end
  end
end

check("solver trace aggregates successful evaluate and solve operations") do
  Dir.mktmpdir("m8-solver-trace") do |directory|
    options = BenchM8::Options.parse([
      "--solver-probe-only", "--out", File.join(directory, "out"),
      "--scratch", File.join(directory, "scratch")
    ])
    driver = BenchM8::Driver.new(options)
    trace = File.join(directory, "solver-trace.jsonl")
    stderr = File.join(directory, "solver-stderr.txt")
    File.binwrite(stderr, "bridge: procs=1 rpc=3 req_bytes=25 resp_bytes=47\n")
    rows = [
      solver_trace_row(id: 1, op: "evaluate_batch", ok: true),
      solver_trace_row(id: 2, op: "solve_batch", ok: true, schema: "celerite.solve_batch/3"),
      solver_trace_row(id: 3, op: "hello", ok: true, request_bytes: 5, response_bytes: 7)
    ]
    write_solver_trace(trace, rows)
    summary, errors = driver.send(:summarize_solver_trace, trace)
    assert(errors.empty?, "legal solver trace rejected: #{errors.join(',')}")
    assert(summary["op_counts"] == { "evaluate_batch" => 1, "hello" => 1, "solve_batch" => 1 },
      "solver op counts mismatch")
    assert(summary["solve_count"] == 1 && summary["eval_count"] == 1, "solve/eval counts mismatch")
    assert(summary["solver_op_sequence"] == %w[evaluate_batch solve_batch], "solver operation order mismatch")
    assert(summary["request_bytes"] == 25 && summary["response_bytes"] == 47, "trace byte totals mismatch")
    sidecar, report_errors = driver.send(:solver_probe_report,
      mode: "off", metrics: { exit_status: 0, signal: nil, timed_out: false },
      trace_path: trace, stderr_path: stderr, lock_sha256: "a" * 64,
      reference_lock_sha256: "a" * 64)
    assert(report_errors.empty?, "legal solver report rejected: #{report_errors.join(',')}")
    assert(sidecar["trace_present"] && sidecar["exit"] == 0 && sidecar["lock_sha256"] == "a" * 64,
      "solver sidecar identity mismatch")
    assert(sidecar["solver_op_sequence"] == %w[evaluate_batch solve_batch] && sidecar["rpc_procs"] == 1,
      "solver sidecar omitted ordered operations or process evidence")
    assert(sidecar["lock_parity"] && sidecar["reference_lock_sha256"] == "a" * 64,
      "solver sidecar omitted lock parity evidence")
    expected_keys = %w[mode exit signal timed_out trace_present op_counts solver_op_sequence solve_count eval_count
      request_bytes response_bytes rpc_procs rpc_count rpc_req_bytes rpc_resp_bytes failed_categories
      lock_sha256 reference_lock_sha256 lock_parity errors]
    assert(sidecar.keys.sort == expected_keys.sort, "solver sidecar contains unsafe or missing fields")
  end
end

check("solver probe reports reject missing evidence and failed locks") do
  Dir.mktmpdir("m8-solver-reject") do |directory|
    options = BenchM8::Options.parse([
      "--solver-probe-only", "--out", File.join(directory, "out"),
      "--scratch", File.join(directory, "scratch")
    ])
    driver = BenchM8::Driver.new(options)
    trace = File.join(directory, "solver-trace.jsonl")
    stderr = File.join(directory, "solver-stderr.txt")
    File.binwrite(stderr, "bridge: procs=1 rpc=4 req_bytes=30 resp_bytes=60\n")
    evaluate = solver_trace_row(id: 1, op: "evaluate_batch", ok: true)
    solve = solver_trace_row(id: 2, op: "solve_batch", ok: true, schema: "celerite.solve_batch/3")
    metrics = { exit_status: 0, signal: nil, timed_out: false }
    report = lambda do |rows, result: metrics, lock_sha256: ("a" * 64), reference_lock_sha256: ("a" * 64)|
      FileUtils.rm_f(trace)
      write_solver_trace(trace, rows) if rows
      driver.send(:solver_probe_report, mode: "off", metrics: result,
        trace_path: trace, stderr_path: stderr, lock_sha256: lock_sha256,
        reference_lock_sha256: reference_lock_sha256)
    end

    sidecar, errors = report.call(nil)
    assert(!sidecar["trace_present"] && errors.include?("solver trace missing"), "missing trace accepted")
    _sidecar, errors = report.call([evaluate])
    assert(errors.include?("no successful solve_batch"), "trace without solve accepted")
    _sidecar, errors = report.call([solve])
    assert(errors.include?("no successful evaluate_batch"), "trace without evaluate accepted")
    failed_solve = solver_trace_row(id: 2, op: "solve_batch", ok: false,
      schema: "celerite.solve_batch/3", error_category: "resolve_failed")
    sidecar, errors = report.call([evaluate, failed_solve])
    assert(sidecar["failed_categories"] == { "resolve_failed" => 1 }, "failed category was not aggregated")
    assert(errors.any? { |error| error.include?("failed bridge ops") }, "failed op accepted")
    _sidecar, errors = report.call([evaluate, solve], result: metrics.merge(exit_status: 1))
    assert(errors.include?("lock exited nonzero"), "nonzero lock accepted")
    _sidecar, errors = report.call([evaluate, solve], result: metrics.merge(timed_out: true, exit_status: nil))
    assert(errors.include?("lock timed out"), "timed-out lock accepted")
    _sidecar, errors = report.call([evaluate, solve], lock_sha256: nil)
    assert(errors.include?("lock file missing"), "missing lock accepted")

    FileUtils.rm_f(trace)
    File.binwrite(trace, "{not-json}\n")
    sidecar, errors = driver.send(:solver_probe_report, mode: "off", metrics: metrics,
      trace_path: trace, stderr_path: stderr, lock_sha256: "a" * 64,
      reference_lock_sha256: "a" * 64)
    assert(errors.any? { |error| error.include?("invalid metadata") }, "malformed JSONL accepted")
    unsafe = evaluate.merge("uri" => "https://example.invalid/candidate")
    sidecar, errors = report.call([unsafe, solve])
    assert(!errors.empty?, "trace with raw URI field accepted")
    assert(!JSON.generate(sidecar).include?("example.invalid"), "sidecar leaked raw URI")
    wrong_schema = solve.merge("schema" => "celerite.solve_batch/2")
    _sidecar, errors = report.call([evaluate, wrong_schema])
    assert(!errors.empty?, "successful solve with wrong schema accepted")

    [[solve, evaluate], [evaluate, evaluate, solve], [evaluate, solve, evaluate],
     [evaluate, solve, solve]].each do |rows|
      sidecar, errors = report.call(rows)
      assert(errors.any? { |error| error.include?("operation sequence") }, "invalid solver order accepted: #{rows.map { |row| row['op'] }.inspect}")
      assert(sidecar["solver_op_sequence"] == rows.map { |row| row["op"] }, "solver order evidence was rewritten")
    end

    ["bridge: procs=2 rpc=4 req_bytes=30 resp_bytes=60\n", "",
     "bridge: procs=1 rpc=4 req_bytes=30 resp_bytes=60\nbridge: procs=1 rpc=4 req_bytes=30 resp_bytes=60\n",
     "bridge: procs=1 rpc=4 rpc=5 req_bytes=30 resp_bytes=60\n",
     "prefix bridge: procs=1 rpc=4 req_bytes=30 resp_bytes=60\n",
     "{ 1, 4, 30, 60 } trailing\n",
     "bridge: procs=x rpc=4 req_bytes=30 resp_bytes=60\n"].each do |text|
      File.binwrite(stderr, text)
      sidecar, errors = report.call([evaluate, solve])
      assert(errors.any? { |error| error.include?("RPC") }, "invalid RPC evidence accepted: #{text.inspect}")
      assert(sidecar["rpc_procs"].nil? || sidecar["rpc_procs"] != 1, "invalid RPC process count was normalized")
    end
    File.binwrite(stderr, "bridge: procs=1 rpc=4 req_bytes=30 resp_bytes=60\n")

    sidecar, errors = report.call([evaluate, solve], lock_sha256: "b" * 64)
    assert(errors.include?("lock parity failed") && !sidecar["lock_parity"], "lock mismatch was not fatal")
    assert(sidecar["lock_sha256"] == "b" * 64 && sidecar["reference_lock_sha256"] == "a" * 64,
      "lock parity failure omitted either digest")
    _sidecar, errors = report.call([evaluate, solve], reference_lock_sha256: nil)
    assert(errors.include?("reference lock file missing"), "missing reference lock accepted")
  end
end

check("solver probe execution fails closed after a nonzero lock fixture") do
  Dir.mktmpdir("m8-solver-execute") do |directory|
    options = BenchM8::Options.parse([
      "--solver-probe-only", "--out", File.join(directory, "out"),
      "--scratch", File.join(directory, "scratch"), "--cold-timeout", "77"
    ])
    FileUtils.mkdir_p(options.out)
    File.binwrite(File.join(options.out, "Gemfile"), "gem 'rails', '8.0.2'\n")
    File.binwrite(File.join(options.out, "Gemfile.lock"), "stale lock\n")
    stale_trace = File.join(options.out, "raw", "solver", "off", "lock", "solver-trace.jsonl")
    write_solver_trace(stale_trace, [solver_trace_row(id: 99, op: "hello", ok: true)])
    driver = BenchM8::Driver.new(options)
    captured = nil
    fake_collector = Object.new
    fake_collector.define_singleton_method(:run) do |command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:|
      captured = [command, env, chdir, timeout_s]
      assert(!File.exist?(File.join(chdir, "Gemfile.lock")), "solver probe reused a prepared lock")
      assert(!File.exist?(env.fetch("M8_SOLVER_TRACE")), "solver probe retained a stale trace")
      File.binwrite(stdout_path, "")
      File.binwrite(stderr_path, "fixture lock failure\nbridge: procs=1 rpc=2 req_bytes=20 resp_bytes=40\n")
      rows = [
        solver_trace_row(id: 1, op: "evaluate_batch", ok: true),
        solver_trace_row(id: 2, op: "solve_batch", ok: true, schema: "celerite.solve_batch/3")
      ]
      File.binwrite(env.fetch("M8_SOLVER_TRACE"), rows.map { |row| JSON.generate(row) }.join("\n") + "\n")
      File.binwrite(File.join(chdir, "Gemfile.lock"), File.binread(File.join(options.out, "Gemfile.lock")))
      { exit_status: 1, signal: nil, timed_out: false }
    end
    original_new = BenchM8::LinuxCollector.method(:new)
    BenchM8::LinuxCollector.define_singleton_method(:new) { |*_args, **_kwargs| fake_collector }
    error = nil
    begin
      driver.send(:execute_solver_probe_mode, "off")
    rescue BenchM8::Error => caught
      error = caught
    ensure
      BenchM8::LinuxCollector.define_singleton_method(:new, original_new)
    end
    assert(error&.message&.include?("lock exited nonzero"), "nonzero fixture lock did not fail closed")
    assert(captured && captured[0] == [options.celerite, "lock"] && captured[3] == 77,
      "solver probe did not use celerite lock with cold timeout")
    sidecar_path = File.join(options.out, "off", "solver-sidecar.json")
    assert(File.file?(sidecar_path), "failed solver probe did not write sidecar")
    sidecar = JSON.parse(File.read(sidecar_path))
    assert(sidecar["exit"] == 1 && sidecar["solve_count"] == 1 && sidecar["eval_count"] == 1,
      "failed solver sidecar omitted observed evidence")
    assert(sidecar["solver_op_sequence"] == %w[evaluate_batch solve_batch] && sidecar["rpc_procs"] == 1,
      "failed solver sidecar omitted ordered operations or process evidence")
    assert(sidecar["lock_parity"], "nonzero fixture was confounded by lock parity")
    assert(File.readlines(stale_trace).length == 2, "stale trace rows survived solver probe")
  end
end

check("solver probe report accepts real CI Linux positive artifact and rejects real old-binary artifact without solve_batch") do
  Dir.mktmpdir("m8-solver-real-artifacts") do |directory|
    options = BenchM8::Options.parse([
      "--solver-probe-only", "--out", File.join(directory, "out"),
      "--scratch", File.join(directory, "scratch")
    ])
    driver = BenchM8::Driver.new(options)
    metrics = { exit_status: 0, signal: nil, timed_out: false }

    # Positive control: real CI Linux artifact from run 46422265864 (baseline 44b62f4, task-331)
    # solver/off trace: evaluate_batch -> bundler_cache_file -> ruby_environment -> solve_batch(ok) -> installed_specs
    positive_trace = File.join(directory, "positive-trace.jsonl")
    positive_stderr = File.join(directory, "positive-stderr.txt")
    write_solver_trace(positive_trace, [
      { "id" => 1, "op" => "evaluate_batch", "request_bytes" => 178, "response_bytes" => 1759,
        "request_sha256" => "4f174f2ebd349a801f66ebea1c2475dc1d07ee871079f48f7d566154a3747f7a",
        "response_sha256" => "9a712f1f5ad697d5fda7b790b228dccbf78b864ac8371bc8f7c07ab0da760998",
        "ok" => true, "error_category" => nil, "schema" => nil },
      { "id" => 2, "op" => "bundler_cache_file", "request_bytes" => 76, "response_bytes" => 144,
        "request_sha256" => "3abd4750117eb6dce3f7a760658f2828e62b39c26dc954e6379c240fe7d0928a",
        "response_sha256" => "797c147051d7bf345b8529900522e62c593ae9992ee36e94c9e975589a89ff06",
        "ok" => true, "error_category" => nil, "schema" => nil },
      { "id" => 3, "op" => "ruby_environment", "request_bytes" => 80, "response_bytes" => 1698,
        "request_sha256" => "d450c7fa0d2603d93fb8fdf790a2d12dc48917972e1e475ae3efd3b521b1c66f",
        "response_sha256" => "74beaf1c896c0de5302d54a4e42797503555bf427fc6f059a38728768f0ccb10",
        "ok" => true, "error_category" => nil, "schema" => nil },
      { "id" => 4, "op" => "solve_batch", "request_bytes" => 7262942, "response_bytes" => 34923,
        "request_sha256" => "6d310de0de23af250d4828fedac78c10ac5734e6924cb5497adfee3381ca4842",
        "response_sha256" => "8d2aa782ff7e7c28c625d55c36710d796fa41d15c230de39c205ecc5a36679a2",
        "ok" => true, "error_category" => nil, "schema" => "celerite.solve_batch/3" },
      { "id" => 5, "op" => "installed_specs", "request_bytes" => 55, "response_bytes" => 23321,
        "request_sha256" => "b608805c85e6d12d07d8a112dab5544c753ae4a0b951bb9214b6faa5f806e3d6",
        "response_sha256" => "1a3de145b0733a5e4e96b5ea56cd0c8a846583a12b1d0efd62037e50d1f74859",
        "ok" => true, "error_category" => nil, "schema" => nil }
    ])
    File.binwrite(positive_stderr, "bridge: procs=1 rpc=5 req_bytes=7263331 resp_bytes=61840\n")
    reference_lock_sha = "4cb06c5782d097e30cb4efc218214803deca217a3fe2efe14f887a9b34d87ee5"
    positive_sidecar, positive_errors = driver.send(:solver_probe_report,
      mode: "off", metrics: metrics, trace_path: positive_trace, stderr_path: positive_stderr,
      lock_sha256: reference_lock_sha, reference_lock_sha256: reference_lock_sha)
    assert(positive_errors.empty?, "real positive artifact rejected: #{positive_errors.join(',')}")
    assert(positive_sidecar["solve_count"] == 1 && positive_sidecar["eval_count"] == 1,
      "real positive artifact solve/eval counts mismatch")
    assert(positive_sidecar["solver_op_sequence"] == %w[evaluate_batch solve_batch],
      "real positive artifact sequence mismatch")
    assert(positive_sidecar["rpc_procs"] == 1 && positive_sidecar["rpc_count"] == 5,
      "real positive artifact RPC evidence mismatch")
    assert(positive_sidecar["lock_parity"], "real positive artifact lock parity mismatch")
    assert(positive_sidecar["failed_categories"].empty?, "real positive artifact reported failed categories")
    assert(positive_sidecar["errors"].empty?, "real positive artifact reported errors")

    # Negative control: real CI Linux artifact from run 46255453249 (baseline 8ab0a34, task-327 前真旧 binary)
    # trace has evaluate_batch but no solve_batch; lock exited 0 with identical lock SHA (same cold scenario baseline),
    # proving the benchmark gate fails closed on a genuine pre-solve-batch binary rather than only synthetic traces.
    negative_trace = File.join(directory, "negative-trace.jsonl")
    negative_stderr = File.join(directory, "negative-stderr.txt")
    write_solver_trace(negative_trace, [
      { "id" => 1, "op" => "evaluate_batch", "request_bytes" => 178, "response_bytes" => 1759,
        "request_sha256" => "f2bf8477814782c50f36bc8a1eb014db2ffbf420963ddca28d6ea35bce7ce513",
        "response_sha256" => "32673800dc6da1056d912ba6863e616f5b2fc2a767d5ba245a95b70ee68581dd",
        "ok" => true, "error_category" => nil, "schema" => nil },
      { "id" => 2, "op" => "bundler_cache_file", "request_bytes" => 76, "response_bytes" => 144,
        "request_sha256" => "3abd4750117eb6dce3f7a760658f2828e62b39c26dc954e6379c240fe7d0928a",
        "response_sha256" => "797c147051d7bf345b8529900522e62c593ae9992ee36e94c9e975589a89ff06",
        "ok" => true, "error_category" => nil, "schema" => nil },
      { "id" => 3, "op" => "ruby_environment", "request_bytes" => 80, "response_bytes" => 1698,
        "request_sha256" => "d450c7fa0d2603d93fb8fdf790a2d12dc48917972e1e475ae3efd3b521b1c66f",
        "response_sha256" => "cd5ddf7563b1b8d6448aba31ef471a790df9a60c6742879d99ec6dcf3bdbeeb5",
        "ok" => true, "error_category" => nil, "schema" => nil },
      { "id" => 4, "op" => "installed_specs", "request_bytes" => 55, "response_bytes" => 23321,
        "request_sha256" => "37d1eea7d3122349af5fd93740a1099094ee89a975e08a177806ffc169d84276",
        "response_sha256" => "d9cce0c9cd98090df0301f69550efb2fb41189e593cf9c4eb56628fc695318dd",
        "ok" => true, "error_category" => nil, "schema" => nil }
    ])
    File.binwrite(negative_stderr, "bridge: procs=1 rpc=4 req_bytes=389 resp_bytes=26918\n")
    old_lock_sha = "6a535375a957c9336b85620d26e000de835b13e4fba21547db94739f44aea09e"
    negative_sidecar, negative_errors = driver.send(:solver_probe_report,
      mode: "off", metrics: metrics, trace_path: negative_trace, stderr_path: negative_stderr,
      lock_sha256: old_lock_sha, reference_lock_sha256: old_lock_sha)
    assert(negative_sidecar["solve_count"] == 0, "real old-binary artifact unexpectedly reported solve_batch")
    assert(negative_sidecar["eval_count"] == 1, "real old-binary artifact lost evaluate_batch evidence")
    assert(negative_sidecar["solver_op_sequence"] == ["evaluate_batch"],
      "real old-binary artifact sequence should contain only evaluate_batch")
    assert(negative_sidecar["rpc_procs"] == 1 && negative_sidecar["rpc_count"] == 4,
      "real old-binary artifact RPC evidence mismatch")
    assert(negative_sidecar["lock_parity"], "lock parity should be isolated from the solve failure")
    assert(negative_sidecar["failed_categories"].empty?, "real old-binary artifact had failed bridge categories")
    assert(negative_errors.include?("no successful solve_batch"),
      "real old-binary artifact was not rejected: #{negative_errors.join(',')}")
  end
end

check("solver probe fails closed when the trace has no solve_batch (old-binary negative control)") do
  # Simulates a pre-solve binary: lock succeeds, exit 0, lock parity holds, but the
  # bridge trace never emits solve_batch. This must be rejected at the execution
  # layer, proving the positive CI evidence is not a false green (audit #4).
  Dir.mktmpdir("m8-solver-negative") do |directory|
    options = BenchM8::Options.parse([
      "--solver-probe-only", "--out", File.join(directory, "out"),
      "--scratch", File.join(directory, "scratch")
    ])
    FileUtils.mkdir_p(options.out)
    reference_lock = "reference lock bytes\n"
    File.binwrite(File.join(options.out, "Gemfile"), "gem 'rails', '8.0.2'\n")
    File.binwrite(File.join(options.out, "Gemfile.lock"), reference_lock)
    driver = BenchM8::Driver.new(options)
    captured = nil
    fake_collector = Object.new
    fake_collector.define_singleton_method(:run) do |_command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:|
      captured = [chdir, timeout_s]
      File.binwrite(stdout_path, "")
      File.binwrite(stderr_path, "bridge: procs=1 rpc=2 req_bytes=20 resp_bytes=40\n")
      # Only evaluate_batch emits — the old binary had no solve_batch operation.
      write_solver_trace(env.fetch("M8_SOLVER_TRACE"), [
        solver_trace_row(id: 1, op: "evaluate_batch", ok: true)
      ])
      # Produced lock is byte-identical to reference: isolate the failure to the
      # missing solve, so lock parity cannot mask the negative control.
      File.binwrite(File.join(chdir, "Gemfile.lock"), reference_lock)
      { exit_status: 0, signal: nil, timed_out: false }
    end
    original_new = BenchM8::LinuxCollector.method(:new)
    BenchM8::LinuxCollector.define_singleton_method(:new) { |*_args, **_kwargs| fake_collector }
    error = nil
    begin
      driver.send(:execute_solver_probe_mode, "off")
    rescue BenchM8::Error => caught
      error = caught
    ensure
      BenchM8::LinuxCollector.define_singleton_method(:new, original_new)
    end
    assert(error&.message&.include?("no successful solve_batch"),
      "old-binary trace without solve_batch was accepted: #{error&.message.inspect}")
    assert(captured && captured[1] == options.cold_timeout,
      "negative control did not run the cold lock probe with the configured timeout")
    sidecar_path = File.join(options.out, "off", "solver-sidecar.json")
    assert(File.file?(sidecar_path), "rejected negative control did not persist its sidecar")
    sidecar = JSON.parse(File.read(sidecar_path))
    assert(sidecar["solve_count"] == 0 && sidecar["eval_count"] == 1,
      "sidecar misreported the absent solve: #{sidecar.inspect}")
    assert(sidecar["solver_op_sequence"] == %w[evaluate_batch],
      "sidecar rewrote the no-solve operation sequence")
    assert(sidecar["lock_parity"], "negative control was confounded by lock parity")
    assert(sidecar["errors"].any? { |e| e.include?("no successful solve_batch") },
      "sidecar omitted the no-solve rejection: #{sidecar['errors'].inspect}")
  end
end

check("RPC parsing fails closed for missing, malformed and duplicate counters") do
  driver = BenchM8::Driver.new(BenchM8::Options.parse(["--baseline-sha", "a" * 40]))
  assert(driver.send(:parse_rpc, "bridge: procs=2 rpc=3 req_bytes=4 resp_bytes=5\n") == [2, 3, 4, 5], "labelled RPC failed")
  assert(driver.send(:parse_rpc, "{2, 3, 4, 5}") == [2, 3, 4, 5], "compact RPC failed")
  ["", "procs=2 rpc=3 req_bytes=4", "procs=x rpc=3 req_bytes=4 resp_bytes=5",
   "bridge: procs=2 rpc=3 req_bytes=4 resp_bytes=5\nbridge: procs=2 rpc=3 req_bytes=4 resp_bytes=5",
   "bridge: procs=2 rpc=3 req_bytes=4 resp_bytes=5\n{2, 3, 4, 5}"].each do |text|
    assert(driver.send(:parse_rpc, text) == [nil, nil, nil, nil], "invalid RPC accepted: #{text.inspect}")
  end
  row = { "rpc_procs" => nil, "rpc_count" => nil, "rpc_req_bytes" => nil, "rpc_resp_bytes" => nil }
  assert(driver.send(:tsv_value, row, "rpc_procs") == "", "nil RPC was fabricated as zero")
end

check("gemspec manifest keys and TSV cover populated and empty specification trees") do
  options = BenchM8::Options.parse(["--baseline-sha", "a" * 40])
  driver = BenchM8::Driver.new(options)
  manifest_keys = %i[normalized_count normalized_sha256 raw_count raw_sha256 rows].sort
  header = "relative_path\tbasename\tsha256\tbytes\tnormalized_excluded"

  Dir.mktmpdir("m8-gemspecs") do |directory|
    bundle = File.join(directory, "bundle")
    specifications = File.join(bundle, "ruby", "4.0.0", "specifications")
    FileUtils.mkdir_p(specifications)
    contents = {
      "example-1.0.gemspec" => "example payload\n",
      "bundler-4.0.24.gemspec" => "oracle payload\n"
    }
    contents.each { |name, content| File.binwrite(File.join(specifications, name), content) }
    expected_rows = contents.keys.sort.map do |name|
      {
        "relative_path" => "ruby/4.0.0/specifications/#{name}",
        "basename" => name,
        "sha256" => sha256(contents.fetch(name)),
        "bytes" => contents.fetch(name).bytesize
      }
    end
    normalized_rows = expected_rows.reject { |row| row["basename"] == options.oracle_spec }

    result = driver.send(:collect_gemspecs, bundle)
    assert(result.keys.sort == manifest_keys, "gemspec manifest keys are not symbol-readable: #{result.inspect}")
    assert(result.fetch(:rows) == expected_rows, "gemspec rows changed ordering or content: #{result.inspect}")
    assert(result.fetch(:raw_count) == 2, "raw gemspec count mismatch: #{result.inspect}")
    assert(result.fetch(:raw_sha256) == manifest_digest(expected_rows), "raw gemspec digest mismatch")
    assert(result.fetch(:normalized_count) == 1, "normalization excluded the wrong entry")
    assert(result.fetch(:normalized_sha256) == manifest_digest(normalized_rows), "normalized gemspec digest mismatch")

    tsv_path = File.join(directory, "gemspecs.tsv")
    driver.send(:write_gemspecs, tsv_path, result)
    expected_tsv = ([header] + expected_rows.map do |row|
      excluded = row["basename"] == options.oracle_spec ? "true" : "false"
      [row["relative_path"], row["basename"], row["sha256"], row["bytes"], excluded].join("\t")
    end).join("\n") + "\n"
    assert(File.binread(tsv_path) == expected_tsv, "gemspec TSV header, rows, or exclusion markers differ")
    assert(File.readlines(tsv_path, chomp: true).length == 3, "gemspec TSV row count mismatch")
  end

  Dir.mktmpdir("m8-gemspecs-empty") do |directory|
    bundle = File.join(directory, "bundle")
    FileUtils.mkdir_p(File.join(bundle, "ruby", "4.0.0", "specifications"))
    result = driver.send(:collect_gemspecs, bundle)
    empty_digest = sha256("")
    assert(result.keys.sort == manifest_keys, "empty gemspec manifest keys are not symbol-readable: #{result.inspect}")
    assert(result.fetch(:rows) == [], "empty specifications tree produced gemspec rows")
    assert(result.fetch(:raw_count) == 0 && result.fetch(:normalized_count) == 0,
      "empty specifications tree produced nonzero counts")
    assert(result.fetch(:raw_sha256) == empty_digest && result.fetch(:normalized_sha256) == empty_digest,
      "empty specifications tree produced the wrong digest")

    tsv_path = File.join(directory, "gemspecs.tsv")
    driver.send(:write_gemspecs, tsv_path, result)
    assert(File.binread(tsv_path) == header + "\n", "empty gemspec TSV is not header-only")
    assert(File.readlines(tsv_path, chomp: true) == [header], "empty gemspec TSV row count mismatch")
  end

  original_win_platform = Gem.method(:win_platform?)
  Gem.define_singleton_method(:win_platform?) { true }
  begin
    relative = driver.send(:relative_to, "C:/Temp/X/MixedDir/File.gemspec", "C:/temp/x")
    assert(relative == "MixedDir/File.gemspec", "Windows relative path comparison ignored case: #{relative.inspect}")
  ensure
    Gem.define_singleton_method(:win_platform?, original_win_platform)
  end
end

check("proc stat parsing is identity-aware and fails closed") do
  fields = Array.new(22, "0")
  fields[0] = "S"
  fields[11] = "12"
  fields[12] = "3"
  fields[19] = "99"
  fields[21] = "4"
  parsed = BenchM8::LinuxCollector.parse_stat(42, "42 (ruby worker) #{fields.join(' ')}")
  assert(parsed && parsed.pid == 42 && parsed.starttime == 99 && parsed.utime == 12 && parsed.stime == 3 && parsed.rss_pages == 4,
    "valid /proc stat fields were not parsed")
  assert(BenchM8::LinuxCollector.parse_stat(42, "broken").nil?, "malformed stat accepted")
  fields[19] = "unknown"
  assert(BenchM8::LinuxCollector.parse_stat(42, "42 (ruby) #{fields.join(' ')}").nil?, "nonnumeric starttime accepted")

  collector = BenchM8::LinuxCollector.allocate
  original_read = File.method(:read)
  original_glob = Dir.method(:glob)
  File.define_singleton_method(:read) do |path, *args, **kwargs|
    case path
    when "/proc/404/stat"
      raise Errno::ESRCH, path
    when "/proc/405/stat"
      raise ArgumentError, "non-system read failure"
    when "/proc/9/task/1/children"
      raise Errno::ESRCH, path
    else
      original_read.call(path, *args, **kwargs)
    end
  end
  Dir.define_singleton_method(:glob) do |pattern, *args, **kwargs|
    pattern == "/proc/9/task/*/children" ? ["/proc/9/task/1/children"] : original_glob.call(pattern, *args, **kwargs)
  end
  begin
    assert(collector.send(:read_stat, 404).nil?, "/proc ESRCH did not degrade to a missing root stat")
    assert(collector.send(:discover_root, 9).nil?, "/proc ESRCH did not degrade to an undiscovered root")
    raised = begin
      collector.send(:read_stat, 405)
      nil
    rescue ArgumentError => error
      error
    end
    assert(raised && raised.message == "non-system read failure", "collector swallowed a non-system read error")
  ensure
    File.define_singleton_method(:read, original_read)
    Dir.define_singleton_method(:glob, original_glob)
  end
end

check("tree sampler sums identities and reports disclosed lower bounds for missed descendants") do
  sampler = FakeTreeSampler.new
  sampler.io_fixture = { 1 => fixture_io, 2 => fixture_io(2) }
  sampler.children_fixture = { 1 => [[2, 101, 5, 1, 25]] }
  sampler.root_identity = [1, 100]
  sampler.sample(stat(pid: 1, starttime: 100, utime: 10, stime: 2, rss_pages: 10))
  sampler.sample(stat(pid: 1, starttime: 100, utime: 20, stime: 4, rss_pages: 20))
  assert(sampler.tree_cpu_user == 0.25, "tree CPU did not sum per-identity maxima")
  assert(sampler.tree_cpu_system == 0.05, "tree system CPU mismatch")
  assert(sampler.tree_rss_peak_kb > 100, "tree RSS did not include child")
  assert(sampler.tree_io.values.sum == fixture_io.values.sum + fixture_io(2).values.sum, "tree IO did not sum identities")
  assert(sampler.root_io == fixture_io, "root IO was changed")
  assert(sampler.complete?, "complete fake tree marked incomplete")
  assert(sampler.exact?, "exact fake tree lost exact marker")
  sampler.io_fixture.delete(2)
  sampler.sample(stat(pid: 1, starttime: 100, utime: 30, stime: 6, rss_pages: 20))
  assert(sampler.complete?, "process exit race discarded previously complete child IO")

  incomplete = FakeTreeSampler.new
  incomplete.io_fixture = { 1 => fixture_io }
  incomplete.children_fixture = { 1 => [[2, 101, 5, 1, 25]] }
  incomplete.root_identity = [1, 100]
  incomplete.sample(stat(pid: 1, starttime: 100, utime: 10, stime: 2, rss_pages: 10))
  assert(incomplete.missed_descendants == 1, "missing child IO was not counted as missed_descendant")
  assert(incomplete.tree_io == fixture_io, "missing child IO should fall back to observed lower-bound IO, not fabricate child bytes")
  assert(incomplete.complete?, "missed descendant with complete required metrics should be a disclosed lower bound")
  assert(!incomplete.exact?, "missed descendant must not be reported as exact")

  proc_sampler = BenchM8::LinuxCollector::TreeSampler.new(clock_ticks: 100, page_size: 4096)
  proc_sampler.root_identity = [1, 100]
  root_io_lines = fixture_io.map { |key, value| "#{key}: #{value}\n" }
  original_glob = Dir.method(:glob)
  original_read = File.method(:read)
  original_foreach = File.method(:foreach)
  Dir.define_singleton_method(:glob) do |pattern, *args, **kwargs|
    pattern == "/proc/1/task/*/children" ? ["/proc/1/task/1/children"] : original_glob.call(pattern, *args, **kwargs)
  end
  File.define_singleton_method(:read) do |path, *args, **kwargs|
    case path
    when "/proc/1/task/1/children"
      "2\n"
    when "/proc/2/stat"
      raise Errno::ESRCH, path
    else
      original_read.call(path, *args, **kwargs)
    end
  end
  File.define_singleton_method(:foreach) do |path, *args, **kwargs, &block|
    case path
    when "/proc/2/io"
      raise Errno::ESRCH, path
    when "/proc/1/io"
      root_io_lines.each { |line| block.call(line) }
    else
      original_foreach.call(path, *args, **kwargs, &block)
    end
  end
  begin
    assert(proc_sampler.send(:read_stat, 2).nil?, "child /proc stat ESRCH did not degrade to nil")
    assert(proc_sampler.send(:read_io, 2).nil?, "child /proc IO ESRCH did not degrade to nil")
    proc_sampler.sample(stat(pid: 1, starttime: 100, utime: 10, stime: 2, rss_pages: 10))
    assert(!proc_sampler.instance_variable_get(:@tree_incomplete), "unseen disappearing child should not poison structural tree state")
    assert(proc_sampler.missed_descendants == 1, "unseen disappearing child was not counted as missed_descendant")
    assert(proc_sampler.complete?, "missed descendant with complete required metrics should be a disclosed lower bound")
    assert(!proc_sampler.exact?, "missed descendant must not be reported as exact")
    assert(proc_sampler.tree_cpu_user == 0.10, "lower-bound tree user CPU lost root sample")
    assert(proc_sampler.tree_cpu_system == 0.02, "lower-bound tree system CPU lost root sample")
    assert(proc_sampler.tree_rss_peak_kb == 40, "lower-bound tree RSS lost root sample")
    assert(proc_sampler.tree_io == fixture_io, "lower-bound tree IO lost root sample")
  ensure
    Dir.define_singleton_method(:glob, original_glob)
    File.define_singleton_method(:read, original_read)
    File.define_singleton_method(:foreach, original_foreach)
  end

  root_io = fixture_io
  sampled_io = root_io.transform_values { 0 }
  sampler_type = Struct.new(:tree_cpu_user, :tree_cpu_system, :tree_rss_peak_kb, :root_io, :tree_io)
  synthetic_sampler = sampler_type.new(0.01, 0.02, 50, root_io, sampled_io)
  collector = BenchM8::LinuxCollector.allocate
  normalized = collector.send(:normalize_tree_metrics, synthetic_sampler,
    { user: 0.04, system: 0.03, rss_kb: 100 })
  assert(normalized[:tree_cpu_user_s] == 0.04, "tree user CPU fell below GNU time root lower bound")
  assert(normalized[:tree_cpu_system_s] == 0.03, "tree system CPU fell below GNU time root lower bound")
  assert(normalized[:tree_rss_peak_kb] == 100, "tree RSS fell below GNU time root lower bound")
  assert(normalized[:tree_io] == root_io, "tree IO fell below sampled root lower bound")
  missing_sampler = sampler_type.new(nil, nil, nil, root_io, sampled_io)
  missing = collector.send(:normalize_tree_metrics, missing_sampler,
    { user: 0.04, system: 0.03, rss_kb: 100 })
  assert(missing.values_at(:tree_cpu_user_s, :tree_cpu_system_s, :tree_rss_peak_kb).all?(&:nil?),
    "root lower bounds fabricated missing sampled metrics")

  self_test_result = {
    exit_status: 0, timed_out: false, collector_complete: true, missing_metrics: [],
    collector_kind: "linux-cgroup-v2+gnu-time", collector_coverage: "cgroup v2 exact",
    collector_exact: true, missed_descendants: 0, cgroup_path: "/sys/fs/cgroup/test",
    root_cpu_user_s: 0.03, root_cpu_system_s: 0.05,
    tree_cpu_user_s: 0.03, tree_cpu_system_s: 0.05,
    root_rss_peak_kb: 100, tree_rss_peak_kb: 101,
    root_io: root_io, tree_io: fixture_io(2)
  }
  assert(BenchM8::LinuxCollector.send(:self_test_errors, self_test_result).empty?,
    "equal tree/root CPU should satisfy the self-test lower bound")
  rss_equal = BenchM8::LinuxCollector.send(:self_test_errors,
    self_test_result.merge(tree_rss_peak_kb: 100))
  assert(rss_equal.any? { |error| error.include?("RSS did not exceed") }, "equal RSS passed self-test")
  io_equal = BenchM8::LinuxCollector.send(:self_test_errors,
    self_test_result.merge(tree_io: root_io))
  assert(io_equal.any? { |error| error.include?("IO did not exceed") }, "equal IO passed self-test")
  process_tree_missing = BenchM8::LinuxCollector.send(:self_test_errors,
    self_test_result.merge(collector_complete: false, missing_metrics: ["process_tree"]))
  assert(process_tree_missing.any? { |error| error.include?("process_tree") }, "missing process_tree passed self-test")

  collector_source = File.read(File.join(ROOT, "script/bench_m8_collector.rb"))
  assert(collector_source.include?("sleep 0.35"), "self-test observation window is too short")
  selected_ruby = File.join(Dir.tmpdir, "Ruby With Space", "ruby")
  captured_command = nil
  original_new = BenchM8::LinuxCollector.method(:new)
  fake_collector = Object.new
  def fake_collector.last_result
    nil
  end
  fake_collector.define_singleton_method(:run) do |command, **_kwargs|
    captured_command = command
    raise BenchM8::CollectionError, "captured self-test argv"
  end
  BenchM8::LinuxCollector.define_singleton_method(:new) { |*_args, **_kwargs| fake_collector }
  begin
    begin
      BenchM8::LinuxCollector.self_test(ruby: selected_ruby)
      raise "self-test did not invoke collector"
    rescue BenchM8::CollectionError
    end
    assert(captured_command && captured_command[0] == selected_ruby, "self-test argv[0] is not the raw Ruby executable path")
    assert(!captured_command[0].include?('"'), "self-test argv[0] contains Ruby dump quotes")
  ensure
    BenchM8::LinuxCollector.define_singleton_method(:new, original_new)
  end
  Dir.mktmpdir("m8-collector-diagnostics") do |directory|
    stderr_path = File.join(directory, "stderr.txt")
    time_path = File.join(directory, "stdout.txt.time")
    File.binwrite(stderr_path, "gnu-time failed\n")
    File.binwrite(time_path, "0.00 0.01 0.02 3 0\n")
    diagnostics = BenchM8::LinuxCollector.send(:self_test_diagnostics,
      { "root_cpu_user_s" => nil, "tree_io" => nil }, stderr_path, time_path)
    assert(diagnostics.include?('"root_cpu_user_s": null'), "failure diagnostics omit last_result JSON")
    assert(diagnostics.include?("gnu-time failed"), "failure diagnostics omit GNU time stderr")
    assert(diagnostics.include?("0.00 0.01 0.02 3 0"), "failure diagnostics omit time output")
  end
end

check("manual workflow is dispatch-only, pinned, fail-closed and secret-free") do
  workflow = YAML.load_file(File.join(ROOT, ".github/workflows/m8-rails-final.yml"))
  trigger = workflow.key?("on") ? workflow["on"] : workflow[true]
  assert(trigger.keys == ["workflow_dispatch"], "workflow has a non-manual trigger")
  assert(workflow["permissions"] == { "contents" => "read" }, "permissions are not minimal")
  job = workflow.fetch("jobs").fetch("rails-final")
  assert(job["runs-on"] == "ubuntu-24.04", "runner is not Ubuntu 24.04")
  assert(job["timeout-minutes"] == 180, "job timeout missing")
  job_env = job.fetch("env")
  assert(job_env["ARTIFACT_DIR"].start_with?("/tmp/"), "artifact directory is not a Linux /tmp path")
  assert(job_env["SCRATCH_DIR"].start_with?("/tmp/"), "scratch directory is not a Linux /tmp path")
  assert(!job_env.values.join("\n").include?("runner."), "job env uses disallowed runner context")
  assert(job_env["ARTIFACT_DIR"].include?('${{ github.run_id }}-${{ github.run_attempt }}'), "artifact directory lacks run identity")
  assert(job_env["SCRATCH_DIR"].include?('${{ github.run_id }}-${{ github.run_attempt }}'), "scratch directory lacks run identity")
  steps = job.fetch("steps")
  run_text = steps.filter_map { |step| step["run"] }.join("\n")
  assert(run_text.include?('^[0-9a-f]{40}$'), "workflow does not validate full baseline SHA")
  steps.each do |step|
    next unless step["uses"]
    assert(step["uses"].match?(/@[0-9a-f]{40}\z/), "mutable action: #{step['uses']}")
  end
  driver_source = File.read(File.join(ROOT, "script/bench_m8.rb"))
  assert(run_text.include?("--probe-only") && driver_source.include?("RubyVM::YJIT.enabled? == false"), "YJIT fail-closed probe missing")
  gnu_time_step = steps.find { |step| step["name"] == "Prove GNU time availability and format support" }
  self_test_step = steps.find { |step| step["run"]&.include?("--self-test") }
  assert(gnu_time_step, "GNU time preflight missing")
  assert(gnu_time_step["run"].include?("/usr/bin/time --version"), "GNU time version proof missing")
  assert(gnu_time_step["run"].include?("sudo apt-get install -y time"), "GNU time install fallback missing")
  assert(gnu_time_step["run"].include?('-f "%e %U %S %M %x"'), "GNU time format proof missing")
  assert(gnu_time_step["run"].include?("gnu-time-format.txt"), "GNU time format evidence missing")
  assert(run_text.include?("--self-test"), "collector self-test missing")
  assert(self_test_step && steps.index(gnu_time_step) < steps.index(self_test_step), "GNU time preflight is after self-test")
  assert(run_text.include?("--mode") && driver_source.include?("Validator.new") && driver_source.include?("validator.generate_summary if ok"), "validator gate missing")
  assert(run_text.include?("--jobs 4"), "parallel Bundler job setting differs from matrix contract")
  assert(run_text.include?("tiers=cold,hot,noop,list,show") && run_text.include?("tiers=hot,noop,list,show"),
    "workflow tiers do not cover the validated readonly matrix")
  assert(run_text.include?("--list-timeout 120 --show-timeout 120") && run_text.include?("--show-gem rails"),
    "workflow lost the readonly tier timeouts or show gem pin")
  matrix_step = steps.find { |step| step["name"] == "Run validated Rails matrix" }
  solver_step = steps.find { |step| step["name"] == "Prove real Rails solve_batch" }
  assert(matrix_step && solver_step && steps.index(matrix_step) < steps.index(solver_step),
    "real Rails solver probe is missing or precedes the validated matrix")
  solver_text = solver_step["run"]
  assert(solver_text.include?("--solver-probe-only --ruby-mode off --ruby-mode on"),
    "solver workflow does not probe both Ruby modes")
  assert(solver_text.include?('--out "$ARTIFACT_DIR/solver"') && solver_text.include?('--scratch "$SCRATCH_DIR/solver"'),
    "solver probe does not use separate artifact/scratch roots")
  assert(solver_text.include?('--baseline-sha "$BASELINE_SHA"') && solver_text.include?('--cold-timeout 1800'),
    "solver probe lost baseline or cold timeout")
  assert(solver_text.include?('--celerite "$GITHUB_WORKSPACE/bin/celerite"') &&
    solver_text.include?('--ruby "$(command -v ruby)"') && solver_text.include?('--bundle-exe "$(command -v bundle)"'),
    "solver probe lost the validated toolchain")
  assert(!solver_text.include?("--runs") && !solver_text.include?("--tiers") && !solver_text.include?("--mode"),
    "solver probe still executes matrix options")
  assert(!run_text.include?("secrets.") && !run_text.include?("GITHUB_TOKEN"), "workflow references secrets")
  setup = steps.find { |step| step["uses"]&.start_with?("ruby/setup-ruby@") }
  assert(setup && setup["with"]["bundler-cache"] == false, "bundler-cache enabled")
  upload = steps.find { |step| step["uses"]&.start_with?("actions/upload-artifact@") }
  seal = steps.find { |step| step["name"] == "Seal artifact checksums" }
  assert(upload && upload["if"] == "always()", "failure artifact upload missing")
  assert(upload["with"]["name"].include?("${{ inputs.baseline_sha }}"), "artifact name lacks baseline SHA")
  assert(seal && steps.index(solver_step) < steps.index(seal) && steps.index(seal) < steps.index(upload),
    "solver evidence is not sealed and uploaded with the matrix artifact")
end

check("validator emits a summary only for a complete current smoke run") do
  Dir.mktmpdir("m8-validator-pass") do |directory|
    fixture = smoke_fixture(directory)
    validator = BenchM8::Validator.new(directory)
    assert(validator.validate, validator.errors.join("\n"))
    summary = validator.generate_summary
    assert(File.file?(File.join(directory, "summary.json")), "valid run did not produce summary")
    summary = JSON.parse(File.read(File.join(directory, "summary.json")))
    assert(summary["units"].length == 16, "smoke summary unit count mismatch")
    assert(summary["units"].values.all? { |unit| unit["n"] == 1 }, "smoke summary n mismatch")
    assert(File.file?(File.join(directory, "summary.tsv")), "valid run did not produce TSV")
    validate_options = BenchM8::Options.parse(["--validate-only", "--out", directory, "--scratch", File.join(directory, "scratch")])
    assert(BenchM8::Driver.new(validate_options).run, "validate-only rerun failed")
    assert(File.file?(File.join(directory, "samples.jsonl")), "validate-only deleted raw sample index")
    assert(File.file?(File.join(directory, "checksums.sha256")), "validate-only did not reseal checksums")
  end
end

check("validator ignores an independent solver evidence subtree") do
  Dir.mktmpdir("m8-validator-solver") do |directory|
    smoke_fixture(directory)
    validator = BenchM8::Validator.new(directory)
    assert(validator.validate, validator.errors.join("\n"))
    before = validator.generate_summary
    solver = File.join(directory, "solver", "off")
    FileUtils.mkdir_p(solver)
    File.binwrite(File.join(solver, "solver-sidecar.json"), JSON.generate(
      "mode" => "off", "exit" => 0, "solve_count" => 1, "eval_count" => 1
    ))
    File.binwrite(File.join(solver, "summary.json"), JSON.generate("units" => { "solver" => {} }))
    File.binwrite(File.join(solver, "samples.jsonl"), "not a matrix sample\n")
    isolated_validator = BenchM8::Validator.new(directory)
    assert(isolated_validator.validate, isolated_validator.errors.join("\n"))
    after = isolated_validator.generate_summary
    assert(after["units"] == before["units"] && after["units"].length == 16,
      "solver subtree changed validated matrix units")
    assert(after["validated_sample_count"] == 16 && isolated_validator.rows.length == 32,
      "solver subtree changed validated matrix sample counts")
  end
end

check("validator rejects missing collector coverage metadata") do
  Dir.mktmpdir("m8-collector-meta") do |directory|
    smoke_fixture(directory)
    rows = File.readlines(File.join(directory, "samples.jsonl")).map { |line| JSON.parse(line) }
    rows.first.delete("missed_descendants")
    rows.first.delete("collector_kind")
    rows.first.delete("collector_coverage")
    File.binwrite(File.join(directory, "samples.jsonl"), rows.map { |row| JSON.generate(row) }.join("\n") + "\n")
    validator = BenchM8::Validator.new(directory)
    assert(!validator.validate(write: false), "missing collector metadata passed validation")
    assert(validator.errors.any? { |e| e.include?("missed_descendants") }, "missing missed_descendants error not reported")
    assert(validator.errors.any? { |e| e.include?("collector_kind") }, "missing collector_kind error not reported")
    assert(validator.errors.any? { |e| e.include?("collector_coverage") }, "missing collector_coverage error not reported")
  end
end

check("validator fails closed and removes stale summary on invalid evidence") do
  Dir.mktmpdir("m8-validator-fail") do |directory|
    smoke_fixture(directory)
    samples_path = File.join(directory, "samples.jsonl")
    rows = File.readlines(samples_path).map { |line| JSON.parse(line) }
    mutations = [
      ->(copy) { copy[0]["run_id"] = "stale-run" },
      ->(copy) { copy[0]["baseline_sha"] = "0" * 40 },
      ->(copy) { copy[0]["root_io"].delete("rchar") },
      ->(copy) { copy[0]["tree_io"]["write_bytes"] = nil },
      ->(copy) { copy[0]["timed_out"] = true },
      ->(copy) { copy[0]["exit_status"] = 1 },
      ->(copy) { copy[0]["yjit_enabled"] = true },
      ->(copy) { copy.find { |row| row["side"] == "bundle" }["rpc_count"] = 0 },
      ->(copy) { copy.find { |row| row["side"] == "celerite" }["rpc_count"] = nil },
      ->(copy) { copy[0]["gemspec_count"] = 0 },
      ->(copy) { copy[0]["lock_sha256"] = "d" * 64 },
      ->(copy, path = directory) { File.write(File.join(path, "manifest.json"),
        JSON.generate(JSON.parse(File.read(File.join(path, "manifest.json"))).merge(
          "actual_order" => JSON.parse(File.read(File.join(path, "manifest.json")))["actual_order"].reverse))) }
    ]
    mutations.each_with_index do |mutation, index|
      Dir.mktmpdir("m8-validator-invalid") do |case_directory|
        smoke_fixture(case_directory)
        case_rows = File.readlines(File.join(case_directory, "samples.jsonl")).map { |line| JSON.parse(line) }
        mutation.call(case_rows, case_directory) if index == 11
        mutation.call(case_rows) unless index == 11
        File.write(File.join(case_directory, "samples.jsonl"), case_rows.map { |row| JSON.generate(row) }.join("\n") + "\n")
        File.write(File.join(case_directory, "summary.json"), "stale")
        File.write(File.join(case_directory, "summary.tsv"), "stale")
        validator = BenchM8::Validator.new(case_directory)
        assert(!validator.validate, "invalid mutation #{index} passed: #{validator.errors.join(' | ')}")
        assert(!File.exist?(File.join(case_directory, "summary.json")), "invalid mutation #{index} retained summary")
        assert(!File.exist?(File.join(case_directory, "summary.tsv")), "invalid mutation #{index} retained TSV")
      end
    end
    assert(rows.length == 32, "fixture row count mismatch")
  end
end

check("stdout normalization folds progress dots, is order-insensitive for identical line multisets, and remains strict on content") do
  driver = BenchM8::Driver.allocate
  with_progress = "Fetching gem metadata from https://rubygems.org/...\nInstalling rake 13.3.0\n"
  folded = "Fetching gem metadata from https://rubygems.org/.\nInstalling rake 13.3.0\n"
  assert(driver.send(:normalize_bundler_progress, with_progress) == folded,
    "progress-dot folding regressed")

  a = <<~OUT
    Fetching gem metadata from https://rubygems.org/...
    Fetching rake 13.3.0
    Installing rake 13.3.0
    Bundle complete! 1 Gemfile dependency, 2 gems now installed.
    Bundled gems are installed into `<SCRATCH>`
  OUT
  b = <<~OUT
    Fetching gem metadata from https://rubygems.org/.
    Installing rake 13.3.0
    Fetching rake 13.3.0
    Bundle complete! 1 Gemfile dependency, 2 gems now installed.
    Bundled gems are installed into `<SCRATCH>`
  OUT
  assert(normalized_stdout_digest(a) == normalized_stdout_digest(b),
    "same-content different-order stdout should normalize to same hash")

  missing_line = <<~OUT
    Fetching gem metadata from https://rubygems.org/.
    Fetching rake 13.3.0
    Bundle complete! 1 Gemfile dependency, 2 gems now installed.
    Bundled gems are installed into `<SCRATCH>`
  OUT
  extra_line = a + "Installing rake 13.3.0\n"
  assert(normalized_stdout_digest(a) != normalized_stdout_digest(missing_line),
    "missing line must change normalized stdout hash")
  assert(normalized_stdout_digest(a) != normalized_stdout_digest(extra_line),
    "extra line must change normalized stdout hash")

  different_version = a.sub("rake 13.3.0", "rake 13.3.1")
  different_gem = a.sub("Installing rake 13.3.0", "Installing rake-compiler 13.3.0")
  assert(normalized_stdout_digest(a) != normalized_stdout_digest(different_version),
    "version difference must change normalized stdout hash")
  assert(normalized_stdout_digest(a) != normalized_stdout_digest(different_gem),
    "gem-name/content difference must change normalized stdout hash")
end

puts "#{$passed} checks, #{$failures.length} failures"
exit($failures.empty? ? 0 : 1)
