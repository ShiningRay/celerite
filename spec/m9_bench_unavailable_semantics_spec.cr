require "./spec_helper"
require "json"

# task-728: unavailable measurements must stay explicit, never a fabricated 0.
# - a zero read counter is the collector's no-live-sample sentinel: the value
#   becomes nil and the sample declares the reason instead of asserting a zero.
# - child rusage is the CPU fallback when /proc sampling misses the value.
# - the S5abi ABI tamper is classified by the reason the run actually reported;
#   the store-level ABI verdict is only claimed when it was reached.
# - bridge rpc/procs carry a reason when they were not sampled.
# These examples only exercise the harness's pure helper functions through
# `ruby -r`; no gem is installed and no benchmark scenario is run.

private def benchmark_root
  File.expand_path("..", __DIR__)
end

private def run_ruby(script : String) : {Process::Status, String, String}
  output = IO::Memory.new
  error = IO::Memory.new
  program = "puts begin\n#{script}\nend"
  status = Process.run(
    ENV["RUBY"]? || "ruby",
    ["-r", "./script/bench_m9.rb", "-e", program],
    chdir: benchmark_root,
    output: output,
    error: error
  )
  {status, output.to_s, error.to_s}
end

private def ruby_json(script : String) : JSON::Any
  status, output, error = run_ruby(script)
  status.success?.should(be_true, error)
  JSON.parse(output)
end

describe "bench_m9 unavailable-measurement semantics" do
  it "normalizes a zero read counter to nil with an explicit reason" do
    result = ruby_json(<<-'RUBY')
      zero = BenchM9.normalize_zero_read(0)
      live = BenchM9.normalize_zero_read(4096)
      missing = BenchM9.normalize_zero_read(nil)
      { "zero" => zero, "live" => live, "missing" => missing }.to_json
    RUBY
    result["zero"].as_a.map(&.raw).should eq([nil, "zero-or-unavailable"])
    result["live"].as_a.map(&.raw).should eq([4096, nil])
    result["missing"].as_a.map(&.raw).should eq([nil, nil])
  end

  it "keeps a zero read out of the measured set in linux_collector_result" do
    result = ruby_json(<<-'RUBY')
      mapped = BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0, observed_process_count: 1,
        tree_io: { read_bytes: 0, write_bytes: 0 }, capabilities: []
      })
      { "read" => mapped["read_bytes"], "capabilities" => mapped["capabilities"],
        "unmeasured" => mapped["unmeasured"] }.to_json
    RUBY
    result["read"].raw.should be_nil
    caps = result["capabilities"].as_a.select { |entry| entry["metric"].as_s == "read_bytes" }
    caps.size.should eq(1)
    caps.first["reason"].as_s.should contain("zero-or-unavailable")
    result["unmeasured"].as_a.map { |entry| entry["metric"].as_s }.should_not contain("read_bytes")
  end

  it "uses child rusage as the CPU fallback when the sampler misses" do
    result = ruby_json(<<-'RUBY')
      mapped = BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0, observed_process_count: 1, capabilities: [],
        tree_cpu_user_s: nil, root_cpu_user_s: nil,
        tree_cpu_system_s: nil, root_cpu_system_s: nil
      }, rusage: { user: 0.25, system: 0.5 })
      { "user" => mapped["cpu_user_s"], "system" => mapped["cpu_system_s"],
        "source" => mapped["cpu_source"] }.to_json
    RUBY
    result["user"].as_f.should eq(0.25)
    result["system"].as_f.should eq(0.5)
    result["source"].as_s.should eq("rusage-fallback")
  end

  it "records the S5abi store-level ABI verdict only when it was reached" do
    result = ruby_json(<<-'RUBY')
      entry = BenchM9.abi_tamper_observation({ "blocking_reasons" => ["entry"] })
      store = BenchM9.abi_tamper_observation({ "blocking_reasons" => ["facts-mismatch:ruby_api_version"] })
      { "entry" => entry, "store" => store }.to_json
    RUBY
    entry = result["entry"]
    entry["store_level_reachable"].as_bool.should be_false
    entry["store_level_reason"].as_s.should eq("facts-mismatch:ruby_api_version")
    entry["note"].as_s.should contain("entry")
    result["store"]["store_level_reachable"].as_bool.should be_true
  end

  it "carries a reason for unsampled bridge rpc/procs instead of a zero" do
    result = ruby_json(<<-'RUBY')
      runner = BenchM9::Runner.allocate
      missing = runner.send(:bridge_stats, "")
      sampled = runner.send(:bridge_stats, "bridge: procs=2 rpc=7")
      values = runner.send(:bridge_metric_values, [{ "bridge" => missing }])
      { "missing" => missing, "sampled" => sampled, "values" => values }.to_json
    RUBY
    result["missing"]["reason"].as_s.should eq("not-sampled")
    result["missing"]["rpc"].raw.should be_nil
    result["sampled"]["rpc"].as_i.should eq(7)
    result["values"].as_a.first["reason"].as_s.should eq("not-sampled")
  end

  it "keeps an unavailable S7 cpu/rss/read reason next to its nil value" do
    result = ruby_json(<<-'RUBY')
      sample = {
        "cpu_user_s" => nil, "cpu_system_s" => nil, "rss_peak_kb" => nil, "read_bytes" => nil,
        "capabilities" => [
          { "metric" => "cpu_total_s", "status" => "capability_unavailable", "reason" => "no cpu sample" },
          { "metric" => "rss_peak_kb", "status" => "capability_unavailable", "reason" => "no rss sample" },
          { "metric" => "read_bytes", "status" => "capability_unavailable", "reason" => "zero-or-unavailable" }
        ]
      }
      BenchM9::Runner.allocate.send(:resource_values, [sample]).slice(
        "cpu_user_reason", "rss_reason", "read_reason"
      ).to_json
    RUBY
    result["cpu_user_reason"].as_a.first.as_s.should eq("no cpu sample")
    result["rss_reason"].as_a.first.as_s.should eq("no rss sample")
    result["read_reason"].as_a.first.as_s.should eq("zero-or-unavailable")
  end
end
