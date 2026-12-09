require "./spec_helper"
require "json"

# task-635: the M9 collector adapters must map the m8 collector's real keys
# (exit_status, root_* fallbacks) instead of inventing nil metrics and must
# derive `unmeasured` from the final mapping.
#
# task-637: byte-level I/O is a declared capability gap on Linux as well as on
# macOS (a 0.2 s process is usually sampled after exit, and read_bytes counts
# disk traffic), so <scenario>.io_read_measured must be known_gap on linux and
# darwin and pass only on Windows. Linux also classifies Ruby processes from
# /proc/<pid>/comm + exe, so ruby_process_count is a real sample there. A metric
# declared as a capability must not be repeated as a generic `unmeasured` entry.
#
# The macOS ps collector itself is host-dependent, so its example is pending off
# darwin; the mapping, expectation selection and classification are plain
# functions and are tested directly. These examples only exercise the harness's
# pure helper functions through `ruby -r`; no gem is installed and no benchmark
# scenario is run.

private def benchmark_root
  File.expand_path("..", __DIR__)
end

private def darwin? : Bool
  {% if flag?(:darwin) %}
    true
  {% else %}
    false
  {% end %}
end

private def run_ruby(script : String) : {Process::Status, String, String}
  output = IO::Memory.new
  error = IO::Memory.new
  # The -e scripts end in a JSON expression; wrap them so the value is printed.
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

describe "M9 collector adapters" do
  it "maps the m8 exit_status to exit_code and keeps the legacy exit_code key" do
    mapped = ruby_json(<<-RUBY)
      r = BenchM9.linux_collector_result({ wall_s: 1.0, exit_status: 7 })
      { exit_status: r["exit_code"],
        legacy: BenchM9.linux_collector_result({ wall_s: 1.0, exit_code: 3 })["exit_code"] }.to_json
      RUBY
    mapped["exit_status"].as_i.should eq(7)
    mapped["legacy"].as_i.should eq(3)
  end

  it "falls back to root_* metrics when the process-tree sampler missed short-lived children" do
    mapped = ruby_json(<<-RUBY)
      r = BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0,
        tree_io: nil, root_io: { read_bytes: 100, write_bytes: 200 },
        tree_cpu_user_s: nil, root_cpu_user_s: 1.5,
        tree_cpu_system_s: nil, root_cpu_system_s: 0.5,
        tree_rss_peak_kb: nil, root_rss_peak_kb: 2048,
        observed_process_count: 3, ruby_process_count: 0
      })
      { cpu_user: r["cpu_user_s"], cpu_system: r["cpu_system_s"], rss: r["rss_peak_kb"],
        read: r["read_bytes"], write: r["write_bytes"], ruby: r["ruby_process_count"],
        capabilities: r["capabilities"], unmeasured: r["unmeasured"] }.to_json
      RUBY
    mapped["cpu_user"].as_f.should eq(1.5)
    mapped["cpu_system"].as_f.should eq(0.5)
    mapped["rss"].as_i.should eq(2048)
    mapped["read"].as_i.should eq(100)
    mapped["write"].as_i.should eq(200)
    mapped["ruby"].as_i.should eq(0)
    mapped["unmeasured"].as_a.should be_empty
    mapped["capabilities"].as_a.should be_empty
  end

  it "reports unmeasured only for fields that are genuinely missing after mapping" do
    mapped = ruby_json(<<-RUBY)
      r = BenchM9.linux_collector_result({ wall_s: 1.0, exit_status: 0 })
      { metrics: r["unmeasured"].map { |m| m["metric"] },
        capabilities: r["capabilities"].map { |c| c["metric"] },
        bytes: [r["read_bytes"], r["write_bytes"]] }.to_json
      RUBY
    metrics = mapped["metrics"].as_a.map(&.as_s)
    # Undeclared metrics stay unmeasured; a declared capability is not repeated.
    metrics.should eq(%w[cpu_user_s cpu_system_s rss_peak_kb process_count ruby_process_count])
    metrics.should_not contain("read_bytes")
    metrics.should_not contain("write_bytes")
    mapped["capabilities"].as_a.map(&.as_s).should eq(%w[read_bytes write_bytes])
    mapped["bytes"].as_a.each { |value| value.raw.should be_nil }
  end

  it "declares the Linux byte-level I/O capability with the documented reason" do
    caps = ruby_json(<<-RUBY)
      BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0,
        tree_io: nil, root_io: nil,
        root_cpu_user_s: 0.1, root_cpu_system_s: 0.2, root_rss_peak_kb: 100,
        observed_process_count: 2, ruby_process_count: 1
      })["capabilities"].to_json
      RUBY
    caps.as_a.size.should eq(2)
    caps.as_a.each do |entry|
      entry["status"].as_s.should eq("capability_unavailable")
      entry["reason"].as_s.should eq(
        "no reliable byte-level counter without ptrace/eBPF; /proc/<pid>/io is only readable while the process lives"
      )
    end
  end

  it "classifies Ruby processes from /proc comm/exe and a fake /proc tree" do
    result = ruby_json(<<-RUBY)
      require "./script/bench_m8_collector"
      require "tmpdir"
      Dir.mktmpdir("fake-proc") do |root|
        Dir.mkdir(File.join(root, "101"))
        File.write(File.join(root, "101", "comm"), "ruby\\n")
        Dir.mkdir(File.join(root, "102"))
        File.write(File.join(root, "102", "comm"), "celerite\\n")
        names = [
          ["ruby", nil], ["ruby3.3", nil], ["celerite", nil],
          ["sh", "/usr/local/bin/ruby"], ["bash", "/opt/rubies/ruby-3.3.0/bin/ruby3.3"],
          ["irb", ""], ["", ""]
        ].map { |comm, exe| BenchM8::LinuxCollector.ruby_process_name?(comm, exe) }
        {
          comm_ruby: BenchM8::LinuxCollector.ruby_process?(101, proc_root: root),
          comm_other: BenchM8::LinuxCollector.ruby_process?(102, proc_root: root),
          missing: BenchM8::LinuxCollector.ruby_process?(999, proc_root: root),
          names: names
        }.to_json
      end
    RUBY
    result["comm_ruby"].as_bool.should be_true
    result["comm_other"].as_bool.should be_false
    result["missing"].as_bool.should be_false
    result["names"].as_a.map(&.as_bool).should eq([true, true, false, true, true, false, false])
  end

  it "counts distinct Ruby pids and reports nil only when nothing was observed" do
    sampled = ruby_json(<<-RUBY)
      require "./script/bench_m8_collector"
      sampler = BenchM8::LinuxCollector::TreeSampler.new(
        clock_ticks: 100, page_size: 4096,
        classifier: ->(pid) { [101, 102].include?(pid) }
      )
      empty = sampler.ruby_process_count
      stat = BenchM8::LinuxCollector::Stat.new(
        pid: 101, starttime: 7, state: "S", utime: 1, stime: 1, rss_pages: 1
      )
      other = BenchM8::LinuxCollector::Stat.new(
        pid: 103, starttime: 8, state: "S", utime: 1, stime: 1, rss_pages: 1
      )
      2.times { sampler.sample(stat) }
      sampler.sample(other)
      { empty: empty, counted: sampler.ruby_process_count }.to_json
    RUBY
    sampled["empty"].raw.should be_nil
    sampled["counted"].as_i.should eq(1)
  end

  # task-640: the macOS collector used to count only the final ps snapshot, so
  # a Ruby child that exited between snapshots could make zero_ruby_processes
  # falsely green. Pids are merged across snapshots and nil is kept when the
  # window observed nothing at all.
  it "accumulates macOS ruby pids across snapshots and keeps nil when unsampled" do
    result = ruby_json(<<-RUBY)
      pids = {}
      BenchM9::MacCollector.track_ruby_pids(pids, { ruby_pids: [11, 12] })
      BenchM9::MacCollector.track_ruby_pids(pids, { ruby_pids: [12, 13] })
      BenchM9::MacCollector.track_ruby_pids(pids, { ruby_pids: [] })
      { counted: BenchM9::MacCollector.ruby_process_count({ 11 => 1 }, pids),
        empty: BenchM9::MacCollector.ruby_process_count({}, pids),
        distinct: pids.keys.sort }.to_json
      RUBY
    result["counted"].as_i.should eq(3)
    result["empty"].raw.should be_nil
    result["distinct"].as_a.map(&.as_i).should eq([11, 12, 13])
  end

  it "parses ps TIME columns in M:SS.cc, H:MM:SS and D-HH:MM:SS forms" do
    parsed = ruby_json(<<-RUBY)
      ["1:02.50", "01:02:03", "2-01:02:03", "", "bogus"].map { |v| BenchM9.parse_ps_time(v) }.to_json
      RUBY
    parsed[0].as_f.should eq(62.5)
    parsed[1].as_f.should eq(3723.0)
    parsed[2].as_f.should eq(176523.0)
    parsed[3].raw.should be_nil
    parsed[4].raw.should be_nil
  end

  it "declares macOS IO as a capability gap with the documented reason" do
    caps = ruby_json("BenchM9.mac_unavailable_io_capabilities.to_json")
    io = caps.as_a.select { |entry| %w[read_bytes write_bytes].includes?(entry["metric"].as_s) }
    io.size.should eq(2)
    io.each do |entry|
      entry["status"].as_s.should eq("capability_unavailable")
      entry["reason"].as_s.should eq("macOS has no /proc and BSD time does not report byte counters")
    end
  end

  it "selects known_gap for the IO assertion on linux and darwin, pass on windows" do
    selected = ruby_json(<<-RUBY)
      { io_mac: BenchM9.io_assertion_expectation(darwin: true, linux: false),
        io_linux: BenchM9.io_assertion_expectation(darwin: false, linux: true),
        io_windows: BenchM9.io_assertion_expectation(darwin: false, linux: false),
        declared_mac: BenchM9.declared_expectation("S1", "S1.io_read_measured", darwin: true, linux: false),
        declared_linux: BenchM9.declared_expectation("S1", "S1.io_read_measured", darwin: false, linux: true),
        declared_windows: BenchM9.declared_expectation("S1", "S1.io_read_measured", darwin: false, linux: false),
        cpu_linux: BenchM9.declared_expectation("S1", "S1.cpu_measured", darwin: false, linux: true),
        rss_linux: BenchM9.declared_expectation("S1", "S1.rss_measured", darwin: false, linux: true) }.to_json
      RUBY
    selected["io_mac"].as_s.should eq("known_gap")
    selected["io_linux"].as_s.should eq("known_gap")
    selected["io_windows"].as_s.should eq("pass")
    selected["declared_mac"].as_s.should eq("known_gap")
    selected["declared_linux"].as_s.should eq("known_gap")
    selected["declared_windows"].as_s.should eq("pass")
    selected["cpu_linux"].as_s.should eq("pass")
    selected["rss_linux"].as_s.should eq("pass")
  end

  # task-640: the m8 collector declares an empty sampling window / incomplete
  # tree in the sample itself. The mapped result must carry that declaration and
  # must not also report the same metric as generically unmeasured.
  it "maps sampling capability gaps and does not repeat them as unmeasured" do
    mapped = ruby_json(<<-RUBY)
      r = BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0,
        observed_process_count: 0, ruby_process_count: nil,
        capabilities: [
          { "metric" => "cpu_user_s", "status" => "capability_unavailable",
            "reason" => "no process samples were observed in the sampling window" },
          { "metric" => "rss_peak_kb", "status" => "capability_unavailable",
            "reason" => "no process samples were observed in the sampling window" }
        ]
      })
      { capabilities: r["capabilities"].map { |e| e["metric"] },
        reasons: r["capabilities"].select { |e| e["metric"] == "cpu_user_s" }.map { |e| e["reason"] },
        unmeasured: r["unmeasured"].map { |m| m["metric"] } }.to_json
      RUBY
    caps = mapped["capabilities"].as_a.map(&.as_s)
    caps.should contain("cpu_user_s")
    caps.should contain("cpu_system_s")
    caps.should contain("rss_peak_kb")
    caps.should contain("ruby_process_count")
    mapped["reasons"].as_a.map(&.as_s).should eq(["no process samples were observed in the sampling window"])
    unmeasured = mapped["unmeasured"].as_a.map(&.as_s)
    # Every nil metric now has a declaration (cpu_system/ruby are synthesized
    # from the same sample evidence), so nothing is repeated as generic
    # unmeasured.
    unmeasured.should be_empty
    caps.should_not contain("process_count")
  end

  # task-640: a metric that has a numeric value must never be declared as a
  # capability, even if a caller hands the mapper a stale declaration.
  it "drops a declared capability when the mapped metric has a numeric value" do
    mapped = ruby_json(<<-RUBY)
      r = BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0, root_cpu_user_s: 1.0,
        capabilities: [
          { "metric" => "cpu_user_s", "status" => "capability_unavailable",
            "reason" => "stale declaration" }
        ]
      })
      { cpu: r["cpu_user_s"], capabilities: r["capabilities"].map { |e| e["metric"] } }.to_json
      RUBY
    mapped["cpu"].as_f.should eq(1.0)
    mapped["capabilities"].as_a.map(&.as_s).should_not contain("cpu_user_s")
  end

  # task-640: expectation is per scenario and per declared metric. The same
  # cpu_measured assertion is a known_gap in S7 (whose sample declared it) but
  # a hard pass in S1 (whose sample did not).
  it "derives known_gap from the sample capabilities of that scenario only" do
    selected = ruby_json(<<-RUBY)
      sample = { "capabilities" => [
        { "metric" => "cpu_user_s", "status" => "capability_unavailable", "reason" => "no samples" },
        { "metric" => "cpu_system_s", "status" => "capability_unavailable", "reason" => "no samples" },
        { "metric" => "ruby_process_count", "status" => "capability_unavailable", "reason" => "no samples" },
        { "metric" => "write_bytes", "status" => "capability_unavailable", "reason" => "no byte counters" }
      ] }
      {
        s7_cpu: BenchM9.declared_expectation("S7", "S7.cpu_measured", samples: [sample]),
        s1_read: BenchM9.declared_expectation("S1", "S1.io_read_measured", samples: [sample]),
        s5l_ruby: BenchM9.declared_expectation("S5l", "S5l.zero_ruby_processes", samples: [sample]),
        s8_write: BenchM9.declared_expectation("S8", "S8.nochange_write_lower_bound", samples: [sample]),
        s8_io: BenchM9.declared_expectation("S8", "S8.io_measured", samples: [sample]),
        no_detail: BenchM9.declared_expectation("S7", "S7.cpu_measured", darwin: false, linux: true)
      }.to_json
      RUBY
    selected["s7_cpu"].as_s.should eq("known_gap")
    selected["s1_read"].as_s.should eq("pass")
    selected["s5l_ruby"].as_s.should eq("known_gap")
    selected["s8_write"].as_s.should eq("known_gap")
    selected["s8_io"].as_s.should eq("known_gap")
    selected["no_detail"].as_s.should eq("pass")
  end

  # task-640: the single normalization point must make a truly failing assertion
  # known_gap, while a declared known_gap that turns green stays a contract
  # violation (unexpected_pass).
  it "normalizes scenario assertions to known_gap only when the metric is declared" do
    result = ruby_json(<<-RUBY)
      runner = BenchM9::Runner.allocate
      runner.instance_variable_set(:@runs, 1)
      scenario = { id: "S7", name: "injected", definition: "injected" }
      sample = { "wall_s" => 1.0, "capabilities" => [
        { "metric" => "cpu_user_s", "status" => "capability_unavailable", "reason" => "no samples" },
        { "metric" => "cpu_system_s", "status" => "capability_unavailable", "reason" => "no samples" }
      ] }
      red_entry = { "id" => "S7.cpu_measured", "pass" => false, "detail" => "nil", "expectation" => "pass" }
      green_entry = { "id" => "S7.cpu_measured", "pass" => true, "detail" => "1.0", "expectation" => "pass" }
      red = runner.send(:scenario_result, scenario, samples: [sample], assertions: [red_entry])
      green = runner.send(:scenario_result, scenario, samples: [sample], assertions: [green_entry])
      { red_expectation: red["assertions"][0]["expectation"], red_status: red["status"],
        green_expectation: green["assertions"][0]["expectation"], green_status: green["status"] }.to_json
      RUBY
    result["red_expectation"].as_s.should eq("known_gap")
    result["red_status"].as_s.should eq("KNOWN_GAP")
    result["green_expectation"].as_s.should eq("known_gap")
    result["green_status"].as_s.should eq("FAIL")
  end

  # task-640: macOS ps reports a combined CPU total, so a sample that declares
  # only the user/system split is still measured by cpu_measured. Declaring the
  # split must not turn a green assertion into a known_gap (unexpected_pass).
  it "does not make cpu_measured a known_gap when the sample has a cpu_total" do
    expectation = ruby_json(<<-RUBY)
      sample = { "cpu_total_s" => 0.02, "capabilities" => [
        { "metric" => "cpu_user_s", "status" => "capability_unavailable", "reason" => "ps reports a combined total" },
        { "metric" => "cpu_system_s", "status" => "capability_unavailable", "reason" => "ps reports a combined total" }
      ] }
      { expectation: BenchM9.declared_expectation("S1", "S1.cpu_measured", samples: [sample]) }.to_json
      RUBY
    expectation["expectation"].as_s.should eq("pass")
  end

  # task-640: a zero read counter is the collector's "no live sample" sentinel,
  # not a real zero-byte measurement; it must be declared, not asserted.
  # A numeric write counter is a legitimate measurement even when it is 0,
  # because S8.io_measured only requires a numeric write value.
  it "declares zero read counters but keeps a numeric zero write as measured" do
    mapped = ruby_json(<<-RUBY)
      r = BenchM9.linux_collector_result({
        wall_s: 1.0, exit_status: 0,
        observed_process_count: 2, ruby_process_count: 1,
        tree_io: { read_bytes: 0, write_bytes: 0 },
        capabilities: []
      })
      { caps: r["capabilities"].select { |c| %w[read_bytes write_bytes].include?(c["metric"]) },
        write: r["write_bytes"],
        unmeasured: r["unmeasured"].map { |m| m["metric"] } }.to_json
      RUBY
    caps = mapped["caps"].as_a
    caps.map { |entry| entry["metric"].as_s }.should eq(%w[read_bytes])
    caps.each do |entry|
      entry["status"].as_s.should eq("capability_unavailable")
      entry["reason"].as_s.should contain("0 is not a real zero-byte count")
    end
    mapped["write"].as_i.should eq(0)
    mapped["unmeasured"].as_a.map(&.as_s).should_not contain("read_bytes")
    mapped["unmeasured"].as_a.map(&.as_s).should_not contain("write_bytes")
  end

  it "picks the macOS ps collector on darwin" do
    next unless darwin?

    selected = ruby_json("BenchM9.build_collector(sample_ms: 10).name")
    selected.as_s.should eq("macos-ps-sampling")
  end
end
# task-664: a macOS sampling window that never observed the root process
# must not fabricate cpu_total_s==0.0; it must report a collector failure.
it "treats an empty macOS snapshot window as collector failure (no fake zero cpu)" do
  result = ruby_json(<<-'RUBY')
      metrics = BenchM9::MacCollector.window_metrics([])
      cpu = metrics["cpu_total_s"]
      { cpu_nil: cpu.nil?, cpu: cpu, rss_nil: metrics["rss_peak_kb"].nil?,
        root_seen: metrics["root_seen"], process_count_nil: metrics["process_count"].nil? }.to_json
    RUBY
  result["cpu_nil"].as_bool.should be_true
  result["rss_nil"].as_bool.should be_true
  result["root_seen"].as_bool.should be_false
  result["process_count_nil"].as_bool.should be_true
end

# task-664: when the root process is observed, cpu/rss are real measurements.
it "reports macOS cpu/rss when the root process is observed" do
  result = ruby_json(<<-'RUBY')
      snapshots = [
        { pids: [42, 43], rss_kb: 1024, cpu_s: 0.25, ruby_pids: [42], rows: 2 },
        { pids: [42], rss_kb: 2048, cpu_s: 0.50, ruby_pids: [42], rows: 1 },
      ]
      metrics = BenchM9::MacCollector.window_metrics(snapshots)
      { cpu: metrics["cpu_total_s"], rss: metrics["rss_peak_kb"],
        process_count: metrics["process_count"], ruby_process_count: metrics["ruby_process_count"],
        root_seen: metrics["root_seen"] }.to_json
    RUBY
  result["cpu"].as_f.should be_close(0.50, 0.001)
  result["rss"].as_i.should eq(2048)
  result["process_count"].as_i.should eq(2)
  result["ruby_process_count"].as_i.should eq(1)
  result["root_seen"].as_bool.should be_true
end

# task-664: collector_coverage comes from the collector, not a hard-coded
# "null elsewhere" string (macOS must self-report).
it "uses collector-reported coverage text instead of null-elsewhere" do
  result = ruby_json(<<-'RUBY')
      runner = BenchM9::Runner.allocate
      runner.instance_variable_set(:@collector, BenchM9::MacCollector.new(sample_ms: 10))
      runner.instance_variable_set(:@runs, 1)
      runner.instance_variable_set(:@sample_ms, 10)
      runner.instance_variable_set(:@artifact_dir, Dir.pwd)
      runner.instance_variable_set(:@bundler_ref, "4.0.24")
      report = runner.send(:build_report, [])
      report["host"].slice("collector", "collector_coverage", "collector_status").to_json
    RUBY
  result["collector"].as_s.should eq("macos-ps-sampling")
  result["collector_coverage"].as_s.should contain("ps process tree")
  result["collector_coverage"].as_s.should_not contain("null elsewhere")
  result["collector_status"].as_s.should eq("ok")
end

# task-664: --require-measured fails when a required metric has no Numeric
# sample in any scenario, but passes for a real measured report.
it "gates --require-measured on the presence of at least one Numeric sample" do
  result = ruby_json(<<-'RUBY')
      report = {
        "format" => "celerite.bench-m9/1",
        "scenarios" => [
          { "id" => "S1", "samples" => [ { "cpu_total_s" => 0.1, "rss_peak_kb" => 1234 } ] },
          { "id" => "S2", "samples" => [ { "cpu_total_s" => 0.2, "rss_peak_kb" => 2345 } ] }
        ]
      }
      missing_cpu = BenchM9.missing_required_metrics(report, ["cpu_total_s"])
      missing_io = BenchM9.missing_required_metrics({
        "scenarios" => [ { "id" => "S1", "samples" => [ { "cpu_total_s" => nil, "read_bytes" => nil } ] } ]
      }, ["cpu_total_s", "read_bytes"])
      { missing_cpu: missing_cpu, missing_io: missing_io }.to_json
    RUBY
  result["missing_cpu"].as_a.size.should eq(0)
  result["missing_io"].as_a.map(&.as_s).should eq(%w[cpu_total_s read_bytes])
end

# task-664: macOS CPU is reported as combined cpu_total_s; the table must not
# hide it behind two "unmeasured" split columns.
it "renders cpu_total_s when split cpu columns are unavailable" do
  result = ruby_json(<<-'RUBY')
      report = {
        "host" => { "collector" => "macos-ps-sampling", "collector_coverage" => "sampled ps process tree lower bound at 50 ms" },
        "scenarios" => [
          { "id" => "S1", "name" => "Ruby-only baseline", "n" => 1, "status" => "PASS", "samples" => [ { "wall_s" => 1.0, "cpu_total_s" => 0.125, "cpu_user_s" => nil, "cpu_system_s" => nil, "rss_peak_kb" => 2048, "read_bytes" => nil, "write_bytes" => nil } ],
            "values" => { "wall_s" => [1.0], "cpu_user_s" => [nil], "cpu_system_s" => [nil], "cpu_total_s" => [0.125], "rss_peak_kb" => [2048], "read_bytes" => [nil], "write_bytes" => [nil] },
            "unmeasured" => [],
            "assertions" => [ { "id" => "S1.exit_zero", "pass" => true, "expectation" => "pass" } ] }
        ],
        "assertions" => { "passed" => 1, "known_gap" => 0, "failed" => 0, "unexpected_pass" => 0 },
        "unmeasured" => [],
        "passed" => true
      }
      table = BenchM9::Runner.new(runs: 1, sample_ms: 50, artifact_dir: ".tmp-scratch/m9-spec", bundler_ref: "4.0.24").send(:render_table, report)
      { has_total: table.include?("T0.125"), has_total_label: table.include?("(total)"), table: table }.to_json
    RUBY
  result["has_total"].as_bool.should be_true
  result["has_total_label"].as_bool.should be_true
end
