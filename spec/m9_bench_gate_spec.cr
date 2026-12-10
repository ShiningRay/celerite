require "./spec_helper"
require "file_utils"
require "json"

# task-666: executable performance gate (--gate).
# The gate rules are pure functions over two parsed report documents, so every
# failure path is exercised here without running the benchmark:
#   1. a report that meets every rule passes;
#   2. a wall median over the 2.5x hard budget fails with scenario and ratio;
#   3. a failed-assertion count increase fails (new known_gap counts too);
#   4. S5d slower than S4 (same run) fails even when both are within budget;
#   5. a baseline scenario missing from the report fails;
#   6. a nil resource metric declared as unmeasured is skipped and listed, not
#      failed.
# Exercised through `ruby -r ./script/bench_m9.rb`; no gem/bench run.
# task-668 additions: a CLI-level `--gate --report` invocation reads a saved
# report instead of running the bench, `--gate-skip-wall` renders the wall
# rule as an explicit SKIP (cross-platform), first-class `--report` without
# `--gate` is rejected, and the fresh-run path enforces `--require-measured`.
# task-684 additions: `--write-baseline` is mutually exclusive with
# --evaluate/--gate/--report and is listed in --help. The real write path
# needs a fresh bench run, so it is deliberately NOT exercised here (specs
# never run the bench); see docs/roadmap-evidence/M9-l183-ci-bench.md.
# task-702 additions: GATE_NO_CHANGE_PAIRS widened to every structural
# no-change path (S5f<=S4, S5lf<=S1, S5a<=S4, S6d<=S6), so the fixture must
# carry all pair members; the widened pairs fail on a same-run regression even
# when both sides are within the wall budget; and --gate-wall-report-only /
# --gate-resources-report-only demote the absolute rules to visible
# `SKIP (report-only: ...)` lines while contract/no_change/coverage stay
# enforced.
# task-729 additions: the absolute rules are two-tier -- >2.5x is a hard
# violation, >1.15x wall / >1.25x resources only records a structured warning
# (metric/ratio/threshold/message) that leaves the exit code at 0. The literal
# L183④ "no regression" reading is not satisfiable on hosted runners; the
# 1.15x-2.5x band is a disclosed deviation. report-only still turns the whole
# threshold check off, warnings included.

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

private def bench_report_with_saved_gate_passing : String
  gate_report(gate_full_scenarios)
end

private def bench_report_with_saved_gate_failing : String
  gate_report(gate_full_scenarios(s1_wall: 3.0))
end

private def gate_rule(rules : JSON::Any, name : String) : JSON::Any
  found = rules.as_a.find { |rule| rule["name"] == name }
  found.should_not(be_nil, "missing gate rule #{name}: #{rules}")
  found.not_nil!
end

private def gate_scenario(
  id : String,
  wall : Float64,
  rss : Float64? = 1000.0,
  read_bytes : Float64? = 10.0,
  write_bytes : Float64? = 20.0,
  unmeasured : Array(String) = [] of String,
  failed : Bool = false,
) : String
  stats = [%("wall_s":{"median":#{wall}})]
  stats << %("rss_peak_kb":{"median":#{rss}}) unless rss.nil?
  stats << %("read_bytes":{"median":#{read_bytes}}) unless read_bytes.nil?
  stats << %("write_bytes":{"median":#{write_bytes}}) unless write_bytes.nil?
  unmeasured_json = unmeasured.map { |metric| %({"metric":"#{metric}","reason":"capability unavailable"}) }
  <<-JSON
  {"id":"#{id}","name":"fixture #{id}","n":1,
   "stats":{#{stats.join(",")}},
   "unmeasured":[#{unmeasured_json.join(",")}],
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

# task-702: the fixture must carry every member of the widened
# GATE_NO_CHANGE_PAIRS; a scenario missing one fails no_change with
# "missing <id>" by design, so all six pairs are present here.
private def gate_full_scenarios(s5d_wall : Float64 = 0.2, s4_wall : Float64 = 1.4,
                                s5l_wall : Float64 = 0.1, s1_wall : Float64 = 1.0,
                                s5f_wall : Float64 = 0.3, s5lf_wall : Float64 = 0.05,
                                s5a_wall : Float64 = 0.4, s6_wall : Float64 = 0.5,
                                s6d_wall : Float64 = 0.25) : Array(String)
  [
    gate_scenario("S1", s1_wall),
    gate_scenario("S4", s4_wall),
    gate_scenario("S5d", s5d_wall),
    gate_scenario("S5l", s5l_wall),
    gate_scenario("S5f", s5f_wall),
    gate_scenario("S5lf", s5lf_wall),
    gate_scenario("S5a", s5a_wall),
    gate_scenario("S6", s6_wall),
    gate_scenario("S6d", s6d_wall),
  ]
end

describe "M9 bench gate (task-666)" do
  it "passes when every rule is met" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios + [gate_scenario("S9", 5.0)])
    rules = gate_rules(current, baseline)
    rules.as_a.each { |rule| rule["pass"].as_bool.should(be_true, rule["detail"].as_s) }
    gate_rule(rules, "coverage")["detail"].as_s.should contain("extra 1: S9")
  end

  it "fails when a wall median exceeds the 2.5x hard baseline budget" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s1_wall: 2.6))
    rules = gate_rules(current, baseline)
    wall = gate_rule(rules, "wall")
    wall["pass"].as_bool.should(be_false)
    wall["detail"].as_s.should contain("S1")
    wall["detail"].as_s.should contain("2.600x")
    wall["detail"].as_s.should contain("2.50x")
  end

  it "tiers wall regressions: warn above 1.15x, pass below, hard-fail above 2.5x (task-729)" do
    baseline = gate_baseline(gate_full_scenarios)

    within = gate_rule(gate_rules(gate_report(gate_full_scenarios(s1_wall: 1.14)), baseline), "wall")
    within["pass"].as_bool.should(be_true)
    within["warnings"].as_a.should(be_empty)

    warn = gate_rule(gate_rules(gate_report(gate_full_scenarios(s1_wall: 1.16)), baseline), "wall")
    warn["pass"].as_bool.should(be_true)
    warn["violations"].as_a.should(be_empty)
    warn["warnings"].as_a.size.should(eq(1))
    warning = warn["warnings"].as_a.first
    warning["metric"].as_s.should eq("S1.wall_s")
    warning["ratio"].as_f.should be_close(1.16, 0.0001)
    warning["threshold"].as_f.should be_close(1.15, 0.0001)
    warning["message"].as_s.should contain("1.16")

    near = gate_rule(gate_rules(gate_report(gate_full_scenarios(s1_wall: 2.49)), baseline), "wall")
    near["pass"].as_bool.should(be_true)
    near["warnings"].as_a.size.should(eq(1))

    hard = gate_rule(gate_rules(gate_report(gate_full_scenarios(s1_wall: 2.51)), baseline), "wall")
    hard["pass"].as_bool.should(be_false)
    hard["violations"].as_a.size.should(eq(1))
    hard["warnings"].as_a.should(be_empty)
  end

  it "tiers resource regressions: warn above 1.25x, hard-fail above 2.5x (task-729)" do
    baseline = gate_baseline(gate_full_scenarios)

    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: 1240.0)
    clean = gate_rule(gate_rules(gate_report(scenarios), baseline), "resources")
    clean["pass"].as_bool.should(be_true)
    clean["warnings"].as_a.should(be_empty)

    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: 1260.0)
    warn = gate_rule(gate_rules(gate_report(scenarios), baseline), "resources")
    warn["pass"].as_bool.should(be_true)
    warn["warnings"].as_a.size.should(eq(1))
    warn["warnings"].as_a.first["metric"].as_s.should eq("S1.rss_peak_kb")
    warn["warnings"].as_a.first["threshold"].as_f.should be_close(1.25, 0.0001)

    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: 2490.0)
    near = gate_rule(gate_rules(gate_report(scenarios), baseline), "resources")
    near["pass"].as_bool.should(be_true)
    near["warnings"].as_a.size.should(eq(1))

    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: 2510.0)
    hard = gate_rule(gate_rules(gate_report(scenarios), baseline), "resources")
    hard["pass"].as_bool.should(be_false)
    hard["violations"].as_a.size.should(eq(1))
    hard["warnings"].as_a.should(be_empty)
  end

  it "exits zero with a ::warning:: annotation for a warn-tier wall regression (task-729)" do
    baseline = gate_baseline(gate_full_scenarios)
    report = gate_report(gate_full_scenarios(s1_wall: 1.5))
    gate_with_saved_reports(report, baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path])
      code.should(eq(0), stderr)
      stdout.should contain("::warning::gate S1.wall_s")
      stdout.should contain("gate: PASS (0 violations, 0 skipped rules, 1 warning)")
    end
  end

  it "fails when the failed assertion count grows" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, failed: true)
    current = gate_report(scenarios, failed: 1)
    rules = gate_rules(current, baseline)
    contract = gate_rule(rules, "contract")
    contract["pass"].as_bool.should(be_false)
    contract["detail"].as_s.should contain("failed 0 -> 1")
    contract["detail"].as_s.should contain("S1.exit_zero")
  end

  it "fails when S5d is slower than S4 even though both are within budget" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s5d_wall: 2.0, s4_wall: 1.0))
    rules = gate_rules(current, baseline)
    no_change = gate_rule(rules, "no_change")
    no_change["pass"].as_bool.should(be_false)
    no_change["detail"].as_s.should contain("S5d")
    no_change["detail"].as_s.should contain("2.0000s")
  end

  it "fails when a baseline scenario is missing from the report" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report([gate_scenario("S1", 1.0), gate_scenario("S5d", 0.2), gate_scenario("S5l", 0.1)])
    rules = gate_rules(current, baseline)
    coverage = gate_rule(rules, "coverage")
    coverage["pass"].as_bool.should(be_false)
    coverage["detail"].as_s.should contain("missing scenario S4")
  end

  it "skips a nil metric declared as an unmeasured capability and lists it" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: nil, unmeasured: ["rss_peak_kb"])
    current = gate_report(scenarios)
    rules = gate_rules(current, baseline)
    rules.as_a.each { |rule| rule["pass"].as_bool.should(be_true, rule["detail"].as_s) }
    resources = gate_rule(rules, "resources")
    resources["detail"].as_s.should contain("skipped 1 declared-unmeasured")
    resources["detail"].as_s.should contain("S1.rss_peak_kb")
  end

  it "gates a saved report via --gate --report without rerunning the bench" do
    baseline = gate_baseline(gate_full_scenarios)
    gate_with_saved_reports(bench_report_with_saved_gate_passing, baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path])
      code.should(eq(0), stderr)
      stdout.should contain("gate: PASS")
      stdout.should_not contain("evaluate: PASS")
      {stdout, stderr, code}
    end
    gate_with_saved_reports(bench_report_with_saved_gate_failing, baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path])
      code.should(eq(1), stderr)
      stdout.should contain("gate: FAIL")
      stdout.should contain("S1")
      {stdout, stderr, code}
    end
    gate_with_saved_reports(bench_report_with_saved_gate_failing, baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path, "--gate-skip-wall"])
      code.should(eq(0), stderr)
      stdout.should contain("gate wall: SKIP (cross-platform)")
      stdout.should contain("gate: PASS")
      {stdout, stderr, code}
    end
  end

  it "rejects --report without --gate (no bench run)" do
    gate_with_saved_reports(bench_report_with_saved_gate_passing, "{}") do |report_path, _baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--report", report_path])
      code.should_not(eq(0), stderr)
      (stdout + stderr).should contain("--report requires --gate")
      code.should_not(eq(0))
      (stdout + stderr).should_not contain("gate wall (")
      {stdout, stderr, code}
    end
  end

  it "renders a cross-platform SKIP gate line when --gate-skip-wall is set" do
    script = <<-RUBY
      require "json"
      rule = BenchM9.gate_skip_wall_rule
      puts BenchM9.gate_line(rule)
      puts JSON.generate(rule)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    output.should contain("gate wall: SKIP (cross-platform)")
    # gate_run_ruby wraps the script in `puts begin … end`, so the trailing
    # nil adds a blank line; pick the JSON line instead of the last line.
    json_line = output.lines.find(&.starts_with?("{"))
    json_line.should_not(be_nil, output)
    wall = JSON.parse(json_line.not_nil!)
    wall["pass"].as_bool.should(be_true)
    wall["skipped"].as_bool.should(be_true)
    wall["violations"].as_a.should(be_empty)
  end

  it "skips platform-dependent rules under --gate-cross-platform" do
    baseline = gate_baseline(gate_full_scenarios)
    # Simulate a cross-platform report: wall far over budget, more known gaps,
    # and missing resources. Only no_change + coverage remain enforced.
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
      report["assertions"]["known_gap"] = (baseline.dig("assertions", "known_gap") || 0) + 2
      report["host"] = {"platform" => "x86_64-linux"}
      baseline["host"] = {"platform" => "x64-mingw-ucrt"}
      rules = BenchM9.gate_rule_results(report, baseline, cross_platform: true)
      puts JSON.generate(rules)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    rules = JSON.parse(output)
    contract = gate_rule(rules, "contract")
    contract["skipped"].as_bool.should(be_true)
    contract["detail"].as_s.should contain("cross-platform")
    contract["detail"].as_s.should contain("x86_64-linux")
    contract["detail"].as_s.should contain("x64-mingw-ucrt")
    gate_rule(rules, "wall")["skipped"].as_bool.should(be_true)
    gate_rule(rules, "resources")["skipped"].as_bool.should(be_true)
    gate_rule(rules, "no_change")["pass"].as_bool.should(be_true)
    gate_rule(rules, "no_change")["skipped"]?.should(be_nil)
    gate_rule(rules, "coverage")["pass"].as_bool.should(be_true)
  end

  it "skips the wall rule end to end under --gate-skip-wall" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s1_wall: 3.0))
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
      rules = BenchM9.gate_rule_results(report, baseline, skip_wall: true)
      puts JSON.generate(rules)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    rules = JSON.parse(output)
    wall = gate_rule(rules, "wall")
    wall["pass"].as_bool.should(be_true)
    wall["skipped"].as_bool.should(be_true)
    wall["detail"].as_s.should contain("SKIP (cross-platform)")
    rules.as_a.each { |rule| rule["pass"].as_bool.should(be_true, rule["detail"].as_s) }
  end

  it "pins the task-702 structural pair list" do
    script = <<-RUBY
      require "json"
      puts JSON.generate(BenchM9::GATE_NO_CHANGE_PAIRS)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    pairs = JSON.parse(output).as_a.map { |pair| pair.as_a.map(&.as_s) }
    pairs.should eq([["S5d", "S4"], ["S5l", "S1"], ["S5f", "S4"], ["S5lf", "S1"], ["S5a", "S4"], ["S6d", "S6"]])
  end

  it "fails when a widened structural pair regresses even though both sides are within budget (task-702)" do
    baseline = gate_baseline(gate_full_scenarios)
    # S5f 1.2x S4 and S6d 1.4x S6 in the SAME run: the absolute wall rule may
    # even pass against baseline, but the structural ratios exceed 1.0.
    current = gate_report(gate_full_scenarios(s5f_wall: 1.2, s4_wall: 1.0, s6d_wall: 0.7, s6_wall: 0.5))
    rules = gate_rules(current, baseline)
    no_change = gate_rule(rules, "no_change")
    no_change["pass"].as_bool.should(be_false)
    no_change["detail"].as_s.should contain("S5f.wall 1.2000s > S4.wall 1.0000s")
    no_change["detail"].as_s.should contain("S6d.wall 0.7000s > S6.wall 0.5000s")
  end

  it "demotes wall and resources to visible report-only SKIP lines (task-702)" do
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
      rules = BenchM9.gate_rule_results(report, baseline,
                                        wall_report_only: true, resources_report_only: true)
      puts JSON.generate(rules)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    rules = JSON.parse(output)
    wall = gate_rule(rules, "wall")
    wall["pass"].as_bool.should(be_true)
    wall["skipped"].as_bool.should(be_true)
    wall["detail"].as_s.should contain("SKIP (report-only: wall")
    resources = gate_rule(rules, "resources")
    resources["pass"].as_bool.should(be_true)
    resources["skipped"].as_bool.should(be_true)
    resources["detail"].as_s.should contain("SKIP (report-only: resources")
    # contract/no_change/coverage stay enforced and still pass on this fixture.
    gate_rule(rules, "contract")["skipped"]?.should(be_nil)
    gate_rule(rules, "no_change")["pass"].as_bool.should(be_true)
    gate_rule(rules, "coverage")["pass"].as_bool.should(be_true)
    rules.as_a.each { |rule| rule["pass"].as_bool.should(be_true, rule["detail"].as_s) }
  end

  it "passes end to end with --gate-wall-report-only --gate-resources-report-only (task-702)" do
    baseline = gate_baseline(gate_full_scenarios)
    # bench_report_with_saved_gate_failing has S1 at 3.0x: the enforced wall
    # rule would fail, the report-only demotion must print both SKIP lines.
    gate_with_saved_reports(bench_report_with_saved_gate_failing, baseline) do |report_path, baseline_path|
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--report", report_path,
                                              "--gate-wall-report-only", "--gate-resources-report-only"])
      code.should(eq(0), stderr)
      stdout.should contain("gate wall: SKIP (report-only: wall")
      stdout.should contain("gate resources: SKIP (report-only: resources")
      stdout.should contain("gate: PASS (0 violations, 2 skipped rules)")
      stdout.should_not contain("::warning::")
    end
  end

  it "disables the wall warn tier under --gate-wall-report-only (task-729)" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s1_wall: 1.5))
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
      rules = BenchM9.gate_rule_results(report, baseline, wall_report_only: true)
      puts JSON.generate(rules)
    RUBY
    status, output, error = gate_run_ruby(script)
    status.success?.should(be_true, error)
    wall = gate_rule(JSON.parse(output), "wall")
    wall["skipped"].as_bool.should(be_true)
    wall["warnings"].as_a.should(be_empty)
  end

  it "fails closed when a nil metric is not declared unmeasured" do
    baseline = gate_baseline(gate_full_scenarios)
    scenarios = gate_full_scenarios
    scenarios[0] = gate_scenario("S1", 1.0, rss: nil)
    current = gate_report(scenarios)
    rules = gate_rules(current, baseline)
    resources = gate_rule(rules, "resources")
    resources["pass"].as_bool.should(be_false)
    resources["detail"].as_s.should contain("S1.rss_peak_kb missing but not declared unmeasured")
  end

  it "rejects --write-baseline combined with --gate (no bench run)" do
    baseline = gate_baseline(gate_full_scenarios)
    gate_with_saved_reports(bench_report_with_saved_gate_passing, baseline) do |_report_path, baseline_path|
      target = File.join(Dir.tempdir, "wb-#{Random::Secure.hex(4)}.json")
      stdout, stderr, _, code = gate_run_cli(["--gate", baseline_path, "--write-baseline", target])
      code.should(eq(1), stderr)
      stderr.should contain("--write-baseline cannot be combined")
      File.exists?(target).should(be_false)
      {stdout, stderr, code}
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
      {stdout2, stderr2, code2}
    end
    {stdout, stderr, code}
  end
end
