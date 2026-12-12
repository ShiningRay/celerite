require "./spec_helper"
require "file_utils"
require "json"

# task-480/task-513/task-517/task-625: the L181 benchmark harness must declare the
# complete scenario matrix, never fabricate a zero for an unavailable metric,
# and fail its gate when a pass assertion is false, a known_gap assertion turns
# green, an assertion is missing or invented, or the report's own summary block
# disagrees with a recomputation from the assertions. task-625 adds CPU/RSS/IO
# resource assertions to every scenario and aligns S3 with the post-task-525
# default exec adapter path. task-647 adds the plugin/source boundary scenarios
# (S5p/S5s), the hit-vs-compat four-way comparison (S5a) and the optional
# `--bundler-ref` profile selector. task-652 adds the stderr/lock/dependency
# axes to S5a and makes the 2.7 profile declare its eight fast-path gaps as
# known_gap with a fixed reason that --evaluate must see.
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

# task-647: the harness's pure helpers (stdout normalization, `--bundler-ref`
# environment mapping) are Ruby functions, so they are exercised by requiring the
# script in a throwaway Ruby process. `require` only defines the module: the
# bench's `main` is guarded by `$PROGRAM_NAME == __FILE__`.
private def run_benchmark_ruby(code : String)
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(
    ENV["RUBY"]? || "ruby",
    ["-e", code],
    chdir: benchmark_root,
    output: output,
    error: error
  )
  {status, output.to_s, error.to_s}
end

# The assertion matrix the harness must declare. task-513 kept S5's L168 zero-*
# gate as S5d and added S5f for the opt-in path. task-621 added S5l/S5lf for the
# lock side. task-625 adds CPU/RSS/IO assertions to every scenario and aligns S3
# with the post-task-525 default exec adapter path. task-647 adds S5p/S5s (the
# structural plugin/source boundary misses) and S5a (hit vs compat equivalence).
# task-713 adds S5x, the combined plugin/source/native boundary miss.
# task-715 hardens S5x: the blocking miss reason is pinned to plugin-index with
# the record-mint diagnostic parsed as a separate kind, and native-two seeding is
# asserted from the install tree instead of a constant.
# task-717 adds S5abi, the cross-ABI record invalidation miss.
private def scenario_assertions : Hash(String, Array(String))
  {
    "S1"    => %w[S1.exit_zero S1.stdout_parity S1.bundler_loaded S1.cpu_measured S1.rss_measured S1.io_read_measured],
    "S2"    => %w[S2.exit_zero S2.stdout_byte_parity S2.adapter_no_bundler S2.wall_ratio_reported S2.cpu_measured S2.rss_measured S2.io_read_measured],
    "S3"    => %w[S3.exit_zero S3.stdout_byte_parity S3.default_exec_uses_adapter S3.wall_ratio_reported S3.cpu_measured S3.rss_measured S3.io_read_measured],
    "S4"    => %w[S4.exit_zero S4.manifest_present S4.wall_measured S4.cpu_measured S4.rss_measured S4.io_read_measured],
    "S5"    => %w[S5.exit_zero S5.no_install_output S5.install_root_unchanged S5.cpu_measured S5.rss_measured S5.io_read_measured],
    "S5d"   => %w[S5d.zero_rpc S5d.zero_ruby_processes S5d.cpu_measured S5d.rss_measured S5d.io_read_measured],
    "S5f"   => %w[S5f.exit_zero S5f.fast_path_hit S5f.zero_rpc S5f.zero_ruby_processes S5f.install_root_unchanged S5f.cpu_measured S5f.rss_measured S5f.io_read_measured],
    "S5l"   => %w[S5l.exit_zero S5l.lock_bytes_unchanged S5l.zero_rpc S5l.zero_ruby_processes S5l.cpu_measured S5l.rss_measured S5l.io_read_measured],
    "S5lf"  => %w[S5lf.exit_zero S5lf.lock_bytes_unchanged S5lf.fast_path_hit S5lf.zero_rpc S5lf.zero_ruby_processes S5lf.cpu_measured S5lf.rss_measured S5lf.io_read_measured],
    "S5p"   => %w[S5p.exit_zero S5p.miss_plugin_index S5p.no_ruby_hit S5p.exit_codes_equal S5p.stdout_equal S5p.stderr_equal S5p.spec_deps_equal S5p.tree_equal S5p.lock_unchanged S5p.compat_exit_zero S5p.cpu_measured S5p.rss_measured S5p.io_read_measured],
    "S5s"   => %w[S5s.exit_zero S5s.miss_sources S5s.no_ruby_hit S5s.exit_codes_equal S5s.stdout_equal S5s.stderr_equal S5s.spec_deps_equal S5s.tree_equal S5s.lock_unchanged S5s.compat_exit_zero S5s.cpu_measured S5s.rss_measured S5s.io_read_measured],
    "S5x"   => %w[S5x.exit_zero S5x.miss_plugin_source S5x.native_extension_seeded S5x.no_ruby_hit S5x.exit_codes_equal S5x.stdout_equal S5x.stderr_equal S5x.spec_deps_equal S5x.spec_deps_nonempty S5x.tree_equal S5x.lock_unchanged S5x.compat_exit_zero S5x.cpu_measured S5x.rss_measured S5x.io_read_measured],
    "S5a"   => %w[S5a.exit_codes_equal S5a.stdout_equal S5a.stderr_equal S5a.spec_deps_equal S5a.spec_deps_nonempty S5a.tree_equal S5a.lock_unchanged S5a.hit_observed S5a.hit_zero_bridge S5a.compat_exit_zero S5a.cpu_measured S5a.rss_measured S5a.io_read_measured],
    "S5abi" => %w[S5abi.exit_zero S5abi.tamper_miss S5abi.restored_hit S5abi.restored_zero_bridge S5abi.exit_codes_equal S5abi.stdout_equal S5abi.stderr_equal S5abi.spec_deps_equal S5abi.spec_deps_nonempty S5abi.tree_equal S5abi.lock_unchanged S5abi.compat_exit_zero S5abi.cpu_measured S5abi.rss_measured S5abi.io_read_measured],
    "S6"    => %w[S6.install_exit_zero S6.extension_artifact S6.manifest_load_parity S6.wall_measured S6.cpu_measured S6.rss_measured S6.io_read_measured],
    "S6d"   => %w[S6d.exit_zero S6d.zero_procs_rpc S6d.zero_ruby_processes S6d.install_root_unchanged S6d.hit_observed S6d.exit_codes_equal S6d.stdout_equal S6d.stderr_equal S6d.spec_deps_equal S6d.tree_equal S6d.lock_unchanged S6d.compat_exit_zero S6d.cpu_measured S6d.rss_measured S6d.io_read_measured],
    "S7"    => %w[S7.checksum_rejected S7.corrupt_rejected S7.failure_cleanup S7.retry_succeeds S7.retry_content S7.cpu_measured S7.rss_measured S7.io_read_measured],
    "S8"    => %w[S8.cold_install_wrote_root S8.nochange_no_rewrite S8.nochange_write_lower_bound S8.io_measured S8.cpu_measured S8.rss_measured S8.io_read_measured],
  }
end

# task-635/637/664: IO byte-counter assertions are known_gap when the host
# collector declares read_bytes unavailable (Linux /proc /proc_io or macOS ps).
# Harness fixtures derive the expectation from declared capability samples, not
# from a hard-coded darwin-only assumption.
private def darwin? : Bool
  {% if flag?(:darwin) %}
    true
  {% else %}
    false
  {% end %}
end

private def linux? : Bool
  {% if flag?(:linux) %}
    true
  {% else %}
    false
  {% end %}
end

private def io_read_known_gap? : Bool
  darwin? || linux?
end

private def known_gap_id?(assertion_id : String) : Bool
  io_read_known_gap? && assertion_id.ends_with?(".io_read_measured")
end

# The harness declares the host IO gap with this fixed reason; a report that
# says only "injected" is rejected as a reason mismatch on macOS/Linux.
private def io_read_gap_reason : String
  "byte-level IO counters are unavailable on this host"
end

private def known_gap_reason(assertion_id : String) : String
  known_gap_id?(assertion_id) ? io_read_gap_reason : "injected"
end

private def expected_expectation(assertion_id : String) : String
  known_gap_id?(assertion_id) ? "known_gap" : "pass"
end

# Builds a full eighteen-scenario report. By default every pass assertion is green
# and both S5d known_gap assertions are red. Knobs inject one breach at a time.
# The top-level summary block is recomputed from the same assertions, so a knob
# that only edits the summary (summary_passed / top_passed / drop_known_gaps)
# proves that --evaluate cross-checks the report against its own assertions.
private def contract_report(name : String,
                            failing_pass : String? = nil,
                            green_known_gap : Bool = false,
                            unmeasured : Bool = false,
                            drop_assertion : String? = nil,
                            extra_pass : String? = nil,
                            summary_passed : Int32? = nil,
                            top_passed : Bool? = nil,
                            drop_known_gaps : Bool = false) : String
  passed = 0
  known_gap = 0
  failed = 0
  unexpected_pass = 0
  gaps = [] of String
  scenarios = scenario_assertions.map do |scenario_id, assertion_ids|
    entries = assertion_ids.reject { |assertion_id| assertion_id == drop_assertion }.map do |assertion_id|
      gap = known_gap_id?(assertion_id)
      green = gap ? green_known_gap : assertion_id != failing_pass
      if gap
        known_gap += 1 unless green
        unexpected_pass += 1 if green
        unless drop_known_gaps
          gaps << %({"scenario":"#{scenario_id}","name":"#{assertion_id}","pass":#{green},"detail":"injected","reason":"#{known_gap_reason(assertion_id)}"})
        end
      elsif green
        passed += 1
      else
        failed += 1
      end
      # task-652: every known_gap carries a reason; --evaluate rejects one that
      # drops it. The default-profile fixtures always inject it.
      reason_json = gap ? %(,"reason":"#{known_gap_reason(assertion_id)}") : ""
      %({"id":"#{assertion_id}","expectation":"#{gap ? "known_gap" : "pass"}","pass":#{green},"detail":"injected"#{reason_json}})
    end
    if extra_pass && scenario_id == "S5"
      entries << %({"id":"#{extra_pass}","expectation":"pass","pass":true,"detail":"injected"})
    end
    extra = unmeasured && scenario_id == "S7" ? %(,"unmeasured":[{"metric":"S7.io","reason":"injected"}]) : ""
    %({"id":"#{scenario_id}","assertions":[#{entries.join(",")}]#{extra}})
  end
  unmeasured_json = unmeasured ? %([{"metric":"S7.io","reason":"injected"}]) : "[]"
  overall = failed.zero? && unexpected_pass.zero? && !unmeasured
  reported_top = top_passed.nil? ? overall : top_passed
  path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "#{name}.json")
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, %({"format":"celerite.bench-m9/1","scenarios":[#{scenarios.join(",")}],"assertions":{"passed":#{summary_passed || passed},"known_gap":#{known_gap},"failed":#{failed},"unexpected_pass":#{unexpected_pass}},"known_gaps":[#{gaps.join(",")}],"unmeasured":#{unmeasured_json},"passed":#{reported_top}}))
  path
end

# task-652/689: the 2.7 profile declares exactly these six fast-path/checksum
# assertions as known_gap, each with a fixed reason. The spec mirrors the text
# so a reason change without an evidence update fails here.
private def profile_272_known_gaps : Hash(String, String)
  fast_path = "2.7 lock has no CHECKSUMS: fast path fails closed by design"
  checksum = "2.7 lock has no CHECKSUMS: the tampered archive cannot be rejected"
  gaps = {
    "S5d.zero_rpc"            => fast_path,
    "S5d.zero_ruby_processes" => fast_path,
    "S5f.fast_path_hit"       => fast_path,
    "S5f.zero_rpc"            => fast_path,
    "S5f.zero_ruby_processes" => fast_path,
    "S7.checksum_rejected"    => checksum,
  }
  # `--bundler-ref` changes the lockfile profile, not the host's IO-counter
  # capability: on macOS/Linux the 2.7 matrix carries the same
  # `io_read_measured` gaps as the default matrix (`known_gap_id?`). Omitting
  # them made this expectation match only Windows.
  if io_read_known_gap?
    scenario_assertions.each do |_sid, ids|
      ids.each do |id|
        gaps[id] = io_read_gap_reason if id.ends_with?(".io_read_measured")
      end
    end
  end
  gaps
end

# Builds a full eighteen-scenario report for the 2.7 profile: the six gap
# assertions are red known_gap with their fixed reasons, everything else is a
# green pass. Knobs inject one breach: omit_reason drops the reason from the
# assertion and its summary entry; green_gap makes one gap unexpectedly green.
private def profile_272_report(name : String,
                               omit_reason : String? = nil,
                               green_gap : String? = nil) : String
  passed = 0
  known_gap = 0
  unexpected_pass = 0
  gaps = [] of String
  scenarios = scenario_assertions.map do |scenario_id, assertion_ids|
    entries = assertion_ids.map do |assertion_id|
      reason = profile_272_known_gaps[assertion_id]?
      if reason
        green = assertion_id == green_gap
        if green
          unexpected_pass += 1
        else
          known_gap += 1
        end
        unless assertion_id == omit_reason
          gaps << %({"scenario":#{scenario_id.to_json},"name":#{assertion_id.to_json},"pass":#{green},"detail":"injected","reason":#{reason.to_json}})
        end
        reason_json = assertion_id == omit_reason ? "" : %(,"reason":#{reason.to_json})
        %({"id":#{assertion_id.to_json},"expectation":"known_gap","pass":#{green},"detail":"injected"#{reason_json}})
      else
        passed += 1
        %({"id":#{assertion_id.to_json},"expectation":"pass","pass":true,"detail":"injected"})
      end
    end
    %({"id":#{scenario_id.to_json},"assertions":[#{entries.join(",")}]})
  end
  path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "#{name}.json")
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, %({"format":"celerite.bench-m9/1","host":{"bundler_ref":"2.7.2"},"scenarios":[#{scenarios.join(",")}],"assertions":{"passed":#{passed},"known_gap":#{known_gap},"failed":0,"unexpected_pass":#{unexpected_pass}},"known_gaps":[#{gaps.join(",")}],"unmeasured":[],"passed":#{unexpected_pass.zero?}}))
  path
end

describe "M9 L181 benchmark harness" do
  it "declares all eighteen scenarios (S5 family / S6d) with N=5 and assertions" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    matrix.size.should eq(18)
    matrix.map { |entry| entry["id"].as_s }.should eq(%w[S1 S2 S3 S4 S5 S5d S5f S5l S5lf S5p S5s S5x S5a S5abi S6 S6d S7 S8])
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
    ids.should eq(%w[S5.exit_zero S5.no_install_output S5.install_root_unchanged S5.cpu_measured S5.rss_measured S5.io_read_measured])
    ids.any? { |id| id.includes?("zero_rpc") || id.includes?("zero_ruby_processes") }.should be_false
  end

  it "declares S5d/S5l L168 default-path gates as pass with CPU/RSS/IO assertions (task-625)" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    s5d = matrix.find { |entry| entry["id"].as_s == "S5d" }.not_nil!
    s5d["assertions"].as_a.map { |entry| entry["id"].as_s }.should eq(%w[S5d.zero_rpc S5d.zero_ruby_processes S5d.cpu_measured S5d.rss_measured S5d.io_read_measured])
    s5d["assertions"].as_a.each do |assertion|
      assertion["expectation"].as_s.should eq(expected_expectation(assertion["id"].as_s))
    end

    s5l = matrix.find { |entry| entry["id"].as_s == "S5l" }.not_nil!
    s5l["assertions"].as_a.map { |entry| entry["id"].as_s }.should eq(%w[S5l.exit_zero S5l.lock_bytes_unchanged S5l.zero_rpc S5l.zero_ruby_processes S5l.cpu_measured S5l.rss_measured S5l.io_read_measured])
    s5l["assertions"].as_a.each do |assertion|
      assertion["expectation"].as_s.should eq(expected_expectation(assertion["id"].as_s))
    end

    s5f = matrix.find { |entry| entry["id"].as_s == "S5f" }.not_nil!
    s5f["assertions"].as_a.each do |assertion|
      assertion["expectation"].as_s.should eq(expected_expectation(assertion["id"].as_s))
    end
  end

  it "declares S3 as the post-task-525 adapter-default exec gate with resource assertions" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    s3 = matrix.find { |entry| entry["id"].as_s == "S3" }.not_nil!
    s3["assertions"].as_a.map { |entry| entry["id"].as_s }.should eq(%w[S3.exit_zero S3.stdout_byte_parity S3.default_exec_uses_adapter S3.wall_ratio_reported S3.cpu_measured S3.rss_measured S3.io_read_measured])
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

  it "declares the expected pass/known_gap matrix (task-637/664: IO is a known gap when collector declares bytes unavailable)" do
    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    matrix.each do |scenario|
      scenario["assertions"].as_a.each do |assertion|
        assertion["expectation"].as_s.should eq(expected_expectation(assertion["id"].as_s))
      end
    end
  end

  it "accepts a report where pass assertions are green and no known_gap remains" do
    path = contract_report("report-contract-ok")
    status, output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_true
    output.includes?("evaluate: PASS").should be_true
    # task-625/task-635: every declared assertion is a pass on non-darwin; on
    # darwin each scenario's IO assertion is a declared known gap instead.
    total = scenario_assertions.values.sum(&.size)
    io_gaps = scenario_assertions.values.sum { |ids| ids.count { |id| id.ends_with?(".io_read_measured") } }
    known_gap_count = io_read_known_gap? ? io_gaps : 0
    output.includes?("passed=#{total - known_gap_count}").should be_true
    output.includes?("known_gap=#{known_gap_count}").should be_true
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

  # task-517: a report that drops any declared assertion must be rejected, even
  # when every remaining assertion is green and the summary still says 82.
  it "exits non-zero when a pass assertion is missing" do
    path = contract_report("report-missing-pass", drop_assertion: "S5.exit_zero")
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("missing assertion: S5.exit_zero").should be_true
  end

  it "exits non-zero when a pass assertion is missing (resource assertion)" do
    path = contract_report("report-missing-resource", drop_assertion: "S5d.cpu_measured")
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("missing assertion: S5d.cpu_measured").should be_true
  end

  # task-517: editing the report's own summary block must not buy a pass.
  it "exits non-zero when the summary block overstates passed" do
    path = contract_report("report-summary-lie", summary_passed: 999)
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("report summary mismatch").should be_true
    total = scenario_assertions.values.sum(&.size)
    io_gaps = scenario_assertions.values.sum { |ids| ids.count { |id| id.ends_with?(".io_read_measured") } }
    recomputed_passed = total - (io_read_known_gap? ? io_gaps : 0)
    error.includes?("passed=999 recomputed=#{recomputed_passed}").should be_true
  end

  it "exits non-zero when the top-level passed flag lies about a red assertion" do
    path = contract_report("report-top-pass-lie", failing_pass: "S7.checksum_rejected", top_passed: true)
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("report summary mismatch").should be_true
    error.includes?("passed=true recomputed=false").should be_true
  end

  # task-635: on darwin the matrix declares one IO known gap per scenario, so an
  # empty known_gaps array is a mismatch there; elsewhere the report is accepted.
  it "cross-checks the top-level known_gaps array against the declared matrix" do
    path = contract_report("report-gaps-dropped", drop_known_gaps: true)
    status, output, error = run_benchmark(["--evaluate", path])
    if io_read_known_gap?
      status.success?.should be_false
      error.includes?("report summary mismatch").should be_true
    else
      status.success?.should be_true
      output.includes?("evaluate: PASS").should be_true
      error.should eq("")
    end
  end

  # task-517: an assertion that the matrix never declared must be rejected, even
  # though it is green and the summary is consistent with the declared ones.
  it "exits non-zero when an undeclared assertion appears" do
    path = contract_report("report-extra-assertion", extra_pass: "S5.invented")
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    status.exit_code.should eq(1)
    error.includes?("undeclared assertion: S5.invented").should be_true
  end

  # task-647: the L181 sentence also asks for the plugin/source edges, which the
  # fast path can only ever miss (plugin root non-empty, non-remote source), and
  # for the hit-vs-compat equivalence the old S5 never measured.
  it "declares S5p/S5s boundary misses and S5a hit-vs-compat equivalence (task-647)" do
    status, output, _error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true

    matrix = JSON.parse(output).as_a
    {
      "S5p" => %w[S5p.exit_zero S5p.miss_plugin_index S5p.no_ruby_hit S5p.exit_codes_equal S5p.stdout_equal S5p.stderr_equal S5p.spec_deps_equal S5p.tree_equal S5p.lock_unchanged S5p.compat_exit_zero S5p.cpu_measured S5p.rss_measured S5p.io_read_measured],
      "S5s" => %w[S5s.exit_zero S5s.miss_sources S5s.no_ruby_hit S5s.exit_codes_equal S5s.stdout_equal S5s.stderr_equal S5s.spec_deps_equal S5s.tree_equal S5s.lock_unchanged S5s.compat_exit_zero S5s.cpu_measured S5s.rss_measured S5s.io_read_measured],
      "S5a" => %w[S5a.exit_codes_equal S5a.stdout_equal S5a.stderr_equal S5a.spec_deps_equal S5a.spec_deps_nonempty S5a.tree_equal S5a.lock_unchanged S5a.hit_observed S5a.hit_zero_bridge S5a.compat_exit_zero S5a.cpu_measured S5a.rss_measured S5a.io_read_measured],
    }.each do |scenario_id, expected|
      entry = matrix.find { |item| item["id"].as_s == scenario_id }.not_nil!
      entry["n"].as_i.should eq(5)
      entry["assertions"].as_a.map { |assertion| assertion["id"].as_s }.should eq(expected)
      entry["assertions"].as_a.each do |assertion|
        assertion["expectation"].as_s.should eq(expected_expectation(assertion["id"].as_s))
      end
    end
  end

  # task-713: S5x is the combined miss the L168 ③ note asks about: plugin tree,
  # path source and native gem in one directory, with the same parity axes as
  # the single-boundary scenarios plus a non-empty spec-dependency assertion.
  it "declares S5x combined plugin/source/native boundary miss (task-713)" do
    status, output, _error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true

    matrix = JSON.parse(output).as_a
    entry = matrix.find { |item| item["id"].as_s == "S5x" }.not_nil!
    expected = %w[S5x.exit_zero S5x.miss_plugin_source S5x.native_extension_seeded S5x.no_ruby_hit S5x.exit_codes_equal S5x.stdout_equal S5x.stderr_equal S5x.spec_deps_equal S5x.spec_deps_nonempty S5x.tree_equal S5x.lock_unchanged S5x.compat_exit_zero S5x.cpu_measured S5x.rss_measured S5x.io_read_measured]
    entry["n"].as_i.should eq(5)
    entry["assertions"].as_a.map { |assertion| assertion["id"].as_s }.should eq(expected)
    entry["assertions"].as_a.each do |assertion|
      assertion["expectation"].as_s.should eq(expected_expectation(assertion["id"].as_s))
    end
  end

  # task-715: S5x's miss attribution must distinguish the blocking gate reason
  # from the record-mint diagnostic printed on the same stderr. fast_path_report
  # parses the two line kinds separately; a record-only stderr has no blocking
  # reason, so the old "any of plugin-index/sources/record" scan cannot pass it.
  it "distinguishes blocking fast-path misses from record-mint diagnostics (task-715)" do
    status, output, error = run_benchmark_ruby(<<-RUBY)
      require File.expand_path("script/bench_m9.rb", Dir.pwd)
      runner = BenchM9::Runner.allocate
      nl = 10.chr
      combined = runner.send(:fast_path_report,
        "fast-path: install miss (plugin-index)" + nl +
        "fast-path: install record miss (fingerprint-Unknown)" + nl)
      unless combined["blocking_reasons"] == ["plugin-index"]
        raise "blocking reasons: " + combined["blocking_reasons"].inspect
      end
      unless combined["record_miss_reasons"] == ["fingerprint-Unknown"]
        raise "record reasons: " + combined["record_miss_reasons"].inspect
      end
      unless combined["sequence"] == ["miss:plugin-index", "record:fingerprint-Unknown"]
        raise "sequence: " + combined["sequence"].inspect
      end
      raise "unexpected hit" if combined["hit"]

      record_only = runner.send(:fast_path_report, "fast-path: install record miss (fingerprint-Unknown)" + nl)
      unless record_only["blocking_reasons"].empty?
        raise "record-only stderr produced a blocking reason: " + record_only["blocking_reasons"].inspect
      end
      unless record_only["sequence"] == ["record:fingerprint-Unknown"]
        raise "record-only sequence: " + record_only["sequence"].inspect
      end

      sources = runner.send(:fast_path_report, "fast-path: install miss (sources)" + nl)
      raise "sources not parsed: " + sources["blocking_reasons"].inspect unless sources["blocking_reasons"] == ["sources"]

      hit = runner.send(:fast_path_report, "fast-path: install hit (digest=abc)" + nl)
      raise "hit not parsed" unless hit["hit"] && hit["blocking_reasons"].empty?
      puts "ok"
    RUBY
    error.to_s.should eq("")
    status.success?.should be_true
    output.to_s.strip.should eq("ok")
  end

  it "accepts --bundler-ref VERSION and documents the 2.7.2 profile (task-647)" do
    status, output, error = run_benchmark(["--bundler-ref", "2.7.2", "--list-scenarios"])
    status.success?.should be_true
    error.should eq("")
    JSON.parse(output).as_a.map { |entry| entry["id"].as_s }.should eq(
      %w[S1 S2 S3 S4 S5 S5d S5f S5l S5lf S5p S5s S5x S5a S5abi S6 S6d S7 S8]
    )

    status, help, error = run_benchmark(["--help"])
    status.success?.should be_true
    error.should eq("")
    help.includes?("--bundler-ref VERSION").should be_true
    help.includes?("default 4.0.24").should be_true
  end

  # task-647: the two pure helpers behind S5a and --bundler-ref are Ruby
  # functions; require the script (main is guarded) and assert their contract.
  it "normalizes compat stdout and maps --bundler-ref to profile selectors (task-647)" do
    status, output, error = run_benchmark_ruby(<<-RUBY)
      require File.expand_path("script/bench_m9.rb", Dir.pwd)
      nl = 10.chr
      summary = ["Bundle complete! 1 Gemfile dependency, 1 gem now installed.",
                 "",
                 "Bundled gems are installed into `./vendor/bundle`"]
      sample = ["bridge: procs=1 rpc=2",
                "fast-path: install hit (digest=abc)",
                "log=/tmp/app/.celerite-cache/fast-path.log",
                *summary].join(nl) + nl
      want = summary.join(nl) + nl
      got = BenchM9.normalize_compat_stdout(sample)
      raise "normalize mismatch: " + got.inspect unless got == want
      stderr_sample = ["bridge: procs=0 rpc=0",
                       "fast-path: install hit (digest=abc)",
                       "fast-path: lock load miss (no-record /tmp/app/.celerite-cache/x.json)",
                       "warning: kept"].join(nl) + nl
      stderr_want = "warning: kept" + nl
      unless BenchM9.normalize_compat_stderr(stderr_sample) == stderr_want
        raise "stderr normalize mismatch: " + BenchM9.normalize_compat_stderr(stderr_sample).inspect
      end
      raise "2.7.2 profile not detected" unless BenchM9.two_seven_profile?("2.7.2")
      raise "2.7 profile not detected" unless BenchM9.two_seven_profile?("2.7")
      raise "default mistaken for 2.7" if BenchM9.two_seven_profile?("4.0.24")
      reason = BenchM9.profile_known_gap_reason("S5d.zero_rpc", "2.7.2")
      unless reason == "2.7 lock has no CHECKSUMS: fast path fails closed by design"
        raise "missing profile reason: " + reason.inspect
      end
      raise "default profile leaked a reason" unless BenchM9.profile_known_gap_reason("S5d.zero_rpc", "4.0.24").nil?
      raise "default bundler ref changed" unless BenchM9::DEFAULT_BUNDLER_REF == "4.0.24"
      raise "default env not empty" unless BenchM9.bundler_ref_env(BenchM9::DEFAULT_BUNDLER_REF) == {}
      env = BenchM9.bundler_ref_env("2.7.2")
      unless env["CELERITE_REFERENCE_BUNDLER_VERSION"] == "2.7.2"
        raise "missing reference version: " + env.inspect
      end
      unless env["CELERITE_PROFILE_BUNDLER_VERSION"] == "2.7.2"
        raise "missing profile selector: " + env.inspect
      end
      other = BenchM9.bundler_ref_env("9.9.9")
      raise "unexpected keys: " + other.keys.inspect unless other.keys == ["CELERITE_REFERENCE_BUNDLER_VERSION"]
      raise "parse mismatch" unless BenchM9.parse_bundler_ref("2.7.2") == "2.7.2"
      begin
        BenchM9.parse_bundler_ref(nil)
        raise "nil accepted"
      rescue ArgumentError
      end
      puts "ok"
      RUBY
    status.success?.should be_true
    output.to_s.strip.should eq("ok")
    error.to_s.should eq("")
  end

  # task-694: the macOS MacCollector measures wall_s/cpu_total_s/rss_peak_kb
  # and declares cpu_user_s/cpu_system_s/read_bytes/write_bytes unavailable,
  # so the macOS leg requires exactly the measurable total. Pin the pure
  # missing_required_metrics contract over a macOS-shaped report.
  it "treats cpu_total_s as the measured CPU metric for --require-measured (task-694)" do
    status, output, error = run_benchmark_ruby(<<-RUBY)
      require File.expand_path("script/bench_m9.rb", Dir.pwd)
      report = { "scenarios" => [{ "samples" => [{
        "wall_s" => 0.1, "cpu_total_s" => 0.05, "rss_peak_kb" => 1024,
        "cpu_user_s" => nil, "cpu_system_s" => nil,
        "read_bytes" => nil, "write_bytes" => nil,
      }] }] }
      missing = BenchM9.missing_required_metrics(report, %w[wall_s cpu_total_s rss_peak_kb])
      raise "measurable macOS metrics wrongly missing: " + missing.inspect unless missing.empty?
      split_missing = BenchM9.missing_required_metrics(report, %w[cpu_user_s cpu_system_s])
      unless split_missing == %w[cpu_user_s cpu_system_s]
        raise "nil split metrics wrongly satisfied: " + split_missing.inspect
      end
      puts "ok"
      RUBY
    status.success?.should be_true
    output.to_s.strip.should eq("ok")
    error.to_s.should eq("")
  end

  # task-690: S7.failure_cleanup must see residue in either installed place,
  # not only the gem file installed_hello reads. The pure BenchM9.hello_residue
  # check and the Runner's hello_residue_clean? helper are exercised in a
  # throwaway Ruby process over four staged states in Dir.mktmpdir.
  it "detects hello gem and spec residue in four staging states (task-690)" do
    status, output, error = run_benchmark_ruby(<<-RUBY)
      require File.expand_path("script/bench_m9.rb", Dir.pwd)
      require "tmpdir"
      require "fileutils"
      abi = "3.4.0"
      runner = BenchM9::Runner.allocate
      runner.instance_variable_set(:@manifest, { "ruby_abi" => abi })
      clean = ->(dir) { runner.send(:hello_residue_clean?, dir) }
      Dir.mktmpdir do |dir|
        residue = BenchM9.hello_residue(dir, abi)
        unless residue == { "gem_file" => false, "spec_file" => false }
          raise "empty residue mismatch: " + residue.inspect
        end
        raise "empty dir not clean" unless clean.call(dir)
        spec_path = File.join(dir, "vendor", "bundle", "ruby", abi, "specifications", "hello-1.0.0.gemspec")
        FileUtils.mkdir_p(File.dirname(spec_path))
        File.write(spec_path, "# stub\\n")
        residue = BenchM9.hello_residue(dir, abi)
        unless residue == { "gem_file" => false, "spec_file" => true }
          raise "spec-only residue mismatch: " + residue.inspect
        end
        raise "spec-only residue mistaken clean" if clean.call(dir)
        FileUtils.rm(spec_path)
        gem_path = File.join(dir, "vendor", "bundle", "ruby", abi, "gems", "hello-1.0.0", "lib", "hello.rb")
        FileUtils.mkdir_p(File.dirname(gem_path))
        File.write(gem_path, "# stub\\n")
        residue = BenchM9.hello_residue(dir, abi)
        unless residue == { "gem_file" => true, "spec_file" => false }
          raise "gem-only residue mismatch: " + residue.inspect
        end
        raise "gem-only residue mistaken clean" if clean.call(dir)
        File.write(spec_path, "# stub\\n")
        residue = BenchM9.hello_residue(dir, abi)
        unless residue == { "gem_file" => true, "spec_file" => true }
          raise "both residue mismatch: " + residue.inspect
        end
        raise "both residue mistaken clean" if clean.call(dir)
      end
      puts "ok"
      RUBY
    status.success?.should be_true
    output.to_s.strip.should eq("ok")
    error.to_s.should eq("")
  end

  # task-652: --bundler-ref 2.7 must turn exactly the eight documented
  # assertions into known_gap with a fixed reason, and must not touch the
  # default profile's matrix.
  it "declares the 2.7 profile known gaps with fixed reasons (task-652)" do
    status, output, error = run_benchmark(["--bundler-ref", "2.7.2", "--list-scenarios"])
    status.success?.should be_true
    error.should eq("")

    matrix = JSON.parse(output).as_a
    gaps = {} of String => String
    matrix.each do |scenario|
      scenario["assertions"].as_a.each do |assertion|
        case assertion["expectation"].as_s
        when "known_gap"
          gaps[assertion["id"].as_s] = assertion["reason"].as_s
        when "pass"
          assertion["reason"].as_s?.should be_nil
        end
      end
    end
    gaps.should eq(profile_272_known_gaps)

    status, output, error = run_benchmark(["--list-scenarios"])
    status.success?.should be_true
    error.should eq("")
    unless io_read_known_gap?
      JSON.parse(output).as_a.each do |scenario|
        scenario["assertions"].as_a.each do |assertion|
          assertion["expectation"].as_s.should eq("pass")
          assertion["reason"].as_s?.should be_nil
        end
      end
    end
  end

  # task-652: a 2.7 report is re-evaluated with the profile matrix from its own
  # host.bundler_ref; dropping a reason or an unexpectedly green gap still fails.
  it "evaluates a 2.7 report against the profile matrix (task-652)" do
    path = profile_272_report("report-272-ok")
    status, output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_true
    output.includes?("evaluate: PASS").should be_true
    output.includes?("known_gap=#{profile_272_known_gaps.size}").should be_true
    error.should eq("")

    path = profile_272_report("report-272-missing-reason", omit_reason: "S5f.zero_rpc")
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    error.includes?("known_gap reason mismatch: S5f.zero_rpc").should be_true

    path = profile_272_report("report-272-green-gap", green_gap: "S5d.zero_rpc")
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    error.includes?("known gap unexpectedly passed").should be_true
  end

  # task-664: a collector that never observed the root process must report a
  # collector failure (not an assertion failure / not a silent pass).
  it "marks collector_failed samples as evaluate FAIL with collector reason" do
    path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "collector-failed.json")
    FileUtils.mkdir_p(File.dirname(path))
    sample = %({"wall_s":1.0,"cpu_total_s":null,"cpu_user_s":null,"cpu_system_s":null,"rss_peak_kb":null,"read_bytes":null,"write_bytes":null,"process_count":null,"ruby_process_count":null,"collector":"macos-ps-sampling","collector_status":"failed","collector_failed":true,"unmeasured":[{"metric":"cpu_total_s","reason":"macOS ps sampler never observed the root process tree"}],"capabilities":[{"metric":"cpu_total_s","status":"capability_unavailable","reason":"macOS ps sampler never observed the root process tree"}]})
    scenarios = scenario_assertions.map do |sid, ids|
      entries = ids.map do |id|
        %({"id":"#{id}","expectation":"pass","pass":true,"detail":"injected"})
      end
      %({"id":"#{sid}","samples":[#{sample}],"assertions":[#{entries.join(",")}]})
    end
    File.write(path, %({"format":"celerite.bench-m9/1","host":{"collector":"macos-ps-sampling","collector_coverage":"sampled ps process tree lower bound at 50 ms; short-lived processes may be missed; ps reports combined CPU time; IO byte counters unavailable on macOS","collector_status":"failed"},"scenarios":[#{scenarios.join(",")}],"assertions":{"passed":#{scenario_assertions.values.sum(&.size)},"known_gap":0,"failed":0,"unexpected_pass":0},"known_gaps":[],"collector_failures":[{"scenario":"S1","collector":"macos-ps-sampling","detail":"collector failed: cpu_total_s: macOS ps sampler never observed the root process tree"}],"unmeasured":[],"passed":true}))
    status, _output, error = run_benchmark(["--evaluate", path])
    status.success?.should be_false
    error.should contain("collector failed")
    error.should contain("cpu_total_s")
    error.should_not contain("assertion failed")
  end

  # task-664: --require-measured makes the missing-metric contract explicit.
  it "fails --require-measured when a required metric is never measured" do
    path = contract_report("require-measured-missing")
    status, _output, error = run_benchmark(["--require-measured", "cpu_total_s", "--evaluate", path])
    status.success?.should be_false
    error.should contain("missing required measured metrics")
    error.should contain("cpu_total_s")
  end

  it "passes --require-measured when a required metric is measured in at least one sample" do
    path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "require-measured-ok.json")
    FileUtils.mkdir_p(File.dirname(path))
    # Build a minimal but fully-valid 18-scenario report with one numeric cpu_total_s.
    sample = %({"wall_s":1.0,"cpu_total_s":0.1,"cpu_user_s":0.05,"cpu_system_s":0.05,"rss_peak_kb":1024,"read_bytes":10,"write_bytes":10,"process_count":1,"ruby_process_count":0})
    scenarios = scenario_assertions.map do |sid, ids|
      entries = ids.map { |id| %({"id":"#{id}","expectation":"pass","pass":true,"detail":"ok"}) }
      %({"id":"#{sid}","samples":[#{sample}],"assertions":[#{entries.join(",")}]})
    end
    File.write(path, %({"format":"celerite.bench-m9/1","host":{"collector":"test","collector_coverage":"test","collector_status":"ok"},"scenarios":[#{scenarios.join(",")}],"assertions":{"passed":#{scenario_assertions.values.sum(&.size)},"known_gap":0,"failed":0,"unexpected_pass":0},"known_gaps":[],"collector_failures":[],"unmeasured":[],"passed":true}))
    status, output, error = run_benchmark(["--require-measured", "cpu_total_s", "--evaluate", path])
    status.success?.should be_true
    output.should contain("evaluate: PASS")
    error.should eq("")
  end

  # task-707: the bench tree snapshot must carry permission bits: each file
  # record gains "mode" (File.stat & 0o7777), a new mode_digest is built like
  # mtime_digest, and tree_size_sha_map folds the mode into its value so the
  # existing S5p/S5s/S5a/S6d tree_equal assertions also compare permissions.
  # The content digest and mtime_digest algorithms must stay byte-identical.
  it "records file modes in the tree snapshot, mode_digest and size:sha map (task-707)" do
    status, output, error = run_benchmark_ruby(<<-RUBY)
      require File.expand_path("script/bench_m9.rb", Dir.pwd)
      require "tmpdir"
      require "fileutils"
      require "digest"
      runner = BenchM9::Runner.allocate
      Dir.mktmpdir do |dir|
        root = File.join(dir, "tree")
        FileUtils.mkdir_p(File.join(root, "lib"))
        File.write(File.join(root, "lib", "a.rb"), "a")
        File.write(File.join(root, "lib", "b.sh"), "b")
        snap = runner.send(:tree_snapshot, root)
        record = snap["files"]["lib/a.rb"]
        raise "file record missing mode: " + record.inspect unless record["mode"].is_a?(Integer)
        unless record["mode"] == File.stat(File.join(root, "lib", "a.rb")).mode & 0o7777
          raise "mode not masked to 0o7777: " + record["mode"].to_s(8)
        end
        expected_modes = snap["files"].keys.sort.map { |path| path + 0.chr + snap["files"][path]["mode"].to_s }.join(10.chr)
        unless snap["mode_digest"] == Digest::SHA256.hexdigest(expected_modes)
          raise "mode_digest mismatch: " + snap["mode_digest"].inspect
        end
        expected_mtimes = snap["files"].keys.sort.map { |path| path + 0.chr + snap["files"][path]["mtime"].to_s }.join(10.chr)
        unless snap["mtime_digest"] == Digest::SHA256.hexdigest(expected_mtimes)
          raise "mtime_digest algorithm changed: " + snap["mtime_digest"].inspect
        end
        expected_content = snap["files"].keys.sort.map { |path| path + 0.chr + snap["files"][path]["sha256"] + 0.chr }.join
        unless snap["digest"] == Digest::SHA256.hexdigest(expected_content)
          raise "content digest algorithm changed: " + snap["digest"].inspect
        end
        mapped = runner.send(:tree_size_sha_map, snap)
        parts = mapped["lib/a.rb"].split(":")
        unless parts.length == 3 && parts[0] == record["bytes"].to_s && parts[1] == record["sha256"] && parts[2] == record["mode"].to_s
          raise "size:sha map lacks mode: " + mapped.inspect
        end
        puts "ok"
      end
    RUBY
    status.success?.should be_true
    output.to_s.strip.should eq("ok")
    error.to_s.should eq("")
  end

  # task-707: tree_equal must go red on a permission-only change, while the
  # unchanged content/mtime digests prove mode was added as a separate axis.
  # Windows split: Ruby/Crystal chmod only maps the read-only bit, so absolute
  # POSIX modes are asserted on POSIX only; on Windows the read-only bit is
  # asserted and the absolute mode is recorded as a capability gap. Relative
  # parity (two trees on the same machine) is enforced on every OS.
  it "flags mode-only tree changes and asserts absolute modes on POSIX only (task-707)" do
    status, output, error = run_benchmark_ruby(<<-RUBY)
      require File.expand_path("script/bench_m9.rb", Dir.pwd)
      require "tmpdir"
      require "fileutils"
      runner = BenchM9::Runner.allocate
      Dir.mktmpdir do |dir|
        measured = File.join(dir, "measured")
        compat = File.join(dir, "compat")
        [measured, compat].each do |root|
          FileUtils.mkdir_p(File.join(root, "gems", "hello-1.0.0", "lib"))
          File.write(File.join(root, "gems", "hello-1.0.0", "lib", "hello.rb"), "hello")
        end
        before = runner.send(:tree_snapshot, measured)
        parity = runner.send(:tree_snapshot, compat)
        diff = runner.send(:tree_content_diff, runner.send(:tree_size_sha_map, before), runner.send(:tree_size_sha_map, parity))
        raise "identical trees not equal: " + diff.inspect unless diff.empty?

        path = File.join(measured, "gems", "hello-1.0.0", "lib", "hello.rb")
        original = File.stat(path).mode & 0o7777
        begin
          target = original == 0o444 ? 0o644 : 0o444
          File.chmod(target, path)
          actual = File.stat(path).mode & 0o7777
          raise "chmod did not change mode: " + original.to_s(8) if actual == original
          after = runner.send(:tree_snapshot, measured)
          raise "content digest folded mode" unless after["digest"] == before["digest"]
          raise "mtime digest folded mode" unless after["mtime_digest"] == before["mtime_digest"]
          raise "mode digest ignored mode" if after["mode_digest"] == before["mode_digest"]
          tampered = runner.send(:tree_content_diff, runner.send(:tree_size_sha_map, before), runner.send(:tree_size_sha_map, after))
          raise "tree_equal did not go red: " + tampered.inspect unless tampered == ["gems/hello-1.0.0/lib/hello.rb"]
        ensure
          File.chmod(original, path)
        end

        exec = File.join(dir, "exec.sh")
        File.write(exec, "#!/bin/sh")
        begin
          if RbConfig::CONFIG["host_os"].match?(/mswin|mingw|cygwin/)
            File.chmod(0o755, exec)
            raise "windows unexpectedly represented 0755" if (File.stat(exec).mode & 0o7777) == 0o755
            File.chmod(0o444, exec)
            raise "windows read-only bit not mapped" unless (File.stat(exec).mode & 0o222) == 0
            puts "ok (windows: absolute POSIX mode is a capability gap; read-only bit asserted)"
          else
            [0o755, 0o644, 0o444].each do |want|
              File.chmod(want, exec)
              got = File.stat(exec).mode & 0o7777
              raise "chmod " + want.to_s(8) + " read back " + got.to_s(8) unless got == want
            end
            puts "ok"
          end
        ensure
          File.chmod(0o644, exec)
        end
      end
    RUBY
    status.success?.should be_true
    output.to_s.strip.should start_with("ok")
    error.to_s.should eq("")
  end

  # task-729/task-23: --evaluate keeps its own exit code separate from the
  # gate's. Three cases pin the split: (a1) a warn-tier wall regression is
  # REPORT-ONLY and still exits 0 with a ::warning::, (a2) a hard violation
  # (here the coverage rule) exits non-zero and names itself, (a3) a >hard
  # wall regression exits 0 but prints REGRESSION_SUSPECT, proving the demotion
  # is reported, not silent. The fixtures need fast-path samples (rule e) and
  # wall medians on both sides (rule c); contract_report carries neither, so
  # they are injected here.
  it "exits zero on gate warnings and non-zero on gate violations under --evaluate (task-729)" do
    fast_path_ids = %w[S5d S5f S5l S5lf S5a S6d]
    inject = ->(name : String, s1_wall : Float64) do
      report = JSON.parse(File.read(contract_report(name)))
      report["scenarios"].as_a.each do |scenario|
        scenario_id = scenario["id"].as_s
        wall = scenario_id == "S1" ? s1_wall : 1.0
        original_stats_keys = scenario["stats"]?.try(&.as_h.try(&.keys)) || [] of String
        stats = scenario["stats"]?.try(&.as_h) || {} of String => JSON::Any
        wall_obj = stats["wall_s"]?.try(&.as_h) || {} of String => JSON::Any
        wall_obj["median"] = JSON.parse(wall.to_json)
        stats["wall_s"] = JSON.parse(wall_obj.to_json)
        scenario.as_h["stats"] = JSON.parse(stats.to_json)
        unless (original_stats_keys - stats.keys).empty?
          raise "inject dropped fixture stats keys: #{(original_stats_keys - stats.keys).join(", ")}"
        end
        if fast_path_ids.includes?(scenario_id)
          # Merge into the fixture's own sample instead of replacing it: the
          # fixture carries the host-dependent assertions (on Linux/macOS
          # io_read is a declared known_gap), and a sample without the matching
          # capability declaration makes --evaluate expect "pass" and report an
          # expectation mismatch (script/bench_m9.rb:1254-1270 switches to
          # per-sample capabilities whenever samples is present).
          samples = scenario["samples"]?.try(&.as_a) || [] of JSON::Any
          sample = samples.first?.try(&.as_h) || JSON.parse(%({"exit_code":0})).as_h
          sample["exit_code"] = JSON.parse("0")
          sample["bridge"] = JSON.parse(%({"rpc":0,"procs":0}))
          unless %w[S5a S6d].includes?(scenario_id)
            sample["fast_path"] = JSON.parse(%({"hit":true}))
          end
          # The fixture declares S*.io_read_measured as known_gap on POSIX; the
          # injected sample has to carry the same capability declaration for
          # --evaluate to derive that expectation from it.
          sample["capabilities"] = JSON.parse(%([{"metric":"read_bytes","status":"capability_unavailable"}])) if io_read_known_gap?
          scenario.as_h["samples"] = JSON.parse("[#{sample.to_json}]")
          # The gate derives the known_gap reason from the sample capability
          # (script/bench_m9.rb:1268-1270), not from the fixture's fixed host
          # reason, so the POSIX fixture has to carry the capability-derived
          # wording or --evaluate reports a reason mismatch.
          if io_read_known_gap?
            scenario.as_h["assertions"].as_a.each do |assertion|
              next unless assertion["id"].as_s.ends_with?(".io_read_measured")

              assertion.as_h["expectation"] = JSON.parse(%("known_gap"))
              assertion.as_h["reason"] = JSON.parse(%("byte-level IO counters unavailable: read_bytes"))
            end
          end
        end
      end
      report.as_h["contract"] = JSON.parse(%({"satisfied":true,"violations":[]}))
      path = File.join(benchmark_root, ".tmp-scratch", "m9-spec", "#{name}.json")
      File.write(path, report.to_json)
      path
    end

    baseline = inject.call("task729-gate-baseline", 1.0)

    # a1: 1.5x wall is only a warning; the gate must stay green.
    warn_report = inject.call("task729-gate-warn", 1.5)
    status, output, error = run_benchmark(["--evaluate", warn_report, "--gate", baseline])
    status.success?.should(be_true, error)
    output.should contain("evaluate: PASS")
    output.should contain("::warning::gate S1.wall_s")
    output.should contain("gate: PASS")
    output.should_not contain("gate: FAIL")
    # The gate writes its report to stdout (script/bench_m9.rb run_gate); only
    # parse/ENOENT failures use stderr, so the assertions read `output`.

    # a2: dropping S1 from the report is a hard coverage violation -> exit 1.
    fail_report = inject.call("task729-gate-fail", 1.0)
    fail_document = JSON.parse(File.read(fail_report))
    fail_document["scenarios"].as_a.reject! { |scenario| scenario["id"].as_s == "S1" }
    File.write(fail_report, fail_document.to_json)
    status, output, error = run_benchmark(["--evaluate", fail_report, "--gate", baseline])
    status.success?.should be_false
    output.should contain("gate coverage: FAIL")
    output.should contain("missing scenario S1")
    output.should contain("gate: FAIL")
    output.should_not contain("::warning::gate S1.wall_s")

    # a3: 3.0x wall is above the hard threshold, hence REPORT-ONLY under
    # task-23: exit stays 0 but the suspect line proves it was not silent.
    suspect_report = inject.call("task729-gate-suspect", 3.0)
    status, output, error = run_benchmark(["--evaluate", suspect_report, "--gate", baseline])
    status.success?.should(be_true, error)
    output.should contain("gate wall: REPORT-ONLY")
    output.should contain("REGRESSION_SUSPECT")
    output.should contain("gate: PASS")
    output.should_not contain("gate: FAIL")
  end
end
