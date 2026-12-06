require "./spec_helper"
require "file_utils"
require "json"

# task-480: the L181 benchmark harness must declare the complete scenario
# matrix, never fabricate a zero for an unavailable metric, and fail its gate
# when an assertion is false. These examples only exercise the harness CLI; no
# gem is installed and no benchmark scenario is run.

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

private def fake_report(failing : Bool) : String
  ids = %w[S1 S2 S3 S4 S5 S5f S6 S7 S8]
  scenarios = ids.map do |id|
    pass = failing && id == "S7" ? "false" : "true"
    %({"id":"#{id}","assertions":[{"id":"#{id}.probe","pass":#{pass},"detail":"injected"}]})
  end
  path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", failing ? "report-fail.json" : "report-pass.json")
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, %({"format":"celerite.bench-m9/1","scenarios":[#{scenarios.join(",")}]}))
  path
end

describe "M9 L181 benchmark harness" do
  it "declares all nine L181 scenarios with N=5 and assertions" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    matrix.size.should eq(9)
    matrix.map { |entry| entry["id"].as_s }.should eq(%w[S1 S2 S3 S4 S5 S5f S6 S7 S8])
    matrix.each do |scenario|
      scenario["name"].as_s.empty?.should be_false
      scenario["definition"].as_s.empty?.should be_false
      scenario["n"].as_i.should eq(5)
      scenario["assertions"].as_a.should_not be_empty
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

  it "exits non-zero when an injected assertion fails" do
    status, _output, error = run_benchmark(["--evaluate", fake_report(failing: true)])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("assertion failed").should be_true
    error.includes?("S7.probe").should be_true
  end

  it "accepts a complete report whose assertions all pass" do
    status, output, error = run_benchmark(["--evaluate", fake_report(failing: false)])
    status.success?.should be_true
    output.includes?("evaluate: PASS").should be_true
    error.should eq("")
  end

  it "rejects an incomplete scenario matrix" do
    path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "report-incomplete.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, %({"format":"celerite.bench-m9/1","scenarios":[{"id":"S1","assertions":[{"id":"S1.probe","pass":true}]}]}))
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    error.includes?("scenario matrix incomplete").should be_true
  end
end
