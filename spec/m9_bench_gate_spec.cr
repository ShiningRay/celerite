require "./spec_helper"
require "file_utils"
require "json"

# task-666: executable performance gate (--gate).
# The gate rules are pure functions over two parsed report documents, so every
# failure path is exercised here without running the benchmark.
# task-23 (M9 gate calibration): the hard gate is contract + fast-path semantics
# + scenario coverage + the unmeasured cap. Absolute wall/resources comparisons
# and same-run structural ratios are REPORT-ONLY: every measurement prints as a
# REGRESSION_SUSPECT / warning line and never changes the exit code. The policy
# change is driven by the A/B/C evidence in
# docs/roadmap-evidence/M9-gate-calibration.md (same commit S5d 5.979x in A,
# 1.001x in B). Exercised through `ruby -r ./script/bench_m9.rb`; no bench run.

private def gate_root
  File.expand_path("..", __DIR__)
end

private def gate_run_ruby(script : String) : {Process::Status, String, String}
  output = IO::Memory.new
  error = IO::Memory.new
  program = "puts begin\n#{script}\nend"
  status = Process.run(
    ENV["RUBY"]? || "ruby",
    ["-r", "./script/bench_m9.rb", "-e", program],
    chdir: gate_root,
    output: output,
    error: error
  )
  {status, output.to_s, error.to_s}
end

private def gate_rules(report_json : String, baseline_json : String) : JSON::Any
  script = <<-RUBY
    require "json"
    report = JSON.parse(<<~'REPORT'
    #{report_json}
    REPORT
    )
    baseline = JSON.parse(<<~'BASELINE'
    #{baseline_json}
    BASELINE
    )
    puts JSON.generate(BenchM9.gate_rule_results(report, baseline))
  RUBY
  status, output, error = gate_run_ruby(script)
  status.success?.should(be_true, error)
  JSON.parse(output)
end

private def gate_run_cli(args : Array(String)) : {String, String, String, Int32}
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(
    ENV["RUBY"]? || "ruby",
    ["script/bench_m9.rb"] + args,
    chdir: gate_root,
    output: output,
    error: error
  )
  {output.to_s, error.to_s, "", status.exit_code}
end

private def gate_with_saved_reports(report_json : String, baseline_json : String, &) : Nil
  dir = Dir.tempdir.rstrip("/")
  stem = "gate-report-#{Random::Secure.hex(4)}"
  report_path = File.join(dir, "#{stem}.report.json")
  baseline_path = File.join(dir, "#{stem}.baseline.json")
  File.write(report_path, report_json)
  File.write(baseline_path, baseline_json)
  begin
    yield report_path, baseline_path
  ensure
    FileUtils.rm_f(report_path)
    FileUtils.rm_f(baseline_path)
  end
  nil
end

private def gate_rule(rules : JSON::Any, name : String) : JSON::Any
  found = rules.as_a.find { |rule| rule["name"] == name }
  found.should_not(be_nil, "missing gate rule #{name}: #{rules}")
  found.not_nil!
end

# One sample carries the semantic surface the hard rule reads: exit code,
# bridge counters, and (where the scenario measures it) the fast-path hit.
private def gate_scenario(
  id : String,
  wall : Float64,
  rss : Float64? = 1000.0,
  read_bytes : Float64? = 10.0,
  write_bytes : Float64? = 20.0,
  unmeasured : Array(String) = [] of String,
  failed : Bool = false,
  rpc : Int32 = 0,
  procs : Int32 = 0,
  exit_code : Int32 = 0,
  fast_hit : Bool? = nil,
  merged_bridge : Bool = false,
) : String
  stats = [%("wall_s":{"median":#{wall}})]
  stats << %("rss_peak_kb":{"median":#{rss}}) unless rss.nil?
  stats << %("read_bytes":{"median":#{read_bytes}}) unless read_bytes.nil?
  stats << %("write_bytes":{"median":#{write_bytes}}) unless write_bytes.nil?
  unmeasured_json = unmeasured.map { |metric| %({"metric":"#{metric}","reason":"capability unavailable"}) }
  fast_path_json = fast_hit.nil? ? "" : %(,"fast_path":{"hit":#{fast_hit}})
  sample = if merged_bridge
             # S5a/S6d merge the bridge counters into the fast_path object.
             %({"collector":"fixture","exit_code":#{exit_code},"ruby_process_count":0,
                "fast_path":{"hit":#{fast_hit},"procs":#{procs},"rpc":#{rpc}}})
           else
             %({"collector":"fixture","exit_code":#{exit_code},"ruby_process_count":0,
                "bridge":{"procs":#{procs},"rpc":#{rpc}}#{fast_path_json}})
           end
  <<-JSON
  {"id":"#{id}","name":"fixture #{id}","n":1,
   "stats":{#{stats.join(",")}},
   "unmeasured":[#{unmeasured_json.join(",")}],
   "samples":[#{sample}],
   "assertions":[{"id":"#{id}.exit_zero","expectation":"pass","pass":#{!failed},"detail":"x"}],
   "pass":#{!failed}}
  JSON
end

private def gate_report(scenarios : Array(String), failed : Int32 = 0, known_gap : Int32 = 0,
                        contract : Bool = true) : String
  <<-JSON
  {"format":"celerite.bench-m9/1","host":{"runs":1},
   "scenarios":[#{scenarios.join(",")}],
   "assertions":{"passed":1,"known_gap":#{known_gap},"failed":#{failed},"unexpected_pass":0},
   "known_gaps":[],
   "unmeasured":[],
   "passed":#{contract},
   "contract":{"satisfied":#{contract},"violations":[]}}
  JSON
end

private def gate_baseline(scenarios : Array(String), failed : Int32 = 0, known_gap : Int32 = 0) : String
  gate_report(scenarios, failed: failed, known_gap: known_gap)
end

# The fixture carries every GATE_NO_CHANGE_PAIRS member and every
# GATE_FAST_PATH_SCENARIOS member, so no rule reports a synthetic "missing".
private def gate_full_scenarios(s5d_wall : Float64 = 0.2, s4_wall : Float64 = 1.4,
                                s5l_wall : Float64 = 0.1, s1_wall : Float64 = 1.0,
                                s5f_wall : Float64 = 0.3, s5lf_wall : Float64 = 0.05,
                                s5a_wall : Float64 = 0.4, s6_wall : Float64 = 0.5,
                                s6d_wall : Float64 = 0.25) : Array(String)
  [
    gate_scenario("S1", s1_wall),
    gate_scenario("S4", s4_wall),
    gate_scenario("S5d", s5d_wall),
    gate_scenario("S5l", s5l_wall, fast_hit: true),
    gate_scenario("S5f", s5f_wall, fast_hit: true),
    gate_scenario("S5lf", s5lf_wall, fast_hit: true),
    gate_scenario("S5a", s5a_wall, fast_hit: true),
    gate_scenario("S6", s6_wall),
    gate_scenario("S6d", s6d_wall, fast_hit: true),
  ]
end

private def bench_report_with_saved_gate_passing : String
  gate_report(gate_full_scenarios)
end

private def bench_report_with_saved_gate_failing : String
  gate_report(gate_full_scenarios(s1_wall: 3.0))
end

describe "M9 bench gate (task-666, recalibrated by task-23)" do
  it "passes when every hard rule is met" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios + [gate_scenario("S9", 5.0)])
    rules = gate_rules(current, baseline)
    rules.as_a.each { |rule| rule["pass"].as_bool.should(be_true, rule["detail"].as_s) }
    gate_rule(rules, "coverage")["detail"].as_s.should contain("extra 1: S9")
    gate_rule(rules, "unmeasured")["detail"].as_s.should contain("0/2 unmeasured")
  end

  it "records a wall median over 2.5x baseline as REPORT-ONLY REGRESSION_SUSPECT (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s1_wall: 2.6))
    rules = gate_rules(current, baseline)
    wall = gate_rule(rules, "wall")
    wall["pass"].as_bool.should(be_true)
    wall["report_only"].as_bool.should(be_true)
    wall["suspects"].as_a.should_not(be_empty)
    wall["detail"].as_s.should contain("S1 2.6000s vs baseline 1.0000s")
    wall["detail"].as_s.should contain("REGRESSION_SUSPECT")
    rules.as_a.each { |rule| rule["pass"].as_bool.should(be_true, rule["detail"].as_s) }
  end

  it "warns above 1.15x without failing and stays silent below it" do
    baseline = gate_baseline(gate_full_scenarios)

    within = gate_rule(gate_rules(gate_report(gate_full_scenarios(s1_wall: 1.14)), baseline), "wall")
    within["pass"].as_bool.should(be_true)
    within["warnings"].as_a.should(be_empty)

    warn = gate_rule(gate_rules(gate_report(gate_full_scenarios(s1_wall: 1.16)), baseline), "wall")
    warn["pass"].as_bool.should(be_true)
    warn["warnings"].as_a.size.should eq(1)
    warn["warnings"].as_a.first["metric"].as_s.should eq("S1.wall_s")
    warn["warnings"].as_a.first["threshold"].as_f.should eq(1.15)
  end

  it "records a structural no-change ratio breach as REPORT-ONLY suspect (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s5f_wall: 1.2, s4_wall: 1.0, s6d_wall: 0.7, s6_wall: 0.5))
    no_change = gate_rule(gate_rules(current, baseline), "no_change")
    no_change["pass"].as_bool.should(be_true)
    no_change["report_only"].as_bool.should(be_true)
    no_change["detail"].as_s.should contain("S5f.wall 1.2000s > S4.wall 1.0000s")
    no_change["detail"].as_s.should contain("S6d.wall 0.7000s > S6.wall 0.5000s")
  end

  it "records an undeclared nil metric as implicit unmeasured instead of failing (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: nil)
    rules = gate_rules(gate_report(scenarios), baseline)
    resources = gate_rule(rules, "resources")
    resources["pass"].as_bool.should(be_true)
    resources["implicit_unmeasured"].as_a.map(&.as_s).should contain("S1.rss_peak_kb")
    resources["detail"].as_s.should contain("implicit unmeasured: S1.rss_peak_kb")
    gate_rule(rules, "unmeasured")["detail"].as_s.should contain("1/2 unmeasured (S1.rss_peak_kb)")
  end

  it "fails when unmeasured metrics exceed the cap of 2 (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: nil, unmeasured: ["rss_peak_kb"])
    scenarios[1] = gate_scenario("S4", 1.4, read_bytes: nil, unmeasured: ["read_bytes"])
    scenarios[2] = gate_scenario("S5d", 0.2, write_bytes: nil, unmeasured: ["write_bytes"])
    rules = gate_rules(gate_report(scenarios), baseline)
    cap = gate_rule(rules, "unmeasured")
    cap["pass"].as_bool.should(be_false)
    cap["detail"].as_s.should contain("unmeasured 3 > limit 2")
  end

  it "fails fast when an S5d sample shows a bridge RPC (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[2] = gate_scenario("S5d", 0.2, rpc: 1)
    semantics = gate_rule(gate_rules(gate_report(scenarios), baseline), "fast_path_semantics")
    semantics["pass"].as_bool.should(be_false)
    semantics["detail"].as_s.should contain("S5d sample #1: rpc=1 (must be 0)")
  end

  it "fails fast when an S5f sample misses the fast path (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[4] = gate_scenario("S5f", 0.3, fast_hit: false)
    semantics = gate_rule(gate_rules(gate_report(scenarios), baseline), "fast_path_semantics")
    semantics["pass"].as_bool.should(be_false)
    semantics["detail"].as_s.should contain("fast-path hit=false (must be true)")
  end

  it "reads bridge counters merged into the fast_path object (S5a shape)" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    # run_s5a merges bridge_stats into sample["fast_path"]; the hard rule must
    # read that shape too, not report "bridge counters missing".
    scenarios[6] = gate_scenario("S5a", 0.4, fast_hit: true, merged_bridge: true)
    semantics = gate_rule(gate_rules(gate_report(scenarios), baseline), "fast_path_semantics")
    semantics["pass"].as_bool.should(be_true, semantics["detail"].as_s)
    semantics["detail"].as_s.should contain("6 samples across 6 scenarios")
  end

  it "still fails on a failed-assertion count increase" do
    baseline = gate_baseline(gate_full_scenarios, failed: 1)
    current = gate_report(gate_full_scenarios, failed: 2)
    contract = gate_rule(gate_rules(current, baseline), "contract")
    contract["pass"].as_bool.should(be_false)
    contract["detail"].as_s.should contain("failed 1 -> 2")
  end

  it "still fails when the contract is unresolved" do
    baseline = gate_baseline(gate_full_scenarios)
    contract = gate_rule(gate_rules(gate_report(gate_full_scenarios, contract: false), baseline), "contract")
    contract["pass"].as_bool.should(be_false)
    contract["detail"].as_s.should contain("contract.satisfied")
  end

  it "still fails when a baseline scenario is missing from the report" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios[0, gate_full_scenarios.size - 1])
    coverage = gate_rule(gate_rules(current, baseline), "coverage")
    coverage["pass"].as_bool.should(be_false)
    coverage["detail"].as_s.should contain("missing scenario S6d")
  end

  it "enforces semantics and the cap under --gate-cross-platform (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s1_wall: 9.0))
    script = <<-RUBY
      require "json"
      report = JSON.parse(<<~'REPORT'
      #{current}
      REPORT
      )
      baseline = JSON.parse(<<~'BASELINE'
      #{baseline}
      BASELINE
      )
      report["host"] = {"platform" => "x86_64-linux"}
      baseline["host"] = {"platform" => "x64-mingw-ucrt"}
      rules = BenchM9.gate_rule_results(report, baseline, cross_platform: true)
      puts JSON.generate(rules)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    rules = JSON.parse(output)
    gate_rule(rules, "contract")["skipped"].as_bool.should(be_true)
    gate_rule(rules, "wall")["skipped"].as_bool.should(be_true)
    gate_rule(rules, "resources")["skipped"].as_bool.should(be_true)
    gate_rule(rules, "fast_path_semantics")["pass"].as_bool.should(be_true)
    gate_rule(rules, "unmeasured")["pass"].as_bool.should(be_true)
    gate_rule(rules, "no_change")["pass"].as_bool.should(be_true)
    gate_rule(rules, "coverage")["pass"].as_bool.should(be_true)
  end

  it "renders a cross-platform SKIP gate line when --gate-skip-wall is set" do
    script = <<-RUBY
      require "json"
      rule = BenchM9.gate_skip_wall_rule
      puts BenchM9.gate_line(rule)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    output.should contain("gate wall: SKIP (cross-platform)")
  end

  it "passes end to end on a saved report whose S1 wall is 3.0x baseline (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    gate_with_saved_reports(bench_report_with_saved_gate_failing, baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path])
      code.should(eq(0), stderr)
      stdout.should contain("gate wall: REPORT-ONLY")
      stdout.should contain("REGRESSION_SUSPECT S1 3.0000s")
      stdout.should contain("gate fast_path_semantics: PASS")
      stdout.should contain("gate: PASS (0 violations, 0 skipped rules, 1 report-only suspect")
    end
  end

  it "fails end to end when a saved report loses fast-path semantics (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[2] = gate_scenario("S5d", 0.2, procs: 2)
    gate_with_saved_reports(gate_report(scenarios), baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path])
      code.should(eq(1), stderr)
      stdout.should contain("gate fast_path_semantics: FAIL")
      stdout.should contain("gate: FAIL (1 violations")
    end
  end

  it "accepts the legacy --gate-wall-report-only switch as a no-op (task-23)" do
    baseline = gate_baseline(gate_full_scenarios)
    gate_with_saved_reports(bench_report_with_saved_gate_passing, baseline) do |report_path, baseline_path|
      stdout, _, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path,
                                         "--gate-wall-report-only", "--gate-resources-report-only"])
      code.should(eq(0))
      stdout.should contain("gate wall: REPORT-ONLY")
    end
  end

  it "rejects --report without --gate (no bench run)" do
    gate_with_saved_reports(bench_report_with_saved_gate_passing, "{}") do |report_path, _baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--report", report_path])
      code.should_not(eq(0), stderr)
      (stdout + stderr).should contain("--report requires --gate")
      (stdout + stderr).should_not contain("gate wall (")
    end
  end

  it "rejects --write-baseline combined with --gate (no bench run)" do
    baseline = gate_baseline(gate_full_scenarios)
    gate_with_saved_reports(bench_report_with_saved_gate_passing, baseline) do |_report_path, baseline_path|
      target = File.join(Dir.tempdir, "wb-#{Random::Secure.hex(4)}.json")
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--write-baseline", target])
      code.should(eq(1), stderr)
      stderr.should contain("--write-baseline cannot be combined")
      File.exists?(target).should(be_false)
    end
  end

  it "lists --write-baseline in help and rejects it combined with --report" do
    stdout, stderr, _, code = gate_run_cli(["--help"])
    code.should(eq(0), stderr)
    stdout.should contain("--write-baseline")
    gate_with_saved_reports(bench_report_with_saved_gate_passing, "{}") do |report_path, _baseline_path|
      target = File.join(Dir.tempdir, "wb-#{Random::Secure.hex(4)}.json")
      stdout2, stderr2, _, code2 = gate_run_cli(["--report", report_path, "--write-baseline", target])
      code2.should(eq(1), stderr2)
      stderr2.should contain("--write-baseline cannot be combined")
      File.exists?(target).should(be_false)
    end
  end
end
