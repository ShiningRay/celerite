#!/usr/bin/env ruby
# frozen_string_literal: true

# Read-only Rails-scale parity harness for M8 (task-363, closes the L166
# "read-only commands at Rails scale" evidence gap).
#
# Measures `check` / `list` / `show` on a warm Rails-sized work tree for both
# celerite and the reference bundler (`bundle _4.0.24_`), records wall/CPU/RSS
# plus the celerite bridge counters (`bridge: procs=… rpc=… req_bytes=… resp_bytes=…`),
# exit status, and a normalised stdout comparison between the two sides.
#
# This is a standalone script on purpose: it must not change the tier
# semantics of script/bench_m8.rb, the judgement of
# script/bench_m8_validator.rb, or .github/workflows/m8-rails-final.yml.
#
# Collectors: CPU/RSS come from the Linux `/proc` + GNU time collector used by
# bench_m8 (script/bench_m8_collector.rb, `linux-proc-tree+gnu-time`). That
# collector does not exist on Windows, so on such hosts the fields stay null
# and `collector` is `"unavailable"`; wall_s/exit/rpc/stdout parity are still
# measured, but such a run is NOT comparable to CI and MUST NOT be quoted as a
# performance result.
#
# Usage (Linux/CI, matching bench_m8's sample environment):
#   ruby script/bench_m8_readonly.rb --celerite bin/celerite --tier check --runs 3
#   ruby script/bench_m8_readonly.rb --celerite bin/celerite --tier list  --runs 3
#   ruby script/bench_m8_readonly.rb --celerite bin/celerite --tier show --gem thor --runs 3
#   ruby script/bench_m8_readonly.rb --bundle --tier check --runs 3          # bundle side only
#   ruby script/bench_m8_readonly.rb --bundle 2.7.2 --tier check --runs 3   # explicit bundler version
#
# The work tree must already be warm (a completed `install` with a populated
# BUNDLE_PATH); this script never installs anything and never touches the
# network if the work tree is warm.

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "timeout"

module BenchM8Readonly
  BRIDGE_LINE = /bridge: procs=(\d+) rpc=(\d+) req_bytes=(\d+) resp_bytes=(\d+)/

  class Error < StandardError; end

  # Options for one parity run.
  class Options
    attr_accessor :celerite, :bundle, :bundle_only, :tier, :gem_name, :runs, :work, :json_path,
                  :yjit, :timeout_s, :poll_ms, :reference_bundler, :command_stub

    def initialize
      @celerite = "bin/celerite"
      @bundle = nil # nil = use default reference_bundler; String = explicit override
      @bundle_only = false
      @tier = "check"
      @gem_name = nil
      @runs = 3
      @work = ".tmp-m8-readonly"
      @json_path = nil
      @yjit = "both"
      @timeout_s = 300
      @poll_ms = 20
      @reference_bundler = "4.0.24"
      @command_stub = nil # controlled self-check command; does not fabricate measurements
    end

    def self.parse(argv)
      options = new
      parser = OptionParser.new do |o|
        o.banner = "usage: ruby script/bench_m8_readonly.rb [options]"
        o.on("--celerite PATH", "celerite executable (default bin/celerite)") { |v| options.celerite = v }
        o.on("--bundle [VERSION]", "use/reference bundler side; optional VERSION overrides --reference-bundler for bundle command (default: reference bundler)") do |v|
          options.bundle = v || :default
          options.bundle_only = true
        end
        o.on("--tier TIER", %w[check list show], "read-only tier: check, list, show (default check)") { |v| options.tier = v }
        o.on("--gem NAME", "gem argument for --tier show") { |v| options.gem_name = v }
        o.on("--runs N", Integer, "samples per cell (>= 1, default 3)") { |v| options.runs = v }
        o.on("--work DIR", "warm work tree root (default .tmp-m8-readonly)") { |v| options.work = v }
        o.on("--json PATH", "write the JSON report to PATH") { |v| options.json_path = v }
        o.on("--yjit MODE", %w[off on both], "YJIT setting: off, on, both (default both)") { |v| options.yjit = v }
        o.on("--timeout S", Float, "per-sample timeout in seconds (default 300)") { |v| options.timeout_s = v }
        o.on("--poll-ms N", Integer, "collector poll interval (default 20)") { |v| options.poll_ms = v }
        o.on("--reference-bundler V", "reference bundler version (default 4.0.24)") { |v| options.reference_bundler = v }
        o.on("--command-stub CMD", "controlled self-check: replace command with CMD (no fabricated measurements)") { |v| options.command_stub = v }
        o.on("-h", "--help", "show this help") { puts o; exit 0 }
      end
      parser.parse!(argv)
      raise Error, "--tier show needs --gem NAME" if options.tier == "show" && options.gem_name.to_s.empty?
      raise Error, "--runs must be >= 1" if options.runs < 1
      options.bundle = options.reference_bundler if options.bundle == :default
      options
    end

    def bundle_version
      @bundle || @reference_bundler
    end

    def yjit_modes
      case @yjit
      when "off" then %w[off]
      when "on" then %w[on]
      else %w[off on]
      end
    end
  end

  # Normalise stdout so a celerite/bundler comparison only notices semantic
  # differences. Semantics aligned with script/bench_m8.rb#normalize_output:
  # scratch path replacement + progress-dot folding + line sorting; boundary
  # order must not change (line content preserved, only whole-line order
  # disregarded by the sort, matching bench_m8's sort_stdout_lines).
  def self.normalise(text, work)
    normalized = text.to_s.gsub(work, "<SCRATCH>")
    begin
      real = File.realpath(work)
      normalized = normalized.gsub(real, "<SCRATCH>")
    rescue Errno::ENOENT
      # keep normalized as-is
    end
    normalize_stdout(normalized)
  end

  def self.normalize_bundler_progress(text)
    text.gsub(/^(Fetching gem metadata from \S+?)\.+$/, "\\1.")
  end

  def self.sort_stdout_lines(text)
    text.each_line.sort.join
  end

  def self.normalize_stdout(text)
    sort_stdout_lines(normalize_bundler_progress(text))
  end

  def self.bridge_stats(stderr)
    match = stderr.to_s.match(BRIDGE_LINE)
    return {} unless match

    {
      "rpc_procs" => match[1].to_i,
      "rpc_count" => match[2].to_i,
      "rpc_req_bytes" => match[3].to_i,
      "rpc_resp_bytes" => match[4].to_i
    }
  end

  # Runs without the Linux collector: wall clock only, every CPU/RSS metric is
  # null. Honest fallback for Windows hosts; the report marks it unavailable.
  module PortableCollector
    KIND = "unavailable"

    module_function

    def available?
      false
    end

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status = nil
      timed_out = false
      out = err = nil
      FileUtils.mkdir_p(File.dirname(stdout_path))
      FileUtils.mkdir_p(File.dirname(stderr_path))
      begin
        Timeout.timeout(timeout_s) do
          out, err, status = Open3.capture3(env, *command, chdir: chdir)
        end
      rescue Timeout::Error
        timed_out = true
        err = "timeout after #{timeout_s}s (portable collector does not reap the child)"
      rescue Errno::ENOENT => e
        err = e.message
      ensure
        File.binwrite(stdout_path, out.to_s)
        File.binwrite(stderr_path, err.to_s)
      end

      {
        exit_status: status&.exitstatus,
        signal: status&.termsig,
        timed_out: timed_out,
        wall_s: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started,
        root_cpu_user_s: nil,
        root_cpu_system_s: nil,
        tree_cpu_user_s: nil,
        tree_cpu_system_s: nil,
        root_rss_peak_kb: nil,
        tree_rss_peak_kb: nil,
        collector: KIND
      }
    end
  end

  # Collector selection: bench_m8's Linux collector when it self-tests, else
  # the portable wall-clock fallback.
  class Collector
    attr_reader :kind, :impl

    def initialize(options)
      @poll_ms = options.poll_ms
      @kind = "unavailable"
      @impl = PortableCollector
      return unless File.exist?("/proc/self/status")

      begin
        require_relative "bench_m8_collector"
        BenchM8::LinuxCollector.self_test(poll_ms: @poll_ms)
        @kind = "linux-proc-tree+gnu-time"
        @impl = :linux
      rescue LoadError, StandardError
        @kind = "unavailable"
        @impl = PortableCollector
      end
    end

    def linux?
      @impl == :linux
    end

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      if linux?
        @linux ||= BenchM8::LinuxCollector.new(poll_ms: @poll_ms)
        @linux.run(command, env: env, chdir: chdir, stdout_path: stdout_path,
                           stderr_path: stderr_path, timeout_s: timeout_s)
      else
        PortableCollector.run(command, env: env, chdir: chdir, stdout_path: stdout_path,
                                       stderr_path: stderr_path, timeout_s: timeout_s)
      end
    end
  end

  class Driver
    def initialize(options)
      @o = options
      @out = File.expand_path(options.work)
      @work = File.join(@out, "work")
      @project = File.join(@out, "project")
      @collector = Collector.new(options)
    end

    def run
      raise Error, "work tree not found: #{@project}" unless File.directory?(@project)
      raise Error, "Gemfile.lock not found in #{@project}" unless File.file?(File.join(@project, "Gemfile.lock"))

      report = {
        "task" => "task-364",
        "tier" => @o.tier,
        "gem" => @o.gem_name,
        "runs" => @o.runs,
        "yjit_modes" => @o.yjit_modes,
        "collector" => @collector.kind,
        "collector_comparable_to_ci" => @collector.linux?,
        "note" => @collector.linux? ? nil : "CPU/RSS unavailable on this host; do not quote performance numbers from this run",
        "work" => @project,
        "bundle_version" => @o.bundle_version,
        "bundle_command" => bundle_command_template,
        "bundle_only" => @o.bundle_only,
        "command_stub" => @o.command_stub,
        "samples" => [],
        "cells" => {}
      }

      impls = @o.bundle_only ? %w[bundle] : %w[celerite bundle]
      impls.each do |impl|
        @o.yjit_modes.each do |yjit|
          samples = (1..@o.runs).map { |index| sample(impl, yjit, index) }
          report["samples"].concat(samples)
          report["cells"]["#{impl}/#{@o.tier}/#{yjit}"] = summarise(samples)
        end
      end

      report["parity"] = @o.bundle_only ? [] : parity(report["cells"])
      write(report)
      report
    end

    private

    def bundle_command_template
      tier = @o.tier
      if tier == "show"
        [RbConfig.ruby, "-S", "bundle", "_#{@o.bundle_version}_", "info", @o.gem_name || "<GEM>"]
      else
        [RbConfig.ruby, "-S", "bundle", "_#{@o.bundle_version}_", tier]
      end
    end

    def command_for(impl, yjit)
      tier = @o.tier
      args =
        if @o.command_stub
          # Controlled self-check path: execute the stub command as-is through the
          # shell on Windows/cmd environments; keeps metrics honest (no fabricated
          # CPU/RSS, collector still reports unavailable on Windows).
          shell_command(@o.command_stub)
        elsif impl == "bundle"
          bundle_command_template
        elsif tier == "show"
          [File.expand_path(@o.celerite), "show", @o.gem_name]
        else
          [File.expand_path(@o.celerite), tier]
        end
      [args, yjit]
    end

    def shell_command(cmd)
      if Gem.win_platform?
        ["cmd.exe", "/c", cmd]
      else
        ["/bin/sh", "-lc", cmd]
      end
    end

    def sample(impl, yjit, index)
      command, mode = command_for(impl, yjit)
      label = "#{impl}-#{@o.tier}-#{yjit}-#{index}"
      raw = File.join(@out, "raw", label)
      FileUtils.mkdir_p(raw)
      env = sample_environment(mode, impl)
      stdout_path = File.join(raw, "stdout.txt")
      stderr_path = File.join(raw, "stderr.txt")
      metrics = @collector.run(command, env: env, chdir: @project,
                                        stdout_path: stdout_path, stderr_path: stderr_path,
                                        timeout_s: @o.timeout_s)
      stdout = File.binread(stdout_path).force_encoding("UTF-8").scrub
      stderr = File.binread(stderr_path).force_encoding("UTF-8").scrub
      record = {
        "label" => label,
        "impl" => impl,
        "tier" => @o.tier,
        "yjit" => yjit,
        "index" => index,
        "command" => command,
        "exit_status" => metrics[:exit_status],
        "signal" => metrics[:signal],
        "timed_out" => metrics[:timed_out],
        "wall_s" => metrics[:wall_s],
        "root_cpu_user_s" => metrics[:root_cpu_user_s],
        "root_cpu_system_s" => metrics[:root_cpu_system_s],
        "tree_cpu_user_s" => metrics[:tree_cpu_user_s],
        "tree_cpu_system_s" => metrics[:tree_cpu_system_s],
        "root_rss_peak_kb" => metrics[:root_rss_peak_kb],
        "tree_rss_peak_kb" => metrics[:tree_rss_peak_kb],
        "collector" => metrics[:collector] || @collector.kind,
        "stdout_sha256" => Digest::SHA256.hexdigest(stdout),
        "stdout_normalised_sha256" => Digest::SHA256.hexdigest(BenchM8Readonly.normalise(stdout, @work)),
        "stdout_normalised" => BenchM8Readonly.normalise(stdout, @work),
        "stderr_tail" => stderr.lines.last(20).join
      }
      record.merge!(BenchM8Readonly.bridge_stats(stderr))
      record
    end

    def sample_environment(yjit, impl)
      env = {
        "HOME" => File.join(@work, "home"),
        "USERPROFILE" => File.join(@work, "home"),
        "BUNDLE_PATH" => File.join(@work, "bundle"),
        "BUNDLE_APP_CONFIG" => File.join(@work, "app-config"),
        "BUNDLE_USER_PLUGIN" => File.join(@work, "app-config", "plugins"),
        "TMPDIR" => File.join(@work, "tmp"),
        "TMP" => File.join(@work, "tmp"),
        "TEMP" => File.join(@work, "tmp"),
        "RUBYOPT" => "",
        "RUBY_YJIT_ENABLE" => yjit == "on" ? "1" : "0",
        "LC_ALL" => "C",
        "CELERITE_BRIDGE_STATS" => "1",
        "CELERITE_PROFILE_BUNDLER_VERSION" => @o.reference_bundler,
        # Bench parity: script/bench_m8.rb:958-976 clears GEM_HOME/GEM_PATH and
        # the gemfile overrides, and seeds with BUNDLE_PATH.
        "GEM_HOME" => nil,
        "GEM_PATH" => nil,
        "RUBYLIB" => nil,
        "BUNDLE_GEMFILE" => nil,
        "BUNDLE_PLUGINS" => "true"
      }
      env["CELERITE_FAST_PATH"] = "1" if impl == "celerite"
      env["CELERITE_EVAL_CACHE"] = "1" if impl == "celerite"
      env
    end

    def summarise(samples)
      ok = samples.reject { |s| s["timed_out"] || s["exit_status"].to_i != 0 }
      cpu_values = ok.map { |s| cpu_seconds(s) }
      rss_values = ok.map { |s| s["tree_rss_peak_kb"] }
      cpu_median = median(cpu_values.compact)
      rss_median = median(rss_values.compact)
      {
        "n" => samples.size,
        "ok" => ok.size,
        "wall_s_median" => median(ok.map { |s| s["wall_s"] }),
        "wall_s_min" => ok.map { |s| s["wall_s"] }.compact.min,
        "wall_s_max" => ok.map { |s| s["wall_s"] }.compact.max,
        "tree_cpu_s_median" => cpu_median,
        "tree_cpu_s_samples" => cpu_values.size,
        "tree_cpu_s_measured" => cpu_values.count { |v| !v.nil? },
        "tree_rss_peak_kb_median" => rss_median,
        "tree_rss_peak_kb_samples" => rss_values.size,
        "tree_rss_peak_kb_measured" => rss_values.count { |v| !v.nil? },
        "rpc_procs" => ok.map { |s| s["rpc_procs"] }.compact.uniq,
        "rpc_count_median" => median(ok.map { |s| s["rpc_count"] }.compact),
        "stdout_normalised_sha256" => ok.map { |s| s["stdout_normalised_sha256"] }.compact.uniq,
        "exit_statuses" => samples.map { |s| s["exit_status"] }.uniq.sort_by { |v| v.to_i },
        "collector" => samples.map { |s| s["collector"] }.compact.uniq
      }
    end

    def cpu_seconds(sample)
      user = sample["tree_cpu_user_s"]
      sys = sample["tree_cpu_system_s"]
      return nil if user.nil? && sys.nil?

      user.to_f + sys.to_f
    end

    def median(values)
      values = values.compact.sort
      return nil if values.empty?

      mid = values.size / 2
      values.size.odd? ? values[mid] : (values[mid - 1] + values[mid]) / 2.0
    end

    # stdout parity is judged per cell: same normalised stdout, same exit code.
    # When either side has no successful sample the stdout comparison is
    # inconclusive and reported as null, not as a false mismatch.
    def parity(cells)
      %w[off on].filter_map do |yjit|
        a = cells["celerite/#{@o.tier}/#{yjit}"]
        b = cells["bundle/#{@o.tier}/#{yjit}"]
        next unless a && b

        comparable = a["ok"].to_i.positive? && b["ok"].to_i.positive?
        {
          "yjit" => yjit,
          "celerite_ok" => a["ok"],
          "bundle_ok" => b["ok"],
          "exit_status_match" => a["exit_statuses"] == b["exit_statuses"],
          "stdout_comparable" => comparable,
          "stdout_normalised_match" => comparable ? (a["stdout_normalised_sha256"] & b["stdout_normalised_sha256"]).any? : nil,
          "rpc_procs_celerite" => a["rpc_procs"]
        }
      end
    end

    def write(report)
      path = @o.json_path || File.join(@out, "readonly-parity.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, JSON.pretty_generate(report) + "\n")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    options = BenchM8Readonly::Options.parse(ARGV)
    BenchM8Readonly::Driver.new(options).run
  rescue BenchM8Readonly::Error => e
    warn "bench_m8_readonly: #{e.message}"
    exit 2
  end
end
