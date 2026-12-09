require "./spec_helper"
require "json"

# task-657: report shape contract for bench_m9.
# - render_table exposes per-scenario rpc/procs columns (bridge stats) and shows
#   "-" when a scenario has no bridge measurement (never 0).
# - derive_unmeasured_metrics skips metrics declared as capability gaps and
#   still reports undeclared missing metrics as unmeasured.
# - table header/column order matches the JSON value keys to prevent drift.
# Pure harness helpers exercised through `ruby -r`; no gem/bench run.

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

private def ruby_text(script : String) : String
  status, output, error = run_ruby(script)
  status.success?.should(be_true, error)
  output.to_s
end

describe "M9 bench report shape (task-657)" do
  it "renders rpc/procs columns and shows '-' for scenarios without bridge stats" do
    out = ruby_text(<<-'RUBY')
      runner = BenchM9::Runner.allocate
      report = {
        "host" => { "runs" => 1, "sample_ms" => 100, "collector" => "test", "collector_coverage" => "test coverage" },
        "scenarios" => [
          {
            "id" => "S5", "name" => "no-change install", "n" => 1, "pass" => true, "status" => "PASS",
            "values" => { "wall_s" => [1.0], "cpu_user_s" => [0.1], "cpu_system_s" => [0.01], "rss_peak_kb" => [1000], "read_bytes" => [10], "write_bytes" => [20], "bridge_rpc" => [9], "bridge_procs" => [1] },
            "stats" => { "wall_s" => { "median" => 1.0 } },
            "assertions" => [{ "id" => "S5.exit_zero", "pass" => true, "expectation" => "pass", "detail" => "ok" }],
            "unmeasured" => []
          },
          {
            "id" => "S4", "name" => "cold install", "n" => 1, "pass" => true, "status" => "PASS",
            "values" => { "wall_s" => [2.0], "cpu_user_s" => [0.2], "cpu_system_s" => [0.02], "rss_peak_kb" => [2000], "read_bytes" => [30], "write_bytes" => [40], "bridge_rpc" => [nil], "bridge_procs" => [nil] },
            "stats" => { "wall_s" => { "median" => 2.0 } },
            "assertions" => [{ "id" => "S4.exit_zero", "pass" => true, "expectation" => "pass", "detail" => "ok" }],
            "unmeasured" => []
          },
          {
            "id" => "S5a", "name" => "hit vs compat equivalence", "n" => 1, "pass" => true, "status" => "PASS",
            "values" => { "wall_s" => [1.5], "cpu_user_s" => [0.1], "cpu_system_s" => [0.01], "rss_peak_kb" => [1000], "read_bytes" => [10], "write_bytes" => [20], "bridge_rpc" => [0], "bridge_procs" => [0] },
            "stats" => { "wall_s" => { "median" => 1.5 } },
            "assertions" => [{ "id" => "S5a.hit_observed", "pass" => true, "expectation" => "pass", "detail" => "ok" }],
            "unmeasured" => []
          },
          {
            "id" => "S5l", "name" => "default-path no-change lock", "n" => 1, "pass" => true, "status" => "PASS",
            "values" => { "wall_s" => [0.5], "cpu_user_s" => [0.1], "cpu_system_s" => [0.01], "rss_peak_kb" => [1000], "read_bytes" => [10], "write_bytes" => [20], "bridge_rpc" => [1], "bridge_procs" => [1], "first_lock_bridge_rpc" => [1], "first_lock_bridge_procs" => [1] },
            "stats" => { "wall_s" => { "median" => 0.5 } },
            "assertions" => [{ "id" => "S5l.exit_zero", "pass" => true, "expectation" => "pass", "detail" => "ok" }],
            "unmeasured" => []
          }
        ],
        "assertions" => { "passed" => 4, "known_gap" => 0, "failed" => 0, "unexpected_pass" => 0 },
        "unmeasured" => [],
        "passed" => true
      }
      runner.send(:render_table, report)
    RUBY
    out.should contain("rpc")
    out.should contain("procs")
    # S5 has bridge rpc=9/procs=1
    out.should contain("S5")
    out.should match(/S5\s+no-change install\s+1\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+9\s+1\s+/)
    # S4 has no bridge data -> "-" (never 0)
    out.should match(/S4\s+cold install\s+1\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+-\s+-\s+/)
    # S5a fast-path hit with 0/0 must show 0 (real measured zero), not "-"
    out.should match(/S5a\s+hit vs compat equivalenc\s+1\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+0\s+0\s+/)
    # S5l shows first/second
    out.should match(/S5l\s+default-path no-change l\s+1\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+1\/1\s+1\/1\s+/)
  end

  it "derive_unmeasured_metrics skips metrics declared as capability gaps" do
    result = ruby_json(<<-'RUBY')
      metrics = { "cpu_user_s" => 0.1, "cpu_system_s" => 0.02, "rss_peak_kb" => 1234, "read_bytes" => nil, "write_bytes" => nil, "process_count" => 3, "ruby_process_count" => 1 }
      capabilities = [
        { "metric" => "read_bytes", "status" => "capability_unavailable", "reason" => "macOS has no /proc and BSD time does not report byte counters" },
        { "metric" => "write_bytes", "status" => "capability_unavailable", "reason" => "macOS has no /proc and BSD time does not report byte counters" }
      ]
      BenchM9.derive_unmeasured_metrics(metrics, capabilities, reason: "macOS collector missing metric").to_json
    RUBY
    names = result.as_a.map { |entry| entry["metric"].as_s }
    names.should_not contain("read_bytes")
    names.should_not contain("write_bytes")
    names.should be_empty
  end

  it "derive_unmeasured_metrics reports undeclared missing metrics as unmeasured" do
    result = ruby_json(<<-'RUBY')
      metrics = { "cpu_user_s" => 0.1, "cpu_system_s" => nil, "rss_peak_kb" => 1234, "read_bytes" => nil, "write_bytes" => nil }
      capabilities = [
        { "metric" => "read_bytes", "status" => "capability_unavailable", "reason" => "declared" }
      ]
      BenchM9.derive_unmeasured_metrics(metrics, capabilities, reason: "collector missing metric").to_json
    RUBY
    names = result.as_a.map { |entry| entry["metric"].as_s }
    names.should contain("cpu_system_s")
    names.should contain("write_bytes")
    names.should_not contain("read_bytes")
    names.should_not contain("cpu_user_s")
    names.should_not contain("rss_peak_kb")
  end

  it "table header/column order matches the JSON value keys used by resource_values" do
    result = ruby_json(<<-'RUBY')
      runner = BenchM9::Runner.allocate
      report = {
        "host" => { "runs" => 1, "sample_ms" => 100, "collector" => "test", "collector_coverage" => "test" },
        "scenarios" => [
          {
            "id" => "S1", "name" => "bundle exec reference", "n" => 1, "pass" => true, "status" => "PASS",
            "values" => { "wall_s" => [1.0], "cpu_user_s" => [0.1], "cpu_system_s" => [0.01], "rss_peak_kb" => [1000], "read_bytes" => [10], "write_bytes" => [20], "bridge_rpc" => [nil], "bridge_procs" => [nil] },
            "stats" => { "wall_s" => { "median" => 1.0 } },
            "assertions" => [{ "id" => "S1.exit_zero", "pass" => true, "expectation" => "pass", "detail" => "ok" }],
            "unmeasured" => []
          }
        ],
        "assertions" => { "passed" => 1, "known_gap" => 0, "failed" => 0, "unexpected_pass" => 0 },
        "unmeasured" => [],
        "passed" => true
      }
      table = runner.send(:render_table, report)
      header = table.lines.find { |l| l.start_with?("id ") }.to_s
      # Header must name the columns in the same order the row formatter emits.
      header_index = ->(name) { header.index(name) }
      order = %w[id scenario n med_s cpu_u_s cpu_s_s rss_kb read_B write_B rpc procs verdict assertions].map { |n| header_index.call(n) }
      { header: header.strip, order: order, has_all: order.none?(&:nil?) }.to_json
    RUBY
    result["has_all"].as_bool.should be_true
    order = result["order"].as_a.map(&.as_i)
    order.should eq(order.sort)
    # also confirm the JSON value keys we rely on are the canonical ones
    header = result["header"].as_s
    header.should contain("rpc")
    header.should contain("procs")
    header.should contain("read_B")
    header.should contain("write_B")
  end
end
