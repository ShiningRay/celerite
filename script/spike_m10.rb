#!/usr/bin/env ruby
# frozen_string_literal: true

# M10 M1-M5 measurement spike (task-719 skeleton; task-721 adds M2/M3).
#
# Layer definitions are taken verbatim from
# docs/roadmap-evidence/M10-decision.md:57-61; this script does not change
# them. M1 runs the four-layer Ruby startup baseline. M2/M3 consume the
# opt-in bridge trace in src/celerite/bridge/client.cr
# (`CELERITE_BRIDGE_TRACE=1` writes one `celerite-trace: <op> <elapsed_ms>`
# line per RPC to stderr). M4 consumes the opt-in phase trace
# (`CELERITE_PHASE_TRACE=1` writes `celerite-phase: <name> <elapsed_ms>`
# lines to stderr) and M5 divides the first-RPC latency by the same-round
# wall.
#
# The collector and the hello-app fixture are reused from
# script/bench_m9.rb (its CLI entry is guarded by
# `$PROGRAM_NAME == __FILE__`, so requiring it runs nothing): Win32
# process-tree sampling on Windows, /proc on Linux, ps on macOS, null
# elsewhere. A metric the host cannot sample stays nil ("unmeasured"); zero
# is never fabricated.
#
# M2-M5 are measurement only: this script does not decide M10/K4-K7 and
# does not conclude which phase is the main bottleneck.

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
  M2_METRICS = %w[wall_ms spawn_ms first_rpc_ms handshake_ms first_rpc_elapsed_ms rpc_count].freeze
  M3_METRICS = %w[op count_per_run median_ms min_ms max_ms share].freeze
  M4_SEGMENTS = %w[gemfile-eval candidate-fetch resolution install-plan bridge-handshake io-write].freeze
  M4_DERIVED = %w[finalize unaccounted].freeze
  M5_FORMS = %w[exec-bridge compat hit].freeze
  M5_RATIO_THRESHOLD = 0.3
  M5_ABSOLUTE_THRESHOLD_MS = 100.0
  M5_SENSITIVITY = [0.2, 0.3, 0.5].freeze
  PHASE_LINE_PATTERN = /\Acelerite-phase: (\S+) (-?[0-9.]+)\z/
  PHASE_NOTE_PREFIX = "celerite-phase-note:"
  BRIDGE_TRACE_PATTERN = /\Acelerite-trace: (\S+) ([0-9.]+)\z/
  BRIDGE_STATS_PATTERN = /bridge: procs=(\d+) rpc=(\d+) req_bytes=(\d+) resp_bytes=(\d+)/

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

  # M2-M5: definitions quoted from M10-decision.md:58-61.
  LAYER_PLANS = {
    "M2" => {
      "name" => "spawn decomposition",
      "definition" => "M10-decision.md:58: process start -> first bridge RPC return, covering Ruby startup, bundler/setup load and handshake; the three forms are celerite exec, S5 and S5f.",
      "owner" => "T3",
      "metrics" => %w[spawn_ms first_rpc_ms handshake_ms],
      "inputs" => ["M1", "CELERITE_BRIDGE_TRACE"],
      "note" => "task-704 correction: after task-622 S5/S5f default shapes perform 0 RPC, so their first-RPC wait does not exist. The measured forms are therefore exec+bridge, the compat install (FAST_PATH=0 EVAL_CACHE=0) and the default hit form (0 RPC; its upper bound degenerates to spawn).",
    },
    "M3" => {
      "name" => "RPC decomposition",
      "definition" => "M10-decision.md:59: per-RPC elapsed time and request/response bytes for the 9 no-change-install RPCs (plugin_gemfile_eval x1, evaluate_gemfile x1, ruby_environment x1, bundler_cache_file x1, installed_specs x1, exec_plugin_hook x4 per docs/roadmap-evidence/M8-batch-protocol.md:77).",
      "owner" => "T3",
      "metrics" => %w[op elapsed_ms request_bytes response_bytes],
      "inputs" => ["CELERITE_BRIDGE_TRACE"],
      "note" => "The 9-RPC composition is inferred, not measured; a second recorded composition exists (task-488). The trace supplies op and elapsed_ms; per-RPC request/response bytes are not emitted by the trace (client.cr:159), so only the aggregate bridge-stat totals are recorded.",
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
        "status" => "decided (task-724)",
        "criteria" => "ratio >= 0.3 AND absolute >= 100 ms; both are required",
        "sensitivity" => [0.2, 0.3, 0.5],
        "note" => "M10-decision.md:77 states no threshold; the lead fixed the two-condition criterion for task-724. The ratio alone is not a pass.",
      },
    },
  }.freeze

  # M2 forms. Every form is a fresh seeded hello-app directory so one sample
  # cannot warm the next. `env` lambdas run inside BenchM9::Runner, whose
  # private helpers build the same environment bench_m9 uses.
  M2_FORMS = {
    "exec-bridge" => {
      "title" => "celerite exec + bridge (non-default shape: bridge resolved from the executable)",
      "command_text" => "<celerite> exec ruby -e 'p 1'",
      "env_overrides" => %w[CELERITE_BRIDGE_TRACE=1 CELERITE_BRIDGE_STATS=1],
      "argv" => ->(runner, _dir) { [runner.send(:celerite_bin), "exec", "ruby", "-e", "p 1"] },
      "env" => lambda do |runner, dir|
        runner.send(:base_env, dir).merge(
          "CELERITE_BRIDGE_TRACE" => "1",
          "CELERITE_BRIDGE_STATS" => "1"
        )
      end,
    },
    "compat" => {
      "title" => "no-change install, compat form (FAST_PATH=0 EVAL_CACHE=0)",
      "command_text" => "<celerite> install (bench_m9 Runner#install_command)",
      "env_overrides" => %w[CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0 CELERITE_BRIDGE_TRACE=1 CELERITE_BRIDGE_STATS=1 CELERITE_FAST_PATH_DEBUG=1],
      "argv" => ->(runner, _dir) { runner.send(:install_command) },
      "env" => ->(runner, dir) { compat_env(runner, dir) },
    },
    "hit" => {
      "title" => "no-change install, default form (fast-path hit; 0 RPC expected)",
      "command_text" => "<celerite> install (bench_m9 Runner#install_command)",
      "env_overrides" => %w[CELERITE_BRIDGE_TRACE=1 CELERITE_BRIDGE_STATS=1 CELERITE_FAST_PATH_DEBUG=1],
      "argv" => ->(runner, _dir) { runner.send(:install_command) },
      "env" => lambda do |runner, dir|
        runner.send(:default_install_env, dir).merge(
          "CELERITE_BRIDGE_TRACE" => "1",
          "CELERITE_BRIDGE_STATS" => "1"
        )
      end,
    },
  }.freeze

  def self.now_monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def self.round3(value)
    value.is_a?(Numeric) ? value.round(3) : nil
  end

  def self.slug(value)
    value.to_s.gsub(/[^0-9A-Za-z]+/, "-").gsub(/\A-|-\z/, "")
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
      dry_run: false,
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
      when "--mode"
        raw = argv.shift.to_s.downcase
        options[:layers] =
          case raw
          when "m1" then ["M1"]
          when "m2" then ["M2"]
          when "m3" then ["M3"]
          when "m2m3", "m2+m3", "m3m2", "m3+m2" then ["M2", "M3"]
          when "m4" then ["M4"]
          when "m5" then ["M5"]
          else
            raise ArgumentError, "--mode must be m1, m2, m3, m4, m5 or m2m3"
          end
      when "--dry-run"
        options[:dry_run] = true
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
      raise ArgumentError, "--runs must be >= #{MIN_RUNS}: every layer takes a median of N>=5 samples"
    end
    raise ArgumentError, "--warmup must be >= 0" if options[:warmup].negative?
    raise ArgumentError, "--timeout must be positive" unless options[:timeout_s].positive?
    raise ArgumentError, "--workdir is not a directory: #{options[:workdir]}" unless File.directory?(options[:workdir])

    options
  end

  def self.help_text
    <<~TEXT
      Usage: ruby script/spike_m10.rb [options]

      M10 M1-M5 measurement spike. M1-M5 are runnable; M4 needs the binary
      built with the CELERITE_PHASE_TRACE instrumentation.
      Layer definitions are quoted from docs/roadmap-evidence/M10-decision.md:57-61.

        --layer LIST      layers to run or select: M1,M2,M3,M4,M5 (default M1)
        --mode MODE       alias for --layer: m1, m2, m3, m4, m5 or m2m3
        --dry-run         print the plan/schema for the selected layers, run nothing
        --runs N          measured samples per layer (default #{DEFAULT_RUNS}; minimum #{MIN_RUNS}, median)
        --warmup N        discarded warmup samples per M1 layer (default #{DEFAULT_WARMUP}; M2/M3 use fresh dirs)
        --format FORMAT   table (default) or json
        --output PATH     also write the full JSON report to PATH
        --artifact-dir P  samples and fixture root (default .tmp-scratch/spike-m10)
        --sample-ms N     process-tree sampling interval (default #{DEFAULT_SAMPLE_MS})
        --timeout SEC     per-command timeout (default #{DEFAULT_TIMEOUT_S})
        --workdir DIR     repository whose bin/celerite is measured (default repo root)
        -h, --help        this help

      M1 layers (M10-decision.md:57, verbatim):
        L1  ruby -e 'p 1'
        L2  ruby -r assets/runtime/setup.rb -e 'p 1'
        L3  ruby -rbundler/setup -e 'p 1'
        L4  bin/celerite exec ruby -e 'p 1'

      M2 forms (M10-decision.md:58; task-704 correction): exec-bridge, compat
      (FAST_PATH=0 EVAL_CACHE=0), hit (default, 0 RPC). M3 profiles: 4.0.24
      (default) and 2.7.2 when its reference Bundler lib resolves. M4 runs the
      compat form with CELERITE_PHASE_TRACE=1 (the phase trace is off and
      silent by default). M5 = first-RPC latency / same-round wall for the
      compat and exec-bridge forms; the hit form performs 0 RPC and is not
      applicable. The pass criterion is ratio >= 0.3 AND absolute >= 100 ms.

      Exit codes: 0 all selected layers measured and valid; 1 a sample
      invalid; 2 argument error; 3 a selected layer is not implemented.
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
    return dry_run_report(options) if options[:dry_run]

    collector = BenchM9.build_collector(sample_ms: options[:sample_ms])
    layers = {}
    m2 = nil
    m3 = nil
    m5 = nil
    if (options[:layers] & %w[M2 M3 M5]).any?
      m2, m3, m5 = measure_m2_m3_m5(options,
                                   want_m2: options[:layers].include?("M2"),
                                   want_m3: options[:layers].include?("M3"),
                                   want_m5: options[:layers].include?("M5"))
    end
    m4 = options[:layers].include?("M4") ? measure_m4(options) : nil
    options[:layers].each do |id|
      layers[id] =
        case id
        when "M1" then measure_m1(options, collector)
        when "M2" then m2
        when "M3" then m3
        when "M4" then m4
        when "M5" then m5
        else plan_of(id)
        end
    end
    {
      "format" => FORMAT,
      "conditions" => conditions(options, collector),
      "options" => report_options(options),
      "layers" => layers,
    }
  end

  def self.report_options(options)
    {
      "layers" => options[:layers],
      "runs" => options[:runs],
      "warmup" => options[:warmup],
      "sample_ms" => options[:sample_ms],
      "timeout_s" => options[:timeout_s],
      "workdir" => options[:workdir],
      "dry_run" => options[:dry_run],
    }
  end

  def self.dry_run_report(options)
    layers = {}
    options[:layers].each do |id|
      layers[id] =
        case id
        when "M1"
          {
            "id" => "M1",
            "name" => "four-layer baseline",
            "status" => "planned",
            "definition" => "M10-decision.md:57: four layers, wall + CPU + RSS each, N>=5, one Windows and one Linux host.",
            "layers" => M1_LAYERS.map { |layer| {"id" => layer[:id], "documented" => layer[:documented]} },
            "metrics" => MEDIAN_METRICS,
          }
        when "M2" then m2_plan
        when "M3" then m3_plan
        when "M4" then m4_plan
        when "M5" then m5_plan
        else plan_of(id)
        end
    end
    {
      "format" => FORMAT,
      "dry_run" => true,
      "conditions" => conditions(options, nil),
      "options" => report_options(options),
      "layers" => layers,
    }
  end

  def self.m2_plan
    {
      "id" => "M2",
      "name" => "spawn decomposition",
      "status" => "planned",
      "definition" => LAYER_PLANS["M2"]["definition"],
      "forms" => M2_FORMS.keys,
      "form_details" => M2_FORMS.to_h do |id, form|
        [id, {
          "title" => form["title"],
          "command" => form["command_text"],
          "env_overrides" => form["env_overrides"],
        }]
      end,
      "metrics" => M2_METRICS,
      "sample_schema" => %w[index exit_code timed_out wall_ms spawn_ms first_rpc_ms handshake_ms
                            first_op first_rpc_elapsed_ms rpc_count trace_ops fast_path bridge_stats],
    }
  end

  def self.m3_plan
    {
      "id" => "M3",
      "name" => "RPC decomposition",
      "status" => "planned",
      "definition" => LAYER_PLANS["M3"]["definition"],
      "profiles" => m3_profile_ids,
      "profile_notes" => {
        "4.0.24" => "default profile",
        "2.7.2" => BenchM9.bundler_272_lib ? "reference lib resolves: #{BenchM9.bundler_272_lib}" : "not measured: reference Bundler 2.7.2 lib not found",
      },
      "form" => "compat (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0)",
      "op_schema" => M3_METRICS,
      "sources" => ["CELERITE_BRIDGE_TRACE stderr lines (op + elapsed_ms)", "CELERITE_BRIDGE_STATS totals (request/response bytes)"],
    }
  end

  def self.m4_plan
    {
      "id" => "M4",
      "name" => "phase decomposition",
      "status" => "planned",
      "definition" => LAYER_PLANS["M4"]["definition"],
      "stages" => LAYER_PLANS["M4"]["stages"],
      "switch" => "CELERITE_PHASE_TRACE=1 (off and silent when unset, empty or \"0\")",
      "form" => "no-change install, compat form (FAST_PATH=0 EVAL_CACHE=0)",
      "metrics" => M4_SEGMENTS + M4_DERIVED,
      "sample_schema" => %w[index exit_code timed_out wall_ms spawn_ms phases notes],
    }
  end

  def self.m5_plan
    {
      "id" => "M5",
      "name" => "upper-bound computation",
      "status" => "planned",
      "definition" => LAYER_PLANS["M5"]["definition"],
      "formula" => LAYER_PLANS["M5"]["formula"],
      "forms" => M5_FORMS,
      "applicable_forms" => %w[exec-bridge compat],
      "not_applicable_forms" => %w[hit],
      "threshold" => LAYER_PLANS["M5"]["threshold"],
      "metrics" => %w[first_rpc_ms wall_ms ratio absolute_ms],
    }
  end

  def self.m3_profile_ids
    ["4.0.24", "2.7.2"]
  end

  def self.conditions(options, collector = nil)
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
      "collector" => collector ? collector.name : "not sampled (dry run)",
      "git_head" => git("rev-parse", "HEAD"),
      "git_branch" => git("rev-parse", "--abbrev-ref", "HEAD"),
      "git_dirty" => !git("status", "--porcelain", "--untracked-files=no").empty?,
      "workdir" => options[:workdir],
      "bundler_profiles" => {
        "default" => BenchM9::DEFAULT_BUNDLER_REF,
        "alternate" => BenchM9::BUNDLER_REF_272,
        "alternate_lib" => BenchM9.bundler_272_lib,
      },
      "bridge_trace" => "CELERITE_BRIDGE_TRACE=1 (stderr: celerite-trace: <op> <elapsed_ms>)",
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

  def self.median_of(samples, key)
    values = samples.map { |sample| sample[key] }.select { |value| value.is_a?(Numeric) }.sort
    values.empty? ? nil : median(values)
  end

  def self.read_capped(path, limit = 20_000)
    return "" unless path && File.file?(path)

    data = File.binread(path)
    data.byteslice(0, limit).to_s.force_encoding(Encoding::UTF_8).scrub
  end

  def self.plan_of(id)
    LAYER_PLANS.fetch(id).merge("id" => id, "status" => "not_implemented")
  end

  # ---------------------------------------------------------------------------
  # M2/M3: trace-driven measurement
  # ---------------------------------------------------------------------------

  # Runs one command, timestamping every stderr line on arrival so M2 can
  # measure process start -> first RPC return without changing the frozen
  # bridge trace format (the trace line carries op and elapsed_ms only).
  # `spawn_ms` is the Process.spawn call itself; `first_rpc_ms` is an upper
  # bound that also includes pipe-read scheduling.
  def self.run_traced(argv, chdir:, env:, timeout_s:, stdout_path: nil, stderr_path: nil)
    started = now_monotonic
    out_r, out_w = IO.pipe
    err_r, err_w = IO.pipe
    pid = Process.spawn(env, *argv, chdir: chdir, in: File::NULL, out: out_w, err: err_w)
    spawn_ms = (now_monotonic - started) * 1000.0
    out_w.close
    err_w.close
    stdout = +""
    stderr = +""
    trace = []
    out_thread = Thread.new do
      out_r.each_line { |line| stdout << line }
    rescue IOError
      nil
    ensure
      out_r.close unless out_r.closed?
    end
    err_thread = Thread.new do
      err_r.each_line do |line|
        at_ms = (now_monotonic - started) * 1000.0
        stderr << line
        if (match = line.chomp.match(BRIDGE_TRACE_PATTERN))
          trace << {"op" => match[1], "elapsed_ms" => match[2].to_f, "at_ms" => at_ms}
        end
      end
    rescue IOError
      nil
    ensure
      err_r.close unless err_r.closed?
    end
    waiter = Thread.new do
      Process.wait2(pid)
    rescue Errno::ECHILD
      nil
    end
    timed_out = waiter.join(timeout_s).nil?
    if timed_out
      begin
        Process.kill("KILL", pid)
      rescue StandardError
        nil
      end
      waiter.join(10)
    end
    status = waiter.alive? ? nil : waiter.value&.last
    out_thread.join(5)
    err_thread.join(5)
    wall_ms = (now_monotonic - started) * 1000.0
    File.binwrite(stdout_path, stdout) if stdout_path
    File.binwrite(stderr_path, stderr) if stderr_path
    {
      "argv" => argv,
      "exit_code" => status ? status.exitstatus : nil,
      "timed_out" => timed_out,
      "wall_ms" => wall_ms,
      "spawn_ms" => spawn_ms,
      "trace" => trace,
      "bridge_stats" => parse_bridge_stats(stderr),
      "fast_path" => parse_fast_path(stderr),
      "stdout_tail" => tail(stdout, 2000),
      "stderr_tail" => tail(stderr, 4000),
    }
  end

  def self.tail(text, limit)
    text.length > limit ? text[-limit..] : text
  end

  def self.parse_bridge_stats(stderr)
    match = stderr.to_s.match(BRIDGE_STATS_PATTERN)
    return nil unless match

    {
      "procs" => match[1].to_i,
      "rpc" => match[2].to_i,
      "req_bytes" => match[3].to_i,
      "resp_bytes" => match[4].to_i,
    }
  end

  def self.parse_fast_path(stderr)
    lines = stderr.to_s.lines.map(&:strip).select { |line| line.start_with?("fast-path: install") }
    miss = lines.find { |line| line.match?(/\Afast-path: install miss \(/) }
    {
      "hit" => lines.any? { |line| line.include?("install hit") },
      "reason" => miss && miss[/\(([^)]*)\)/, 1],
      "lines" => lines,
    }
  end

  # Builds the hello-app fixture through BenchM9::Runner's private builders
  # (prepare! would also build native gems and runtime dirs this spike does
  # not need).
  def self.fixture_runner(artifact_dir, sample_ms)
    FileUtils.mkdir_p(artifact_dir)
    runner = BenchM9::Runner.new(runs: 1, sample_ms: sample_ms, artifact_dir: artifact_dir)
    home = File.join(artifact_dir, "home")
    FileUtils.mkdir_p(home)
    runner.instance_variable_set(:@home, home)
    runner.send(:build_hello_dep_gem)
    runner.send(:build_hello_gem)
    [runner, runner.send(:build_hello_app)]
  end

  def self.profile_runner(artifact_dir, sample_ms, bundler_ref)
    FileUtils.mkdir_p(File.join(artifact_dir, "runner-#{slug(bundler_ref)}"))
    runner = BenchM9::Runner.new(runs: 1, sample_ms: sample_ms,
                                artifact_dir: File.join(artifact_dir, "runner-#{slug(bundler_ref)}"),
                                bundler_ref: bundler_ref)
    runner.instance_variable_set(:@home, File.join(artifact_dir, "home"))
    runner
  end

  # A fresh copy of the hello app, fully installed once so the measured run
  # sees a no-change install.
  def self.seeded_sample!(runner, app_base, root, label)
    dir = runner.send(:copy_tree, app_base, label)
    env = runner.send(:default_install_env, dir)
    result = run_traced(runner.send(:install_command), chdir: dir, env: env,
                        timeout_s: 300,
                        stdout_path: File.join(root, "#{label}.seed.stdout"),
                        stderr_path: File.join(root, "#{label}.seed.stderr"))
    unless result["exit_code"] == 0
      first = result["stderr_tail"].to_s.lines.first.to_s.strip
      raise "seed install failed in #{dir}: exit=#{result["exit_code"].inspect} #{first}"
    end
    dir
  end

  def self.compat_env(runner, dir)
    runner.send(:default_install_env, dir).merge(
      "CELERITE_FAST_PATH" => "0",
      "CELERITE_EVAL_CACHE" => "0",
      "CELERITE_BRIDGE_TRACE" => "1",
      "CELERITE_BRIDGE_STATS" => "1"
    )
  end

  def self.measure_m2_m3_m5(options, want_m2:, want_m3:, want_m5:)
    root = File.join(options[:artifact_dir], "m2m3")
    FileUtils.rm_rf(root)
    FileUtils.mkdir_p(root)
    runner, app_base = fixture_runner(File.join(root, "fixture"), options[:sample_ms])

    # The compat 4.0.24 run is the only shape where the documented RPCs are
    # observable (the default form hits before the bridge spawns), so M2 and
    # M3 share its samples.
    compat_4024 =
      if want_m2 || want_m3 || want_m5
        measure_install_samples(runner, app_base, root, "compat-4024", options)
      end

    # M2 and M5 share one sampling pass so wall and first-RPC latency
    # come from the same round under the same conditions.
    forms = (want_m2 || want_m5) ? sample_m2_forms(runner, app_base, root, options, compat_4024) : nil
    m2 = want_m2 ? m2_report(forms) : nil
    m3 = want_m3 ? m3_report(app_base, root, options, compat_4024) : nil
    m5 = want_m5 ? m5_report(forms) : nil
    [m2, m3, m5]
  end

  def self.measure_install_samples(runner, app_base, root, label, options)
    options[:runs].times.map do |index|
      dir = seeded_sample!(runner, app_base, root, "#{label}-#{index}")
      result = run_traced(runner.send(:install_command), chdir: dir, env: compat_env(runner, dir),
                          timeout_s: options[:timeout_s],
                          stdout_path: File.join(root, "#{label}-#{index}.stdout"),
                          stderr_path: File.join(root, "#{label}-#{index}.stderr"))
      trace_sample(index, result)
    end
  end

  def self.trace_sample(index, result)
    first = result["trace"].first
    {
      "index" => index,
      "exit_code" => result["exit_code"],
      "timed_out" => result["timed_out"],
      "wall_ms" => round3(result["wall_ms"]),
      "spawn_ms" => round3(result["spawn_ms"]),
      "first_rpc_ms" => first && round3(first["at_ms"]),
      "handshake_ms" => first && round3(first["at_ms"] - result["spawn_ms"]),
      "first_op" => first && first["op"],
      "first_rpc_elapsed_ms" => first && round3(first["elapsed_ms"]),
      "rpc_count" => result["trace"].size,
      "trace_ops" => result["trace"].map { |entry| entry["op"] },
      "trace" => result["trace"].map do |entry|
        {"op" => entry["op"], "elapsed_ms" => round3(entry["elapsed_ms"]), "at_ms" => round3(entry["at_ms"])}
      end,
      "fast_path" => result["fast_path"],
      "bridge_stats" => result["bridge_stats"],
      "stderr_tail" => result["stderr_tail"],
    }
  end

  def self.m2_form(id, samples, valid)
    {
      "id" => id,
      "title" => M2_FORMS.fetch(id)["title"],
      "runs" => samples.size,
      "valid" => valid,
      "samples" => samples,
      "median" => {
        "wall_ms" => median_of(samples, "wall_ms"),
        "spawn_ms" => median_of(samples, "spawn_ms"),
        "first_rpc_ms" => median_of(samples, "first_rpc_ms"),
        "handshake_ms" => median_of(samples, "handshake_ms"),
        "first_rpc_elapsed_ms" => median_of(samples, "first_rpc_elapsed_ms"),
        "rpc_count" => median_of(samples, "rpc_count"),
        "first_op" => samples.map { |sample| sample["first_op"] }.compact.tally.max_by { |_op, count| count }&.first,
      },
    }
  end

  def self.sample_m2_forms(runner, app_base, root, options, compat_samples)
    forms = {}
    exec_samples = options[:runs].times.map do |index|
      dir = seeded_sample!(runner, app_base, root, "m2-exec-#{index}")
      result = run_traced(M2_FORMS.fetch("exec-bridge")["argv"].call(runner, dir),
                          chdir: dir,
                          env: M2_FORMS.fetch("exec-bridge")["env"].call(runner, dir),
                          timeout_s: options[:timeout_s],
                          stdout_path: File.join(root, "m2-exec-#{index}.stdout"),
                          stderr_path: File.join(root, "m2-exec-#{index}.stderr"))
      trace_sample(index, result)
    end
    forms["exec-bridge"] = exec_samples
    forms["compat"] = compat_samples
    hit_samples = options[:runs].times.map do |index|
      dir = seeded_sample!(runner, app_base, root, "m2-hit-#{index}")
      result = run_traced(M2_FORMS.fetch("hit")["argv"].call(runner, dir),
                          chdir: dir,
                          env: M2_FORMS.fetch("hit")["env"].call(runner, dir),
                          timeout_s: options[:timeout_s],
                          stdout_path: File.join(root, "m2-hit-#{index}.stdout"),
                          stderr_path: File.join(root, "m2-hit-#{index}.stderr"))
      trace_sample(index, result)
    end
    forms["hit"] = hit_samples
    forms
  end

  def self.m2_report(samples_by_form)
    forms = {}
    M2_FORMS.each_key do |id|
      samples = samples_by_form.fetch(id)
      valid =
        if id == "hit"
          samples.all? { |sample| sample["exit_code"] == 0 && !sample["timed_out"] && sample["rpc_count"] == 0 }
        else
          samples.all? { |sample| sample["exit_code"] == 0 && !sample["timed_out"] && sample["rpc_count"].to_i >= 1 }
        end
      forms[id] = m2_form(id, samples, valid)
    end
    forms["hit"]["m5_input"] = "degenerate: 0 RPC, so there is no handshake term; an upper bound would be spawn only"

    {
      "id" => "M2",
      "name" => "spawn decomposition",
      "status" => "measured",
      "definition" => LAYER_PLANS["M2"]["definition"],
      "forms_note" => LAYER_PLANS["M2"]["note"],
      "metrics" => M2_METRICS,
      "runs" => options[:runs],
      "forms" => forms,
    }
  end

  def self.aggregate_ops(samples)
    totals = Hash.new { |hash, key| hash[key] = [] }
    counts = Hash.new { |hash, key| hash[key] = [] }
    samples.each do |sample|
      sample["trace"].group_by { |entry| entry["op"] }.each do |op, entries|
        entries.each { |entry| totals[op] << entry["elapsed_ms"] }
        counts[op] << entries.size
      end
    end
    medians = totals.transform_values { |values| median(values.sort) }
    total_median = medians.values.sum
    medians.map do |op, value|
      values = totals[op].sort
      {
        "op" => op,
        "count_per_run" => counts[op].uniq.length == 1 ? counts[op].first : nil,
        "counts" => counts[op],
        "n" => values.size,
        "median_ms" => round3(value),
        "min_ms" => round3(values.first),
        "max_ms" => round3(values.last),
        "share" => total_median.zero? ? nil : (value / total_median),
      }
    end.sort_by { |entry| -entry["median_ms"] }
  end

  def self.m3_profile(bundler_ref, samples, extra = {})
    ops = aggregate_ops(samples)
    bytes = samples.map { |sample| sample["bridge_stats"] }.compact
    {
      "bundler_ref" => bundler_ref,
      "status" => "measured",
      "form" => "compat (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0)",
      "samples" => samples,
      "composition" => samples.first && samples.first["trace_ops"],
      "composition_stable" => samples.map { |sample| sample["trace_ops"] }.uniq.length == 1,
      "ops" => ops,
      "rpc_count_per_run" => samples.map { |sample| sample["rpc_count"] },
      "rpc_median_ms" => round3(ops.sum { |entry| entry["median_ms"].to_f }),
      "bytes" => {
        "request" => bytes.empty? ? nil : median(bytes.map { |entry| entry["req_bytes"] }.sort),
        "response" => bytes.empty? ? nil : median(bytes.map { |entry| entry["resp_bytes"] }.sort),
        "per_rpc" => "not emitted by the trace (client.cr:159); only aggregate bridge-stat totals",
        "samples" => bytes.map { |entry| {"req_bytes" => entry["req_bytes"], "resp_bytes" => entry["resp_bytes"]} },
      },
    }.merge(extra)
  end

  def self.m3_report(app_base, root, options, compat_4024)
    profiles = {}
    profiles["4.0.24"] = m3_profile("4.0.24", compat_4024,
                                    "profile_selectors" => {},
                                    "note" => "default profile")
    if BenchM9.bundler_272_lib.nil?
      profiles["2.7.2"] = {
        "bundler_ref" => "2.7.2",
        "status" => "not_measured",
        "reason" => "reference Bundler 2.7.2 lib not found in #{BenchM9::BUNDLER_272_LIB_CANDIDATES.join(" or ")}",
      }
    else
      begin
        runner = profile_runner(File.join(root, "fixture"), options[:sample_ms], "2.7.2")
        samples = measure_install_samples(runner, app_base, root, "compat-272", options)
        profiles["2.7.2"] = m3_profile("2.7.2", samples,
                                      "profile_selectors" => BenchM9.bundler_ref_env("2.7.2"),
                                      "note" => "Bundler 2.7 compatibility profile")
      rescue StandardError => error
        profiles["2.7.2"] = {
          "bundler_ref" => "2.7.2",
          "status" => "not_measured",
          "reason" => "#{error.class}: #{error.message}",
        }
      end
    end
    {
      "id" => "M3",
      "name" => "RPC decomposition",
      "status" => "measured",
      "definition" => LAYER_PLANS["M3"]["definition"],
      "note" => LAYER_PLANS["M3"]["note"],
      "metrics" => M3_METRICS,
      "form" => "compat (the default form performs 0 RPC; see M2 hit)",
      "runs" => options[:runs],
      "profiles" => profiles,
    }
  end

  # ---------------------------------------------------------------------------
  # M4: phase decomposition (CELERITE_PHASE_TRACE)
  # ---------------------------------------------------------------------------

  def self.parse_phase_report(stderr)
    phases = {}
    notes = []
    stderr.to_s.each_line do |line|
      text = line.strip
      if (match = text.match(PHASE_LINE_PATTERN))
        phases[match[1]] = match[2].to_f
      elsif text.start_with?(PHASE_NOTE_PREFIX)
        notes << text
      end
    end
    phases.empty? ? nil : {"phases" => phases, "notes" => notes}
  end

  def self.m4_valid?(sample)
    return false unless sample["exit_code"] == 0 && !sample["timed_out"] && sample["phases"]

    (M4_SEGMENTS + M4_DERIVED).all? { |name| sample["phases"].key?(name) }
  end

  def self.measure_m4(options)
    root = File.join(options[:artifact_dir], "m4")
    FileUtils.rm_rf(root)
    FileUtils.mkdir_p(root)
    runner, app_base = fixture_runner(File.join(root, "fixture"), options[:sample_ms])
    samples = options[:runs].times.map do |index|
      dir = seeded_sample!(runner, app_base, root, "m4-#{index}")
      env = compat_env(runner, dir).merge("CELERITE_PHASE_TRACE" => "1")
      stderr_path = File.join(root, "m4-#{index}.stderr")
      result = run_traced(runner.send(:install_command), chdir: dir, env: env,
                          timeout_s: options[:timeout_s],
                          stdout_path: File.join(root, "m4-#{index}.stdout"),
                          stderr_path: stderr_path)
      parsed = parse_phase_report(File.file?(stderr_path) ? File.read(stderr_path) : result["stderr_tail"])
      {
        "index" => index,
        "exit_code" => result["exit_code"],
        "timed_out" => result["timed_out"],
        "wall_ms" => round3(result["wall_ms"]),
        "spawn_ms" => round3(result["spawn_ms"]),
        "phases" => parsed && parsed["phases"].transform_values { |value| round3(value) },
        "notes" => parsed ? parsed["notes"] : [],
        "stderr_tail" => result["stderr_tail"],
      }
    end
    m4_report(samples, options)
  end

  def self.m4_median(samples)
    usable = samples.select { |sample| sample["phases"] }
    return nil if usable.empty?

    wall = median_of(usable, "wall_ms")
    segments = M4_SEGMENTS.to_h do |name|
      value = median(usable.map { |sample| sample["phases"][name] }.compact.sort)
      [name, {
        "ms" => round3(value),
        "share_of_external_wall" => wall && wall.positive? && value ? round3(value / wall) : nil,
      }]
    end
    finalize = median(usable.map { |sample| sample["phases"]["finalize"] }.compact.sort)
    unaccounted_in_process = median(usable.map { |sample| sample["phases"]["unaccounted"] }.compact.sort)
    internal = segments.values.sum { |entry| entry["ms"].to_f }
    in_process_wall = internal + finalize.to_f + unaccounted_in_process.to_f
    {
      "wall_external_ms" => round3(wall),
      "wall_in_process_ms" => round3(in_process_wall),
      "process_boundary_ms" => wall ? round3(wall - in_process_wall) : nil,
      "internal_sum_ms" => round3(internal),
      "finalize_ms" => round3(finalize),
      "unaccounted_in_process_ms" => round3(unaccounted_in_process),
      "unaccounted_external_ms" => wall ? round3(wall - internal - finalize.to_f) : nil,
      "segments" => segments,
    }
  end

  def self.m4_report(samples, options)
    {
      "id" => "M4",
      "name" => "phase decomposition",
      "status" => "measured",
      "definition" => LAYER_PLANS["M4"]["definition"],
      "stages" => LAYER_PLANS["M4"]["stages"],
      "switch" => "CELERITE_PHASE_TRACE: unset, empty or \"0\" is off; anything else is on. Off is the default and adds no output.",
      "form" => "no-change install, compat form (FAST_PATH=0 EVAL_CACHE=0) with CELERITE_PHASE_TRACE=1",
      "runs" => options[:runs],
      "valid" => samples.all? { |sample| m4_valid?(sample) },
      "samples" => samples,
      "median" => m4_median(samples),
      "stage_sources" => {
        "harness and process start" => "not measured in-process: it runs before PhaseTrace loads. It is inside wall_external and is reported through process_boundary_ms / unaccounted_external_ms, both derived.",
        "Gemfile evaluation / fingerprint" => "PhaseTrace gemfile-eval (the first RPC is attributed to bridge-handshake instead)",
        "candidate fetch" => "PhaseTrace candidate-fetch on the legacy index path only; the solve_batch path fetches and resolves in one RPC, so it is merged into resolution",
        "resolution" => "PhaseTrace resolution (includes candidate fetch on the solve_batch path)",
        "install plan" => "PhaseTrace install-plan",
        "bridge handshake" => "PhaseTrace bridge-handshake (bridge spawn + first RPC return)",
        "I/O writes" => "PhaseTrace io-write (staging, publishing, lockfile write)",
      },
      "merged_segments" => [
        {
          "stages" => ["candidate fetch", "resolution"],
          "reason" => "In this run they are separable: the index fetch is attributed to candidate fetch and the remaining solve time to resolution. On the solve_batch path one RPC performs both in Ruby, so the two would merge; the report does not assume which path ran.",
        },
      ],
      "unaccounted_note" => "unaccounted_external = wall_external - internal segments - finalize. It is derived, not measured, and contains process start (before PhaseTrace loads) and teardown. unaccounted_in_process is the trace's own remainder; process_boundary_ms = wall_external - wall_in_process is the derived process-start-plus-teardown gap.",
      "rpc_note" => "The bridge-handshake segment is the first RPC return latency, so it includes Ruby startup, setup load and the handshake; it is not pure spawn.",
    }
  end

  # ---------------------------------------------------------------------------
  # M5: embedding upper bound
  # ---------------------------------------------------------------------------

  def self.m5_form(id, samples)
    wall = median_of(samples, "wall_ms")
    first = median_of(samples, "first_rpc_ms")
    ratio = wall && wall.positive? && first ? first / wall : nil
    absolute_ok = first ? first >= M5_ABSOLUTE_THRESHOLD_MS : false
    ratio_ok = ratio ? ratio >= M5_RATIO_THRESHOLD : false
    {
      "id" => id,
      "applicable" => !first.nil?,
      "runs" => samples.size,
      "numerator_ms" => round3(first),
      "numerator_definition" => "(spawn + handshake) = first-RPC return latency; it includes Ruby startup, setup load and the handshake, so it is not pure spawn",
      "spawn_ms" => round3(median_of(samples, "spawn_ms")),
      "handshake_ms" => round3(median_of(samples, "handshake_ms")),
      "wall_ms" => round3(wall),
      "ratio" => ratio ? round3(ratio) : nil,
      "absolute_ms" => round3(first),
      "threshold" => {
        "ratio" => M5_RATIO_THRESHOLD,
        "absolute_ms" => M5_ABSOLUTE_THRESHOLD_MS,
        "requires" => "both",
        "ratio_met" => ratio_ok,
        "absolute_met" => absolute_ok,
        "pass" => ratio_ok && absolute_ok,
      },
      "sensitivity" => M5_SENSITIVITY.to_h do |level|
        [format("%.1f", level), {
          "ratio_met" => ratio ? ratio >= level : false,
          "absolute_met" => absolute_ok,
          "both" => (ratio ? ratio >= level : false) && absolute_ok,
        }]
      end,
    }
  end

  def self.m5_report(samples_by_form)
    forms = M5_FORMS.to_h do |id|
      form = m5_form(id, samples_by_form.fetch(id))
      unless form["applicable"]
        form["not_applicable_reason"] = "0 RPC in the hit form: there is no handshake term, so the ratio is not applicable"
      end
      [id, form]
    end
    {
      "id" => "M5",
      "name" => "upper-bound computation",
      "status" => "measured",
      "definition" => LAYER_PLANS["M5"]["definition"],
      "formula" => LAYER_PLANS["M5"]["formula"],
      "threshold" => LAYER_PLANS["M5"]["threshold"],
      "scope" => "The ratio applies to the compat and exec-bridge forms only; the hit form performs 0 RPC.",
      "caveat" => "The numerator is the first-RPC return latency: it includes Ruby startup, setup load and the handshake, so it is not pure spawn. No conclusion about the main bottleneck is drawn here.",
      "runs" => samples_by_form.values.first.size,
      "forms" => forms,
    }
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
    if report["dry_run"]
      puts "dry run: nothing executed"
    end
    report["layers"].each do |id, layer|
      case id
      when "M1"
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
      when "M2"
        puts
        puts "M2 spawn decomposition (M10-decision.md:58) N=#{options["runs"]} median"
        if layer["status"] == "planned"
          puts "    forms: #{layer["forms"].join(", ")}; metrics: #{layer["metrics"].join(", ")}"
          next
        end
        puts format("%-12s %-5s %10s %10s %14s %13s %-14s %4s",
                    "form", "valid", "wall_ms", "spawn_ms", "first_rpc_ms", "handshake_ms", "first_op", "rpc")
        layer["forms"].each do |form_id, form|
          median = form["median"]
          puts format("%-12s %-5s %10s %10s %14s %13s %-14s %4s",
                      form_id, form["valid"] ? "yes" : "no", fmt_ms(median["wall_ms"]),
                      fmt_ms(median["spawn_ms"]), fmt_ms(median["first_rpc_ms"]),
                      fmt_ms(median["handshake_ms"]), median["first_op"] || "-",
                      median["rpc_count"].nil? ? "-" : median["rpc_count"].to_i)
        end
        puts "    hit form: #{layer["forms"]["hit"]["m5_input"]}" if layer["forms"]["hit"]
      when "M3"
        puts
        puts "M3 RPC decomposition (M10-decision.md:59) form=compat N=#{options["runs"]} median"
        if layer["status"] == "planned"
          puts "    profiles: #{layer["profiles"].join(", ")}; op schema: #{layer["op_schema"].join(", ")}"
          next
        end
        layer["profiles"].each do |ref, profile|
          if profile["status"] == "not_measured"
            puts "  profile #{ref}: not measured (#{profile["reason"]})"
            next
          end
          puts "  profile #{ref}  rpc=#{profile["rpc_count_per_run"].inspect}  " \
               "req_bytes=#{profile["bytes"]["request"].inspect} resp_bytes=#{profile["bytes"]["response"].inspect}"
          puts format("    %-24s %5s %12s %12s %12s %8s",
                      "op", "count", "median_ms", "min_ms", "max_ms", "share")
          profile["ops"].each do |entry|
            puts format("    %-24s %5s %12s %12s %12s %8s",
                        entry["op"], entry["count_per_run"] || "-", fmt_ms(entry["median_ms"]),
                        fmt_ms(entry["min_ms"]), fmt_ms(entry["max_ms"]),
                        entry["share"].nil? ? "-" : format("%.2f", entry["share"]))
          end
        end
      when "M4"
        puts
        puts "M4 phase decomposition (M10-decision.md:60) form=compat N=#{options["runs"]} median"
        if layer["status"] == "planned"
          puts "    stages: #{layer["stages"].join("; ")}"
          puts "    switch: #{layer["switch"]}"
          next
        end
        median = layer["median"]
        if median.nil?
          puts "    invalid: #{layer["invalid_reason"] || "no valid sample"}"
          next
        end
        puts "  wall_external=#{fmt_ms(median["wall_external_ms"])} wall_in_process=#{fmt_ms(median["wall_in_process_ms"])} " \
             "process_boundary=#{fmt_ms(median["process_boundary_ms"])} (derived)"
        puts format("    %-30s %12s %10s  %s", "stage", "ms", "share", "source")
        puts format("    %-30s %12s %10s  %s", "harness and process start", "-", "-", "not measured in-process (before PhaseTrace loads)")
        M4_SEGMENTS.each do |name|
          entry = median["segments"][name]
          share = entry["share_of_external_wall"]
          puts format("    %-30s %12s %10s  %s", name, fmt_ms(entry["ms"]),
                      share.nil? ? "-" : format("%.1f%%", share * 100), "PhaseTrace")
        end
        puts format("    %-30s %12s %10s  %s", "finalize", fmt_ms(median["finalize_ms"]), "-", "PhaseTrace finalize")
        puts format("    %-30s %12s %10s  %s", "unaccounted (derived)", fmt_ms(median["unaccounted_external_ms"]), "-", "wall_external - internal - finalize")
        puts "    note: Unaccounted includes process start and teardown; it is derived, not measured."
      when "M5"
        puts
        puts "M5 embedding upper bound (M10-decision.md:61) = (spawn + handshake) / wall"
        if layer["status"] == "planned"
          puts "    forms: #{layer["forms"].join(", ")}; threshold: #{layer["threshold"]["status"]}"
          next
        end
        puts format("%-12s %-6s %12s %12s %8s %10s %-9s %-9s",
                    "form", "valid?", "numerator_ms", "wall_ms", "ratio", "abs_ms", "ratio>=.3", "abs>=100")
        layer["forms"].each do |id, form|
          threshold = form["threshold"]
          puts format("%-12s %-6s %12s %12s %8s %10s %-9s %-9s",
                      id, form["applicable"] ? "yes" : "n/a",
                      fmt_ms(form["numerator_ms"]), fmt_ms(form["wall_ms"]),
                      form["ratio"].nil? ? "-" : format("%.3f", form["ratio"]),
                      fmt_ms(form["absolute_ms"]),
                      threshold["ratio_met"] ? "yes" : "no",
                      threshold["absolute_met"] ? "yes" : "no")
        end
        puts "    numerator = first-RPC return latency: includes Ruby startup, setup load and handshake; not pure spawn."
        puts "    hit form: #{layer["forms"]["hit"]["not_applicable_reason"]}" if layer["forms"]["hit"] && !layer["forms"]["hit"]["applicable"]
        puts "    sensitivity (both conditions; absolute fixed at 100 ms):"
        M5_SENSITIVITY.each do |level|
          cells = layer["forms"].reject { |_id, form| !form["applicable"] }.map do |id, form|
            "#{id}=#{form["sensitivity"][format("%.1f", level)]["both"] ? "yes" : "no"}"
          end
          puts "      ratio >= #{format("%.1f", level)}: #{cells.join("  ")}"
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

  def self.fmt_ms(value)
    value.is_a?(Numeric) ? format("%.1f", value) : "null"
  end

  def self.exit_code(report)
    options = report["options"] || {}
    unimplemented = report["layers"].any? { |id, layer| id != "M1" && layer["status"] == "not_implemented" }
    return 3 if unimplemented
    return 0 if report["dry_run"]

    m1 = report["layers"]["M1"]
    return 1 if m1 && m1["layers"].any? { |layer| !layer["valid"] }

    m2 = report["layers"]["M2"]
    return 1 if m2 && m2["forms"].any? { |_id, form| !form["valid"] }

    m3 = report["layers"]["M3"]
    if m3
      measured = m3["profiles"].values.select { |profile| profile["status"] == "measured" }
      return 1 if measured.empty?
      return 1 if measured.any? { |profile| profile["samples"].any? { |sample| sample["exit_code"] != 0 || sample["timed_out"] } }
    end

    m4 = report["layers"]["M4"]
    return 1 if m4 && !m4["valid"]

    m5 = report["layers"]["M5"]
    if m5
      applicable = m5["forms"].reject { |_id, form| !form["applicable"] }
      return 1 if applicable.empty? || applicable.any? { |_id, form| form["ratio"].nil? || form["wall_ms"].nil? }
    end

    0
  end
end

exit(SpikeM10.run_cli(ARGV)) if $PROGRAM_NAME == __FILE__
