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

  it "picks the macOS ps collector on darwin" do
    next unless darwin?

    selected = ruby_json("BenchM9.build_collector(sample_ms: 10).name")
    selected.as_s.should eq("macos-ps-sampling")
  end
end
