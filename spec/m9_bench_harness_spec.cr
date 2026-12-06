require "./spec_helper"
require "file_utils"
require "json"

# task-480/task-513: the L181 benchmark harness must declare the complete
# scenario matrix, never fabricate a zero for an unavailable metric, and fail
# its gate when a pass assertion is false or a known_gap assertion turns green.
# These examples only exercise the harness CLI; no gem is installed and no
# benchmark scenario is run.

private def benchmark_root
  File.expand_path("..", __DIR__)
end

private def benchmark_script
  File.join(benchmark_root, "script", "bench_m9.rb")
end

private def run_benchmark(args : Array(String))
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(
    ENV["RUBY"]? || "ruby",
    [benchmark_script] + args,
    chdir: benchmark_root,
    output: output,
    error: error
  )
  {status, output.to_s, error.to_s}
end

# The assertion matrix the harness must declare. S5 keeps only the L181 shape
# assertions; S5d carries the L168 default-path gate as known_gap; S5f keeps the
# opt-in fast-path gate as pass.
private def scenario_assertions : Hash(String, Array(String))
  {
    "S1"  => %w[S1.exit_zero S1.stdout_parity S1.bundler_loaded],
    "S2"  => %w[S2.exit_zero S2.stdout_byte_parity S2.adapter_no_bundler S2.wall_ratio_reported],
    "S3"  => %w[S3.exit_zero S3.stdout_byte_parity S3.default_exec_loads_bundler S3.wall_ratio_reported],
    "S4"  => %w[S4.exit_zero S4.manifest_present S4.wall_measured],
    "S5"  => %w[S5.exit_zero S5.no_install_output S5.install_root_unchanged],
    "S5d" => %w[S5d.zero_rpc S5d.zero_ruby_processes],
    "S5f" => %w[S5f.exit_zero S5f.fast_path_hit S5f.zero_rpc S5f.zero_ruby_processes S5f.install_root_unchanged],
    "S6"  => %w[S6.install_exit_zero S6.extension_artifact S6.manifest_load_parity S6.wall_measured],
    "S7"  => %w[S7.checksum_rejected S7.corrupt_rejected S7.failure_cleanup S7.retry_succeeds S7.retry_content],
    "S8"  => %w[S8.cold_install_wrote_root S8.nochange_no_rewrite S8.nochange_write_lower_bound S8.io_measured],
  }
end

private def known_gap_id?(assertion_id : String) : Bool
  assertion_id.starts_with?("S5d.")
end

# Builds a full ten-scenario report. By default every pass assertion is green
# and both S5d known_gap assertions are red. Knobs inject one breach at a time.
private def contract_report(name : String,
                            failing_pass : String? = nil,
                            green_known_gap : Bool = false,
                            unmeasured : Bool = false) : String
  scenarios = scenario_assertions.map do |scenario_id, assertion_ids|
    entries = assertion_ids.map do |assertion_id|
      known_gap = known_gap_id?(assertion_id)
      pass = known_gap ? green_known_gap : assertion_id != failing_pass
      expectation = known_gap ? "known_gap" : "pass"
      %({"id":"#{assertion_id}","expectation":"#{expectation}","pass":#{pass},"detail":"injected"})
    end
    extra = unmeasured && scenario_id == "S7" ? %(,"unmeasured":[{"metric":"S7.io","reason":"injected"}]) : ""
    %({"id":"#{scenario_id}","assertions":[#{entries.join(",")}]#{extra}})
  end
  top_unmeasured = unmeasured ? %(,"unmeasured":[{"metric":"S7.io","reason":"injected"}]) : ""
  path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "#{name}.json")
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, %({"format":"celerite.bench-m9/1","scenarios":[#{scenarios.join(",")}]#{top_unmeasured}}))
  path
end

describe "M9 L181 benchmark harness" do
  it "declares all ten scenarios (S5 / S5d / S5f) with N=5 and assertions" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    matrix.size.should eq(10)
    matrix.map { |entry| entry["id"].as_s }.should eq(%w[S1 S2 S3 S4 S5 S5d S5f S6 S7 S8])
    matrix.each do |scenario|
      scenario["name"].as_s.empty?.should be_false
      scenario["definition"].as_s.empty?.should be_false
      scenario["n"].as_i.should eq(5)
      scenario["assertions"].as_a.should_not be_empty
      scenario["assertions"].as_a.each do |assertion|
        assertion["id"].as_s.empty?.should be_false
        %w[pass known_gap].should contain(assertion["expectation"].as_s)
      end
    end
  end

  it "keeps S5 free of the L168 zero-* assertions" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    s5 = matrix.find { |entry| entry["id"].as_s == "S5" }.not_nil!
    ids = s5["assertions"].as_a.map { |entry| entry["id"].as_s }
    ids.should eq(%w[S5.exit_zero S5.no_install_output S5.install_root_unchanged])
    ids.any? { |id| id.includes?("zero_rpc") || id.includes?("zero_ruby_processes") }.should be_false
  end

  it "declares S5d as the L168 default-path gate and marks it known_gap" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    s5d = matrix.find { |entry| entry["id"].as_s == "S5d" }.not_nil!
    s5d["assertions"].as_a.map { |entry| entry["id"].as_s }.should eq(%w[S5d.zero_rpc S5d.zero_ruby_processes])
    s5d["assertions"].as_a.each do |assertion|
      assertion["expectation"].as_s.should eq("known_gap")
    end

    s5f = matrix.find { |entry| entry["id"].as_s == "S5f" }.not_nil!
    s5f["assertions"].as_a.each do |assertion|
      assertion["expectation"].as_s.should eq("pass")
    end
  end

  it "returns null, not zero, when the collector has no data" do
    status, output, error = run_benchmark(["--selftest-collector"])
    status.success?.should be_true
    error.should eq("")

    %w[cpu_user_s cpu_system_s rss_peak_kb read_bytes write_bytes process_count ruby_process_count].each do |metric|
      output.includes?(%("#{metric}": null)).should be_true
    end
    output.includes?(%("collector": "none")).should be_true
    output.includes?(%("coverage": "unmeasured")).should be_true

    metrics = JSON.parse(output)
    metrics["unmeasured"].as_a.size.should eq(7)
    metrics["wall_s"].as_f.should be > 0
  end

  it "exits non-zero when a pass assertion is false" do
    path = contract_report("report-pass-fail", failing_pass: "S7.checksum_rejected")
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("assertion failed").should be_true
    error.includes?("S7.checksum_rejected").should be_true
  end

  it "exits non-zero when a known_gap assertion unexpectedly passes" do
    path = contract_report("report-gap-green", green_known_gap: true)
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("known gap unexpectedly passed").should be_true
    error.includes?("S5d.zero_rpc").should be_true
  end

  it "accepts a report where pass assertions are green and known_gap stays red" do
    path = contract_report("report-contract-ok")
    status, output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_true
    output.includes?("evaluate: PASS").should be_true
    # task-513: known_gap is reported, never counted into passed: 35 green pass
    # assertions plus 2 red known-gap assertions, not 37 passed.
    output.includes?("passed=35").should be_true
    output.includes?("known_gap=2").should be_true
    output.includes?("failed=0").should be_true
    error.should eq("")
  end

  it "exits non-zero when any metric is unmeasured" do
    path = contract_report("report-unmeasured", unmeasured: true)
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("unmeasured metrics present").should be_true
  end

  it "rejects an incomplete scenario matrix" do
    path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "report-incomplete.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, %({"format":"celerite.bench-m9/1","scenarios":[{"id":"S1","assertions":[{"id":"S1.exit_zero","pass":true}]}]}))
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    error.includes?("scenario matrix incomplete").should be_true
  end
end
