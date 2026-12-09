require "./spec_helper"
require "json"

# task-666: executable performance gate (--gate).
# The gate rules are pure functions over two parsed report documents, so every
# failure path is exercised here without running the benchmark:
#   1. a report that meets every rule passes;
#   2. a wall median over the 1.15x budget fails with scenario and ratio;
#   3. a failed-assertion count increase fails (new known_gap counts too);
#   4. S5d slower than S4 (same run) fails even when both are within budget;
#   5. a baseline scenario missing from the report fails;
#   6. a nil resource metric declared as unmeasured is skipped and listed, not
#      failed.
# Exercised through `ruby -r ./script/bench_m9.rb`; no gem/bench run.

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

private def gate_full_scenarios(s5d_wall : Float64 = 0.2, s4_wall : Float64 = 1.4,
                                s5l_wall : Float64 = 0.1, s1_wall : Float64 = 1.0) : Array(String)
  [
    gate_scenario("S1", s1_wall),
    gate_scenario("S4", s4_wall),
    gate_scenario("S5d", s5d_wall),
    gate_scenario("S5l", s5l_wall),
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

  it "fails when a wall median exceeds the 1.15x baseline budget" do
    baseline = gate_baseline(gate_full_scenarios)
    current = gate_report(gate_full_scenarios(s1_wall: 1.5))
    rules = gate_rules(current, baseline)
    wall = gate_rule(rules, "wall")
    wall["pass"].as_bool.should(be_false)
    wall["detail"].as_s.should contain("S1")
    wall["detail"].as_s.should contain("1.500x")
    wall["detail"].as_s.should contain("1.15x")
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
end
