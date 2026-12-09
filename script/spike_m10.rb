#!/usr/bin/env ruby
# frozen_string_literal: true

# M10 M1-M5 measurement spike skeleton (task-719).
#
# Layer definitions are taken verbatim from
# docs/roadmap-evidence/M10-decision.md:57-61; this script does not change
# them. Only M1 (the four-layer Ruby startup baseline) is runnable in this
# slice. M2-M5 are declared with their documented inputs, metrics and owners
# so later slices (T3/T4) fill in the measurement instead of redefining it.
#
# M2/M3 timing for later slices comes from the opt-in bridge trace in
# src/celerite/bridge/client.cr (`CELERITE_BRIDGE_TRACE=1` writes one
# `celerite-trace: <op> <elapsed_ms>` line per RPC to stderr). This skeleton
# does not consume it yet.
#
# The collector is reused from script/bench_m9.rb (its CLI entry is guarded by
# `$PROGRAM_NAME == __FILE__`, so requiring it runs nothing): Win32 process-tree
# sampling on Windows, /proc on Linux, ps on macOS, null elsewhere. A metric the
# host cannot sample stays nil ("unmeasured"); zero is never fabricated.

require "fileutils"
require "json"
require "rbconfig"
require "time"

require_relative "bench_m9"

module SpikeM10
  FORMAT = "celerite.spike-m10/1"
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_RUNS = 5
  MIN_RUNS = 5
  DEFAULT_WARMUP = 1
  DEFAULT_SAMPLE_MS = BenchM9::DEFAULT_SAMPLE_MS
  DEFAULT_TIMEOUT_S = 120
  DEFAULT_ARTIFACT_DIR = File.expand_path("../.tmp-scratch/spike-m10", __dir__)
  LAYER_IDS = %w[M1 M2 M3 M4 M5].freeze
  MEDIAN_METRICS = %w[wall_s cpu_user_s cpu_system_s rss_peak_kb read_bytes write_bytes].freeze

  # M1: M10-decision.md:57, four commands verbatim. `argv` is how the shell
  # form is handed to Process.spawn on each host; `documented` stays the
  # original text so a report never hides what was actually asked for.
  M1_LAYERS = [
    {
      id: "L1",
      documented: "ruby -e 'p 1'",
      argv: ->(_context) { ["ruby", "-e", "p 1"] },
    },
    {
      id: "L2",
      documented: "ruby -r assets/runtime/setup.rb -e 'p 1'",
      argv: ->(_context) { ["ruby", "-r", "assets/runtime/setup.rb", "-e", "p 1"] },
    },
    {
      id: "L3",
      documented: "ruby -rbundler/setup -e 'p 1'",
      argv: ->(_context) { ["ruby", "-rbundler/setup", "-e", "p 1"] },
    },
    {
      id: "L4",
      documented: "bin/celerite exec ruby -e 'p 1'",
      argv: ->(context) { [context[:celerite], "exec", "ruby", "-e", "p 1"] },
    },
  ].freeze

  # M2-M5: definitions quoted from M10-decision.md:58-61. `status` is always
  # reported as not_implemented in this slice, with the owning slice named.
  LAYER_PLANS = {
    "M2" => {
      "name" => "spawn decomposition",
      "definition" => "M10-decision.md:58: process start -> first bridge RPC return, covering Ruby startup, bundler/setup load and handshake; the three forms are celerite exec, S5 and S5f.",
      "owner" => "T3",
      "metrics" => %w[spawn_ms first_rpc_ms handshake_ms],
      "inputs" => ["M1", "CELERITE_BRIDGE_TRACE"],
      "note" => "task-704 correction: after task-622 S5/S5f default shapes perform 0 RPC, so their first-RPC wait does not exist; the three forms need re-derivation before measuring.",
    },
    "M3" => {
      "name" => "RPC decomposition",
      "definition" => "M10-decision.md:59: per-RPC elapsed time and request/response bytes for the 9 no-change-install RPCs (plugin_gemfile_eval x1, evaluate_gemfile x1, ruby_environment x1, bundler_cache_file x1, installed_specs x1, exec_plugin_hook x4 per docs/roadmap-evidence/M8-batch-protocol.md:77).",
      "owner" => "T3",
      "metrics" => %w[op elapsed_ms request_bytes response_bytes],
      "inputs" => ["CELERITE_BRIDGE_TRACE"],
      "note" => "The 9-RPC composition is inferred, not measured; a second recorded composition exists (task-488). The trace supplies op and elapsed_ms; byte fields would extend the trace line in a later slice.",
    },
    "M4" => {
      "name" => "phase decomposition",
      "definition" => "M10-decision.md:60: split wall into seven stages with absolute values and shares.",
      "owner" => "T4",
      "stages" => [
        "harness and process start",
        "Gemfile evaluation / fingerprint",
        "candidate fetch",
        "resolution",
        "install plan",
        "bridge handshake",
        "I/O writes",
      ],
      "inputs" => ["M1", "M2", "M3"],
      "note" => "M2 covers stages 1 and 6; M3 covers the wire time of stages 2-4; the Crystal-side remainder is the residual wall - sum(required).",
    },
    "M5" => {
      "name" => "upper-bound computation",
      "definition" => "M10-decision.md:61: (spawn + handshake) / wall; the ratio is an upper bound on embedding benefit and only counts when measured under the same conditions as M1-M4.",
      "owner" => "T4",
      "formula" => "(spawn + handshake) / wall",
      "inputs" => ["M1", "M2", "M4"],
      "threshold" => {
        "status" => "pending adjudication",
        "note" => "M10-decision.md:77 states no threshold; task-704 proposed ratio >= 0.3 and absolute >= 100 ms, which needs the lead's decision before a pass/fail can be emitted.",
      },
    },
  }.freeze

  def self.now_monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def self.parse(argv)
    options = {
      layers: ["M1"],
      runs: DEFAULT_RUNS,
      warmup: DEFAULT_WARMUP,
      format: "table",
      output: nil,
      artifact_dir: DEFAULT_ARTIFACT_DIR,
      sample_ms: DEFAULT_SAMPLE_MS,
      timeout_s: DEFAULT_TIMEOUT_S,
      workdir: ROOT,
      original_argv: argv.dup,
    }
    until argv.empty?
      argument = argv.shift
      case argument
      when "--help", "-h"
        puts help_text
        return nil
      when "--layer", "--layers"
        raw = argv.shift.to_s
        layers = raw.split(",").map { |entry| entry.strip.upcase }.reject(&:empty?)
        if layers.empty? || !layers.all? { |entry| LAYER_IDS.include?(entry) }
          raise ArgumentError, "--layer accepts a comma-separated subset of #{LAYER_IDS.join(", ")}"
        end
        options[:layers] = layers
      when "--runs"
        options[:runs] = Integer(argv.shift)
      when "--warmup"
        options[:warmup] = Integer(argv.shift)
      when "--format"
        value = argv.shift.to_s
        raise ArgumentError, "--format must be table or json" unless %w[table json].include?(value)

        options[:format] = value
      when "--output"
        options[:output] = File.expand_path(argv.shift.to_s)
      when "--artifact-dir"
        options[:artifact_dir] = File.expand_path(argv.shift.to_s)
      when "--sample-ms"
        options[:sample_ms] = Integer(argv.shift)
      when "--timeout"
        options[:timeout_s] = Integer(argv.shift)
      when "--workdir"
        options[:workdir] = File.expand_path(argv.shift.to_s)
      else
        raise ArgumentError, "unknown argument: #{argument}"
      end
    end
    if options[:runs] < MIN_RUNS
      raise ArgumentError, "--runs must be >= #{MIN_RUNS}: M1 takes a median of N>=5 samples"
    end
    raise ArgumentError, "--warmup must be >= 0" if options[:warmup].negative?
    raise ArgumentError, "--timeout must be positive" unless options[:timeout_s].positive?
    raise ArgumentError, "--workdir is not a directory: #{options[:workdir]}" unless File.directory?(options[:workdir])

    options
  end

  def self.help_text
    <<~TEXT
      Usage: ruby script/spike_m10.rb [options]

      M10 M1-M5 measurement spike skeleton. Only M1 is runnable in task-719.
      Layer definitions are quoted from docs/roadmap-evidence/M10-decision.md:57-61.

        --layer LIST      layers to run or select: M1,M2,M3,M4,M5 (default M1)
        --runs N          measured samples per M1 layer (default #{DEFAULT_RUNS}; minimum #{MIN_RUNS}, median)
        --warmup N        discarded warmup samples per M1 layer (default #{DEFAULT_WARMUP})
        --format FORMAT   table (default) or json
        --output PATH     also write the full JSON report to PATH
        --artifact-dir P  stdout/stderr samples root (default .tmp-scratch/spike-m10)
        --sample-ms N     process-tree sampling interval (default #{DEFAULT_SAMPLE_MS})
        --timeout SEC     per-command timeout (default #{DEFAULT_TIMEOUT_S})
        --workdir DIR     directory the layer commands run in (default repo root)
        -h, --help        this help

      M1 layers (M10-decision.md:57, verbatim):
        L1  ruby -e 'p 1'
        L2  ruby -r assets/runtime/setup.rb -e 'p 1'
        L3  ruby -rbundler/setup -e 'p 1'
        L4  bin/celerite exec ruby -e 'p 1'

      M2-M5 are declared but not implemented here (T3/T4 own the measurement).
      Exit codes: 0 all selected layers valid; 1 some M1 layer invalid;
      3 a selected M2-M5 layer is not implemented yet.
    TEXT
  end

  def self.run_cli(argv)
    options = parse(argv)
    return 0 if options.nil?

    report = build_report(options)
    emit(report, options)
    exit_code(report)
  rescue ArgumentError => error
    warn "spike_m10: #{error.message}"
    warn "try: ruby script/spike_m10.rb --help"
    2
  end

  def self.build_report(options)
    FileUtils.mkdir_p(options[:artifact_dir])
    collector = BenchM9.build_collector(sample_ms: options[:sample_ms])
    layers = {}
    options[:layers].each do |id|
      layers[id] =
        if id == "M1"
          measure_m1(options, collector)
        else
          plan_of(id)
        end
    end
    {
      "format" => FORMAT,
      "conditions" => conditions(options, collector),
      "options" => {
        "layers" => options[:layers],
        "runs" => options[:runs],
        "warmup" => options[:warmup],
        "sample_ms" => options[:sample_ms],
        "timeout_s" => options[:timeout_s],
        "workdir" => options[:workdir],
      },
      "layers" => layers,
    }
  end

  def self.conditions(options, collector)
    {
      "generated_at" => Time.now.utc.iso8601,
      "command" => "ruby script/spike_m10.rb #{options[:original_argv].join(" ")}".strip,
      "ruby" => RUBY_DESCRIPTION,
      "ruby_platform" => RUBY_PLATFORM,
      "ruby_arch" => RbConfig::CONFIG["arch"],
      "host_os" => RbConfig::CONFIG["host_os"],
      "platform" => if Gem.win_platform?
                      "windows"
                    elsif RbConfig::CONFIG["host_os"].to_s.match?(/darwin/i)
                      "darwin"
                    else
                      "linux"
                    end,
      "hostname" => ENV["COMPUTERNAME"] || ENV["HOSTNAME"] || `hostname`.strip,
      "collector" => collector.name,
      "git_head" => git("rev-parse", "HEAD"),
      "git_branch" => git("rev-parse", "--abbrev-ref", "HEAD"),
      "git_dirty" => !git("status", "--porcelain", "--untracked-files=no").empty?,
      "workdir" => options[:workdir],
    }
  end

  def self.git(*arguments)
    IO.popen(["git", *arguments], chdir: ROOT, err: File::NULL, &:read).to_s.strip
  rescue StandardError
    "unknown"
  end

  def self.measure_m1(options, collector)
    context = {celerite: resolve_celerite(options[:workdir])}
    {
      "id" => "M1",
      "name" => "four-layer baseline",
      "status" => "measured",
      "definition" => "M10-decision.md:57: four layers, wall + CPU + RSS each, N>=5, one Windows and one Linux host.",
      "conditions" => {
        "celerite_executable" => context[:celerite],
        "workdir" => options[:workdir],
      },
      "layers" => M1_LAYERS.map { |layer| run_layer(layer, context, options, collector) },
    }
  end

  def self.resolve_celerite(workdir)
    candidates = [File.join(workdir, "bin", "celerite.exe"), File.join(workdir, "bin", "celerite")]
    candidates.find { |path| File.file?(path) } || candidates.last
  end

  def self.run_layer(layer, context, options, collector)
    argv = layer[:argv].call(context)
    samples = []
    (options[:warmup] + options[:runs]).times do |index|
      warmup = index < options[:warmup]
      stdout_path = File.join(options[:artifact_dir], "#{layer[:id]}-#{index}.stdout")
      stderr_path = File.join(options[:artifact_dir], "#{layer[:id]}-#{index}.stderr")
      sample =
        begin
          collector.run(
            argv,
            env: {},
            chdir: options[:workdir],
            stdout_path: stdout_path,
            stderr_path: stderr_path,
            timeout_s: options[:timeout_s]
          )
        rescue StandardError => error
          {
            "collector" => "error",
            "coverage" => "unmeasured",
            "wall_s" => nil,
            "cpu_user_s" => nil,
            "cpu_system_s" => nil,
            "rss_peak_kb" => nil,
            "exit_code" => nil,
            "timed_out" => false,
            "error" => "#{error.class}: #{error.message}",
            "unmeasured" => [],
          }
        end
      samples << sample.merge(
        "warmup" => warmup,
        "stdout" => read_capped(stdout_path),
        "stderr" => read_capped(stderr_path)
      )
    end
    measured = samples.reject { |sample| sample["warmup"] }
    valid = measured.all? { |sample| valid_sample?(sample) }
    {
      "id" => layer[:id],
      "documented" => layer[:documented],
      "argv" => argv,
      "valid" => valid,
      "invalid_reason" => invalid_reason(measured),
      "samples" => measured,
      "median" => median_metrics(measured),
    }
  end

  def self.valid_sample?(sample)
    sample["exit_code"] == 0 && !sample["timed_out"] && sample["stdout"].to_s.strip == "1"
  end

  def self.invalid_reason(samples)
    failed = samples.reject { |sample| valid_sample?(sample) }
    return nil if failed.empty?

    first = failed.first
    parts = ["exit_code=#{first["exit_code"].inspect}"]
    parts << "timed_out=true" if first["timed_out"]
    parts << "error=#{first["error"]}" if first["error"]
    stderr = first["stderr"].to_s.strip
    parts << "stderr=#{stderr.lines.first.to_s.strip}" unless stderr.empty?
    "#{failed.size}/#{samples.size} samples invalid (#{parts.join(", ")})"
  end

  def self.median_metrics(samples)
    MEDIAN_METRICS.to_h do |metric|
      values = samples.map { |sample| sample[metric] }.select { |value| value.is_a?(Numeric) }.sort
      [metric, values.empty? ? nil : median(values)]
    end
  end

  def self.median(values)
    middle = values.length / 2
    values.length.odd? ? values[middle] : (values[middle - 1] + values[middle]) / 2.0
  end

  def self.read_capped(path, limit = 20_000)
    return "" unless path && File.file?(path)

    data = File.binread(path)
    data.byteslice(0, limit).to_s.force_encoding(Encoding::UTF_8).scrub
  end

  def self.plan_of(id)
    LAYER_PLANS.fetch(id).merge("id" => id, "status" => "not_implemented")
  end

  def self.emit(report, options)
    payload = JSON.pretty_generate(report)
    if options[:output]
      FileUtils.mkdir_p(File.dirname(options[:output]))
      File.open(options[:output], "wb") { |file| file.write("#{payload}\n") }
    end
    if options[:format] == "json"
      puts payload
    else
      print_table(report)
    end
  end

  def self.print_table(report)
    conditions = report["conditions"]
    options = report["options"]
    puts "#{FORMAT}  host=#{conditions["platform"]}  ruby=#{conditions["ruby"]}"
    puts "HEAD=#{conditions["git_head"]}  dirty=#{conditions["git_dirty"]}  collector=#{conditions["collector"]}"
    report["layers"].each do |id, layer|
      if id == "M1"
        puts
        puts "M1 four-layer baseline (M10-decision.md:57) N=#{options["runs"]} median, warmup=#{options["warmup"]}"
        puts format("%-3s %-46s %-5s %10s %10s %10s %12s",
                    "id", "command", "valid", "wall_s", "cpu_user", "cpu_sys", "rss_kb")
        layer["layers"].each do |entry|
          median = entry["median"]
          puts format("%-3s %-46s %-5s %10s %10s %10s %12s",
                      entry["id"], entry["documented"], entry["valid"] ? "yes" : "no",
                      fmt(median["wall_s"]), fmt(median["cpu_user_s"]),
                      fmt(median["cpu_system_s"]), fmt(median["rss_peak_kb"]))
          puts "    invalid: #{entry["invalid_reason"]}" if entry["invalid_reason"]
        end
      else
        puts
        puts "#{id} #{layer["name"]}: not implemented (owner #{layer["owner"]})"
        puts "    #{layer["definition"]}"
      end
    end
  end

  def self.fmt(value)
    value.is_a?(Numeric) ? format("%.4f", value) : "unmeasured"
  end

  def self.exit_code(report)
    unimplemented = report["layers"].any? { |id, layer| id != "M1" && layer["status"] == "not_implemented" }
    return 3 if unimplemented

    m1 = report["layers"]["M1"]
    return 1 if m1 && m1["layers"].any? { |layer| !layer["valid"] }

    0
  end
end

exit(SpikeM10.run_cli(ARGV)) if $PROGRAM_NAME == __FILE__
