#!/usr/bin/env ruby
# frozen_string_literal: true

# M9 / L181 end-to-end install benchmark.
#
# The harness measures the installation and execution paths that L181 names:
#   S1 bundle exec reference, S2 direct runtime adapter, S3 celerite default exec,
#   S4 cold install, S5 no-change install (default shape observation),
#   S5d default-path L168 gate (0 Ruby / 0 RPC, default-on),
#   S5f opt-in fast-path L168 gate, S5l default-path no-change lock gate
#   (0 Ruby / 0 RPC, default-on), S5lf opt-in fast-path
#   no-change lock gate, S6 native extension install + load,
#   S6d default-path no-change native extension install (0 Ruby / 0 RPC, L168 gate),
#   S7 failed install cleanup + retry, S8 install-root disk writes.
#
# Collector contract: when the host cannot sample a metric the value is nil and
# the report says "unmeasured"; zero is never fabricated. Windows samples the
# process tree through Win32_Process at 50 ms and reports a lower bound. Linux
# delegates to script/bench_m8_collector.rb. Other hosts use the null collector.
#
# task-513: S5 observes the default no-change install shape and keeps only the
# L181 assertions (exit 0, no Installing output, install root untouched). The
# L168 "0 Ruby / 0 RPC" gate lives in S5d (default shape, pass) and S5f
# (opt-in fast path, pass). Every assertion carries expectation "pass"
# (default) or "known_gap"; a known_gap assertion must be red and is not counted
# as a pass. Exit code 0 means the contract holds: every pass assertion is
# green, every known_gap assertion is still red, and no metric is unmeasured.
# A known_gap that turns green, a pass assertion that turns red, or any
# unmeasured metric exits 1. Fixture/preparation failures exit 2.
#
# task-621: L168 covers lock as well as install. The install half is S5d/S5f;
# the lock half is S5l (default shape: a seed install writes Gemfile.lock, then
# two consecutive `celerite lock` runs must exit 0 and keep the lock bytes; the
# zero-* pair is pass on the default shape) and S5lf (opt-in fast path: the first lock mints
# the command certificate, the second unchanged lock must hit, keep the bytes
# and stay 0 Ruby / 0 RPC).
#
# task-625: L168 also requires the report to carry wall, CPU, RSS, RPC and I/O,
# not just a speed ratio. Every scenario reports cpu_user_s/cpu_system_s,
# rss_peak_kb, read_bytes and write_bytes (medians in render_table, "unmeasured"
# when the collector has no sample) and registers three contract assertions:
# <scenario>.cpu_measured, <scenario>.rss_measured and
# <scenario>.io_read_measured. S3 asserts the post-task-525 default: the default
# exec path uses the runtime adapter and does not load the real bundler/setup.rb
# (S3.default_exec_uses_adapter, same mechanism as S2, detail keeps
# loaded/defined/setup_source_file verbatim).
#
# task-637: byte-level I/O is a declared capability gap on both POSIX hosts.
# /proc/<pid>/io only answers while the process lives, so a 0.2 s scenario is
# usually sampled after exit, and macOS has no /proc at all.
# <scenario>.io_read_measured is therefore known_gap on linux and darwin and
# "pass" only on Windows; read_bytes/write_bytes stay honest (a sample or nil).
# The Linux collector classifies Ruby processes from /proc/<pid>/comm + exe, so
# ruby_process_count is a real sample there (0 when no Ruby process was seen).
# A metric declared in `capabilities` is never repeated as an `unmeasured` entry;
# undeclared metrics still are. Null collectors still report nil/unmeasured.

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "shellwords"
require "time"

module BenchM9
  FORMAT = "celerite.bench-m9/1"
  DEFAULT_RUNS = 5
  DEFAULT_SAMPLE_MS = 50
  DEFAULT_ARTIFACT_DIR = File.expand_path("../.tmp-scratch/bench-m9", __dir__)
  ROOT = File.expand_path("..", __dir__)
  ADAPTER = File.join(ROOT, "assets", "runtime", "setup.rb")
  # task-647: the reference Bundler release the whole run emulates. The default
  # keeps the child environment byte-identical to the pre-task-647 bench; only an
  # explicit non-default `--bundler-ref` injects the profile selectors.
  DEFAULT_BUNDLER_REF = "4.0.24"
  BUNDLER_REF_272 = "2.7.2"
  # task-666: executable performance gate (--gate). Every threshold is
  # configurable (--gate-wall-tolerance / --gate-rss-tolerance /
  # --gate-io-tolerance) but keeps a hard-coded default.
  DEFAULT_GATE_WALL_TOLERANCE = 1.15
  DEFAULT_GATE_RSS_TOLERANCE = 1.25
  DEFAULT_GATE_IO_TOLERANCE = 1.25
  # task-729: two-tier absolute regression policy. A ratio above
  # GATE_ABSOLUTE_HARD_TOLERANCE is a hard violation; a ratio above the
  # configured warn tolerance but at or below the hard one only records a
  # warning (structured as metric/ratio/threshold/message) and never changes
  # the exit code. The 1.15x-2.5x wall band (1.25x-2.5x resources) is a
  # disclosed deviation from the literal L183④ "no regression" reading, which
  # hosted-runner variance makes unsatisfiable; see docs/roadmap-evidence/.
  GATE_ABSOLUTE_HARD_TOLERANCE = 2.5
  GATE_RESOURCE_METRICS = %w[rss_peak_kb read_bytes write_bytes].freeze
  # task-702: no-change paths must never be slower than the reference install
  # they skip. The pair list covers EVERY structural no-change path, not just
  # the two task-666 pairs:
  #   - S5d<=S4  and S5l<=S1 (task-666 originals)
  #   - S5f<=S4, S5lf<=S1, S5a<=S4, S6d<=S6 (task-702 widened)
  # Why widen: absolute wall/resource values are a function of hosted-runner
  # variance, not of product code -- push run 48305373047 measured 1.201x-1.978x
  # wall across 7 scenarios with ZERO product-code diff between baseline head
  # 5842041 and report head 5d7a513, while run 48304622731 passed the same
  # configuration at 1.002x. Same-run structural ratios are variance-resistant
  # because both sides share the machine, the run and the fixed overhead.
  # Measured on the committed Linux baseline (m9-gate-baseline-linux.json,
  # task-685): S5d/S4=0.400x, S5l/S1=0.201x, S5f/S4=0.400x, S5lf/S1=0.201x,
  # S5a/S4=0.400x, S6d/S6=0.250x -- all << 1.0, so the widened pairs pass on
  # real data. False-green counterexamples this widening must NOT introduce:
  #   (1) if no-change and cold paths slow down together (fixed overhead added
  #       to every install) the ratios stay <=1.0 while absolute values
  #       regress -- hence absolute wall demotes to report-only on push, but
  #       the ratio rule alone is not the whole defense;
  #   (2) if ONLY hit paths (S5a, S6d) regress they stay below cold -- without
  #       these pairs nobody catches them; with them a 1.3x hit-path slowdown
  #       is caught even though it remains < cold.
  GATE_NO_CHANGE_PAIRS = [
    %w[S5d S4], %w[S5l S1], %w[S5f S4], %w[S5lf S1], %w[S5a S4], %w[S6d S6],
  ].freeze
  # `Celerite::Profile.ENV_KEY` selects the reference release, and the bridge
  # forwards `CELERITE_REFERENCE_BUNDLER_VERSION` from that profile. The 2.7.2
  # reference lib is needed as well because gem activation is invisible inside
  # the isolated BUNDLE_PATH the bench uses.
  BUNDLER_272_LIB_CANDIDATES = [
    File.join(ROOT, ".upstream-specs", "v2.7.2", "bundler", "lib"),
    "C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib",
  ].freeze
  HELLO_SOURCE = <<~RUBY
    module Hello
      def self.greet
        "hello-from-gem"
      end
    end
  RUBY
  # task-707: the hello fixture carries one executable script so the bench
  # tree comparison has a 0755 witness file. On POSIX the gem tar/install
  # keeps 0755 & ~umask; on Windows Ruby/Crystal chmod maps only the
  # read-only bit, so the file lands as a plain 0644 there (relative parity
  # between measured and compat runs on the same machine still holds).
  HELLO_EXEC_SOURCE = "#!/bin/sh\nexit 0\n".freeze
  TAMPERED_SOURCE = <<~RUBY
    module Hello
      def self.greet
        "TAMPERED"
      end
    end
  RUBY
  # task-652: the hello fixture carries one runtime dependency so the
  # dependency-parity axis compares a non-empty set ([] == [] was weak
  # evidence). hello_dep itself has no dependencies, so the lock stays tiny.
  HELLO_DEP_SOURCE = <<~RUBY
    module HelloDep
      def self.tag
        "hello-dep"
      end
    end
  RUBY
  HELLO_RUNTIME_DEPENDENCY = { "name" => "hello_dep", "version" => ">= 0" }.freeze

  SCENARIOS = [
    {
      id: "S1",
      name: "bundle exec reference",
      definition: "bundle exec ruby app.rb on a celerite-materialized bundle; Bundler 4.0.24 baseline",
      assertions: %w[S1.exit_zero S1.stdout_parity S1.bundler_loaded S1.cpu_measured S1.rss_measured S1.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S2",
      name: "direct runtime adapter",
      definition: "ruby -r assets/runtime/setup.rb app.rb with CELERITE_RUNTIME_ROOT/MANIFEST/LOCK_DIGEST",
      assertions: %w[S2.exit_zero S2.stdout_byte_parity S2.adapter_no_bundler S2.wall_ratio_reported S2.cpu_measured S2.rss_measured S2.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S3",
      name: "celerite default exec",
      definition: "bin/celerite exec ruby app.rb (default path, post-task-525 runtime adapter preferred)",
      assertions: %w[S3.exit_zero S3.stdout_byte_parity S3.default_exec_uses_adapter S3.wall_ratio_reported S3.cpu_measured S3.rss_measured S3.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S4",
      name: "cold install",
      definition: "celerite install --local with an empty bundle path",
      assertions: %w[S4.exit_zero S4.manifest_present S4.wall_measured S4.cpu_measured S4.rss_measured S4.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5",
      name: "no-change install",
      definition: "second celerite install --local after a completed install; default shape, observes exit 0, no Installing output and an untouched install root. The L168 0 Ruby / 0 RPC gate is S5d, not this scenario (task-513)",
      assertions: %w[S5.exit_zero S5.no_install_output S5.install_root_unchanged S5.cpu_measured S5.rss_measured S5.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5d",
      name: "default-path no-change install",
      definition: "same no-change install shape as S5 under the real product default: the fast path is on by default (disable only with CELERITE_FAST_PATH=0 / CELERITE_EVAL_CACHE=0), so a no-change install must stay 0 Ruby / 0 RPC",
      assertions: %w[S5d.zero_rpc S5d.zero_ruby_processes S5d.cpu_measured S5d.rss_measured S5d.io_read_measured],
      known_gaps: %w[],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5f",
      name: "no-change install (explicit fast path env)",
      definition: "same no-change install shape as S5 with the explicit fast-path-on env (legacy spelling: CELERITE_FAST_PATH=1 and CELERITE_EVAL_CACHE=1); same bench now also proves the product default (S5d)",
      assertions: %w[S5f.exit_zero S5f.fast_path_hit S5f.zero_rpc S5f.zero_ruby_processes S5f.install_root_unchanged S5f.cpu_measured S5f.rss_measured S5f.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5l",
      name: "default-path no-change lock",
      definition: "same no-change lock shape as S2f under the real product default: the fast path is on by default (disable only with CELERITE_FAST_PATH=0 / CELERITE_EVAL_CACHE=0), so a no-change lock must stay 0 Ruby / 0 RPC",
      assertions: %w[S5l.exit_zero S5l.lock_bytes_unchanged S5l.zero_rpc S5l.zero_ruby_processes S5l.cpu_measured S5l.rss_measured S5l.io_read_measured],
      known_gaps: %w[],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5lf",
      name: "no-change lock (explicit fast path env)",
      definition: "same no-change lock shape as S2f with the explicit fast-path-on env (legacy spelling: CELERITE_FAST_PATH=1 and CELERITE_EVAL_CACHE=1); same bench now also proves the product default (S5l)",
      assertions: %w[S5lf.exit_zero S5lf.lock_bytes_unchanged S5lf.fast_path_hit S5lf.zero_rpc S5lf.zero_ruby_processes S5lf.cpu_measured S5lf.rss_measured S5lf.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5p",
      name: "plugin boundary miss",
      definition: "plain project plus a real app plugin tree (.bundle/plugin/index written by `celerite plugin install --path`): a plugin/source hit is structurally impossible (lock_fast_path.cr REMOTE_SOURCE_TYPES + plugin-index gate), so a default-path install must exit 0, miss with reason plugin-index (or record) and never hit; after a default-path seed install and dropping vendor/cache (task-681, mirroring S6d so measured and compat face the same pre-state), the measured default-path miss and the compatibility-path run (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) over the same directory must match on exit code, normalized stdout/stderr, installed-spec dependencies, install-tree size:sha256 and Gemfile.lock SHA-256",
      assertions: %w[S5p.exit_zero S5p.miss_plugin_index S5p.no_ruby_hit S5p.exit_codes_equal S5p.stdout_equal S5p.stderr_equal S5p.spec_deps_equal S5p.tree_equal S5p.lock_unchanged S5p.compat_exit_zero S5p.cpu_measured S5p.rss_measured S5p.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5s",
      name: "source boundary miss",
      definition: "project whose Gemfile resolves hello from a local path: a non-Rubygems (source) install cannot mint a fast-path record, so the second default-path install must exit 0, miss with reason record (or sources) and never hit; after the seed install and dropping vendor/cache (task-681, mirroring S6d so measured and compat face the same pre-state), the measured default-path miss and the compatibility-path run (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) over the same seeded directory must match on exit code, normalized stdout/stderr, installed-spec dependencies, install-tree size:sha256 and Gemfile.lock SHA-256",
      assertions: %w[S5s.exit_zero S5s.miss_sources S5s.no_ruby_hit S5s.exit_codes_equal S5s.stdout_equal S5s.stderr_equal S5s.spec_deps_equal S5s.tree_equal S5s.lock_unchanged S5s.compat_exit_zero S5s.cpu_measured S5s.rss_measured S5s.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5x",
      name: "combined plugin/source/native boundary miss",
      definition: "one project directory that combines all three boundary conditions (an app plugin tree written by `celerite plugin install --path`, a Gemfile resolving hello_dep from a local path, and the S6 native-two gem in vendor/cache): a plugin/source hit is structurally impossible (lock_fast_path.cr plugin-index gate plus REMOTE_SOURCE_TYPES), so a default-path install must exit 0, miss with blocking reason exactly plugin-index (the plugin gate is decided before source/record; the record-mint diagnostic that follows is a distinct line kind and the whole sequence is pinned), never hit, and the native-two gem must be evidenced in the install tree (installed gemspec plus a built extension artifact); after a default-path seed install and dropping vendor/cache (mirroring S5p/S5s/S6d so measured and compat face the same pre-state), the measured default-path miss and the compatibility-path run (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) over the same directory must match on exit code, normalized stdout/stderr, non-empty installed-spec dependencies, install-tree size:sha256 and Gemfile.lock SHA-256",
      assertions: %w[S5x.exit_zero S5x.miss_plugin_source S5x.native_extension_seeded S5x.no_ruby_hit S5x.exit_codes_equal S5x.stdout_equal S5x.stderr_equal S5x.spec_deps_equal S5x.spec_deps_nonempty S5x.tree_equal S5x.lock_unchanged S5x.compat_exit_zero S5x.cpu_measured S5x.rss_measured S5x.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5a",
      name: "hit vs compat equivalence",
      definition: "same plain fixture (hello gem with a non-empty runtime dependency hello_dep): default-environment seed install, then a default-environment install that hits, then CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0; exit code, stdout and stderr bytes (bridge:/fast-path: and cache lines removed), non-empty installed-spec dependency set, install-tree size:sha256 and Gemfile.lock SHA-256 must match, and the hit must perform no bridge RPC",
      assertions: %w[S5a.exit_codes_equal S5a.stdout_equal S5a.stderr_equal S5a.spec_deps_equal S5a.spec_deps_nonempty S5a.tree_equal S5a.lock_unchanged S5a.hit_observed S5a.hit_zero_bridge S5a.compat_exit_zero S5a.cpu_measured S5a.rss_measured S5a.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S5abi",
      name: "cross-ABI fast-path record invalidation",
      definition: "seed a default-path install record, then edit only its abi.ruby_api_version so it no longer matches the running Ruby: the next default-path install must exit 0 with a fast-path miss (never a hit or a crash), must match the compatibility path (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) on exit code, normalized stdout/stderr, installed-spec dependencies, install-tree size:sha256 and Gemfile.lock SHA-256, and after the pre-tamper cache snapshot is restored it must hit again with no bridge RPC",
      assertions: %w[S5abi.exit_zero S5abi.tamper_miss S5abi.restored_hit S5abi.restored_zero_bridge S5abi.exit_codes_equal S5abi.stdout_equal S5abi.stderr_equal S5abi.spec_deps_equal S5abi.spec_deps_nonempty S5abi.tree_equal S5abi.lock_unchanged S5abi.compat_exit_zero S5abi.cpu_measured S5abi.rss_measured S5abi.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S6",
      name: "native extension install + load",
      definition: "build a C extension with the real Ruby/gcc toolchain, celerite install, then load through celerite exec",
      assertions: %w[S6.install_exit_zero S6.extension_artifact S6.manifest_load_parity S6.wall_measured S6.cpu_measured S6.rss_measured S6.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S6d",
      name: "default-path no-change native extension install",
      definition: "native-extension project (S6 fixture): cold seed install, then a no-change install under the real product default; L168 gate requires 0 Ruby / 0 RPC on the no-change install and unchanged install-tree content, and the cache-reuse axes (exit code, normalized stdout/stderr, installed-spec dependencies, install-tree size:sha256 and Gemfile.lock SHA-256) must match a compatibility-path run (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) over the same seeded directory",
      assertions: %w[S6d.exit_zero S6d.zero_procs_rpc S6d.zero_ruby_processes S6d.install_root_unchanged S6d.hit_observed S6d.exit_codes_equal S6d.stdout_equal S6d.stderr_equal S6d.spec_deps_equal S6d.tree_equal S6d.lock_unchanged S6d.compat_exit_zero S6d.cpu_measured S6d.rss_measured S6d.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S7",
      name: "failure recovery",
      definition: "checksum-tampered gem and truncated archive must fail non-zero with no residue, then a restored retry installs",
      assertions: %w[S7.checksum_rejected S7.corrupt_rejected S7.failure_cleanup S7.retry_succeeds S7.retry_content S7.cpu_measured S7.rss_measured S7.io_read_measured],
      n: DEFAULT_RUNS,
    },
    {
      id: "S8",
      name: "disk writes",
      definition: "cold install vs no-change install: install-root digest + mtime digest + WriteTransferCount lower bound",
      assertions: %w[S8.cold_install_wrote_root S8.nochange_no_rewrite S8.nochange_write_lower_bound S8.io_measured S8.cpu_measured S8.rss_measured S8.io_read_measured],
      n: DEFAULT_RUNS,
    },
  ].freeze

  SCENARIO_BY_ID = SCENARIOS.to_h { |scenario| [scenario[:id], scenario] }.freeze

  class AssertionError < StandardError; end

  module ProcessRunner
    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def read_capped(path, limit = 100_000)
      return "" unless path && File.file?(path)

      data = File.binread(path)
      data.byteslice(0, limit).to_s.force_encoding(Encoding::UTF_8).scrub
    end

    def kill_tree(pid)
      if Gem.win_platform?
        system("taskkill", "/PID", pid.to_s, "/T", "/F", out: File::NULL, err: File::NULL)
      else
        Process.kill("KILL", pid)
      end
    rescue StandardError
      nil
    end

    def wait_with_timeout(pid, timeout_s)
      deadline = now + timeout_s
      loop do
        done = Process.waitpid(pid, Process::WNOHANG)
        return [$?, false] if done

        if now > deadline
          kill_tree(pid)
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
          return [$?, true]
        end
        sleep 0.02
      end
    end
  end

  class NullCollector
    include ProcessRunner

    attr_reader :name

    def initialize(reason: "collector unavailable on this host")
      @reason = reason
      @name = "none"
    end

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      started = now
      pid = Process.spawn(env, *command, chdir: chdir, out: stdout_path, err: stderr_path)
      status, timed_out = wait_with_timeout(pid, timeout_s)
      {
        "collector" => @name,
        "coverage" => "unmeasured",
        "wall_s" => now - started,
        "cpu_user_s" => nil,
        "cpu_system_s" => nil,
        "rss_peak_kb" => nil,
        "read_bytes" => nil,
        "write_bytes" => nil,
        "process_count" => nil,
        "ruby_process_count" => nil,
        "exit_code" => status&.exitstatus,
        "timed_out" => timed_out,
        "unmeasured" => [
          "cpu_user_s", "cpu_system_s", "rss_peak_kb", "read_bytes", "write_bytes",
          "process_count", "ruby_process_count",
        ].map { |metric| { "metric" => metric, "reason" => @reason } },
      }
    end
  end

  class Win32Collector
    include ProcessRunner

    PROCESS_ENTRY_SIZE = 568
    TH32CS_SNAPPROCESS = 0x00000002
    PROCESS_QUERY_INFORMATION = 0x0400
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000

    attr_reader :name

    def initialize(sample_ms: DEFAULT_SAMPLE_MS)
      @sample_ms = sample_ms
      @name = "win32-process-sampling"
      load_api
    end

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      @seen = {}
      @samples = 0
      @root_pid = nil
      @root_name = File.basename(command.first.to_s).downcase
      started = now
      pid = Process.spawn(env, *command, chdir: chdir, out: stdout_path, err: stderr_path)
      @root_pid = pid
      buffers = allocate_buffers

      status = nil
      timed_out = false
      deadline = started + timeout_s
      loop do
        sample_tree(pid, buffers)
        done = Process.waitpid(pid, Process::WNOHANG)
        if done
          status = $?
          break
        end
        if now > deadline
          kill_tree(pid)
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
          status = $?
          timed_out = true
          break
        end
        sleep(@sample_ms / 1000.0)
      end
      wall = now - started

      metrics = aggregate
      metrics.merge(
        "collector" => @name,
        "coverage" => "sampled process tree lower bound at #{@sample_ms} ms; short-lived processes may be missed; IO counters cover the sampled tree",
        "wall_s" => wall,
        "exit_code" => status&.exitstatus,
        "timed_out" => timed_out,
        "sample_ms" => @sample_ms,
        "samples" => @samples,
        "unmeasured" => metrics["unmeasured"] || [],
      )
    ensure
      free_buffers(buffers) if defined?(buffers) && buffers
    end

    private

    def load_api
      require "fiddle/import"
      api = Module.new
      api.extend(Fiddle::Importer)
      api.dlload("kernel32.dll", "psapi.dll")
      api.extern("void* CreateToolhelp32Snapshot(unsigned long, unsigned long)")
      api.extern("int Process32FirstW(void*, void*)")
      api.extern("int Process32NextW(void*, void*)")
      api.extern("void* OpenProcess(unsigned long, int, unsigned long)")
      api.extern("int GetProcessTimes(void*, void*, void*, void*, void*)")
      api.extern("int GetProcessIoCounters(void*, void*)")
      api.extern("int GetProcessMemoryInfo(void*, void*, unsigned long)")
      api.extern("int CloseHandle(void*)")
      @api = api
    end

    def allocate_buffers
      {
        entry: Fiddle::Pointer.malloc(PROCESS_ENTRY_SIZE, Fiddle::RUBY_FREE),
        times: Fiddle::Pointer.malloc(32, Fiddle::RUBY_FREE),
        io: Fiddle::Pointer.malloc(48, Fiddle::RUBY_FREE),
        mem: Fiddle::Pointer.malloc(80, Fiddle::RUBY_FREE),
      }
    end

    def free_buffers(buffers)
      buffers.each_value do |pointer|
        pointer.free
      rescue StandardError
        nil
      end
    end

    def note_seen(pid, name, values)
      @seen[pid] ||= { "name" => name, "user" => 0.0, "system" => 0.0, "rss_kb" => 0, "read" => 0, "write" => 0 }
      entry = @seen[pid]
      entry["name"] = name if name && !name.empty?
      entry["user"] = [entry["user"], values["user"].to_f].max
      entry["system"] = [entry["system"], values["system"].to_f].max
      entry["rss_kb"] = [entry["rss_kb"], values["rss_kb"].to_i].max
      entry["read"] = [entry["read"], values["read"].to_i].max
      entry["write"] = [entry["write"], values["write"].to_i].max
    end

    def sample_tree(root_pid, buffers)
      @samples += 1
      children = Hash.new { |hash, key| hash[key] = [] }
      names = {}
      snapshot = @api.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
      if snapshot.nil? || snapshot.to_i == -1
        sample_one(root_pid, @root_name, buffers)
        return
      end

      entry = buffers[:entry]
      entry[0, 4] = [PROCESS_ENTRY_SIZE].pack("L")
      ok = @api.Process32FirstW(snapshot, entry)
      while ok != 0
        pid = entry[8, 4].unpack1("L")
        ppid = entry[32, 4].unpack1("L")
        name = entry[44, 520].dup.force_encoding(Encoding::UTF_16LE).encode(
          Encoding::UTF_8, invalid: :replace, undef: :replace, replace: ""
        ).split("\u0000").first.to_s
        if pid.positive?
          names[pid] = name
          children[ppid] << pid
        end
        ok = @api.Process32NextW(snapshot, entry)
      end
      @api.CloseHandle(snapshot)

      queue = [root_pid]
      visited = {}
      until queue.empty?
        pid = queue.shift
        next if visited[pid]

        visited[pid] = true
        sample_one(pid, names[pid] || (pid == root_pid ? @root_name : ""), buffers)
        children[pid].each { |child| queue << child unless visited[child] }
      end
    rescue StandardError
      sample_one(root_pid, @root_name, buffers)
    end

    def sample_one(pid, name, buffers)
      handle = nil
      handle = @api.OpenProcess(PROCESS_QUERY_INFORMATION | 0x0010, 0, pid)
      if handle.nil? || handle.to_i.zero?
        handle = @api.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
      end
      return if handle.nil? || handle.to_i.zero?

      values = {}
      times = buffers[:times]
      if @api.GetProcessTimes(handle, times, times + 8, times + 16, times + 24) != 0
        values["system"] = times[16, 8].unpack1("Q") / 10_000_000.0
        values["user"] = times[24, 8].unpack1("Q") / 10_000_000.0
      end

      io = buffers[:io]
      if @api.GetProcessIoCounters(handle, io) != 0
        values["read"] = io[24, 8].unpack1("Q")
        values["write"] = io[32, 8].unpack1("Q")
      end

      mem = buffers[:mem]
      mem[0, 4] = [80].pack("L")
      if @api.GetProcessMemoryInfo(handle, mem, 80) != 0
        values["rss_kb"] = mem[8, 8].unpack1("Q") / 1024
      end

      note_seen(pid, name, values) unless values.empty?
    ensure
      @api.CloseHandle(handle) if handle && handle.to_i != 0
    end

    def aggregate
      missing = []
      total_user = @seen.values.sum { |entry| entry["user"] }
      total_system = @seen.values.sum { |entry| entry["system"] }
      rss_values = @seen.values.map { |entry| entry["rss_kb"] }.compact
      rss = rss_values.max
      read = @seen.values.sum { |entry| entry["read"] }
      write = @seen.values.sum { |entry| entry["write"] }
      ruby_count = @seen.values.count { |entry| entry["name"].to_s.downcase.start_with?("ruby") }

      cpu_user = @seen.empty? ? nil : total_user
      cpu_system = @seen.empty? ? nil : total_system
      read_bytes = @seen.empty? ? nil : read
      write_bytes = @seen.empty? ? nil : write
      rss_peak_kb = @seen.empty? ? nil : rss
      read_bytes, read_reason = BenchM9.normalize_zero_read(read_bytes)
      # task-728: a nil resource value must carry an explicit reason. Declare it
      # as a capability gap instead of fabricating 0 or leaving a bare nil.
      capabilities = []
      if read_reason
        capabilities << {
          "metric" => "read_bytes",
          "status" => "capability_unavailable",
          "reason" => "#{read_reason}: a 0 ReadTransferCount is the no-live-sample sentinel, not a zero-byte read",
        }
      end
      if !@seen.empty? && !(rss_peak_kb.is_a?(Numeric) && rss_peak_kb.positive?)
        rss_peak_kb = nil
        capabilities << {
          "metric" => "rss_peak_kb",
          "status" => "capability_unavailable",
          "reason" => "the Win32 sampler observed no positive RSS value",
        }
      end

      missing << "cpu_user_s" if cpu_user.nil?
      missing << "cpu_system_s" if cpu_system.nil?
      missing << "rss_peak_kb" if rss_peak_kb.nil? && capabilities.none? { |entry| entry["metric"] == "rss_peak_kb" }
      missing << "read_bytes" if read_bytes.nil? && read_reason.nil?
      missing << "write_bytes" if write_bytes.nil?
      missing << "ruby_process_count" if @seen.empty?

      result = {
        "cpu_user_s" => cpu_user,
        "cpu_system_s" => cpu_system,
        "rss_peak_kb" => rss_peak_kb,
        "read_bytes" => read_bytes,
        "write_bytes" => write_bytes,
        "process_count" => @seen.empty? ? nil : @seen.size,
        "ruby_process_count" => @seen.empty? ? nil : ruby_count,
      }
      result["capabilities"] = capabilities
      result["unmeasured"] = missing.uniq.map { |metric| { "metric" => metric, "reason" => "no process sample observed" } }
      result
    end
  end

  class LinuxCollector
    include ProcessRunner

    attr_reader :name

    def initialize(sample_ms: DEFAULT_SAMPLE_MS)
      require_relative "bench_m8_collector"
      @inner = BenchM8::LinuxCollector.new(poll_ms: sample_ms)
      @name = "linux-proc-sampling"
    end

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      # task-728: the child is reaped inside the inner collector, so the delta
      # of the reaped-children CPU times is the rusage fallback when /proc
      # sampling misses the value.
      before = Process.times
      raw = @inner.run(
        command,
        env: env,
        chdir: chdir,
        stdout_path: stdout_path,
        stderr_path: stderr_path,
        timeout_s: timeout_s
      )
      after = Process.times
      rusage = { user: after.cutime - before.cutime, system: after.cstime - before.cstime }
      BenchM9.linux_collector_result(raw, name: @name, rusage: rusage)
    end
  end

  # task-657: derive unmeasured metrics from a measured-metrics map and the
  # declared capability list. A metric that is declared as a capability gap is
  # never reported as unmeasured (it is expected-unavailable, not missing);
  # only metrics that are neither declared nor numeric become unmeasured.
  # Mirrors the Linux collector's declared-skip so macOS/Windows collectors
  # cannot produce false "unmeasured" failures for declared gaps (task-640).
  def self.derive_unmeasured_metrics(metrics, capabilities, reason: "collector missing metric")
    declared = capabilities.filter_map { |entry| entry["metric"] if entry.is_a?(Hash) }
    metrics.each_with_object([]) do |(metric, value), list|
      next if declared.include?(metric)

      list << { "metric" => metric, "reason" => reason } unless value.is_a?(Numeric)
    end
  end

  # task-728: a 0 read counter is the collector's "no live sample" sentinel, not
  # a real zero-byte read. Normalize it to nil and carry the reason so the
  # assertion treats it as unmeasured instead of passing on a fabricated 0.
  def self.normalize_zero_read(value)
    return [value, nil] unless value.is_a?(Numeric) && value.zero?

    [nil, "zero-or-unavailable"]
  end

  # task-728: the ABI tamper edits the record, which also changes the evaluation
  # fingerprint the record is matched against, so S5abi observes an entry-level
  # miss. Record the reason the run actually reported instead of asserting the
  # store-level ABI verdict blindly.
  def self.abi_tamper_observation(fast_path)
    reasons = Array(fast_path.is_a?(Hash) ? fast_path["blocking_reasons"] : nil)
    store_reason = "facts-mismatch:ruby_api_version"
    reached = reasons.include?(store_reason)
    {
      "observed_reasons" => reasons,
      "store_level_reason" => store_reason,
      "store_level_reachable" => reached,
      "note" => reached ? "store-level ABI verdict observed" : "store-level ABI verdict not reached; earlier gate(s): #{reasons.join(", ")}",
    }
  end

  def self.linux_collector_result(raw, name: "linux-proc-sampling", rusage: nil)
    io = raw[:tree_io] || raw[:root_io] || {}
    read = io[:read_bytes]
    read = io[:rchar] unless read.is_a?(Numeric)
    read, read_reason = normalize_zero_read(read)
    write = io[:write_bytes]
    write = io[:wchar] unless write.is_a?(Numeric)
    cpu_user = raw[:tree_cpu_user_s]
    cpu_user = raw[:root_cpu_user_s] unless cpu_user.is_a?(Numeric)
    cpu_system = raw[:tree_cpu_system_s]
    cpu_system = raw[:root_cpu_system_s] unless cpu_system.is_a?(Numeric)
    rusage_used = false
    if rusage.is_a?(Hash)
      if !cpu_user.is_a?(Numeric) && rusage[:user].is_a?(Numeric)
        cpu_user = rusage[:user]
        rusage_used = true
      end
      if !cpu_system.is_a?(Numeric) && rusage[:system].is_a?(Numeric)
        cpu_system = rusage[:system]
        rusage_used = true
      end
    end
    rss = raw[:tree_rss_peak_kb]
    rss = raw[:root_rss_peak_kb] unless rss.is_a?(Numeric)
    exit_code = raw.key?(:exit_status) ? raw[:exit_status] : raw[:exit_code]
    ruby_count = raw[:ruby_process_count]

    mapped = {
      "cpu_user_s" => cpu_user,
      "cpu_system_s" => cpu_system,
      "rss_peak_kb" => rss,
      "read_bytes" => read,
      "write_bytes" => write,
      "process_count" => raw[:observed_process_count],
      "ruby_process_count" => ruby_count,
    }
    # task-640: the m8 collector declares sampling-related capability gaps in
    # the sample itself (empty window / incomplete tree). Keep those alongside
    # the byte-level IO gap; never declare a metric that mapped to a number.
    capabilities = linux_unavailable_io_capabilities(read: read, write: write, read_reason: read_reason) +
                   linux_sampling_capabilities(raw, mapped)
    capabilities = capabilities.uniq { |entry| entry["metric"] }
    unmeasured = derive_unmeasured_metrics(mapped, capabilities, reason: "Linux collector missing metric")

    {
      "collector" => name,
      "coverage" => raw[:coverage] || "sampled /proc process tree lower bound",
      "wall_s" => raw[:wall_s],
      "cpu_user_s" => cpu_user,
      "cpu_system_s" => cpu_system,
      "cpu_source" => rusage_used ? "rusage-fallback" : "sampler",
      "rss_peak_kb" => rss,
      "read_bytes" => read,
      "write_bytes" => write,
      "process_count" => raw[:observed_process_count],
      "ruby_process_count" => ruby_count,
      "exit_code" => exit_code,
      "timed_out" => raw[:timed_out],
      "unmeasured" => unmeasured,
      "capabilities" => capabilities,
    }
  end

  # task-640: copy the m8 sample-level sampling gaps into the mapped result.
  # A raw result built by an older collector (or a test fixture) has no
  # `capabilities` key; absence means "nothing declared", not "measured".
  # When the collector did sample but the final mapped metric is still nil
  # (for example GNU time root accounting was unavailable), synthesize the gap
  # from the sample evidence so a nil is never mistaken for a contract failure.
  def self.linux_sampling_capabilities(raw, mapped)
    entries = raw[:capabilities].is_a?(Array) ? raw[:capabilities] : []
    declared = entries.select { |entry| entry.is_a?(Hash) }.to_h { |entry| [entry["metric"], entry] }
    sampling_evidence = raw.key?(:observed_process_count) || raw.key?(:tree_incomplete) || raw.key?(:capabilities)
    return [] unless sampling_evidence

    reason =
      if raw[:observed_process_count].to_i.zero?
        "no process samples were observed in the sampling window"
      elsif raw[:tree_incomplete]
        "process tree incomplete; descendant processes were missed"
      else
        "sampling did not yield a usable value (process exited before a sample or root accounting was unavailable)"
      end
    %w[cpu_user_s cpu_system_s rss_peak_kb ruby_process_count].filter_map do |metric|
      next unless mapped[metric].nil?

      entry = declared[metric]
      next if entry && entry["status"] != "capability_unavailable"

      {
        "metric" => metric,
        "status" => "capability_unavailable",
        "reason" => entry && !entry["reason"].to_s.empty? ? entry["reason"].to_s : "#{reason}; #{metric} cannot be attributed from this sample",
      }
    end
  end

  # task-637/task-640: byte counters are declared when absent. task-640 also
  # treats a non-positive value as the collector's "no live sample" sentinel:
  # a 0 means the window never read the counter, not that the process read
  # zero bytes.
  def self.linux_unavailable_io_capabilities(read:, write:, read_reason: nil)
    {
      "read_bytes" => read,
      "write_bytes" => write,
    }.filter_map do |metric, value|
      # read_bytes assertions require > 0, so a 0 read is a sentinel too.
      # write_bytes assertions accept any numeric value (including 0), so a
      # numeric write is a real measurement and must not be declared.
      next if value.is_a?(Numeric) && (metric == "write_bytes" || value.positive?)

      reason =
        if metric == "read_bytes" && read_reason
          "#{read_reason}: 0 is not a real zero-byte count; the sampling window saw no live process sample"
        elsif value.is_a?(Numeric)
          "#{metric} is 0 because the sampling window saw no live process sample; 0 is not a real zero-byte count"
        else
          "no reliable byte-level counter without ptrace/eBPF; /proc/<pid>/io is only readable while the process lives"
        end
      { "metric" => metric, "status" => "capability_unavailable", "reason" => reason }
    end
  end

  class MacCollector
    include ProcessRunner

    attr_reader :name

    def initialize(sample_ms: DEFAULT_SAMPLE_MS)
      @sample_ms = sample_ms
      @name = "macos-ps-sampling"
    end

    # task-640: Ruby processes can appear in any snapshot, not only the last
    # one. Merge the pids seen by each snapshot so a short-lived child is not
    # lost just because the final `ps` no longer shows it.
    def self.track_ruby_pids(ruby_pids, snapshot)
      Array(snapshot[:ruby_pids]).each { |ruby_pid| ruby_pids[ruby_pid] = true }
    end

    # nil (not 0) when the window saw no process at all; otherwise the distinct
    # Ruby pids accumulated across snapshots.
    def self.ruby_process_count(observed, ruby_pids)
      observed.empty? ? nil : ruby_pids.size
    end

    # task-664: a window is only measurable when at least one injected snapshot
    # actually contained a ps row for the root or its subtree. A collector that
    # never saw a row has no CPU/RSS measurement; it must report nil, never 0.0.
    def self.window_saw_root?(snapshots)
      Array(snapshots).any? { |snapshot| snapshot[:rows].to_i.positive? }
    end

    # Pure aggregation over injected snapshots (`rows` counts the matched ps
    # rows). Zero rows across the whole window means the collector failed, so
    # cpu_total_s/rss_peak_kb stay nil instead of a fabricated 0.
    def self.window_metrics(snapshots)
      snapshots = Array(snapshots)
      saw_root = window_saw_root?(snapshots)
      max_rss_kb = 0
      cpu_s = 0.0
      observed = Hash.new(0)
      ruby_pids = {}
      snapshots.each do |snapshot|
        max_rss_kb = [max_rss_kb, snapshot[:rss_kb].to_i].max
        cpu_s = [cpu_s, snapshot[:cpu_s].to_f].max
        Array(snapshot[:pids]).each { |seen_pid| observed[seen_pid] += 1 }
        track_ruby_pids(ruby_pids, snapshot)
      end
      {
        "cpu_total_s" => saw_root ? cpu_s : nil,
        "rss_peak_kb" => saw_root && max_rss_kb.positive? ? max_rss_kb : nil,
        "process_count" => observed.empty? ? nil : observed.size,
        "ruby_process_count" => ruby_process_count(observed, ruby_pids),
        "root_seen" => saw_root,
      }
    end

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      started = now
      pid = Process.spawn(env, *command, chdir: chdir, out: stdout_path, err: stderr_path)
      samples = 0
      snapshots = []
      timed_out = false
      status = nil
      deadline = started + timeout_s
      loop do
        snap = sample_process_tree(pid)
        samples += 1
        snapshots << snap
        done = Process.waitpid(pid, Process::WNOHANG)
        if done
          status = $?
          break
        end
        if now > deadline
          kill_tree(pid)
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
          status = $?
          timed_out = true
          break
        end
        sleep(@sample_ms / 1000.0)
      end
      wall = now - started
      snapshots << sample_process_tree(pid)
      metrics = MacCollector.window_metrics(snapshots)
      root_seen = metrics.delete("root_seen")
      capabilities = BenchM9.mac_unavailable_io_capabilities
      # task-664: when the sampler never saw the root tree there is no CPU/RSS
      # measurement at all. Declare those metrics unavailable so the resource
      # assertions read as a collection gap rather than a product regression;
      # the collector status below is what makes the run fail.
      unless root_seen
        reason = "macOS ps sampler never observed the root process tree"
        capabilities += [
          { "metric" => "cpu_total_s", "status" => "capability_unavailable", "reason" => reason },
          { "metric" => "rss_peak_kb", "status" => "capability_unavailable", "reason" => reason },
        ]
      end
      # task-657: skip unmeasured for metrics that are declared capabilities
      # (read_bytes/write_bytes/cpu_user_s/cpu_system_s declared-unavailable on
      # macOS), mirroring linux_collector_result. Only truly-missing,
      # undeclared metrics become unmeasured; declared gaps stay known_gap.
      unmeasured = BenchM9.derive_unmeasured_metrics(metrics, capabilities, reason: "macOS collector missing metric")
      {
        "collector" => @name,
        "collector_status" => root_seen ? "ok" : "failed",
        "collector_failed" => !root_seen,
        "root_seen" => root_seen,
        "coverage" => "sampled ps process tree lower bound at #{@sample_ms} ms; short-lived processes may be missed; ps reports combined CPU time; IO byte counters unavailable on macOS",
        "wall_s" => wall,
        "cpu_user_s" => nil,
        "cpu_system_s" => nil,
        "cpu_total_s" => metrics["cpu_total_s"],
        "rss_peak_kb" => metrics["rss_peak_kb"],
        "read_bytes" => nil,
        "write_bytes" => nil,
        "process_count" => metrics["process_count"],
        "ruby_process_count" => metrics["ruby_process_count"],
        "exit_code" => status&.exitstatus,
        "timed_out" => timed_out,
        "samples" => samples,
        "sample_ms" => @sample_ms,
        "unmeasured" => unmeasured,
        "capabilities" => capabilities,
      }
    end

    def sample_process_tree(root_pid)
      table = BenchM9.ps_snapshot
      pids = BenchM9.descendant_pids(root_pid, table)
      pids = [root_pid] if pids.empty? && BenchM9.pid_alive?(root_pid)
      rows = 0
      rss_kb = 0
      cpu_s = 0.0
      ruby_pids = []
      pids.each do |pid|
        row = table[pid]
        next unless row

        rows += 1
        rss_kb += row[:rss_kb].to_i
        cpu_s += row[:cpu_s].to_f
        comm = row[:comm].to_s.downcase
        ruby_pids << pid if comm == "ruby" || comm.end_with?("/ruby")
      end
      { pids: pids, rss_kb: rss_kb, cpu_s: cpu_s, ruby_pids: ruby_pids, rows: rows }
    rescue StandardError
      { pids: [], rss_kb: 0, cpu_s: 0.0, ruby_pids: [], rows: 0 }
    end
  end

  # task-635: ps reports one combined CPU time per process, so macOS cannot
  # split user from system time. The split is declared as a capability gap while
  # the combined total still counts as measured CPU.
  def self.mac_unavailable_io_capabilities
    [
      {
        "metric" => "read_bytes",
        "status" => "capability_unavailable",
        "reason" => "macOS has no /proc and BSD time does not report byte counters",
      },
      {
        "metric" => "write_bytes",
        "status" => "capability_unavailable",
        "reason" => "macOS has no /proc and BSD time does not report byte counters",
      },
      {
        "metric" => "cpu_user_s",
        "status" => "capability_unavailable",
        "reason" => "macOS ps reports combined CPU time; the user/system split is unavailable",
      },
      {
        "metric" => "cpu_system_s",
        "status" => "capability_unavailable",
        "reason" => "macOS ps reports combined CPU time; the user/system split is unavailable",
      },
    ]
  end

  def self.parse_ps_time(value)
    text = value.to_s.strip
    return nil if text.empty?

    days = 0
    if text.include?("-")
      day_text, text = text.split("-", 2)
      return nil unless day_text.match?(/\A\d+\z/)

      days = day_text.to_i
    end
    parts = text.split(":")
    return nil if parts.empty? || parts.length > 3
    return nil unless parts.all? { |part| part.match?(/\A\d+(?:\.\d+)?\z/) }

    seconds = parts.pop.to_f
    minutes = parts.pop.to_f
    hours = parts.empty? ? 0.0 : parts.pop.to_f
    ((days * 24 + hours) * 60 + minutes) * 60 + seconds
  end

  def self.ps_snapshot
    output = `ps -axo pid=,ppid=,rss=,time=,comm= 2>/dev/null`
    return {} unless $?.respond_to?(:success?) && $?.success?

    table = {}
    output.each_line do |line|
      stripped = line.strip
      next if stripped.empty?

      match = stripped.match(/\A(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s+(.*)\z/)
      next unless match

      pid = match[1].to_i
      table[pid] = {
        ppid: match[2].to_i,
        rss_kb: match[3].to_i,
        cpu_s: parse_ps_time(match[4]) || 0.0,
        comm: match[5].to_s.strip,
      }
    end
    table
  rescue StandardError
    {}
  end

  def self.descendant_pids(root_pid, table)
    children = Hash.new { |hash, key| hash[key] = [] }
    table.each do |pid, row|
      children[row[:ppid]] << pid
    end
    queue = [root_pid]
    seen = {}
    out = []
    until queue.empty?
      current = queue.shift
      next if seen[current]

      seen[current] = true
      out << current if table.key?(current) || current == root_pid
      children[current].each { |child| queue << child unless seen[child] }
    end
    out
  end

  def self.pid_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  rescue StandardError
    false
  end

  def self.darwin_host?
    RbConfig::CONFIG["host_os"].to_s.match?(/darwin/i)
  end

  def self.linux_host?
    RbConfig::CONFIG["host_os"].to_s.match?(/linux/i)
  end

  def self.build_collector(sample_ms:)
    if Gem.win_platform?
      Win32Collector.new(sample_ms: sample_ms)
    elsif File.directory?("/proc") && File.executable?("/usr/bin/time")
      LinuxCollector.new(sample_ms: sample_ms)
    elsif darwin_host?
      MacCollector.new(sample_ms: sample_ms)
    else
      NullCollector.new(reason: "no Win32, /proc+/usr/bin/time or macOS ps collector available")
    end
  rescue StandardError => error
    NullCollector.new(reason: "collector initialisation failed: #{error.class}: #{error.message}")
  end

  def self.expectation_of(assertion)
    value = assertion["expectation"]
    value.nil? ? "pass" : value
  end

  def self.reason_of(assertion)
    assertion.is_a?(Hash) ? assertion["reason"].to_s.strip : ""
  end

  def self.assertion_counts(assertions)
    {
      "passed" => assertions.count { |entry| expectation_of(entry) == "pass" && entry["pass"] == true },
      "known_gap" => assertions.count { |entry| expectation_of(entry) == "known_gap" && entry["pass"] != true },
      "failed" => assertions.count { |entry| expectation_of(entry) == "pass" && entry["pass"] != true },
      "unexpected_pass" => assertions.count { |entry| expectation_of(entry) == "known_gap" && entry["pass"] == true },
    }
  end

  # task-640: an assertion's expectation comes from the capabilities declared by
  # the samples in that scenario, not from the host platform. A scenario whose
  # sample says "cpu_user_s unavailable" expects its cpu_measured assertion to be
  # red (known_gap); the same assertion stays a hard pass in a scenario whose
  # sample measured CPU. `samples: nil` means "no sample detail" (for example
  # --list-scenarios) and falls back to the platform-level IO declaration.
  def self.resource_metrics_for(assertion_id)
    case assertion_id
    when /\.cpu_measured\z/ then %w[cpu_user_s cpu_system_s]
    when /\.rss_measured\z/ then %w[rss_peak_kb]
    when /\.zero_ruby_processes\z/ then %w[ruby_process_count]
    when /\.io_read_measured\z/ then %w[read_bytes]
    when /\.io_measured\z/ then %w[write_bytes]
    when /\.nochange_write_lower_bound\z/ then %w[write_bytes]
    else []
    end
  end

  def self.capability_metrics(samples)
    Array(samples).flat_map { |sample| sample.is_a?(Hash) ? Array(sample["capabilities"]) : [] }
                  .select { |entry| entry.is_a?(Hash) && entry["status"] == "capability_unavailable" }
                  .map { |entry| entry["metric"] }
                  .compact
                  .uniq
  end

  # task-635/task-637: neither macOS nor Linux can sample byte-level IO
  # reliably, so the no-detail matrix declares IO as known_gap on both POSIX
  # hosts; only Windows must pass it. Reports with sample detail use the
  # per-sample capabilities above instead.
  def self.io_assertion_expectation(darwin: darwin_host?, linux: linux_host?)
    darwin || linux ? "known_gap" : "pass"
  end

  # task-647: the fast-path hit and the compatibility run print the same install
  # result on stdout; only the wrappers' own diagnostics (`bridge:`, `fast-path:`)
  # and absolute cache paths differ. Drop exactly those lines and keep the rest,
  # including blank lines, so the comparison still catches real output drift.
  def self.normalize_compat_stdout(text)
    text.each_line.reject do |line|
      stripped = line.strip
      stripped.start_with?("bridge:", "fast-path:") || stripped.include?(".celerite")
    end.join
  end

  # task-652: stderr needs the same normalization as stdout before hit vs compat
  # can be compared. The wrappers emit diagnostics that legitimately differ
  # between the two runs: `bridge:` (procs/rpc counters), `fast-path:` (hit or
  # miss plus record digests/nonces), and absolute `.celerite-cache` paths. Any
  # other stderr line - a warning, an error, a stack frame - is kept verbatim so
  # the comparison still catches real diagnostics drift.
  def self.normalize_compat_stderr(text)
    normalize_compat_stdout(text)
  end

  # task-690: existence-only residue check for S7.failure_cleanup. A failed
  # install must leave neither the installed gem file nor its installed-spec
  # gemspec behind; checking only the gem file (installed_hello) cannot see a
  # leftover specifications/hello-1.0.0.gemspec. No file content is read.
  def self.hello_residue(dir, ruby_abi)
    {
      "gem_file" => File.file?(File.join(dir, "vendor", "bundle", "ruby", ruby_abi, "gems", "hello-1.0.0", "lib", "hello.rb")),
      "spec_file" => File.file?(File.join(dir, "vendor", "bundle", "ruby", ruby_abi, "specifications", "hello-1.0.0.gemspec")),
    }
  end

  # task-647: `--bundler-ref` selects the emulated reference Bundler release. The
  # effective selectors are CELERITE_PROFILE_BUNDLER_VERSION (Celerite::Profile)
  # and CELERITE_REFERENCE_BUNDLER_VERSION (forwarded to the bridge from that
  # profile; setting it alone is overwritten), plus the 2.7.2 reference lib.
  # The default returns {} so the default path's child environment keeps the
  # exact bytes it had before this task.
  def self.bundler_ref_env(ref)
    return {} if ref == DEFAULT_BUNDLER_REF

    env = { "CELERITE_REFERENCE_BUNDLER_VERSION" => ref }
    if ref == BUNDLER_REF_272
      env["CELERITE_PROFILE_BUNDLER_VERSION"] = ref
      lib = bundler_272_lib
      env["CELERITE_REFERENCE_BUNDLER_LIB"] = lib if lib
    end
    env
  end

  def self.bundler_272_lib
    BUNDLER_272_LIB_CANDIDATES.find { |path| File.directory?(path) }
  end

  # Rejects a flag with no value instead of silently running the default profile.
  def self.parse_bundler_ref(value)
    if value.nil? || value.empty?
      raise ArgumentError, "--bundler-ref needs a version"
    end

    value
  end

  # task-652: a Bundler 2.7 lock has no CHECKSUMS section, so the app-cache
  # checksum gate in src/celerite/install_fast_path.cr can never verify the
  # installed gem archives and the fast path fails closed by design. The
  # zero-* and checksum gates below therefore cannot turn green under that
  # profile; that is a product capability boundary, not a regression. The
  # reference 2.7 profile declares exactly these six assertions as known_gap,
  # each with a fixed reason so --evaluate can reject a report that drops it.
  # task-689: S6d.zero_procs_rpc / S6d.zero_ruby_processes were removed from
  # this list after two consecutive measured 2.7.2 runs (task-688 evidence,
  # Windows --runs 1) showed the native no-change install hitting the fast
  # path (hit=true, procs=0, rpc=0, digest=73c6c8891162) instead of failing
  # closed; the declaration now follows that measurement.
  # task-732: the S5d/S5f install miss is the app-cache checksum gate
  # (src/celerite/install_fast_path.cr:588): a 2.7 lock has no CHECKSUMS, so
  # the vendor/cache archives cannot be verified and the gate fails closed.
  # S6d/S5a hit only because they drop vendor/cache first. Root cause and
  # impact: docs/roadmap-evidence/M8-l168-bundler-272-fast-path.md.
  TWO_SEVEN_FAST_PATH_REASON = "2.7 lock has no CHECKSUMS: fast path fails closed by design"
  TWO_SEVEN_CHECKSUM_REASON = "2.7 lock has no CHECKSUMS: the tampered archive cannot be rejected"
  TWO_SEVEN_KNOWN_GAPS = %w[
    S5d.zero_rpc S5d.zero_ruby_processes S5f.fast_path_hit S5f.zero_rpc
    S5f.zero_ruby_processes S7.checksum_rejected
  ].freeze

  def self.two_seven_profile?(bundler_ref)
    ref = bundler_ref.to_s
    ref == "2.7" || ref.start_with?("2.7.")
  end

  def self.profile_known_gap_reason(assertion_id, bundler_ref)
    return nil unless two_seven_profile?(bundler_ref)
    return nil unless TWO_SEVEN_KNOWN_GAPS.include?(assertion_id)

    assertion_id == "S7.checksum_rejected" ? TWO_SEVEN_CHECKSUM_REASON : TWO_SEVEN_FAST_PATH_REASON
  end

  def self.declared_expectation(scenario_id, assertion_id, **options)
    declared_expectation_details(scenario_id, assertion_id, **options)["expectation"]
  end

  # Returns {"expectation" => "pass"|"known_gap", "reason" => String|nil}. The
  # reason is required for every known_gap: contract_violations rejects a
  # report whose known_gap carries no reason, so a gap can never be declared
  # silently. The 2.7 profile is checked first; it overrides the default
  # matrix without changing the default profile's bytes.
  def self.declared_expectation_details(scenario_id, assertion_id, darwin: darwin_host?, linux: linux_host?, samples: nil,
    bundler_ref: DEFAULT_BUNDLER_REF)
    profile_reason = profile_known_gap_reason(assertion_id, bundler_ref)
    return { "expectation" => "known_gap", "reason" => profile_reason } if profile_reason

    scenario = SCENARIO_BY_ID[scenario_id]
    return pass_declaration unless scenario

    metric_expectation = resource_metrics_for(assertion_id)
    if samples
      declared = capability_metrics(samples)
      if assertion_id.end_with?(".cpu_measured")
        # The assertion is satisfied by cpu_total_s (macOS reports a combined
        # total, Linux derives it from the split). Only a sample that has no
        # total at all and declares both split metrics is a CPU capability gap;
        # declaring the split alone must not turn a green total into known_gap.
        total_missing = samples.all? { |sample| sample["cpu_total_s"].nil? }
        return gap_declaration("CPU split unavailable: #{declared.join(", ")}") if total_missing && metric_expectation.all? { |metric| declared.include?(metric) }
        return pass_declaration
      end
      # task-640: POSIX byte-level IO is a platform capability gap regardless of
      # whether the sampler happened to return a 0 sentinel. Keep the existing
      # darwin/linux declaration for both read and write assertions.
      if assertion_id.end_with?(".io_read_measured")
        return gap_declaration("byte-level IO counters unavailable: read_bytes") if declared.include?("read_bytes")
        return pass_declaration
      end
      if assertion_id.end_with?(".io_measured") || assertion_id.end_with?(".nochange_write_lower_bound")
        return gap_declaration("byte-level IO counters unavailable: write_bytes") if declared.include?("write_bytes")
        return pass_declaration
      end
      if metric_expectation.any? { |metric| declared.include?(metric) }
        return gap_declaration("resource metric unavailable: #{(metric_expectation & declared).join(", ")}")
      end
      # A resource assertion with samples but no declaration is expected to be
      # measured; the platform switch is only the no-detail default.
      return pass_declaration unless metric_expectation.empty?
    elsif assertion_id.end_with?(".io_read_measured")
      return pass_declaration unless io_assertion_expectation(darwin: darwin, linux: linux) == "known_gap"

      return gap_declaration("byte-level IO counters are unavailable on this host")
    end

    return gap_declaration("declared scenario known gap") if Array(scenario[:known_gaps]).include?(assertion_id)

    pass_declaration
  end

  def self.pass_declaration
    { "expectation" => "pass", "reason" => nil }
  end

  def self.gap_declaration(reason)
    { "expectation" => "known_gap", "reason" => reason }
  end

  def self.collector_failure_detail(sample)
    sample = sample.is_a?(Hash) ? sample : {}
    reason = Array(sample["unmeasured"]).filter_map do |entry|
      next unless entry.is_a?(Hash)

      metric = entry["metric"].to_s
      next unless %w[cpu_total_s cpu_user_s cpu_system_s rss_peak_kb process_count ruby_process_count].include?(metric)

      text = entry["reason"].to_s.strip
      text.empty? ? metric : "#{metric}: #{text}"
    end.first
    reason ||= "collector did not observe the root process tree"
    reason
  end

  # task-513: one contract for the runner and --evaluate. A known_gap assertion
  # is expected to be red; if it turns green the product fixed the gap and the
  # harness must fail until the expectation is promoted to "pass".
  def self.contract_violations(report)
    scenarios = report["scenarios"].is_a?(Array) ? report["scenarios"] : []
    assertions = scenarios.flat_map { |scenario| scenario["assertions"].to_a }
    violations = []

    failed = assertions.select { |assertion| expectation_of(assertion) == "pass" && assertion["pass"] != true }
    unless failed.empty?
      details = failed.map { |assertion| "#{assertion["id"]}: #{assertion["detail"]}" }.join("; ")
      violations << "assertion failed: #{details}"
    end

    unexpected = assertions.select { |assertion| expectation_of(assertion) == "known_gap" && assertion["pass"] == true }
    unless unexpected.empty?
      details = unexpected.map { |assertion| "#{assertion["id"]}: #{assertion["detail"]}" }.join("; ")
      violations << "known gap unexpectedly passed: #{details}"
    end

    collector_failures = []
    scenarios.each do |scenario|
      Array(scenario["samples"]).each do |sample|
        next unless sample.is_a?(Hash) && sample["collector_failed"] == true

        collector_failures << {
          "scenario" => scenario["id"],
          "collector" => sample["collector"],
          "detail" => collector_failure_detail(sample),
        }
      end
    end
    if collector_failures.empty? && report["host"].is_a?(Hash) &&
       report["host"]["collector_status"].to_s.start_with?("failed")
      collector_failures << {
        "scenario" => "host",
        "collector" => report["host"]["collector"],
        "detail" => "host.collector_status=#{report["host"]["collector_status"]}",
      }
    end
    unless collector_failures.empty?
      details = collector_failures.map { |entry| "#{entry["scenario"]}: #{entry["detail"]}" }.join("; ")
      violations << "collector failed: #{details}"
    end

    unmeasured = []
    unmeasured.concat(report["unmeasured"]) if report["unmeasured"].is_a?(Array)
    scenarios.each { |scenario| unmeasured.concat(Array(scenario["unmeasured"])) }
    unmeasured = unmeasured.uniq
    violations << "unmeasured metrics present: #{unmeasured.size}" unless unmeasured.empty?

    # task-652: a known_gap is only honest if it carries its fixed reason. A
    # report that drops the reason (or the whole summary entry) is rejected, so
    # a 2.7-profile gap can never be declared silently.
    missing_reasons = assertions.select do |assertion|
      expectation_of(assertion) == "known_gap" && reason_of(assertion).empty?
    end
    unless missing_reasons.empty?
      violations << "known_gap reason missing: #{missing_reasons.map { |assertion| assertion["id"] }.join(", ")}"
    end

    summary_gaps = report["known_gaps"].is_a?(Array) ? report["known_gaps"] : []
    missing_summary_reasons = summary_gaps.select do |gap|
      gap.is_a?(Hash) && gap["reason"].to_s.strip.empty?
    end
    unless missing_summary_reasons.empty?
      violations << "known_gap reason missing in summary: #{missing_summary_reasons.map { |gap| gap["name"] }.join(", ")}"
    end

    violations
  end

  def self.evaluate_report!(report)
    raise AssertionError, "not a #{FORMAT} report" unless report.is_a?(Hash)

    host = report["host"].is_a?(Hash) ? report["host"] : {}
    bundler_ref = host["bundler_ref"].nil? || host["bundler_ref"].to_s.empty? ? DEFAULT_BUNDLER_REF : host["bundler_ref"]
    scenarios = report["scenarios"]
    raise AssertionError, "scenarios must be an array" unless scenarios.is_a?(Array)
    raise AssertionError, "scenario matrix incomplete: #{scenarios.size}/#{SCENARIOS.size}" unless scenarios.size == SCENARIOS.size

    ids = scenarios.map { |scenario| scenario["id"] }
    missing = SCENARIOS.map { |scenario| scenario[:id] } - ids
    raise AssertionError, "missing scenarios: #{missing.join(", ")}" unless missing.empty?

    # The report must not relabel a declared assertion, drop one, or invent one
    # to hide a red pass assertion or a green known gap.
    mismatches = assertion_matrix_violations(scenarios, bundler_ref: bundler_ref)
    raise AssertionError, mismatches.join("; ") unless mismatches.empty?

    # task-517: recompute the summary from the assertions and reject a report
    # whose own summary block disagrees with it.
    summary = summary_violations(report, scenarios)
    raise AssertionError, summary.join("; ") unless summary.empty?

    violations = contract_violations(report)
    raise AssertionError, violations.join("; ") unless violations.empty?

    true
  end

  # task-652: --list-scenarios is profile-aware so the 2.7 matrix (and the fixed
  # reason of every known_gap) can be inspected without running a benchmark.
  def self.scenario_matrix(bundler_ref: DEFAULT_BUNDLER_REF)
    SCENARIOS.map do |scenario|
      {
        "id" => scenario[:id],
        "name" => scenario[:name],
        "definition" => scenario[:definition],
        "assertions" => scenario[:assertions].map do |assertion_id|
          expectation = declared_expectation_details(scenario[:id], assertion_id, bundler_ref: bundler_ref)
          {
            "id" => assertion_id,
            "expectation" => expectation["expectation"],
            "reason" => expectation["reason"],
          }
        end,
        "n" => scenario[:n],
      }
    end
  end

  class Runner
    include ProcessRunner

    # task-647: exposed for the spec's default-value check.
    attr_reader :bundler_ref
    # task-652: lockfile digests captured by prepare!, compared by S5a.
    attr_reader :locks
    # task-666: --gate compares the report this run just built.
    attr_reader :report

    def initialize(runs:, sample_ms:, artifact_dir:, bundler_ref: DEFAULT_BUNDLER_REF)
      @runs = runs
      @sample_ms = sample_ms
      @artifact_dir = File.expand_path(artifact_dir)
      @bundler_ref = BenchM9.parse_bundler_ref(bundler_ref)
      @scratch = File.join(@artifact_dir, "scratch")
      @logs = File.join(@artifact_dir, "logs")
      @collector = BenchM9.build_collector(sample_ms: sample_ms)
      @assertions = []
      @unmeasured = []
      @notes = []
      @hello_gem = nil
      @hello_dep_gem = nil
      @tampered_hello_gem = nil
      @corrupt_cut = nil
      @native_gem = nil
      @native_reference_stdout = nil
      @native_error = nil
      @manifest = nil
      @runtime_dirs = []
      @locks = {}
    end

    def run
      prepare!
      results = SCENARIOS.map { |scenario| run_scenario(scenario) }
      report = build_report(results)
      @report = report
      path = write_report(report)
      puts render_table(report)
      puts "report: #{path}"
      report["passed"] ? 0 : 1
    end

    private

    def prepare!
      FileUtils.rm_rf(@scratch)
      FileUtils.rm_rf(@logs)
      FileUtils.mkdir_p(@scratch)
      FileUtils.mkdir_p(@logs)
      FileUtils.mkdir_p(File.join(@artifact_dir, "src"))
      @home = File.join(@scratch, "home")
      FileUtils.mkdir_p(@home)

      build_hello_dep_gem
      build_hello_gem
      @app_base = build_hello_app
      seed = copy_tree(@app_base, "seed-hello")
      capture(install_command, chdir: seed, env: install_env(seed), label: "seed hello install")
      lock = File.join(seed, "Gemfile.lock")
      raise "seed install did not produce Gemfile.lock" unless File.file?(lock)

      FileUtils.cp(lock, File.join(@app_base, "Gemfile.lock"))
      # task-652: S5a compares the lockfile bytes itself (S4l-style digest), not
      # only the installed tree: a hit must be a true no-op for Gemfile.lock.
      @locks = { "base" => lock_digest(File.join(@app_base, "Gemfile.lock")) }
      manifest_path = manifest_path(seed)
      raise "seed install did not produce a runtime manifest" unless File.file?(manifest_path)

      @manifest = JSON.parse(File.read(manifest_path))
      @runtime_dirs = Array.new(@runs) do |index|
        dir = copy_tree(@app_base, format("runtime-%02d", index + 1))
        capture(install_command, chdir: dir, env: install_env(dir), label: "runtime seed #{index + 1}")
        raise "runtime seed #{index + 1} missing manifest" unless File.file?(manifest_path(dir))

        dir
      end

      build_tampered_hello_gem
      prepare_native!
    end

    def hello_gemspec
      <<~RUBY
        Gem::Specification.new do |spec|
          spec.name = "hello"
          spec.version = "1.0.0"
          spec.summary = "benchmark hello"
          spec.authors = ["celerite bench"]
          spec.files = ["lib/hello.rb", "exe/hello"]
          spec.license = "MIT"
          spec.add_runtime_dependency "hello_dep", ">= 0"
        end
      RUBY
    end

    def build_hello_dep_gem
      source = File.join(@artifact_dir, "src", "hello_dep")
      FileUtils.rm_rf(source)
      write_file(File.join(source, "hello_dep.gemspec"), <<~RUBY)
        Gem::Specification.new do |spec|
          spec.name = "hello_dep"
          spec.version = "1.0.0"
          spec.summary = "benchmark hello dependency"
          spec.authors = ["celerite bench"]
          spec.files = ["lib/hello_dep.rb"]
          spec.license = "MIT"
        end
      RUBY
      write_file(File.join(source, "lib", "hello_dep.rb"), HELLO_DEP_SOURCE)
      gem_path = build_gem(source, "hello_dep")
      @hello_dep_gem = File.join(@artifact_dir, "src", "hello_dep-1.0.0.gem")
      FileUtils.cp(gem_path, @hello_dep_gem)
    end

    # task-707: write the 0755 exec witness (see HELLO_EXEC_SOURCE). Used by
    # both the plain and tampered hello builds so the gemspec `files` list
    # always resolves to a real file with identical content.
    def write_hello_exec(source)
      path = File.join(source, "exe", "hello")
      write_file(path, HELLO_EXEC_SOURCE)
      File.chmod(0o755, path)
    end

    def build_hello_gem
      source = File.join(@artifact_dir, "src", "hello")
      FileUtils.rm_rf(source)
      write_file(File.join(source, "hello.gemspec"), hello_gemspec)
      write_file(File.join(source, "lib", "hello.rb"), HELLO_SOURCE)
      write_hello_exec(source)
      gem_path = build_gem(source, "hello")
      @hello_gem = File.join(@artifact_dir, "src", "hello-1.0.0.gem")
      FileUtils.cp(gem_path, @hello_gem)
      @corrupt_cut = [(last_nonzero_byte(@hello_gem) + 1) / 2, 512].max
    end

    def build_tampered_hello_gem
      source = File.join(@artifact_dir, "src", "hello")
      write_file(File.join(source, "hello.gemspec"), hello_gemspec)
      write_file(File.join(source, "lib", "hello.rb"), TAMPERED_SOURCE)
      write_hello_exec(source)
      gem_path = build_gem(source, "hello-tampered")
      @tampered_hello_gem = File.join(@artifact_dir, "src", "hello-tampered-1.0.0.gem")
      FileUtils.cp(gem_path, @tampered_hello_gem)
      raise "tampered gem has the same checksum as the original" if Digest::SHA256.file(@hello_gem).hexdigest == Digest::SHA256.file(@tampered_hello_gem).hexdigest

      write_file(File.join(source, "lib", "hello.rb"), HELLO_SOURCE)
    end

    def build_hello_app
      dir = File.join(@artifact_dir, "src", "app")
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(File.join(dir, "vendor", "cache"))
      write_file(File.join(dir, "Gemfile"), <<~RUBY)
        source "http://127.0.0.1:9/"
        gem "hello"
      RUBY
      write_file(File.join(dir, "app.rb"), <<~RUBY)
        require "hello"
        puts "app:ok"
        puts Hello.greet
      RUBY
      # `loaded=`/`bundler=` are the historical observation S1/S3/S2 have always
      # printed. `probe_json=` carries the same two values plus the resolved
      # `Bundler.setup` source location, so S2 can tell "no real bundler" apart
      # from "the adapter's own shim" without guessing from a substring.
      write_file(File.join(dir, "probe.rb"), <<~RUBY)
        setup = $LOADED_FEATURES.any? { |feature| feature =~ %r{/bundler/setup\\.rb$} }
        puts "loaded=\#{setup}"
        puts "bundler=\#{defined?(Bundler) ? 1 : 0}"
        require "json"
        bundler_defined = defined?(Bundler)
        location = bundler_defined && Bundler.respond_to?(:setup) ? Bundler.method(:setup).source_location : nil
        puts "probe_json=" + JSON.generate(
          "loaded_feature" => setup,
          "bundler_defined" => bundler_defined,
          "setup_source_file" => location && location[0],
          "setup_source_line" => location && location[1]
        )
      RUBY
      FileUtils.cp(@hello_gem, File.join(dir, "vendor", "cache", "hello-1.0.0.gem"))
      FileUtils.cp(@hello_dep_gem, File.join(dir, "vendor", "cache", "hello_dep-1.0.0.gem"))
      dir
    end

    def prepare_native!
      source = File.join(@artifact_dir, "src", "native-two")
      FileUtils.rm_rf(source)
      write_file(File.join(source, "native-two.gemspec"), <<~RUBY)
        Gem::Specification.new do |spec|
          spec.name = "native-two"
          spec.version = "1.0.0"
          spec.summary = "benchmark native extension"
          spec.authors = ["celerite bench"]
          spec.files = ["lib/native_two.rb", "ext/native_two/extconf.rb", "ext/native_two/native_two.c"]
          spec.extensions = ["ext/native_two/extconf.rb"]
          spec.license = "MIT"
        end
      RUBY
      write_file(File.join(source, "lib", "native_two.rb"), "require \"native_two/native_two\"\n")
      write_file(File.join(source, "ext", "native_two", "extconf.rb"), "require \"mkmf\"\ncreate_makefile(\"native_two/native_two\")\n")
      write_file(File.join(source, "ext", "native_two", "native_two.c"), <<~C)
        #include <ruby.h>
        void Init_native_two(void) {
          rb_define_module("NativeTwo");
        }
      C
      gem_path = build_gem(source, "native-two")
      @native_gem = File.join(@artifact_dir, "src", "native-two-1.0.0.gem")
      FileUtils.cp(gem_path, @native_gem)

      dir = File.join(@artifact_dir, "src", "native-app")
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(File.join(dir, "vendor", "cache"))
      write_file(File.join(dir, "Gemfile"), "source \"http://127.0.0.1:9/\"\ngem \"native-two\"\n")
      write_file(File.join(dir, "app.rb"), <<~RUBY)
        require "native_two"
        puts "app:ok"
        puts NativeTwo.name
      RUBY
      write_file(File.join(dir, "probe.rb"), <<~RUBY)
        require "native_two"
        spec = Gem.loaded_specs["native-two"]
        raise "missing native-two spec" unless spec

        puts "native=\#{NativeTwo.name}"
        puts "spec=\#{spec.full_name}"
      RUBY
      FileUtils.cp(@native_gem, File.join(dir, "vendor", "cache", "native-two-1.0.0.gem"))
      @native_base = dir

      seed = copy_tree(@native_base, "seed-native")
      seed_install = capture(install_command, chdir: seed, env: install_env(seed, toolchain: true), label: "seed native install")
      unless seed_install[:status] == 0
        raise "native seed install failed (#{seed_install[:status]}): #{seed_install[:stderr]}"
      end
      lock = File.join(seed, "Gemfile.lock")
      raise "native seed install did not produce Gemfile.lock" unless File.file?(lock)

      FileUtils.cp(lock, File.join(@native_base, "Gemfile.lock"))
      reference = capture(
        [RbConfig.ruby, "-S", "bundle", "exec", "ruby", "probe.rb"],
        chdir: seed,
        env: base_env(seed),
        label: "native reference load"
      )
      raise "native reference load failed: #{reference[:stderr]}" unless reference[:status] == 0
      @native_reference_stdout = normalized(reference[:stdout])
    rescue StandardError => error
      @native_error = "#{error.class}: #{error.message}"
    end

    def build_gem(source, label)
      output, error, status = Open3.capture3(
        { "RUBYOPT" => "", "RUBYLIB" => "", "BUNDLE_GEMFILE" => nil },
        RbConfig.ruby, "-S", "gem", "build", "#{File.basename(source)}.gemspec",
        chdir: source
      )
      raise "gem build failed for #{label}: #{error}#{output}" unless status.success?

      # task-652: hello_dep also starts with "hello", so match the label exactly.
      gem_name = %w[hello hello-tampered].include?(label) ? "hello-1.0.0.gem" : "#{label}-1.0.0.gem"
      gem = File.join(source, gem_name)
      gem = Dir.glob(File.join(source, "*.gem")).max_by { |path| File.mtime(path) } unless File.file?(gem)
      raise "gem build produced no .gem for #{label}" unless gem && File.file?(gem)

      gem
    end

    def last_nonzero_byte(path)
      data = File.binread(path)
      index = data.bytesize - 1
      index -= 1 while index >= 0 && data.getbyte(index).zero?
      index
    end

    def copy_tree(source, name)
      destination = File.join(@scratch, name)
      FileUtils.rm_rf(destination)
      FileUtils.mkdir_p(destination)
      Dir.children(source).each do |child|
        FileUtils.cp_r(File.join(source, child), destination)
      end
      destination
    end

    def write_file(path, content)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end

    def base_env(dir)
      tmp = File.join(dir, "tmp")
      FileUtils.mkdir_p(tmp)
      env = {
        "BUNDLE_GEMFILE" => File.join(dir, "Gemfile"),
        "BUNDLE_PATH" => File.join(dir, "vendor", "bundle"),
        "BUNDLE_APP_CONFIG" => File.join(dir, ".bundle"),
        "BUNDLE_JOBS" => "2",
        "HOME" => @home,
        "USERPROFILE" => @home,
        "TMP" => tmp,
        "TEMP" => tmp,
        "TMPDIR" => tmp,
        "CELERITE_CACHE_DIR" => File.join(dir, ".celerite-cache"),
        "RUBYOPT" => "",
        "RUBYLIB" => nil,
        "BUNDLE_USER_HOME" => File.join(@home, ".bundle"),
        "BUNDLE_USER_CACHE" => File.join(@home, ".bundle", "cache"),
        "CELERITE_RUNTIME" => nil,
        "CELERITE_RUNTIME_ROOT" => nil,
        "CELERITE_RUNTIME_MANIFEST" => nil,
        "CELERITE_RUNTIME_REQUIRE" => nil,
        "CELERITE_RUNTIME_SCOPE" => nil,
        "CELERITE_RUNTIME_LOCK_DIGEST" => nil,
        "CELERITE_RUNTIME_DEBUG" => nil,
      }
      # task-647: profile selectors are injected only for a non-default
      # `--bundler-ref`; on the default this merge is a no-op.
      env.merge!(BenchM9.bundler_ref_env(@bundler_ref))
      env
    end

    # task-647: the S5p/S5s/S5a runs must observe the product default (fast path
    # on, opt-in switches unset). Nil unsets an inherited CELERITE_FAST_PATH=0 /
    # CELERITE_EVAL_CACHE=0 so a developer shell cannot change the scenario, and
    # the reason switch makes the miss visible on stderr.
    def default_install_env(dir)
      install_env(dir).merge(
        "CELERITE_FAST_PATH" => nil,
        "CELERITE_EVAL_CACHE" => nil,
        "CELERITE_FAST_PATH_DEBUG" => "1"
      )
    end

    # `fast_path: true` turns on the two opt-in switches named by the source
    # (`CELERITE_FAST_PATH`, `CELERITE_EVAL_CACHE`; both must be exactly "1")
    # plus the reason switch. S5 keeps the default (all three unset).
    def install_env(dir, toolchain: false, fast_path: false)
      env = base_env(dir).merge(
        "CELERITE_BRIDGE_STATS" => "1",
        "BUNDLE_FROZEN" => "false",
        "BUNDLE_DEPLOYMENT" => "false"
      )
      if fast_path
        env["CELERITE_FAST_PATH"] = "1"
        env["CELERITE_EVAL_CACHE"] = "1"
        env["CELERITE_FAST_PATH_DEBUG"] = "1"
      end
      env.merge!(toolchain_env) if toolchain
      env
    end

    def toolchain_env
      candidates = ["C:\\msys64\\usr\\bin", "C:\\msys64\\ucrt64\\bin"].select { |path| File.directory?(path) }
      return {} if candidates.empty?

      current = ENV["PATH"].to_s.split(File::PATH_SEPARATOR)
      missing = candidates.reject { |path| current.any? { |entry| entry.casecmp?(path) } }
      { "PATH" => (missing + current).join(File::PATH_SEPARATOR) }
    end

    def adapter_env(dir)
      manifest_path = manifest_path(dir)
      manifest = JSON.parse(File.read(manifest_path))
      base_env(dir).merge(
        "CELERITE_RUNTIME" => nil,
        "CELERITE_RUNTIME_ROOT" => manifest.fetch("install_root"),
        "CELERITE_RUNTIME_MANIFEST" => manifest_path,
        "CELERITE_RUNTIME_LOCK_DIGEST" => manifest.fetch("lockfile_digest"),
        "CELERITE_RUNTIME_REQUIRE" => nil,
        "CELERITE_RUNTIME_SCOPE" => nil,
      )
    end

    def manifest_path(dir)
      File.join(dir, "vendor", "bundle", "ruby", @manifest ? @manifest.fetch("ruby_abi") : RbConfig::CONFIG["ruby_version"], ".celerite-runtime-manifest.json")
    end

    def install_command
      [celerite_bin, "install", "--local"]
    end

    # task-621: `celerite lock` takes no switches; the argv is exactly
    # ["lock"]. Confirmed in src/celerite/cli/commands.cr (`lock` :2985,
    # `run_lock` :3028), which is where LockFastPath.attempt is called.
    def lock_command
      [celerite_bin, "lock"]
    end

    def lock_path(dir)
      File.join(dir, "Gemfile.lock")
    end

    def lock_digest(path)
      File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
    end

    def celerite_bin
      @celerite_bin ||= begin
        path = Gem.win_platform? ? File.join(ROOT, "bin", "celerite.exe") : File.join(ROOT, "bin", "celerite")
        raise "#{path} is missing; run `shards build` first" unless File.file?(path)

        path
      end
    end

    def capture(command, chdir:, env:, label:)
      stdout_path = File.join(@logs, "#{label.tr(" /", "__")}.out")
      stderr_path = File.join(@logs, "#{label.tr(" /", "__")}.err")
      stdout, stderr, status = Open3.capture3(env, *command, chdir: chdir)
      File.write(stdout_path, stdout)
      File.write(stderr_path, stderr)
      {
        command: command,
        stdout: stdout,
        stderr: stderr,
        status: status.exitstatus,
        stdout_path: stdout_path,
        stderr_path: stderr_path,
      }
    end

    def measure(scenario_id, index, command, chdir:, env:, timeout_s: 300)
      stdout_path = File.join(@logs, format("%s-%02d.out", scenario_id.downcase, index + 1))
      stderr_path = File.join(@logs, format("%s-%02d.err", scenario_id.downcase, index + 1))
      metrics = @collector.run(
        command,
        env: env,
        chdir: chdir,
        stdout_path: stdout_path,
        stderr_path: stderr_path,
        timeout_s: timeout_s
      )
      metrics.merge(
        "command" => command,
        "stdout" => read_capped(stdout_path),
        "stderr" => read_capped(stderr_path),
        "stdout_path" => stdout_path,
        "stderr_path" => stderr_path
      )
    end

    def assertion(id, description, pass, detail, expectation: "pass")
      entry = {
        "id" => id,
        "description" => description,
        "expectation" => expectation,
        "pass" => pass,
        "detail" => detail,
      }
      @assertions << entry
      entry
    end

    def resource_assertions(scenario_id, samples)
      cpu_user_values = samples.map { |sample| sample["cpu_user_s"] }
      cpu_system_values = samples.map { |sample| sample["cpu_system_s"] }
      cpu_values = samples.map { |sample| cpu_seconds(sample) }
      rss_values = samples.map { |sample| sample["rss_peak_kb"] }
      read_values = samples.map { |sample| sample["read_bytes"] }

      # task-625: CPU 用户态+内核态 > 0，或采样器明确给出了值；极快运行允许总和为 0.0。
      # Accept explicit numeric samples (sum may be 0.0 on a very fast run).
      # task-635: macOS ps only reports combined CPU time, so the measured
      # criterion is the total (cpu_seconds accepts cpu_total_s or the split).
      cpu_measured = cpu_values.all? { |value| value.is_a?(Numeric) }
      cpu_positive = cpu_values.any? { |value| value.is_a?(Numeric) && value > 0 }
      rss_measured = rss_values.all? { |value| value.is_a?(Numeric) && value > 0 }
      read_measured = read_values.all? { |value| value.is_a?(Numeric) && value > 0 }
      [
        assertion(
          "#{scenario_id}.cpu_measured",
          "CPU user+system seconds were sampled (positive sum or explicit numeric sample)",
          cpu_measured && (cpu_positive || cpu_values.any? { |value| value.is_a?(Numeric) }),
          { "cpu_user_s" => cpu_user_values, "cpu_system_s" => cpu_system_values, "cpu_total_s" => cpu_values }.inspect
        ),
        assertion(
          "#{scenario_id}.rss_measured",
          "RSS peak KiB was sampled (> 0)",
          rss_measured,
          rss_values.inspect
        ),
        assertion(
          "#{scenario_id}.io_read_measured",
          "read_bytes was sampled (> 0)",
          read_measured,
          read_values.inspect
        ),
      ]
    end

    def cpu_seconds(sample)
      total = sample["cpu_total_s"]
      return total.to_f if total.is_a?(Numeric)

      user = sample["cpu_user_s"]
      system = sample["cpu_system_s"]
      return nil unless user.is_a?(Numeric) || system.is_a?(Numeric)

      user.to_f + system.to_f
    end

    # task-657: bridge RPC/procs per sample for the report table/JSON.
    # Source by scenario (per task): S5/S5d/S5f/S5l/S5lf/S6d use sample["bridge"];
    # S5a uses sample["fast_path"] (which carries merged bridge stats); S5l also
    # records the first lock as sample["first_lock_bridge"]. Values are nil when
    # the scenario has no bridge measurement (no "0" fabrication).
    def bridge_metric_values(samples)
      samples.map do |sample|
        source = [sample["bridge"], sample["fast_path"]].find do |candidate|
          candidate.is_a?(Hash) && (!candidate["rpc"].nil? || !candidate["procs"].nil? || !candidate["reason"].nil?)
        end
        rpc = source && source["rpc"]
        procs = source && source["procs"]
        reason = if source && source.key?("rpc") && source.key?("procs") && source["reason"]
                   source["reason"]
                 elsif rpc.nil? && procs.nil?
                   "not-sampled"
                 end
        { "rpc" => rpc, "procs" => procs, "reason" => reason }
      end
    end

    def metric_reason(sample, metric)
      return nil if sample[metric].is_a?(Numeric)

      capabilities = Array(sample["capabilities"])
      entry = capabilities.find { |capability| capability.is_a?(Hash) && capability["metric"] == metric }
      if entry.nil? && metric.start_with?("cpu_")
        entry = capabilities.find { |capability| capability.is_a?(Hash) && capability["metric"] == "cpu_total_s" }
      end
      return entry["reason"] if entry

      unmeasured = Array(sample["unmeasured"]).find { |item| item.is_a?(Hash) && item["metric"] == metric }
      unmeasured && unmeasured["reason"]
    end

    def resource_values(samples)
      bridge = bridge_metric_values(samples)
      values = {
        "wall_s" => samples.map { |sample| sample["wall_s"] },
        "cpu_user_s" => samples.map { |sample| sample["cpu_user_s"] },
        "cpu_system_s" => samples.map { |sample| sample["cpu_system_s"] },
        "cpu_total_s" => samples.map { |sample| sample["cpu_total_s"] },
        "rss_peak_kb" => samples.map { |sample| sample["rss_peak_kb"] },
        "read_bytes" => samples.map { |sample| sample["read_bytes"] },
        "write_bytes" => samples.map { |sample| sample["write_bytes"] },
        "bridge_rpc" => bridge.map { |entry| entry["rpc"] },
        "bridge_procs" => bridge.map { |entry| entry["procs"] },
        "bridge_rpc_reason" => bridge.map { |entry| entry["rpc"].nil? ? entry["reason"] : nil },
        "bridge_procs_reason" => bridge.map { |entry| entry["procs"].nil? ? entry["reason"] : nil },
        "cpu_user_reason" => samples.map { |sample| metric_reason(sample, "cpu_user_s") },
        "cpu_system_reason" => samples.map { |sample| metric_reason(sample, "cpu_system_s") },
        "rss_reason" => samples.map { |sample| metric_reason(sample, "rss_peak_kb") },
        "read_reason" => samples.map { |sample| metric_reason(sample, "read_bytes") },
      }
      # S5l records the first lock's bridge separately; expose it so the
      # first-vs-second lock shape is visible without guessing.
      if samples.any? { |sample| sample["first_lock_bridge"].is_a?(Hash) }
        values["first_lock_bridge_rpc"] = samples.map { |sample| sample.dig("first_lock_bridge", "rpc") }
        values["first_lock_bridge_procs"] = samples.map { |sample| sample.dig("first_lock_bridge", "procs") }
      end
      values
    end

    def add_unmeasured(metric, reason, scenario: nil)
      entry = { "metric" => metric, "reason" => reason }
      entry["scenario"] = scenario if scenario
      @unmeasured << entry
    end

    def stats(values)
      numbers = Array(values).compact.select { |value| value.is_a?(Numeric) }
      return nil if numbers.empty?

      sorted = numbers.sort
      middle = sorted.size / 2
      median = sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
      { "n" => sorted.size, "min" => sorted.first, "median" => median, "max" => sorted.last }
    end

    def normalized(text)
      text.to_s.gsub("\r\n", "\n")
    end

    def bridge_stats(stderr)
      match = stderr.match(/bridge: procs=(\d+) rpc=(\d+)/)
      return { "procs" => nil, "rpc" => nil, "reason" => "not-sampled" } unless match

      { "procs" => match[1].to_i, "rpc" => match[2].to_i }
    end

    # One `probe.rb` line, parsed. A missing or malformed line is not a pass:
    # `loaded_feature` stays nil so the "no real bundler/setup" half fails.
    def s2_probe_record(stdout)
      text = stdout.to_s
      line = text.lines.find { |entry| entry.start_with?("probe_json=") }
      if line.nil?
        return { "parsed" => false, "loaded_feature" => nil, "shim_owned" => nil,
                 "detail" => "probe_json missing; raw=#{text.strip.inspect}" }
      end

      data = JSON.parse(line.delete_prefix("probe_json=").strip)
      defined_value = data["bundler_defined"]
      file = data["setup_source_file"]
      # No Bundler at all is still "no real bundler"; a defined Bundler must
      # resolve `setup` back to the adapter file, never to RubyGems' Bundler.
      shim_owned = defined_value.nil? ? true : (file.is_a?(String) && same_file?(file, ADAPTER))
      {
        "parsed" => true,
        "loaded_feature" => data["loaded_feature"] == true,
        "bundler_defined" => defined_value,
        "setup_source_file" => file,
        "setup_source_line" => data["setup_source_line"],
        "shim_owned" => shim_owned,
        "detail" => "loaded=#{data["loaded_feature"].inspect} defined=#{defined_value.inspect} " \
                    "setup=#{file.inspect}:#{data["setup_source_line"].inspect} shim_owned=#{shim_owned}",
      }
    rescue StandardError => error
      { "parsed" => false, "loaded_feature" => nil, "shim_owned" => nil,
        "detail" => "probe_json unreadable (#{error.class}: #{error.message}); raw=#{text.strip.inspect}" }
    end

    def same_file?(left, right)
      normalize_path(left) == normalize_path(right)
    end

    def normalize_path(path)
      File.expand_path(path.to_s).tr("\\", "/").downcase
    end

    # The literal `fast-path: install ...` lines `CELERITE_FAST_PATH_DEBUG=1`
    # writes to stderr, kept verbatim so the evidence doc can quote them.
    # task-715: the two line kinds are not interchangeable. A blocking gate miss
    # is `install miss (reason)`; `install record miss (reason)` is the
    # post-Ruby record-minting diagnostic (install_fast_path.cr). They are
    # parsed separately so an assertion cannot be satisfied by the wrong kind.
    def fast_path_report(stderr)
      lines = stderr.to_s.lines.map(&:strip).select { |line| line.start_with?("fast-path: install") }
      tokens = lines.filter_map do |line|
        if (match = line.match(/\Afast-path: install miss \(([^)]*)\)\z/))
          "miss:#{match[1]}"
        elsif (match = line.match(/\Afast-path: install record miss \(([^)]*)\)\z/))
          "record:#{match[1]}"
        end
      end
      blocking = tokens.select { |token| token.start_with?("miss:") }.map { |token| token.delete_prefix("miss:") }
      record_misses = tokens.select { |token| token.start_with?("record:") }.map { |token| token.delete_prefix("record:") }
      miss = lines.find { |line| line.match?(/\Afast-path: install miss \(/) }
      {
        "hit" => lines.any? { |line| line.include?("install hit") },
        "reason" => miss && miss[/\(([^)]*)\)/, 1],
        "blocking_reasons" => blocking,
        "record_miss_reasons" => record_misses,
        "sequence" => tokens,
        "lines" => lines,
      }
    end

    # The literal `fast-path: lock ...` lines the lock fast path prints when
    # CELERITE_FAST_PATH_DEBUG=1 (src/celerite/lock_fast_path.cr), kept verbatim
    # so the evidence doc can quote the hit / miss reason.
    def lock_report(stderr)
      lines = stderr.to_s.lines.map(&:strip).select { |line| line.start_with?("fast-path: lock") }
      miss = lines.find { |line| line.include?("lock miss") }
      {
        "hit" => lines.any? { |line| line.include?("lock hit") },
        "reason" => miss && miss[/\(([^)]*)\)/, 1],
        "lines" => lines,
      }
    end

    def exit_zero?(samples)
      samples.all? { |sample| sample["exit_code"] == 0 && sample["timed_out"] != true }
    end

    def tree_snapshot(root)
      unless File.directory?(root)
        return { "exists" => false, "file_count" => 0, "bytes" => 0, "digest" => nil, "mtime_digest" => nil, "mode_digest" => nil, "files" => {} }
      end

      files = Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }
      digest = Digest::SHA256.new
      mtimes = []
      modes = []
      total = 0
      file_records = {}
      files.sort.each do |path|
        relative = path.delete_prefix(root + File::SEPARATOR).tr("\\", "/")
        hash = Digest::SHA256.file(path).hexdigest
        size = File.size(path)
        mtime = File.mtime(path).to_f
        # task-707: permission bits (masked to 0o7777) ride alongside
        # sha256/bytes/mtime. The content `digest` and `mtime_digest`
        # algorithms are deliberately unchanged (baseline compatibility and
        # the S8 before/after contrast); mode gets its own digest built the
        # same way as mtime_digest. Windows handling: Ruby File.chmod/stat
        # on Windows maps only the read-only bit (0755 reads back 0644), so
        # absolute mode values are only asserted on POSIX; same-machine
        # relative parity (measured vs compat) is enforced unchanged.
        mode = File.stat(path).mode & 0o7777
        total += size
        digest << relative << "\0" << hash << "\0"
        mtimes << "#{relative}\0#{mtime}"
        modes << "#{relative}\0#{mode}"
        file_records[relative] = { "sha256" => hash, "bytes" => size, "mtime" => mtime, "mode" => mode }
      end
      {
        "exists" => true,
        "file_count" => files.size,
        "bytes" => total,
        "digest" => digest.hexdigest,
        "mtime_digest" => Digest::SHA256.hexdigest(mtimes.join("\n")),
        "mode_digest" => Digest::SHA256.hexdigest(modes.join("\n")),
        "files" => file_records,
      }
    end

    def changed_paths(before, after)
      left = before["files"] || {}
      right = after["files"] || {}
      (left.keys | right.keys).select { |path| left[path] != right[path] }.sort
    end

    def installed_hello(dir)
      path = File.join(dir, "vendor", "bundle", "ruby", @manifest.fetch("ruby_abi"), "gems", "hello-1.0.0", "lib", "hello.rb")
      File.file?(path) ? File.read(path) : nil
    end

    # task-690: true only when neither the installed gem file nor the
    # installed-spec gemspec remains (see BenchM9.hello_residue).
    def hello_residue_clean?(dir)
      residue = BenchM9.hello_residue(dir, @manifest.fetch("ruby_abi"))
      !residue["gem_file"] && !residue["spec_file"]
    end

    def extension_artifacts(dir)
      root = File.join(dir, "vendor", "bundle", "ruby", @manifest.fetch("ruby_abi"), "extensions")
      Dir.glob(File.join(root, "**", "*")).select { |path| File.file?(path) && path.match?(/\.(so|dll|bundle)\z/i) }
    end

    def run_scenario(scenario)
      case scenario[:id]
      when "S1" then run_s1(scenario)
      when "S2" then run_s2(scenario)
      when "S3" then run_s3(scenario)
      when "S4" then run_s4(scenario)
      when "S5" then run_s5(scenario)
      when "S5d" then run_s5d(scenario)
      when "S5f" then run_s5_fastpath(scenario)
      when "S5l" then run_s5l(scenario)
      when "S5lf" then run_s5_lock_fastpath(scenario)
      when "S5p" then run_s5_plugin_boundary(scenario)
      when "S5s" then run_s5_source_boundary(scenario)
      when "S5x" then run_s5_combined_boundary(scenario)
      when "S5a" then run_s5_compat(scenario)
      when "S5abi" then run_s5_cross_abi(scenario)
      when "S6" then run_s6(scenario)
      when "S6d" then run_s6d(scenario)
      when "S7" then run_s7(scenario)
      when "S8" then run_s8(scenario)
      else raise "unknown scenario #{scenario[:id]}"
      end
    end

    # task-717: cross-ABI invalidation. The fast-path record stores the Ruby ABI
    # it was written under (abi.ruby_api_version and friends), and that ABI also
    # feeds the evaluation-fingerprint runtime check. Seed a record, edit only
    # that one field, and the next default-path install must fall back
    # gracefully (exit 0, a miss, never a hit and never a crash) with the same
    # result as the compatibility path. The miss leg legitimately re-mints the
    # record and its certificate, so the hit leg restores the whole pre-tamper
    # cache snapshot taken right after the seed, not just the record file
    # (restoring only the record leaves a stale certificate and misses).
    def run_s5_cross_abi(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5abi-%02d", index + 1))
        cache = File.join(dir, ".celerite-cache")
        snapshot = format("%s-cache", dir)
        seed = capture(install_command, chdir: dir, env: default_install_env(dir), label: "S5abi seed #{index + 1}")
        seed_lock = lock_digest(lock_path(dir))
        FileUtils.rm_rf(File.join(dir, "vendor", "cache"))
        records = Dir.glob(File.join(cache, "fast-path", "**", "*.json")).sort
        raise "S5abi seed #{index + 1} wrote #{records.size} fast-path records, expected exactly 1" unless records.size == 1
        record_path = records.first
        original = JSON.parse(File.binread(record_path))
        abi_before = original.fetch("abi").fetch("ruby_api_version")
        FileUtils.cp_r(cache, snapshot)
        tampered = JSON.parse(File.binread(record_path))
        tampered["abi"]["ruby_api_version"] = "0.0.0"
        File.binwrite(record_path, JSON.generate(tampered) + "\n")
        tampered_record = JSON.parse(File.read(record_path))
        tamper_applied = tampered_record["abi"]["ruby_api_version"] == "0.0.0" &&
          tampered_record["abi"].keys.sort == original["abi"].keys.sort &&
          tampered_record.keys.sort == original.keys.sort &&
          abi_before != "0.0.0"
        miss = measure("S5abi", index, install_command, chdir: dir, env: default_install_env(dir))
        miss_lock = lock_digest(lock_path(dir))
        miss_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        miss_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        compat = measure(
          "S5abi", @runs + index, install_command,
          chdir: dir,
          env: default_install_env(dir).merge("CELERITE_FAST_PATH" => "0", "CELERITE_EVAL_CACHE" => "0")
        )
        compat_lock = lock_digest(lock_path(dir))
        compat_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        FileUtils.rm_rf(cache)
        FileUtils.cp_r(snapshot, cache)
        FileUtils.rm_rf(snapshot)
        restored = measure("S5abi", 2 * @runs + index, install_command, chdir: dir, env: default_install_env(dir))
        restored_lock = lock_digest(lock_path(dir))
        sample = miss
        sample["seed_exit_code"] = seed[:status]
        sample["tamper_applied"] = tamper_applied
        sample["abi_before"] = abi_before
        sample["abi_after"] = tampered_record["abi"]["ruby_api_version"]
        sample["fast_path"] = fast_path_report(miss["stderr"])
        sample["store_level_abi"] = BenchM9.abi_tamper_observation(sample["fast_path"])
        sample["restored_fast_path"] = fast_path_report(restored["stderr"]).merge(bridge_stats(restored["stderr"]))
        sample["miss_exit_code"] = miss["exit_code"]
        sample["compat_exit_code"] = compat["exit_code"]
        sample["restored_exit_code"] = restored["exit_code"]
        sample["miss_stdout_normalized"] = BenchM9.normalize_compat_stdout(miss["stdout"].to_s)
        sample["compat_stdout_normalized"] = BenchM9.normalize_compat_stdout(compat["stdout"].to_s)
        sample["miss_stderr_normalized"] = BenchM9.normalize_compat_stderr(miss["stderr"].to_s)
        sample["compat_stderr_normalized"] = BenchM9.normalize_compat_stderr(compat["stderr"].to_s)
        sample["spec_deps"] = miss_specs
        sample["compat_spec_deps"] = compat_specs
        sample["miss_tree"] = miss_tree
        sample["compat_tree"] = compat_tree
        sample["seed_lock_sha256"] = seed_lock
        sample["miss_lock_sha256"] = miss_lock
        sample["compat_lock_sha256"] = compat_lock
        sample["restored_lock_sha256"] = restored_lock
        samples << sample
      end
      exit_zero = samples.all? do |sample|
        sample["seed_exit_code"] == 0 && sample["miss_exit_code"] == 0 && sample["restored_exit_code"] == 0
      end
      # The ABI lives in the record *and* in the evaluation fingerprint the
      # record is matched against, so the tampered record is rejected while
      # looking up its evaluation entry ("entry") before the store-level ABI
      # verdict ("facts-mismatch:ruby_api_version") can be reached. Pin the
      # reason the run actually reports: a miss, never a hit.
      tamper_miss = samples.all? do |sample|
        sample["tamper_applied"] && !sample["fast_path"]["hit"] &&
          sample["fast_path"]["blocking_reasons"] == ["entry"]
      end
      restored_hits = samples.all? { |sample| sample["restored_fast_path"]["hit"] }
      restored_bridge_zero = samples.all? do |sample|
        sample["restored_fast_path"]["procs"] == 0 && sample["restored_fast_path"]["rpc"] == 0
      end
      exit_codes_equal = samples.all? { |sample| sample["miss_exit_code"] == sample["compat_exit_code"] }
      stdout_equal = samples.all? { |sample| sample["miss_stdout_normalized"] == sample["compat_stdout_normalized"] }
      stderr_equal = samples.all? { |sample| sample["miss_stderr_normalized"] == sample["compat_stderr_normalized"] }
      specs_equal = samples.all? { |sample| sample["spec_deps"] == sample["compat_spec_deps"] }
      specs_nonempty = samples.all? { |sample| !sample["spec_deps"].empty? && !sample["compat_spec_deps"].empty? }
      trees_equal = samples.all? { |sample| sample["miss_tree"] == sample["compat_tree"] }
      locks_equal = samples.all? do |sample|
        sample.values_at("seed_lock_sha256", "miss_lock_sha256", "compat_lock_sha256", "restored_lock_sha256").uniq.size == 1
      end
      compat_zero = samples.all? { |sample| sample["compat_exit_code"] == 0 }
      assertions = [
        assertion("S5abi.exit_zero", "seed, ABI-tampered and restored installs all exit 0", exit_zero,
                  samples.map { |sample| [sample["seed_exit_code"], sample["miss_exit_code"], sample["restored_exit_code"]] }.inspect),
        assertion("S5abi.tamper_miss", "the ABI-edited record is a fast-path miss (blocking reason entry), never a hit",
                  tamper_miss, samples.map { |sample| [sample["abi_before"], sample["abi_after"], sample["fast_path"]] }.inspect),
        assertion("S5abi.restored_hit", "after the pre-tamper cache snapshot is restored the install hits the fast path",
                  restored_hits, samples.map { |sample| sample["restored_fast_path"] }.inspect),
        assertion("S5abi.restored_zero_bridge", "the restored hit performs no bridge RPC and spawns no bridge process",
                  restored_bridge_zero,
                  samples.map { |sample| { "procs" => sample["restored_fast_path"]["procs"], "rpc" => sample["restored_fast_path"]["rpc"] } }.inspect),
        assertion("S5abi.exit_codes_equal", "the ABI-miss and compat installs exit with the same code",
                  exit_codes_equal, samples.map { |sample| [sample["miss_exit_code"], sample["compat_exit_code"]] }.inspect),
        assertion("S5abi.stdout_equal", "ABI-miss and compat stdout match after bridge/fast-path/cache lines are removed",
                  stdout_equal, samples.map { |sample| { "miss" => sample["miss_stdout_normalized"], "compat" => sample["compat_stdout_normalized"] } }.inspect),
        assertion("S5abi.stderr_equal", "ABI-miss and compat stderr match after bridge/fast-path/cache lines are removed",
                  stderr_equal, samples.map { |sample| { "miss" => sample["miss_stderr_normalized"], "compat" => sample["compat_stderr_normalized"] } }.inspect),
        assertion("S5abi.spec_deps_equal", "installed-spec dependency names and requirements match",
                  specs_equal, samples.map { |sample| { "miss" => sample["spec_deps"], "compat" => sample["compat_spec_deps"] } }.inspect),
        assertion("S5abi.spec_deps_nonempty", "the installed-spec dependency set is non-empty on both sides",
                  specs_nonempty, samples.map { |sample| { "miss" => sample["spec_deps"], "compat" => sample["compat_spec_deps"] } }.inspect),
        assertion("S5abi.tree_equal", "install-tree content (size:sha256 per relative path) matches",
                  trees_equal, samples.map { |sample| { "miss" => sample["miss_tree"], "compat" => sample["compat_tree"] } }.inspect),
        assertion("S5abi.lock_unchanged", "Gemfile.lock SHA-256 is identical across seed, ABI miss, compat and restored hit",
                  locks_equal,
                  samples.map { |sample| sample.values_at("seed_lock_sha256", "miss_lock_sha256", "compat_lock_sha256", "restored_lock_sha256") }.inspect),
        assertion("S5abi.compat_exit_zero", "the compatibility-path install exits 0", compat_zero,
                  samples.map { |sample| sample["compat_exit_code"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5abi", samples))
      values = resource_values(samples)
      values["store_level_abi_reachable"] = samples.map { |sample| sample.dig("store_level_abi", "store_level_reachable") }
      scenario_result(scenario, samples: samples, assertions: assertions, values: values)
    end

    def scenario_result(scenario, samples:, assertions:, values: {}, unmeasured: [], notes: [])
      measured = samples.any? { |sample| sample["wall_s"].is_a?(Numeric) }
      sample_unmeasured = samples.flat_map { |sample| sample["unmeasured"].to_a }
      unmeasured = (unmeasured + sample_unmeasured).uniq
      # task-640: derive each expectation from the capabilities declared by this
      # scenario's samples. This is the single place that decides known_gap, so
      # resource, Ruby-count, and IO assertions cannot disagree with the sample.
      # task-652: the profile comes from the runner's --bundler-ref and every
      # known_gap carries its fixed reason into the report.
      assertions.each do |entry|
        expectation = BenchM9.declared_expectation_details(scenario[:id], entry["id"], samples: samples, bundler_ref: @bundler_ref)
        entry["expectation"] = expectation["expectation"]
        entry["reason"] = expectation["reason"]
      end
      failed = assertions.count { |entry| entry["expectation"] == "pass" && entry["pass"] != true }
      unexpected = assertions.count { |entry| entry["expectation"] == "known_gap" && entry["pass"] == true }
      known_gap = assertions.count { |entry| entry["expectation"] == "known_gap" && entry["pass"] != true }
      status = if failed.positive? || unexpected.positive? || !unmeasured.empty?
                 "FAIL"
               elsif known_gap.positive?
                 "KNOWN_GAP"
               else
                 "PASS"
               end
      {
        "id" => scenario[:id],
        "name" => scenario[:name],
        "definition" => scenario[:definition],
        "command" => samples.first&.fetch("command", nil),
        "n" => @runs,
        "measured" => measured,
        "status" => status,
        "unmeasured" => unmeasured,
        "notes" => notes,
        "samples" => samples,
        "values" => values,
        "stats" => values.transform_values { |series| stats(series) },
        "assertions" => assertions,
        "pass" => failed.zero? && unexpected.zero? && unmeasured.empty?,
      }
    end

    def runtime_probe(dir, env)
      capture(
        [RbConfig.ruby, "-S", "bundle", "exec", "ruby", "probe.rb"],
        chdir: dir,
        env: env,
        label: "runtime probe"
      )
    end

    def run_s1(scenario)
      samples = []
      probes = []
      @runtime_dirs.each_with_index do |dir, index|
        sample = measure("S1", index, [RbConfig.ruby, "-S", "bundle", "exec", "ruby", "app.rb"], chdir: dir, env: base_env(dir), timeout_s: 120)
        samples << sample
        probes << capture([RbConfig.ruby, "-S", "bundle", "exec", "ruby", "probe.rb"], chdir: dir, env: base_env(dir), label: "S1 probe #{index + 1}")
      end
      @s1_wall_samples = samples.map { |sample| sample["wall_s"] }
      @s1_stdout = samples.first["stdout"]
      baseline = samples.first["stdout"]
      assertions = [
        assertion("S1.exit_zero", "every bundle exec run exits 0", exit_zero?(samples), samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S1.stdout_parity", "app stdout is stable across runs", samples.all? { |sample| sample["stdout"] == baseline }, "#{samples.map { |sample| sample["stdout"].bytesize }.inspect} bytes"),
        assertion("S1.bundler_loaded", "bundle exec loads bundler/setup and defines Bundler", probes.all? { |probe| probe[:stdout].include?("loaded=true") && probe[:stdout].include?("bundler=1") }, probes.map { |probe| probe[:stdout].strip }.inspect),
      ]
      assertions.concat(resource_assertions("S1", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples))
    end

    def run_s2(scenario)
      samples = []
      probes = []
      @runtime_dirs.each_with_index do |dir, index|
        env = adapter_env(dir)
        samples << measure("S2", index, [RbConfig.ruby, "-r#{ADAPTER}", "app.rb"], chdir: dir, env: env, timeout_s: 120)
        probes << capture([RbConfig.ruby, "-r#{ADAPTER}", "probe.rb"], chdir: dir, env: env, label: "S2 probe #{index + 1}")
      end
      reference = @s1_stdout
      ratio = ratio_of(samples, @s1_wall_samples)
      # task-495: the old criterion demanded `bundler=0`, which task-485 made
      # impossible by design (`assets/runtime/setup.rb` defines a minimal
      # `Bundler.setup`/`require`). The criterion is now: no real
      # `bundler/setup.rb` in `$LOADED_FEATURES`, and if `Bundler` exists its
      # `setup` must be defined inside the adapter file. `defined?(Bundler)` is
      # still reported in the detail for audit, but no longer decides the pass.
      records = probes.map { |probe| s2_probe_record(probe[:stdout]) }
      no_real_setup = records.all? { |record| record["loaded_feature"] == false }
      shim_owned = records.all? { |record| record["shim_owned"] == true }
      assertions = [
        assertion("S2.exit_zero", "every adapter run exits 0", exit_zero?(samples), samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S2.stdout_byte_parity", "adapter app stdout is byte-identical to bundle exec", samples.all? { |sample| sample["stdout"] == reference }, "s1=#{reference.to_s.bytesize}B s2=#{samples.map { |sample| sample["stdout"].bytesize }.inspect}"),
        assertion("S2.adapter_no_bundler", "adapter path does not load the real bundler/setup and any Bundler constant comes from the adapter shim", no_real_setup && shim_owned, records.map { |record| record["detail"] }.inspect),
        assertion("S2.wall_ratio_reported", "S2/S1 wall ratio is measured", !ratio.nil?, ratio.nil? ? "unmeasured" : format("%.4f", ratio)),
      ]
      assertions.concat(resource_assertions("S2", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples).merge("wall_ratio_vs_s1" => [ratio].compact))
    end

    def run_s3(scenario)
      samples = []
      probes = []
      @runtime_dirs.each_with_index do |dir, index|
        env = base_env(dir).merge("CELERITE_RUNTIME" => nil)
        samples << measure("S3", index, [celerite_bin, "exec", "ruby", "app.rb"], chdir: dir, env: env, timeout_s: 120)
        probes << capture([celerite_bin, "exec", "ruby", "probe.rb"], chdir: dir, env: env, label: "S3 probe #{index + 1}")
      end
      reference = @s1_stdout
      ratio = ratio_of(samples, @s1_wall_samples)
      # task-625: task-525 made the default exec prefer the runtime adapter
      # (same mechanism as S2) instead of loading real bundler/setup. The old
      # S3.default_exec_loads_bundler assertion encoded the pre-task-525 default
      # and is no longer the declared contract.
      records = probes.map { |probe| s2_probe_record(probe[:stdout]) }
      no_real_setup = records.all? { |record| record["loaded_feature"] == false }
      shim_owned = records.all? { |record| record["shim_owned"] == true }
      assertions = [
        assertion("S3.exit_zero", "every celerite exec run exits 0", exit_zero?(samples), samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S3.stdout_byte_parity", "default exec app stdout is byte-identical to bundle exec", samples.all? { |sample| sample["stdout"] == reference }, "s1=#{reference.to_s.bytesize}B s3=#{samples.map { |sample| sample["stdout"].bytesize }.inspect}"),
        assertion("S3.default_exec_uses_adapter", "default exec uses runtime adapter and does not load real bundler/setup.rb (post-task-525 default)", no_real_setup && shim_owned, records.map { |record| record["detail"] }.inspect),
        assertion("S3.wall_ratio_reported", "S3/S1 wall ratio is measured", !ratio.nil?, ratio.nil? ? "unmeasured" : format("%.4f", ratio)),
      ]
      assertions.concat(resource_assertions("S3", samples))
      scenario_result(scenario, samples: samples, assertions: assertions,
        values: resource_values(samples).merge("wall_ratio_vs_s1" => [ratio].compact))
    end

    def run_s4(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s4-%02d", index + 1))
        sample = measure("S4", index, install_command, chdir: dir, env: install_env(dir))
        sample["manifest_present"] = File.file?(manifest_path(dir))
        samples << sample
      end
      assertions = [
        assertion("S4.exit_zero", "cold install exits 0", exit_zero?(samples), samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S4.manifest_present", "cold install writes the runtime manifest", samples.all? { |sample| sample["manifest_present"] }, samples.map { |sample| sample["manifest_present"] }.inspect),
        assertion("S4.wall_measured", "cold install wall is measured", samples.all? { |sample| sample["wall_s"].is_a?(Numeric) }, "n=#{samples.size}"),
      ]
      assertions.concat(resource_assertions("S4", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples))
    end

    def run_s5(scenario)
      samples = []
      digests = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5-%02d", index + 1))
        capture(install_command, chdir: dir, env: install_env(dir), label: "S5 seed #{index + 1}")
        before = tree_snapshot(File.join(dir, "vendor", "bundle"))
        sample = measure("S5", index, install_command, chdir: dir, env: install_env(dir))
        after = tree_snapshot(File.join(dir, "vendor", "bundle"))
        sample["bridge"] = bridge_stats(sample["stderr"])
        sample["changed_paths"] = changed_paths(before, after)
        sample["install_root_unchanged"] = before["digest"] == after["digest"] && before["mtime_digest"] == after["mtime_digest"]
        sample["before"] = before
        sample["after"] = after
        samples << sample
        digests << sample["install_root_unchanged"]
      end
      no_install = samples.all? { |sample| !sample["stdout"].include?("Installing ") }
      # task-513: bridge RPC and ruby_process_count stay in the samples for the
      # report and for the S5d L168 gate, but they are not L181 assertions here.
      assertions = [
        assertion("S5.exit_zero", "no-change install exits 0", exit_zero?(samples), samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S5.no_install_output", "no-change install prints no Installing step", no_install, samples.map { |sample| sample["stdout"].include?("Installing ") }.inspect),
        assertion("S5.install_root_unchanged", "install root content and mtimes are unchanged", digests.all?, samples.map { |sample| sample["changed_paths"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples))
    end

    # task-513: S5d carries the L168 default-path gate that S5 used to carry by
    # mistake. The default shape is currently 1 Ruby / 9 RPC, so both assertions
    # are known_gap: they are expected to be red and are reported, not hidden.
    # When the product default reaches 0/0 they turn green and --evaluate fails
    # with "known gap unexpectedly passed" until the expectation is promoted.
    def run_s5d(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5d-%02d", index + 1))
        capture(install_command, chdir: dir, env: install_env(dir), label: "S5d seed #{index + 1}")
        sample = measure("S5d", index, install_command, chdir: dir, env: install_env(dir))
        sample["bridge"] = bridge_stats(sample["stderr"])
        samples << sample
      end
      zero_rpc = samples.all? { |sample| sample["bridge"]["rpc"] == 0 }
      zero_ruby = samples.all? { |sample| sample["ruby_process_count"] == 0 }
      assertions = [
        assertion("S5d.zero_rpc", "default-path no-change install performs 0 bridge RPC (L168)", zero_rpc, samples.map { |sample| sample["bridge"] }.inspect),
        assertion("S5d.zero_ruby_processes", "default-path no-change install spawns 0 Ruby processes (L168)", zero_ruby, samples.map { |sample| sample["ruby_process_count"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5d", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples))
    end

    # task-495: a parallel round, not a replacement. S5 above keeps measuring
    # the default shape (switches off) and keeps failing honestly; S5f answers
    # the narrower question "does the opt-in fast path reach 0 Ruby / 0 RPC on
    # an unchanged install". The cold seed install runs with the same switches
    # because it is what mints the fast-path record.
    def run_s5_fastpath(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5f-%02d", index + 1))
        seed = capture(install_command, chdir: dir, env: install_env(dir, fast_path: true), label: "S5f seed #{index + 1}")
        before = tree_snapshot(File.join(dir, "vendor", "bundle"))
        sample = measure("S5f", index, install_command, chdir: dir, env: install_env(dir, fast_path: true))
        after = tree_snapshot(File.join(dir, "vendor", "bundle"))
        sample["seed_exit_code"] = seed[:status]
        sample["seed_fast_path"] = fast_path_report(seed[:stderr])
        sample["bridge"] = bridge_stats(sample["stderr"])
        sample["fast_path"] = fast_path_report(sample["stderr"])
        sample["changed_paths"] = changed_paths(before, after)
        sample["install_root_unchanged"] = before["digest"] == after["digest"] && before["mtime_digest"] == after["mtime_digest"]
        samples << sample
      end
      hits = samples.all? { |sample| sample["fast_path"]["hit"] }
      zero_rpc = samples.all? { |sample| sample["bridge"]["rpc"] == 0 }
      zero_ruby = samples.all? { |sample| sample["ruby_process_count"] == 0 }
      unchanged = samples.all? { |sample| sample["install_root_unchanged"] }
      assertions = [
        assertion("S5f.exit_zero", "opt-in no-change install exits 0", exit_zero?(samples), samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S5f.fast_path_hit", "the opt-in install takes the fast path and prints the hit line", hits, samples.map { |sample| sample["fast_path"]["lines"] }.inspect),
        assertion("S5f.zero_rpc", "a fast-path no-change install performs 0 bridge RPC", zero_rpc, samples.map { |sample| sample["bridge"] }.inspect),
        assertion("S5f.zero_ruby_processes", "a fast-path no-change install spawns 0 Ruby processes", zero_ruby, samples.map { |sample| sample["ruby_process_count"] }.inspect),
        assertion("S5f.install_root_unchanged", "install root content and mtimes are unchanged on the opt-in path", unchanged, samples.map { |sample| sample["changed_paths"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5f", samples))
      notes = samples.each_with_index.filter_map do |sample, index|
        next if sample["fast_path"]["hit"]

        "S5f sample #{index + 1} missed the fast path: reason=#{sample["fast_path"]["reason"].inspect} lines=#{sample["fast_path"]["lines"].inspect} seed=#{sample["seed_fast_path"]["lines"].inspect}"
      end
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples), notes: notes)
    end

    # task-621: the lock side of L168. `celerite lock` has no install bridge
    # twin: the first unchanged lock still runs the Ruby bridge (1 RPC) and
    # mints the lock record; the default shape never takes a fast path, so both
    # zero-* assertions are known_gap here, exactly like S5d on the install
    # side. When the product default reaches 0/0 they turn green and --evaluate
    # fails with "known gap unexpectedly passed" until the expectation is
    # promoted.
    def run_s5l(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5l-%02d", index + 1))
        seed = capture(install_command, chdir: dir, env: install_env(dir), label: "S5l seed #{index + 1}")
        seeded = lock_digest(lock_path(dir))
        first = capture(lock_command, chdir: dir, env: install_env(dir), label: "S5l lock1 #{index + 1}")
        sample = measure("S5l", index, lock_command, chdir: dir, env: install_env(dir))
        sample["seed_exit_code"] = seed[:status]
        sample["first_lock_exit_code"] = first[:status]
        sample["first_lock_bridge"] = bridge_stats(first[:stderr])
        sample["bridge"] = bridge_stats(sample["stderr"])
        sample["lock_sha256_seeded"] = seeded
        sample["lock_sha256_after"] = lock_digest(lock_path(dir))
        sample["lock_bytes_unchanged"] = !seeded.nil? && seeded == sample["lock_sha256_after"]
        samples << sample
      end
      exits = samples.all? { |sample| sample["first_lock_exit_code"] == 0 && sample["exit_code"] == 0 }
      bytes = samples.all? { |sample| sample["lock_bytes_unchanged"] }
      zero_rpc = samples.all? { |sample| sample["bridge"]["rpc"] == 0 }
      zero_ruby = samples.all? { |sample| sample["ruby_process_count"] == 0 }
      assertions = [
        assertion("S5l.exit_zero", "two consecutive no-change lock runs exit 0", exits,
                  samples.map { |sample| [sample["first_lock_exit_code"], sample["exit_code"]] }.inspect),
        assertion("S5l.lock_bytes_unchanged", "the lock file bytes are unchanged across the no-change lock", bytes,
                  samples.map { |sample| [sample["lock_sha256_seeded"], sample["lock_sha256_after"]] }.inspect),
        assertion("S5l.zero_rpc", "default-path no-change lock performs 0 bridge RPC (L168)", zero_rpc,
                  samples.map { |sample| { "first" => sample["first_lock_bridge"], "second" => sample["bridge"] } }.inspect),
        assertion("S5l.zero_ruby_processes", "default-path no-change lock spawns 0 Ruby processes (L168)", zero_ruby,
                  samples.map { |sample| sample["ruby_process_count"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5l", samples))
      scenario_result(scenario, samples: samples, assertions: assertions,
                      values: resource_values(samples))
    end

    # task-621: the opt-in lock fast path. The seed install and the first
    # unchanged lock still run the bridge (the lock miss reason is
    # verdict:certificate-command) and mint the certificate; the second lock is
    # the no-change measurement and must hit with 0 Ruby / 0 RPC.
    def run_s5_lock_fastpath(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5lf-%02d", index + 1))
        seed = capture(install_command, chdir: dir, env: install_env(dir, fast_path: true), label: "S5lf seed #{index + 1}")
        seeded = lock_digest(lock_path(dir))
        mint = capture(lock_command, chdir: dir, env: install_env(dir, fast_path: true), label: "S5lf lock1 #{index + 1}")
        sample = measure("S5lf", index, lock_command, chdir: dir, env: install_env(dir, fast_path: true))
        sample["seed_exit_code"] = seed[:status]
        sample["mint_lock_exit_code"] = mint[:status]
        sample["mint_lock_fast_path"] = lock_report(mint[:stderr])
        sample["mint_lock_bridge"] = bridge_stats(mint[:stderr])
        sample["bridge"] = bridge_stats(sample["stderr"])
        sample["fast_path"] = lock_report(sample["stderr"])
        sample["lock_sha256_seeded"] = seeded
        sample["lock_sha256_after"] = lock_digest(lock_path(dir))
        sample["lock_bytes_unchanged"] = !seeded.nil? && seeded == sample["lock_sha256_after"]
        samples << sample
      end
      exits = samples.all? { |sample| sample["mint_lock_exit_code"] == 0 && sample["exit_code"] == 0 }
      bytes = samples.all? { |sample| sample["lock_bytes_unchanged"] }
      hits = samples.all? { |sample| sample["fast_path"]["hit"] }
      zero_rpc = samples.all? { |sample| sample["bridge"]["rpc"] == 0 }
      zero_ruby = samples.all? { |sample| sample["ruby_process_count"] == 0 }
      assertions = [
        assertion("S5lf.exit_zero", "the opt-in no-change lock exits 0", exits,
                  samples.map { |sample| [sample["mint_lock_exit_code"], sample["exit_code"]] }.inspect),
        assertion("S5lf.lock_bytes_unchanged", "the lock file bytes are unchanged on the opt-in lock path", bytes,
                  samples.map { |sample| [sample["lock_sha256_seeded"], sample["lock_sha256_after"]] }.inspect),
        assertion("S5lf.fast_path_hit", "the opt-in no-change lock takes the fast path and prints the hit line", hits,
                  samples.map { |sample| { "mint" => sample["mint_lock_fast_path"], "measured" => sample["fast_path"] } }.inspect),
        assertion("S5lf.zero_rpc", "a fast-path no-change lock performs 0 bridge RPC", zero_rpc,
                  samples.map { |sample| sample["bridge"] }.inspect),
        assertion("S5lf.zero_ruby_processes", "a fast-path no-change lock spawns 0 Ruby processes", zero_ruby,
                  samples.map { |sample| sample["ruby_process_count"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5lf", samples))
      notes = samples.each_with_index.filter_map do |sample, index|
        next if sample["fast_path"]["hit"]

        "S5lf sample #{index + 1} missed the lock fast path: reason=#{sample["fast_path"]["reason"].inspect} " \
          "lines=#{sample["fast_path"]["lines"].inspect} mint=#{sample["mint_lock_fast_path"]["lines"].inspect}"
      end
      scenario_result(scenario, samples: samples, assertions: assertions,
                      values: resource_values(samples), notes: notes)
    end

    # task-647: S5p pins the structural boundary the roadmap's cache-reuse
    # sentence runs into. `Celerite::LockFastPath` can never mint a record for a
    # project whose app plugin root holds an index (`lock_fast_path.cr`'s
    # plugin_tree_empty? gate runs before the remote-source gate), so the most a
    # plugin project can prove is a *correct boundary miss*: exit 0, a
    # plugin-index (or record) miss reason, and no hit.
    BOUNDARY_PLUGIN = "boundary_plugin"

    def write_boundary_plugin(dir)
      root = File.join(dir, BOUNDARY_PLUGIN)
      write_file(File.join(root, "#{BOUNDARY_PLUGIN}.gemspec"), <<~RUBY)
        Gem::Specification.new do |spec|
          spec.name = "#{BOUNDARY_PLUGIN}"
          spec.version = "1.0.0"
          spec.summary = "task-647 boundary plugin"
          spec.authors = ["celerite bench"]
          spec.files = ["plugins.rb", "lib/#{BOUNDARY_PLUGIN}.rb"]
          spec.license = "MIT"
        end
      RUBY
      write_file(File.join(root, "plugins.rb"), %(require "#{BOUNDARY_PLUGIN}"\n))
      write_file(File.join(root, "lib", "#{BOUNDARY_PLUGIN}.rb"), <<~RUBY)
        module BoundaryPlugin
          VERSION = "1.0.0"
        end
      RUBY
    end

    # task-681: parity axis for the plugin boundary. After the plugin install a
    # default-path seed install runs, vendor/cache is dropped (mirroring
    # run_s6d/run_s5_compat so measured and compat face the same pre-state),
    # then the measured default-path install and a compatibility-path install
    # (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) over the same directory must
    # match on exit code, normalized stdout/stderr, installed-spec
    # dependencies, install-tree size:sha256 and Gemfile.lock SHA-256. A seed
    # is required for isomorphism: a first install after dropping vendor/cache
    # exits 7 (no local gems left to install from) and prints Installing lines
    # the compat run cannot reproduce, while a seeded measured install still
    # misses with plugin-index exactly as before.
    def run_s5_plugin_boundary(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5p-%02d", index + 1))
        write_boundary_plugin(dir)
        plugin = capture(
          [celerite_bin, "plugin", "install", BOUNDARY_PLUGIN, "--path", "./#{BOUNDARY_PLUGIN}"],
          chdir: dir,
          env: default_install_env(dir),
          label: "S5p plugin install #{index + 1}"
        )
        seed = capture(install_command, chdir: dir, env: default_install_env(dir), label: "S5p seed #{index + 1}")
        seed_lock = lock_digest(lock_path(dir))
        FileUtils.rm_rf(File.join(dir, "vendor", "cache"))
        sample = measure("S5p", index, install_command, chdir: dir, env: default_install_env(dir))
        hit_lock = lock_digest(lock_path(dir))
        hit_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        hit_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        compat = measure(
          "S5p", @runs + index, install_command,
          chdir: dir,
          env: default_install_env(dir).merge("CELERITE_FAST_PATH" => "0", "CELERITE_EVAL_CACHE" => "0")
        )
        compat_lock = lock_digest(lock_path(dir))
        compat_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        sample["plugin_install_exit_code"] = plugin[:status]
        sample["plugin_install_stdout"] = plugin[:stdout]
        sample["plugin_index_present"] = File.file?(File.join(dir, ".bundle", "plugin", "index"))
        sample["fast_path"] = fast_path_report(sample["stderr"])
        sample["seed_exit_code"] = seed[:status]
        sample["compat_exit_code"] = compat["exit_code"]
        sample["hit_stdout_normalized"] = BenchM9.normalize_compat_stdout(sample["stdout"].to_s)
        sample["compat_stdout_normalized"] = BenchM9.normalize_compat_stdout(compat["stdout"].to_s)
        sample["hit_stderr_normalized"] = BenchM9.normalize_compat_stderr(sample["stderr"].to_s)
        sample["compat_stderr_normalized"] = BenchM9.normalize_compat_stderr(compat["stderr"].to_s)
        sample["hit_spec_deps"] = hit_specs
        sample["compat_spec_deps"] = compat_specs
        sample["hit_tree"] = hit_tree
        sample["compat_tree"] = compat_tree
        sample["tree_diff"] = tree_content_diff(hit_tree, compat_tree)
        sample["seed_lock_sha256"] = seed_lock
        sample["hit_lock_sha256"] = hit_lock
        sample["compat_lock_sha256"] = compat_lock
        samples << sample
      end
      exit_ok = samples.all? { |sample| sample["seed_exit_code"] == 0 && sample["exit_code"] == 0 }
      boundary = samples.all? do |sample|
        lines = sample["fast_path"]["lines"]
        reported = lines.any? { |line| line.include?("plugin-index") || line.include?("record") }
        reported && !sample["fast_path"]["hit"]
      end
      no_hit = samples.all? { |sample| sample["fast_path"]["hit"] == false }
      exit_codes_equal = samples.all? { |sample| sample["exit_code"] == sample["compat_exit_code"] }
      stdout_equal = samples.all? { |sample| sample["hit_stdout_normalized"] == sample["compat_stdout_normalized"] }
      stderr_equal = samples.all? { |sample| sample["hit_stderr_normalized"] == sample["compat_stderr_normalized"] }
      specs_equal = samples.all? { |sample| sample["hit_spec_deps"] == sample["compat_spec_deps"] }
      trees_equal = samples.all? { |sample| sample["tree_diff"].empty? }
      locks_equal = samples.all? do |sample|
        sample["seed_lock_sha256"] == sample["hit_lock_sha256"] &&
          sample["hit_lock_sha256"] == sample["compat_lock_sha256"]
      end
      compat_zero = samples.all? { |sample| sample["compat_exit_code"] == 0 }
      parity_details = samples.map do |sample|
        {
          "hit_exit" => sample["exit_code"],
          "compat_exit" => sample["compat_exit_code"],
          "hit_stdout" => sample["hit_stdout_normalized"],
          "compat_stdout" => sample["compat_stdout_normalized"],
          "hit_stderr" => sample["hit_stderr_normalized"],
          "compat_stderr" => sample["compat_stderr_normalized"],
          "tree_diff" => sample["tree_diff"].first(8),
          "hit_spec_deps" => sample["hit_spec_deps"],
          "compat_spec_deps" => sample["compat_spec_deps"],
          "seed_lock" => sample["seed_lock_sha256"],
          "hit_lock" => sample["hit_lock_sha256"],
          "compat_lock" => sample["compat_lock_sha256"],
        }
      end.inspect
      assertions = [
        assertion("S5p.exit_zero", "plugin-project default-path install exits 0", exit_ok,
                  samples.map { |sample| [sample["seed_exit_code"], sample["exit_code"]] }.inspect),
        assertion("S5p.miss_plugin_index",
                  "the fast path reports a plugin-index (or record) miss and no hit",
                  boundary,
                  samples.map { |sample| sample["fast_path"] }.inspect),
        assertion("S5p.no_ruby_hit", "no sample reached a Ruby fast-path hit", no_hit,
                  samples.map { |sample| sample["fast_path"]["hit"] }.inspect),
        assertion("S5p.exit_codes_equal", "measured miss and compat installs exit with the same code",
                  exit_codes_equal, parity_details),
        assertion("S5p.stdout_equal", "measured miss and compat stdout match after bridge/fast-path/cache lines are removed",
                  stdout_equal, parity_details),
        assertion("S5p.stderr_equal", "measured miss and compat stderr match after bridge/fast-path/cache lines are removed",
                  stderr_equal, parity_details),
        assertion("S5p.spec_deps_equal", "installed-spec dependency names and requirements match",
                  specs_equal, parity_details),
        assertion("S5p.tree_equal", "install-tree content (size:sha256 per relative path) matches after the compat run",
                  trees_equal, parity_details),
        assertion("S5p.lock_unchanged", "Gemfile.lock SHA-256 is identical after the seed, the measured miss and the compat run",
                  locks_equal, parity_details),
        assertion("S5p.compat_exit_zero", "the compatibility-path install exits 0", compat_zero,
                  samples.map { |sample| sample["compat_exit_code"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5p", samples))
      scenario_result(scenario, samples: samples, assertions: assertions,
                      values: resource_values(samples))
    end

    # task-647: S5s pins the second structural boundary: a non-Rubygems (path)
    # source cannot mint a fast-path record, so the second install misses. The
    # measured reason is `record` (the plan key never becomes mintable); the
    # assertion accepts `sources` too because that is the gate a remote-source
    # lock with a minted record would stop at.
    # task-681: parity axis for the source boundary, mirroring run_s6d: after
    # the seed install records its lock, vendor/cache is dropped so the
    # measured default-path miss and the compatibility-path install
    # (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) over the same seeded
    # directory face the same pre-state and must match on exit code,
    # normalized stdout/stderr, installed-spec dependencies, install-tree
    # size:sha256 and Gemfile.lock SHA-256.
    def run_s5_source_boundary(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5s-%02d", index + 1))
        FileUtils.cp_r(File.join(@artifact_dir, "src", "hello"), File.join(dir, "hello-src"))
        write_file(File.join(dir, "Gemfile"), <<~RUBY)
          source "http://127.0.0.1:9/"
          gem "hello", path: "./hello-src"
        RUBY
        FileUtils.rm_f(File.join(dir, "Gemfile.lock"))
        seed = capture(install_command, chdir: dir, env: default_install_env(dir), label: "S5s seed #{index + 1}")
        seed_lock = lock_digest(lock_path(dir))
        FileUtils.rm_rf(File.join(dir, "vendor", "cache"))
        sample = measure("S5s", index, install_command, chdir: dir, env: default_install_env(dir))
        hit_lock = lock_digest(lock_path(dir))
        hit_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        hit_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        compat = measure(
          "S5s", @runs + index, install_command,
          chdir: dir,
          env: default_install_env(dir).merge("CELERITE_FAST_PATH" => "0", "CELERITE_EVAL_CACHE" => "0")
        )
        compat_lock = lock_digest(lock_path(dir))
        compat_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        sample["seed_exit_code"] = seed[:status]
        sample["lockfile_present"] = File.file?(File.join(dir, "Gemfile.lock"))
        sample["fast_path"] = fast_path_report(sample["stderr"])
        sample["compat_exit_code"] = compat["exit_code"]
        sample["hit_stdout_normalized"] = BenchM9.normalize_compat_stdout(sample["stdout"].to_s)
        sample["compat_stdout_normalized"] = BenchM9.normalize_compat_stdout(compat["stdout"].to_s)
        sample["hit_stderr_normalized"] = BenchM9.normalize_compat_stderr(sample["stderr"].to_s)
        sample["compat_stderr_normalized"] = BenchM9.normalize_compat_stderr(compat["stderr"].to_s)
        sample["hit_spec_deps"] = hit_specs
        sample["compat_spec_deps"] = compat_specs
        sample["hit_tree"] = hit_tree
        sample["compat_tree"] = compat_tree
        sample["tree_diff"] = tree_content_diff(hit_tree, compat_tree)
        sample["seed_lock_sha256"] = seed_lock
        sample["hit_lock_sha256"] = hit_lock
        sample["compat_lock_sha256"] = compat_lock
        samples << sample
      end
      exit_ok = samples.all? { |sample| sample["seed_exit_code"] == 0 && sample["exit_code"] == 0 }
      boundary = samples.all? do |sample|
        lines = sample["fast_path"]["lines"]
        reported = lines.any? { |line| line.include?("sources") || line.include?("record") }
        reported && !sample["fast_path"]["hit"]
      end
      no_hit = samples.all? { |sample| sample["fast_path"]["hit"] == false }
      exit_codes_equal = samples.all? { |sample| sample["exit_code"] == sample["compat_exit_code"] }
      stdout_equal = samples.all? { |sample| sample["hit_stdout_normalized"] == sample["compat_stdout_normalized"] }
      stderr_equal = samples.all? { |sample| sample["hit_stderr_normalized"] == sample["compat_stderr_normalized"] }
      specs_equal = samples.all? { |sample| sample["hit_spec_deps"] == sample["compat_spec_deps"] }
      trees_equal = samples.all? { |sample| sample["tree_diff"].empty? }
      locks_equal = samples.all? do |sample|
        sample["seed_lock_sha256"] == sample["hit_lock_sha256"] &&
          sample["hit_lock_sha256"] == sample["compat_lock_sha256"]
      end
      compat_zero = samples.all? { |sample| sample["compat_exit_code"] == 0 }
      parity_details = samples.map do |sample|
        {
          "hit_exit" => sample["exit_code"],
          "compat_exit" => sample["compat_exit_code"],
          "hit_stdout" => sample["hit_stdout_normalized"],
          "compat_stdout" => sample["compat_stdout_normalized"],
          "hit_stderr" => sample["hit_stderr_normalized"],
          "compat_stderr" => sample["compat_stderr_normalized"],
          "tree_diff" => sample["tree_diff"].first(8),
          "hit_spec_deps" => sample["hit_spec_deps"],
          "compat_spec_deps" => sample["compat_spec_deps"],
          "seed_lock" => sample["seed_lock_sha256"],
          "hit_lock" => sample["hit_lock_sha256"],
          "compat_lock" => sample["compat_lock_sha256"],
        }
      end.inspect
      assertions = [
        assertion("S5s.exit_zero", "source-project seed and default-path install exit 0", exit_ok,
                  samples.map { |sample| [sample["seed_exit_code"], sample["exit_code"]] }.inspect),
        assertion("S5s.miss_sources",
                  "the fast path reports a sources (or record) miss and no hit",
                  boundary,
                  samples.map { |sample| sample["fast_path"] }.inspect),
        assertion("S5s.no_ruby_hit", "no sample reached a Ruby fast-path hit", no_hit,
                  samples.map { |sample| sample["fast_path"]["hit"] }.inspect),
        assertion("S5s.exit_codes_equal", "measured miss and compat installs exit with the same code",
                  exit_codes_equal, parity_details),
        assertion("S5s.stdout_equal", "measured miss and compat stdout match after bridge/fast-path/cache lines are removed",
                  stdout_equal, parity_details),
        assertion("S5s.stderr_equal", "measured miss and compat stderr match after bridge/fast-path/cache lines are removed",
                  stderr_equal, parity_details),
        assertion("S5s.spec_deps_equal", "installed-spec dependency names and requirements match",
                  specs_equal, parity_details),
        assertion("S5s.tree_equal", "install-tree content (size:sha256 per relative path) matches after the compat run",
                  trees_equal, parity_details),
        assertion("S5s.lock_unchanged", "Gemfile.lock SHA-256 is identical after the seed, the measured miss and the compat run",
                  locks_equal, parity_details),
        assertion("S5s.compat_exit_zero", "the compatibility-path install exits 0", compat_zero,
                  samples.map { |sample| sample["compat_exit_code"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5s", samples))
      scenario_result(scenario, samples: samples, assertions: assertions,
                      values: resource_values(samples))
    end

    # task-713: the combined boundary miss. The roadmap's L168 ③ note lists a
    # post-hit plugin/source/native combination; a hit is mutually exclusive
    # with the plugin/source gates, so the honest combined scenario is a miss.
    # One directory carries every structural miss cause at once: the plugin tree
    # (plugin-index gate, checked before sources), a path-sourced hello_dep
    # (non-remote source, REMOTE_SOURCE_TYPES) and the S6 native-two gem (the
    # native extension path must not turn the miss into a hit). Parity mirrors
    # S5p/S5s/S6d: seed, drop vendor/cache, measured default-path install, then
    # CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0 over the same directory.
    def run_s5_combined_boundary(scenario)
      if @native_error
        samples = []
        assertions = SCENARIO_BY_ID["S5x"][:assertions].map do |id|
          assertion(id, "combined boundary install", false, "fixture preparation failed: #{@native_error}")
        end
        return scenario_result(scenario, samples: samples, assertions: assertions,
                               unmeasured: [{ "metric" => "S5x.native", "reason" => @native_error }])
      end

      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5x-%02d", index + 1))
        # hello_dep is the path source here so that the installed hello gemspec
        # still carries its runtime dependency: the spec-dependency axis must not
        # be a vacuous [] == [] comparison (a path gem itself is never installed
        # under vendor/bundle, so path-sourcing hello would empty that axis).
        FileUtils.cp_r(File.join(@artifact_dir, "src", "hello_dep"), File.join(dir, "hello-dep-src"))
        FileUtils.cp(@native_gem, File.join(dir, "vendor", "cache", "native-two-1.0.0.gem"))
        write_file(File.join(dir, "Gemfile"), <<~RUBY)
          source "http://127.0.0.1:9/"
          gem "hello"
          gem "hello_dep", path: "./hello-dep-src"
          gem "native-two"
        RUBY
        FileUtils.rm_f(File.join(dir, "Gemfile.lock"))
        write_boundary_plugin(dir)
        plugin = capture(
          [celerite_bin, "plugin", "install", BOUNDARY_PLUGIN, "--path", "./#{BOUNDARY_PLUGIN}"],
          chdir: dir,
          env: default_install_env(dir),
          label: "S5x plugin install #{index + 1}"
        )
        # The native-two extension is built during the seed, so the seed (and
        # the no-change installs that reuse it) carry the msys toolchain.
        seed_env = default_install_env(dir).merge(toolchain_env)
        seed = capture(install_command, chdir: dir, env: seed_env, label: "S5x seed #{index + 1}")
        seed_lock = lock_digest(lock_path(dir))
        FileUtils.rm_rf(File.join(dir, "vendor", "cache"))
        sample = measure("S5x", index, install_command, chdir: dir, env: seed_env)
        hit_lock = lock_digest(lock_path(dir))
        hit_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        hit_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        compat = measure(
          "S5x", @runs + index, install_command,
          chdir: dir,
          env: seed_env.merge("CELERITE_FAST_PATH" => "0", "CELERITE_EVAL_CACHE" => "0")
        )
        compat_lock = lock_digest(lock_path(dir))
        compat_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        sample["plugin_install_exit_code"] = plugin[:status]
        sample["plugin_install_stdout"] = plugin[:stdout]
        sample["plugin_index_present"] = File.file?(File.join(dir, ".bundle", "plugin", "index"))
        sample["path_source_present"] = File.directory?(File.join(dir, "hello-dep-src"))
        # task-715: prove native-two from the measured install tree instead of
        # asserting a constant. The installed gemspec must exist and the
        # extension must have been built under extensions/ (native_two.so here).
        native_specs = hit_tree.keys.grep(%r{/specifications/native-two-1\.0\.0\.gemspec\z})
        native_extensions = hit_tree.keys.grep(%r{/extensions/.*/native-two-1\.0\.0/.*\.(?:so|dll|bundle)\z}i)
        sample["native_gem_seeded"] = !native_specs.empty? && !native_extensions.empty?
        sample["native_gem_paths"] = (native_specs + native_extensions).sort
        sample["fast_path"] = fast_path_report(sample["stderr"])
        sample["seed_exit_code"] = seed[:status]
        sample["compat_exit_code"] = compat["exit_code"]
        sample["hit_stdout_normalized"] = BenchM9.normalize_compat_stdout(sample["stdout"].to_s)
        sample["compat_stdout_normalized"] = BenchM9.normalize_compat_stdout(compat["stdout"].to_s)
        sample["hit_stderr_normalized"] = BenchM9.normalize_compat_stderr(sample["stderr"].to_s)
        sample["compat_stderr_normalized"] = BenchM9.normalize_compat_stderr(compat["stderr"].to_s)
        sample["hit_spec_deps"] = hit_specs
        sample["compat_spec_deps"] = compat_specs
        sample["hit_tree"] = hit_tree
        sample["compat_tree"] = compat_tree
        sample["tree_diff"] = tree_content_diff(hit_tree, compat_tree)
        sample["seed_lock_sha256"] = seed_lock
        sample["hit_lock_sha256"] = hit_lock
        sample["compat_lock_sha256"] = compat_lock
        samples << sample
      end
      exit_ok = samples.all? { |sample| sample["seed_exit_code"] == 0 && sample["exit_code"] == 0 }
      # task-715: lock_fast_path.cr decides the plugin root before it can load a
      # record or judge sources, so plugin-index must be the blocking reason.
      # The record-mint diagnostic is a distinct line kind, and the exact
      # measured sequence is pinned: accepting any one of the three tokens (or
      # a subset) would let a record-only stderr pass as a plugin-index miss.
      boundary = samples.all? do |sample|
        report = sample["fast_path"]
        report["blocking_reasons"] == ["plugin-index"] &&
          report["sequence"] == ["miss:plugin-index", "record:fingerprint-Unknown"] &&
          report["hit"] == false
      end
      no_hit = samples.all? { |sample| sample["fast_path"]["hit"] == false }
      exit_codes_equal = samples.all? { |sample| sample["exit_code"] == sample["compat_exit_code"] }
      stdout_equal = samples.all? { |sample| sample["hit_stdout_normalized"] == sample["compat_stdout_normalized"] }
      stderr_equal = samples.all? { |sample| sample["hit_stderr_normalized"] == sample["compat_stderr_normalized"] }
      specs_equal = samples.all? { |sample| sample["hit_spec_deps"] == sample["compat_spec_deps"] }
      specs_nonempty = samples.all? { |sample| !sample["hit_spec_deps"].empty? && !sample["compat_spec_deps"].empty? }
      trees_equal = samples.all? { |sample| sample["tree_diff"].empty? }
      locks_equal = samples.all? do |sample|
        sample["seed_lock_sha256"] == sample["hit_lock_sha256"] &&
          sample["hit_lock_sha256"] == sample["compat_lock_sha256"]
      end
      compat_zero = samples.all? { |sample| sample["compat_exit_code"] == 0 }
      parity_details = samples.map do |sample|
        {
          "hit_exit" => sample["exit_code"],
          "compat_exit" => sample["compat_exit_code"],
          "hit_stdout" => sample["hit_stdout_normalized"],
          "compat_stdout" => sample["compat_stdout_normalized"],
          "hit_stderr" => sample["hit_stderr_normalized"],
          "compat_stderr" => sample["compat_stderr_normalized"],
          "tree_diff" => sample["tree_diff"].first(8),
          "hit_spec_deps" => sample["hit_spec_deps"],
          "compat_spec_deps" => sample["compat_spec_deps"],
          "seed_lock" => sample["seed_lock_sha256"],
          "hit_lock" => sample["hit_lock_sha256"],
          "compat_lock" => sample["compat_lock_sha256"],
        }
      end.inspect
      native_seeded = samples.all? { |sample| sample["native_gem_seeded"] }
      assertions = [
        assertion("S5x.exit_zero", "combined-boundary seed and default-path install exit 0", exit_ok,
                  samples.map { |sample| [sample["seed_exit_code"], sample["exit_code"]] }.inspect),
        assertion("S5x.miss_plugin_source",
                  "the blocking fast-path miss is exactly plugin-index (the plugin gate precedes source/record) and the full line sequence matches",
                  boundary,
                  samples.map { |sample| sample["fast_path"].slice("blocking_reasons", "record_miss_reasons", "sequence", "hit") }.inspect),
        assertion("S5x.native_extension_seeded",
                  "native-two is installed with a built extension artifact, not assumed from the fixture",
                  native_seeded,
                  samples.map { |sample| sample["native_gem_paths"] }.inspect),
        assertion("S5x.no_ruby_hit", "no sample reached a Ruby fast-path hit", no_hit,
                  samples.map { |sample| sample["fast_path"]["hit"] }.inspect),
        assertion("S5x.exit_codes_equal", "measured miss and compat installs exit with the same code",
                  exit_codes_equal, parity_details),
        assertion("S5x.stdout_equal", "measured miss and compat stdout match after bridge/fast-path/cache lines are removed",
                  stdout_equal, parity_details),
        assertion("S5x.stderr_equal", "measured miss and compat stderr match after bridge/fast-path/cache lines are removed",
                  stderr_equal, parity_details),
        assertion("S5x.spec_deps_equal", "installed-spec dependency names and requirements match",
                  specs_equal, parity_details),
        assertion("S5x.spec_deps_nonempty", "the installed-spec dependency set is non-empty on both sides",
                  specs_nonempty, parity_details),
        assertion("S5x.tree_equal", "install-tree content (size:sha256 per relative path) matches after the compat run",
                  trees_equal, parity_details),
        assertion("S5x.lock_unchanged", "Gemfile.lock SHA-256 is identical after the seed, the measured miss and the compat run",
                  locks_equal, parity_details),
        assertion("S5x.compat_exit_zero", "the compatibility-path install exits 0", compat_zero,
                  samples.map { |sample| sample["compat_exit_code"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5x", samples))
      scenario_result(scenario, samples: samples, assertions: assertions,
                      values: resource_values(samples))
    end

    # task-647: the roadmap's cache-reuse sentence asks for "outputs, dependency
    # acceptance, file content and exit code unchanged" across cache reuse. On
    # the same plain fixture, compare a fast-path hit against the compatibility
    # path (CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0) on four axes. vendor/cache
    # is dropped after the seed because the compat path re-caches it and prints
    # "Updating files in vendor/cache"; that upstream behavior is S5's subject,
    # not the cache result this scenario compares.
    def run_s5_compat(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s5a-%02d", index + 1))
        # task-652: the seed runs with the *default* environment (fast path on
        # by default; CELERITE_FAST_PATH / CELERITE_EVAL_CACHE are not injected).
        # The cache directory is fresh, so this re-install misses the install
        # record and falls back to the bridge, which is what lets the measured
        # run below prove the default hit instead of an explicitly switched one.
        seed = capture(install_command, chdir: dir, env: default_install_env(dir), label: "S5a seed #{index + 1}")
        seed_lock = lock_digest(lock_path(dir))
        FileUtils.rm_rf(File.join(dir, "vendor", "cache"))
        hit = measure("S5a", index, install_command, chdir: dir, env: default_install_env(dir))
        hit_lock = lock_digest(lock_path(dir))
        hit_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        hit_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        compat = measure(
          "S5a", @runs + index, install_command,
          chdir: dir,
          env: default_install_env(dir).merge("CELERITE_FAST_PATH" => "0", "CELERITE_EVAL_CACHE" => "0")
        )
        compat_lock = lock_digest(lock_path(dir))
        compat_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        sample = hit
        sample["seed_exit_code"] = seed[:status]
        # task-652: the hit must be a real fast-path hit (no bridge process, no
        # RPC), so keep the bridge counters next to the fast-path reason lines.
        # `bridge:`/`fast-path:` lines are still removed before the stderr
        # comparison, but the counters stay quoted in the sample.
        sample["fast_path"] = fast_path_report(hit["stderr"]).merge(bridge_stats(hit["stderr"]))
        sample["hit_exit_code"] = hit["exit_code"]
        sample["compat_exit_code"] = compat["exit_code"]
        sample["hit_stdout_normalized"] = BenchM9.normalize_compat_stdout(hit["stdout"].to_s)
        sample["compat_stdout_normalized"] = BenchM9.normalize_compat_stdout(compat["stdout"].to_s)
        sample["hit_stderr_normalized"] = BenchM9.normalize_compat_stderr(hit["stderr"].to_s)
        sample["compat_stderr_normalized"] = BenchM9.normalize_compat_stderr(compat["stderr"].to_s)
        sample["spec_deps"] = hit_specs
        sample["compat_spec_deps"] = compat_specs
        sample["hit_tree"] = hit_tree
        sample["compat_tree"] = compat_tree
        sample["seed_lock_sha256"] = seed_lock
        sample["hit_lock_sha256"] = hit_lock
        sample["compat_lock_sha256"] = compat_lock
        samples << sample
      end
      exit_codes_equal = samples.all? { |sample| sample["hit_exit_code"] == sample["compat_exit_code"] }
      stdout_equal = samples.all? { |sample| sample["hit_stdout_normalized"] == sample["compat_stdout_normalized"] }
      stderr_equal = samples.all? { |sample| sample["hit_stderr_normalized"] == sample["compat_stderr_normalized"] }
      specs_equal = samples.all? { |sample| sample["spec_deps"] == sample["compat_spec_deps"] }
      specs_nonempty = samples.all? { |sample| !sample["spec_deps"].empty? && !sample["compat_spec_deps"].empty? }
      trees_equal = samples.all? { |sample| sample["hit_tree"] == sample["compat_tree"] }
      hits = samples.all? { |sample| sample["fast_path"]["hit"] }
      hit_bridge_zero = samples.all? do |sample|
        procs = sample["fast_path"]["procs"]
        rpc = sample["fast_path"]["rpc"]
        procs == 0 && rpc == 0
      end
      locks_equal = samples.all? do |sample|
        sample["seed_lock_sha256"] == sample["hit_lock_sha256"] &&
          sample["hit_lock_sha256"] == sample["compat_lock_sha256"]
      end
      compat_zero = samples.all? { |sample| sample["compat_exit_code"] == 0 }
      assertions = [
        assertion("S5a.exit_codes_equal", "hit and compat installs exit with the same code",
                  exit_codes_equal,
                  samples.map { |sample| [sample["hit_exit_code"], sample["compat_exit_code"]] }.inspect),
        assertion("S5a.stdout_equal", "hit and compat stdout match after bridge/fast-path/cache lines are removed",
                  stdout_equal,
                  samples.map { |sample| { "hit" => sample["hit_stdout_normalized"], "compat" => sample["compat_stdout_normalized"] } }.inspect),
        assertion("S5a.stderr_equal", "hit and compat stderr match after bridge/fast-path/cache lines are removed",
                  stderr_equal,
                  samples.map { |sample| { "hit" => sample["hit_stderr_normalized"], "compat" => sample["compat_stderr_normalized"] } }.inspect),
        assertion("S5a.spec_deps_equal", "installed-spec dependency names and requirements match",
                  specs_equal,
                  samples.map { |sample| { "hit" => sample["spec_deps"], "compat" => sample["compat_spec_deps"] } }.inspect),
        assertion("S5a.spec_deps_nonempty", "the installed-spec dependency set is non-empty on both sides",
                  specs_nonempty,
                  samples.map { |sample| { "hit" => sample["spec_deps"], "compat" => sample["compat_spec_deps"] } }.inspect),
        assertion("S5a.tree_equal", "install-tree content (size:sha256 per relative path) matches",
                  trees_equal,
                  samples.map { |sample| { "hit" => sample["hit_tree"], "compat" => sample["compat_tree"] } }.inspect),
        assertion("S5a.lock_unchanged", "Gemfile.lock SHA-256 is identical before the hit and after the compat run",
                  locks_equal,
                  samples.map { |sample| [sample["seed_lock_sha256"], sample["hit_lock_sha256"], sample["compat_lock_sha256"]] }.inspect),
        assertion("S5a.hit_observed", "the measured default-environment install hit the fast path", hits,
                  samples.map { |sample| sample["fast_path"] }.inspect),
        assertion("S5a.hit_zero_bridge", "a fast-path hit performs no bridge RPC and spawns no bridge process",
                  hit_bridge_zero,
                  samples.map { |sample| { "procs" => sample["fast_path"]["procs"], "rpc" => sample["fast_path"]["rpc"] } }.inspect),
        assertion("S5a.compat_exit_zero", "the compatibility-path install exits 0", compat_zero,
                  samples.map { |sample| sample["compat_exit_code"] }.inspect),
      ]
      assertions.concat(resource_assertions("S5a", samples))
      scenario_result(scenario, samples: samples, assertions: assertions,
                      values: resource_values(samples))
    end

    # task-647: installed-spec dependency rows, read from the generated gemspecs
    # (`Gem::Specification#to_ruby` emits add_runtime_dependency /
    # add_development_dependency with a %q<> or quoted name and a requirement
    # array). Returns "type:name requirement" so both sides compare structurally.
    DEPENDENCY_LINE = /\.add_(runtime|development)_dependency\(\s*(?:%q<([^>]+)>|%q\{([^}]+)\}|["']([^"']+)["'])(?:\.freeze)?\s*,\s*(.+)\)\s*$/

    def spec_dependencies(install_root)
      Dir.glob(File.join(install_root, "**", "specifications", "*.gemspec")).sort.flat_map do |path|
        File.readlines(path).filter_map do |line|
          match = line.match(DEPENDENCY_LINE)
          next unless match

          name = match[2] || match[3] || match[4]
          "#{match[1]}:#{name} #{match[5].strip}"
        end
      end
    end

    # task-647: the tree comparison ignores mtimes and compares content identity
    # only: every relative path maps to "<bytes>:<sha256>".
    # task-707: permission bits are appended ("<bytes>:<sha256>:<mode>") so the
    # existing S5p/S5s/S5a/S6d tree_equal assertions also catch mode changes,
    # with the same assertion names and counts. The mode value is whatever
    # File.stat reports on this OS (on Windows only the read-only bit is real),
    # so the axis is an exact same-machine parity check, not a POSIX-mode claim.
    def tree_size_sha_map(snapshot)
      files = snapshot["files"].is_a?(Hash) ? snapshot["files"] : {}
      files.keys.sort.to_h { |path| [path, "#{files[path]["bytes"]}:#{files[path]["sha256"]}:#{files[path]["mode"]}"] }
    end

    # task-676: relative paths whose content identity differs between two
    # size:sha256 maps; the union of keys also catches files added or removed.
    def tree_content_diff(left, right)
      (left.keys | right.keys).sort.reject { |path| left[path] == right[path] }
    end

    def run_s6(scenario)
      if @native_error
        samples = []
        assertions = SCENARIO_BY_ID["S6"][:assertions].map do |id|
          assertion(id, "native extension install and load", false, "fixture preparation failed: #{@native_error}")
        end
        return scenario_result(scenario, samples: samples, assertions: assertions, unmeasured: [{ "metric" => "S6.native", "reason" => @native_error }])
      end

      samples = []
      @runs.times do |index|
        dir = copy_tree(@native_base, format("s6-%02d", index + 1))
        install = measure("S6", index, install_command, chdir: dir, env: install_env(dir, toolchain: true))
        load = measure("S6-load", index, [celerite_bin, "exec", "ruby", "probe.rb"], chdir: dir, env: base_env(dir).merge("CELERITE_RUNTIME" => "manifest"), timeout_s: 120)
        install["extension_artifacts"] = extension_artifacts(dir)
        install["load_exit_code"] = load["exit_code"]
        install["load_stdout"] = load["stdout"]
        install["load_stderr"] = load["stderr"]
        install["load_stdout_path"] = load["stdout_path"]
        samples << install
      end
      artifacts = samples.flat_map { |sample| sample["extension_artifacts"] }
      assertions = [
        assertion("S6.install_exit_zero", "native install exits 0", samples.all? { |sample| sample["exit_code"] == 0 && sample["timed_out"] != true }, samples.map { |sample| sample["exit_code"] }.inspect),
        assertion("S6.extension_artifact", "a .so/.dll extension artifact exists in the install root", !artifacts.empty?, artifacts.first(4).inspect),
        assertion("S6.manifest_load_parity", "celerite exec manifest load matches the bundle exec reference", samples.all? { |sample| sample["load_exit_code"] == 0 && normalized(sample["load_stdout"]) == @native_reference_stdout }, "reference=#{@native_reference_stdout.to_s.strip.inspect}"),
        assertion("S6.wall_measured", "native install wall is measured", samples.all? { |sample| sample["wall_s"].is_a?(Numeric) }, "n=#{samples.size}"),
      ]
      assertions.concat(resource_assertions("S6", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples))
    end

    # task-631: native-extension no-change install (L168 gate on the S6 fixture).
    # Reuses the S6 native gem/app fixture. The seed is a cold local install
    # (allowed; uses the real Ruby/gcc toolchain). The measured sample is a
    # second no-change install under the real product default (no fast-path env
    # override). A miss is not relaxed: the miss reason stays in the detail and
    # the assertion fails, so the residual gap is recorded as-is.
    #
    # task-676: after the default-path run the same seeded directory is installed
    # once more with CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0. That
    # compatibility run is the reference for the roadmap's cache-reuse sentence
    # on a native-extension project: exit code, normalized stdout/stderr,
    # installed-spec dependencies, install-tree size:sha256 and Gemfile.lock
    # SHA-256 must be identical, so a hit cannot silently change the result.
    # vendor/cache is dropped after the seed mirroring task-647/run_s5_compat, so hit and compat face the same cache state.
    def run_s6d(scenario)
      if @native_error
        samples = []
        assertions = SCENARIO_BY_ID["S6d"][:assertions].map do |id|
          assertion(id, "native extension no-change install", false, "fixture preparation failed: #{@native_error}")
        end
        return scenario_result(scenario, samples: samples, assertions: assertions, unmeasured: [{ "metric" => "S6d.native", "reason" => @native_error }])
      end

      samples = []
      @runs.times do |index|
        dir = copy_tree(@native_base, format("s6d-%02d", index + 1))
        seed = capture(install_command, chdir: dir, env: install_env(dir, toolchain: true), label: "S6d seed #{index + 1}")
        seed_lock = lock_digest(lock_path(dir))
        FileUtils.rm_rf(File.join(dir, "vendor", "cache"))
        before = tree_snapshot(File.join(dir, "vendor", "bundle"))
        # The debug switch only turns on the `fast-path:` diagnostic lines; it
        # does not enable or disable the path itself, so this sample still
        # measures the real product default.
        measured_env = install_env(dir, toolchain: true).merge("CELERITE_FAST_PATH_DEBUG" => "1")
        sample = measure("S6d", index, install_command, chdir: dir, env: measured_env)
        after = tree_snapshot(File.join(dir, "vendor", "bundle"))
        hit_lock = lock_digest(lock_path(dir))
        hit_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat = measure(
          "S6d", @runs + index, install_command,
          chdir: dir,
          env: install_env(dir, toolchain: true).merge("CELERITE_FAST_PATH" => "0", "CELERITE_EVAL_CACHE" => "0")
        )
        compat_lock = lock_digest(lock_path(dir))
        compat_specs = spec_dependencies(File.join(dir, "vendor", "bundle"))
        compat_tree = tree_size_sha_map(tree_snapshot(File.join(dir, "vendor", "bundle")))
        sample["seed_exit_code"] = seed[:status]
        sample["bridge"] = bridge_stats(sample["stderr"])
        sample["fast_path"] = fast_path_report(sample["stderr"])
        sample["changed_paths"] = changed_paths(before, after)
        sample["install_root_unchanged"] = before["digest"] == after["digest"]
        sample["mtime_unchanged"] = before["mtime_digest"] == after["mtime_digest"]
        sample["tree_digest_before"] = before["digest"]
        sample["tree_digest_after"] = after["digest"]
        sample["tree_files_before"] = before["file_count"]
        sample["tree_files_after"] = after["file_count"]
        sample["compat_exit_code"] = compat["exit_code"]
        sample["hit_stdout_normalized"] = BenchM9.normalize_compat_stdout(sample["stdout"].to_s)
        sample["compat_stdout_normalized"] = BenchM9.normalize_compat_stdout(compat["stdout"].to_s)
        sample["hit_stderr_normalized"] = BenchM9.normalize_compat_stderr(sample["stderr"].to_s)
        sample["compat_stderr_normalized"] = BenchM9.normalize_compat_stderr(compat["stderr"].to_s)
        sample["hit_tree"] = tree_size_sha_map(after)
        sample["compat_tree"] = compat_tree
        sample["hit_spec_deps"] = hit_specs
        sample["compat_spec_deps"] = compat_specs
        sample["seed_lock_sha256"] = seed_lock
        sample["hit_lock_sha256"] = hit_lock
        sample["compat_lock_sha256"] = compat_lock
        samples << sample
      end
      exits_match = samples.all? { |sample| sample["seed_exit_code"] == 0 && sample["exit_code"] == 0 && sample["timed_out"] != true }
      zero_procs_rpc = samples.all? { |sample| sample["bridge"]["procs"] == 0 && sample["bridge"]["rpc"] == 0 }
      zero_ruby = samples.all? { |sample| sample["ruby_process_count"] == 0 }
      unchanged = samples.all? { |sample| sample["install_root_unchanged"] }
      hits = samples.all? { |sample| sample["fast_path"]["hit"] }
      exit_codes_equal = samples.all? { |sample| sample["exit_code"] == sample["compat_exit_code"] }
      stdout_equal = samples.all? { |sample| sample["hit_stdout_normalized"] == sample["compat_stdout_normalized"] }
      stderr_equal = samples.all? { |sample| sample["hit_stderr_normalized"] == sample["compat_stderr_normalized"] }
      specs_equal = samples.all? { |sample| sample["hit_spec_deps"] == sample["compat_spec_deps"] }
      trees_equal = samples.all? { |sample| tree_content_diff(sample["hit_tree"], sample["compat_tree"]).empty? }
      locks_equal = samples.all? do |sample|
        sample["seed_lock_sha256"] == sample["hit_lock_sha256"] &&
          sample["hit_lock_sha256"] == sample["compat_lock_sha256"]
      end
      compat_zero = samples.all? { |sample| sample["compat_exit_code"] == 0 }
      miss_details = samples.map do |sample|
        {
          "seed_exit_code" => sample["seed_exit_code"],
          "exit_code" => sample["exit_code"],
          "compat_exit_code" => sample["compat_exit_code"],
          "bridge" => sample["bridge"],
          "ruby_process_count" => sample["ruby_process_count"],
          "fast_path" => sample["fast_path"],
          "install_root_unchanged" => sample["install_root_unchanged"],
          "changed_paths" => sample["changed_paths"],
        }
      end.inspect
      parity_details = samples.map do |sample|
        {
          "hit_exit" => sample["exit_code"],
          "compat_exit" => sample["compat_exit_code"],
          "hit_stdout" => sample["hit_stdout_normalized"],
          "compat_stdout" => sample["compat_stdout_normalized"],
          "tree_diff" => tree_content_diff(sample["hit_tree"], sample["compat_tree"]).first(8),
          "hit_spec_deps" => sample["hit_spec_deps"],
          "compat_spec_deps" => sample["compat_spec_deps"],
          "seed_lock" => sample["seed_lock_sha256"],
          "hit_lock" => sample["hit_lock_sha256"],
          "compat_lock" => sample["compat_lock_sha256"],
        }
      end.inspect
      assertions = [
        assertion("S6d.exit_zero", "seed cold install and no-change install both exit 0", exits_match, samples.map { |sample| [sample["seed_exit_code"], sample["exit_code"]] }.inspect),
        assertion("S6d.zero_procs_rpc", "default-path no-change native extension install performs 0 bridge procs / 0 RPC (L168)", zero_procs_rpc, miss_details),
        assertion("S6d.zero_ruby_processes", "default-path no-change native extension install spawns 0 Ruby processes (L168)", zero_ruby, miss_details),
        assertion("S6d.install_root_unchanged", "install tree content SHA-256 digest is identical to the post-seed install (no files changed)", unchanged, miss_details),
        assertion("S6d.hit_observed", "the measured default-environment native install hit the fast path", hits, samples.map { |sample| sample["fast_path"] }.inspect),
        assertion("S6d.exit_codes_equal", "hit and compat native installs exit with the same code", exit_codes_equal, parity_details),
        assertion("S6d.stdout_equal", "hit and compat native stdout match after bridge/fast-path/cache lines are removed", stdout_equal, parity_details),
        assertion("S6d.stderr_equal", "hit and compat native stderr match after bridge/fast-path/cache lines are removed", stderr_equal, samples.map { |sample| { "hit" => sample["hit_stderr_normalized"], "compat" => sample["compat_stderr_normalized"] } }.inspect),
        assertion("S6d.spec_deps_equal", "installed-spec dependency names and requirements match for the native project", specs_equal, parity_details),
        assertion("S6d.tree_equal", "install-tree content (size:sha256 per relative path) matches after the compat run", trees_equal, parity_details),
        assertion("S6d.lock_unchanged", "Gemfile.lock SHA-256 is identical before the hit and after the compat run", locks_equal, parity_details),
        assertion("S6d.compat_exit_zero", "the compatibility-path native install exits 0", compat_zero, samples.map { |sample| sample["compat_exit_code"] }.inspect),
      ]
      assertions.concat(resource_assertions("S6d", samples))
      notes = samples.each_with_index.filter_map do |sample, index|
        next if sample["bridge"]["procs"] == 0 && sample["bridge"]["rpc"] == 0

        "S6d sample #{index + 1} missed 0/0: bridge=#{sample["bridge"].inspect} ruby=#{sample["ruby_process_count"].inspect} fast_path_reason=#{sample["fast_path"]["reason"].inspect} fast_path_lines=#{sample["fast_path"]["lines"].inspect}"
      end
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples), notes: notes)
    end

    def run_s7(scenario)
      samples = []
      checksum_exits = []
      corrupt_exits = []
      cleanup = []
      retries = []
      contents = []
      checksum_accepted = 0
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s7-checksum-%02d", index + 1))
        FileUtils.cp(@tampered_hello_gem, File.join(dir, "vendor", "cache", "hello-1.0.0.gem"))
        tampered = measure("S7-checksum", index, install_command, chdir: dir, env: install_env(dir))
        tampered["installed"] = installed_hello(dir)
        tampered["hello_residue"] = BenchM9.hello_residue(dir, @manifest.fetch("ruby_abi"))
        checksum_exits << tampered["exit_code"]
        if tampered["exit_code"] == 0
          checksum_accepted += 1
        else
          cleanup << hello_residue_clean?(dir)
          FileUtils.cp(@hello_gem, File.join(dir, "vendor", "cache", "hello-1.0.0.gem"))
          retry_sample = measure("S7-checksum-retry", index, install_command, chdir: dir, env: install_env(dir))
          retries << retry_sample["exit_code"]
          contents << installed_hello(dir)
        end

        corrupt_dir = copy_tree(@app_base, format("s7-corrupt-%02d", index + 1))
        corrupt_gem = File.join(corrupt_dir, "vendor", "cache", "hello-1.0.0.gem")
        data = File.binread(corrupt_gem)
        File.binwrite(corrupt_gem, data.byteslice(0, @corrupt_cut))
        corrupt = measure("S7-corrupt", index, install_command, chdir: corrupt_dir, env: install_env(corrupt_dir))
        corrupt["installed"] = installed_hello(corrupt_dir)
        corrupt["hello_residue"] = BenchM9.hello_residue(corrupt_dir, @manifest.fetch("ruby_abi"))
        corrupt_exits << corrupt["exit_code"]
        cleanup << (corrupt["exit_code"] != 0 ? hello_residue_clean?(corrupt_dir) : false)
        FileUtils.cp(@hello_gem, corrupt_gem)
        corrupt_retry = measure("S7-corrupt-retry", index, install_command, chdir: corrupt_dir, env: install_env(corrupt_dir))
        retries << corrupt_retry["exit_code"]
        contents << installed_hello(corrupt_dir)
        samples << tampered.merge(
          "corrupt_exit_code" => corrupt["exit_code"],
          "corrupt_hello_residue" => corrupt["hello_residue"],
          "corrupt_stdout" => corrupt["stdout"],
          "corrupt_stderr" => corrupt["stderr"],
          "retry_exit_codes" => [retries[-2], retries[-1]].compact
        )
      end
      assertions = [
        assertion("S7.checksum_rejected", "a checksum-tampered vendor/cache gem is rejected non-zero", checksum_exits.all? { |code| code && code != 0 }, checksum_exits.inspect),
        assertion("S7.corrupt_rejected", "a truncated gem archive is rejected non-zero", corrupt_exits.all? { |code| code && code != 0 }, corrupt_exits.inspect),
        assertion("S7.failure_cleanup", "failed installs leave no installed hello gem/spec", cleanup.all?, cleanup.inspect),
        assertion("S7.retry_succeeds", "restored gem retries exit 0", retries.compact.size == retries.size && retries.all? { |code| code == 0 }, retries.inspect),
        assertion("S7.retry_content", "retried install contains the original hello content", contents.all? { |content| content == HELLO_SOURCE }, contents.inspect),
      ]
      assertions.concat(resource_assertions("S7", samples))
      notes = []
      notes << "checksum violation accepted with exit 0; celerite installed the tampered gem without checking Gemfile.lock CHECKSUMS" if checksum_exits.any? { |code| code == 0 }
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples), notes: notes)
    end

    def run_s8(scenario)
      samples = []
      @runs.times do |index|
        dir = copy_tree(@app_base, format("s8-%02d", index + 1))
        cold = measure("S8-cold", index, install_command, chdir: dir, env: install_env(dir))
        first = tree_snapshot(File.join(dir, "vendor", "bundle"))
        nochange = measure("S8-nochange", index, install_command, chdir: dir, env: install_env(dir))
        second = tree_snapshot(File.join(dir, "vendor", "bundle"))
        nochange["unchanged"] = first["digest"] == second["digest"] && first["mtime_digest"] == second["mtime_digest"]
        nochange["changed_paths"] = changed_paths(first, second)
        nochange["first"] = first
        nochange["second"] = second
        cold["first"] = first
        samples << nochange.merge(
          "cold_exit_code" => cold["exit_code"],
          "cold_wall_s" => cold["wall_s"],
          "cold_write_bytes" => cold["write_bytes"],
          "cold_read_bytes" => cold["read_bytes"],
          "nochange_write_bytes" => nochange["write_bytes"]
        )
      end
      writes = samples.map { |sample| sample["nochange_write_bytes"] }
      cold_writes = samples.map { |sample| sample["cold_write_bytes"] }
      io_measured = writes.all? { |value| value.is_a?(Numeric) } && cold_writes.all? { |value| value.is_a?(Numeric) }
      lower_bound = io_measured && samples.all? { |sample| sample["nochange_write_bytes"] <= sample["cold_write_bytes"] }
      assertions = [
        assertion("S8.cold_install_wrote_root", "cold install writes a non-empty install root", samples.all? { |sample| sample["first"]["file_count"].to_i.positive? && sample["first"]["bytes"].to_i.positive? }, samples.map { |sample| sample["first"]["file_count"] }.inspect),
        assertion("S8.nochange_no_rewrite", "no-change install leaves install-root content and mtimes unchanged", samples.all? { |sample| sample["unchanged"] }, samples.map { |sample| sample["changed_paths"] }.inspect),
        assertion("S8.nochange_write_lower_bound", "no-change WriteTransferCount lower bound does not exceed cold install", lower_bound, io_measured ? writes.inspect : "unmeasured"),
        assertion("S8.io_measured", "WriteTransferCount was sampled", io_measured, io_measured ? "measured" : "unmeasured"),
      ]
      assertions.concat(resource_assertions("S8", samples))
      scenario_result(scenario, samples: samples, assertions: assertions, values: resource_values(samples).merge("cold_write_bytes" => cold_writes.compact))
    end

    def run_s1_reference_stdout
      @s1_reference_stdout ||= begin
        dir = @runtime_dirs.first
        capture([RbConfig.ruby, "-S", "bundle", "exec", "ruby", "app.rb"], chdir: dir, env: base_env(dir), label: "S1 reference stdout")[:stdout]
      end
    end

    def ratio_of(samples, baseline)
      return nil if samples.empty? || baseline.nil? || baseline.empty?

      numerator = stats(samples.map { |sample| sample["wall_s"] })&.fetch("median", nil)
      denominator = stats(baseline)&.fetch("median", nil)
      return nil unless numerator && denominator && denominator.positive?

      numerator / denominator
    end

    # task-664: prefer the coverage string the collector reported with its own
    # samples (macOS reports ps sampling limits, Linux reports /proc); fall back
    # to a per-collector description when a report carries no samples.
    def collector_coverage_text(results = nil)
      reported = Array(results).flat_map { |result| Array(result["samples"]) }.filter_map do |sample|
        next unless sample.is_a?(Hash)

        text = sample["coverage"].to_s.strip
        text.empty? ? nil : text
      end.uniq.first
      return reported unless reported.nil?

      raw = @collector.respond_to?(:coverage) ? @collector.coverage : nil
      return raw.to_s unless raw.nil? || raw.to_s.strip.empty?

      case @collector.name
      when "win32-process-sampling"
        "sampled process-tree lower bound at #{@sample_ms} ms; short-lived processes may be missed; IO counters cover the sampled tree"
      when "linux-proc-sampling"
        "sampled /proc process tree lower bound at #{@sample_ms} ms; per-process IO counters and RSS/CPU sampled from /proc"
      when "macos-ps-sampling"
        "sampled ps process tree lower bound at #{@sample_ms} ms; short-lived processes may be missed; ps reports combined CPU time; IO byte counters unavailable on macOS"
      when "none"
        "unmeasured"
      else
        "unmeasured (unknown collector #{@collector.name.inspect})"
      end
    end

    def collector_status_text(results = nil)
      samples = Array(results).flat_map { |result| Array(result["samples"]) }
      return "ok" if samples.empty?

      failed = samples.select { |sample| sample.is_a?(Hash) && sample["collector_failed"] == true }
      return "ok" if failed.empty?

      names = failed.map { |sample| sample["collector"].to_s }.reject(&:empty?).uniq
      names.empty? ? "failed" : "failed (#{names.join(", ")})"
    end

    def build_report(results)
      @s1_wall_samples = results.find { |result| result["id"] == "S1" }&.fetch("samples", [])&.map { |sample| sample["wall_s"] } || []
      assertions = results.flat_map { |result| result["assertions"] }
      unmeasured = results.flat_map { |result| result["unmeasured"] }
      counts = BenchM9.assertion_counts(assertions)
      known_gaps = results.flat_map do |result|
        result["assertions"].select { |entry| entry["expectation"] == "known_gap" }.map do |entry|
          {
            "scenario" => result["id"],
            "name" => entry["id"],
            "pass" => entry["pass"],
            "detail" => entry["detail"],
            "reason" => entry["reason"],
          }
        end
      end
      collector_failures = results.flat_map do |result|
        Array(result["samples"]).filter_map do |sample|
          next unless sample.is_a?(Hash) && sample["collector_failed"] == true

          {
            "scenario" => result["id"],
            "collector" => sample["collector"],
            "detail" => BenchM9.collector_failure_detail(sample),
          }
        end
      end
      report = {
        "format" => FORMAT,
        "generated_at" => Time.now.utc.iso8601,
        "host" => {
          "platform" => RUBY_PLATFORM,
          "ruby" => RUBY_VERSION,
          "crystal" => nil,
          "runs" => @runs,
          "sample_ms" => @sample_ms,
          "bundler_ref" => @bundler_ref,
          "root" => ROOT,
          "collector" => @collector.name,
          "collector_coverage" => collector_coverage_text(results),
          "collector_status" => collector_status_text(results),
          "git_head" => git_head,
        },
        "scenarios" => results,
        "assertions" => counts.merge("items" => assertions),
        "known_gaps" => known_gaps,
        "collector_failures" => collector_failures,
        "measured" => results.select { |result| result["measured"] }.map { |result| result["id"] },
        "unmeasured" => unmeasured,
        "passed" => false,
      }
      violations = BenchM9.contract_violations(report)
      report["passed"] = violations.empty?
      report["contract"] = { "satisfied" => violations.empty?, "violations" => violations }
      report
    end

    def git_head
      output, = Open3.capture2("git", "-C", ROOT, "rev-parse", "HEAD")
      output.strip
    rescue StandardError
      nil
    end

    def write_report(report)
      path = File.join(@artifact_dir, "bench_m9_#{Time.now.utc.strftime("%Y%m%dT%H%M%SZ")}.json")
      File.write(path, JSON.pretty_generate(report))
      path
    end

    # task-657: format a bridge metric (rpc/procs) for the table. Shows median
    # when measured; "-" when no bridge data exists for the scenario (never 0).
    # When a first_lock_bridge series is present (S5l), show "first/second"
    # medians so both lock phases are visible.
    def bridge_metric_text(values, first_lock_values = nil)
      second = stats(values)
      first = stats(first_lock_values)
      return "-" unless second || first

      fmt = ->(stat) { stat ? stat["median"].to_i.to_s : "-" }
      return fmt.call(second) unless first

      "#{fmt.call(first)}/#{fmt.call(second)}"
    end

    def render_table(report)
      lines = []
      lines << "M9 / L181 Bench (#{report["host"]["runs"]} runs, sample #{report["host"]["sample_ms"]} ms)"
      # rpc/procs: bridge RPC count and spawned Ruby-process count (median; "-" = no bridge in scenario).
      # S5l shows first-lock/second-lock medians as "first/second".
      lines << format(
        "%-4s %-24s %4s %9s %9s %9s %8s %10s %10s %5s %5s %8s %s",
        "id", "scenario", "n", "med_s", "cpu_u_s", "cpu_s_s", "rss_kb", "read_B", "write_B", "rpc", "procs", "verdict", "assertions"
      )
      lines << ("-" * 172)
      report["scenarios"].each do |scenario|
        values = scenario["values"] || {}
        median = scenario.dig("stats", "wall_s", "median")
        cpu_user = stats(values["cpu_user_s"])
        cpu_system = stats(values["cpu_system_s"])
        cpu_total = stats(values["cpu_total_s"])
        rss = stats(values["rss_peak_kb"])
        read_bytes = stats(values["read_bytes"])
        write_bytes = stats(values["write_bytes"])
        cpu_user_text = cpu_user ? format("%.3f", cpu_user["median"]) : "unmeasured"
        cpu_system_text = cpu_system ? format("%.3f", cpu_system["median"]) : "unmeasured"
        # task-664: macOS reports combined CPU only; fall back to cpu_total_s so
        # the table keeps CPU evidence visible without changing Win/Linux split.
        if !cpu_user && !cpu_system && cpu_total
          cpu_user_text = format("T%.3f", cpu_total["median"])
          cpu_system_text = "(total)"
        end
        rss_text = rss ? rss["median"].to_i.to_s : "unmeasured"
        read_text = read_bytes ? read_bytes["median"].to_i.to_s : "unmeasured"
        write_text = write_bytes ? write_bytes["median"].to_i.to_s : "unmeasured"
        rpc_text = bridge_metric_text(values["bridge_rpc"], values["first_lock_bridge_rpc"])
        procs_text = bridge_metric_text(values["bridge_procs"], values["first_lock_bridge_procs"])
        passed = scenario["assertions"].count { |entry| entry["expectation"] == "pass" && entry["pass"] == true }
        expected = scenario["assertions"].count { |entry| entry["expectation"] == "pass" }
        known_gap = scenario["assertions"].count { |entry| entry["expectation"] == "known_gap" && entry["pass"] != true }
        counter = known_gap.positive? ? "#{passed}/#{expected} +#{known_gap} known_gap" : "#{passed}/#{expected}"
        lines << format(
          "%-4s %-24s %4d %9s %9s %9s %8s %10s %10s %5s %5s %8s %s",
          scenario["id"], scenario["name"][0, 24], scenario["n"],
          median ? format("%.4f", median) : "null",
          cpu_user_text[0, 9],
          cpu_system_text[0, 9],
          rss_text[0, 8],
          read_text[0, 10],
          write_text[0, 10],
          rpc_text[0, 5],
          procs_text[0, 5],
          scenario["status"] || (scenario["pass"] ? "PASS" : "FAIL"),
          counter
        )
        scenario["assertions"].each do |entry|
          if entry["expectation"] == "known_gap"
            if entry["pass"] == true
              lines << "    UNEXPECTED PASS #{entry["id"]}: #{entry["detail"]}"
            else
              lines << "    KNOWN GAP #{entry["id"]}: #{entry["detail"]}"
            end
          elsif entry["pass"] != true
            lines << "    FAIL #{entry["id"]}: #{entry["detail"]}"
          end
        end
        scenario["unmeasured"].each do |entry|
          lines << "    unmeasured #{entry["metric"]}: #{entry["reason"]}"
        end
      end
      lines << ""
      Array(report["collector_failures"]).each do |failure|
        lines << "#{failure["scenario"]}: #{failure["detail"]} (#{failure["collector"]})"
      end
      lines << "collector: #{report["host"]["collector"]} (#{report["host"]["collector_coverage"]})" \
               "#{report["host"]["collector_status"].to_s.start_with?("failed") ? " [collector failed]" : ""}"
      counts = report["assertions"]
      lines << format(
        "assertions: %d passed / %d known_gap / %d failed / %d unexpected_pass; unmeasured: %d; overall: %s",
        counts["passed"], counts["known_gap"], counts["failed"], counts["unexpected_pass"],
        report["unmeasured"].size, report["passed"] ? "PASS" : "FAIL"
      )
      lines.join("\n")
    end
  end

  # task-517: --evaluate must walk SCENARIOS assertion by assertion. Before this
  # check, deleting a green pass assertion (for example S5.exit_zero) still
  # exited 0 because only declared known_gap assertions were verified.
  # task-652: the profile comes from the report's own host.bundler_ref, so a
  # 2.7 report is re-evaluated with the 2.7 matrix (and its reasons); a report
  # without host.bundler_ref falls back to the default profile.
  def self.assertion_matrix_violations(scenarios, bundler_ref: DEFAULT_BUNDLER_REF)
    violations = []
    scenarios.each do |scenario|
      declared = SCENARIO_BY_ID[scenario["id"]]
      next unless declared

      declared_ids = declared[:assertions]
      reported = scenario["assertions"].is_a?(Array) ? scenario["assertions"] : []
      declared_ids.each do |assertion_id|
        entry = reported.find { |assertion| assertion["id"] == assertion_id }
        expectation = declared_expectation_details(
          scenario["id"], assertion_id, samples: scenario["samples"], bundler_ref: bundler_ref
        )
        expected = expectation["expectation"]
        if entry.nil?
          message = expected == "known_gap" ? "missing known_gap assertion" : "missing assertion"
          violations << "#{message}: #{assertion_id}"
        elsif expectation_of(entry) != expected
          violations << "expectation mismatch: #{assertion_id} must be #{expected}"
        elsif expected == "known_gap" && reason_of(entry) != expectation["reason"].to_s
          violations << "known_gap reason mismatch: #{assertion_id} must be #{expectation["reason"]}"
        end
      end
      reported.each do |assertion|
        next if declared_ids.include?(assertion["id"])

        violations << "undeclared assertion: #{assertion["id"]}"
      end
    end
    violations
  end

  # task-517: the report's own summary block must agree with a recomputation
  # from its assertions. Before this check, editing assertions.passed to 999,
  # known_gaps to [], or passed to true still exited 0.
  def self.summary_violations(report, scenarios)
    assertions = scenarios.flat_map { |scenario| scenario["assertions"].to_a }
    recomputed = assertion_counts(assertions)
    recomputed_gaps = scenarios.flat_map do |scenario|
      scenario["assertions"].to_a
              .select { |assertion| expectation_of(assertion) == "known_gap" }
              .map { |assertion| [scenario["id"], assertion["id"], assertion["pass"] == true] }
    end
    recomputed_unmeasured = scenarios.sum { |scenario| Array(scenario["unmeasured"]).size }
    recomputed_passed = recomputed["failed"].zero? &&
                        recomputed["unexpected_pass"].zero? &&
                        recomputed_unmeasured.zero?

    reported = report["assertions"]
    unless reported.is_a?(Hash)
      return ["report summary mismatch: assertions=missing recomputed=#{recomputed.inspect}"]
    end

    violations = []
    recomputed.each do |key, value|
      next if reported[key] == value

      violations << "report summary mismatch: #{key}=#{reported[key].inspect} recomputed=#{value}"
    end

    reported_gaps =
      if report["known_gaps"].is_a?(Array)
        report["known_gaps"].map { |gap| [gap["scenario"], gap["name"], gap["pass"] == true] }
      end
    if reported_gaps != recomputed_gaps
      violations << "report summary mismatch: known_gaps=#{reported_gaps ? reported_gaps.size : "missing"} " \
                    "recomputed=#{recomputed_gaps.size}"
    end

    reported_unmeasured = report["unmeasured"].is_a?(Array) ? report["unmeasured"].size : nil
    if reported_unmeasured != recomputed_unmeasured
      violations << "report summary mismatch: unmeasured=#{reported_unmeasured.inspect} " \
                    "recomputed=#{recomputed_unmeasured}"
    end

    %w[passed overall].each do |key|
      next if key == "overall" && !report.key?("overall")
      next if report[key] == recomputed_passed

      violations << "report summary mismatch: #{key}=#{report[key].inspect} recomputed=#{recomputed_passed}"
    end

    if report["contract"].is_a?(Hash) && report["contract"]["satisfied"] != recomputed_passed
      violations << "report summary mismatch: contract.satisfied=" \
                    "#{report["contract"]["satisfied"].inspect} recomputed=#{recomputed_passed}"
    end

    violations
  end

  def self.missing_required_metrics(report, required_metrics)
    metrics = Array(required_metrics).map(&:to_s).map(&:strip).reject(&:empty?)
    return [] if metrics.empty?

    metrics.select do |metric|
      scenarios = Array(report["scenarios"])
      scenarios.none? do |scenario|
        Array(scenario["samples"]).any? do |sample|
          sample.is_a?(Hash) && sample[metric].is_a?(Numeric)
        end
      end
    end
  end

  # task-23 (M9 gate calibration): wall/resources absolute comparisons and the
  # cross-scenario ratio rules are REPORT-ONLY. Hosted-runner variance makes
  # them non-reproducible (same commit: A run 48846231686 measured S5d 5.979x,
  # B run 48846231718 measured it green at 0.0504s; A/C reused the same slow
  # runner, B a different one). They still print every measurement as
  # REGRESSION_SUSPECT / warning lines so the evidence stays visible, but they
  # can never flip the exit code. The hard gate is now the semantic,
  # platform-invariant surface: contract, fast-path semantics (rpc/procs/hit/
  # exit), scenario coverage, and the unmeasured cap. Basing policy on
  # reproducibility instead of baseline currency is recorded in
  # docs/roadmap-evidence/M9-gate-calibration.md.
  GATE_UNMEASURED_LIMIT = 2
  GATE_FAST_PATH_SCENARIOS = %w[S5d S5f S5l S5lf S5a S6d].freeze
  GATE_WALL_REPORT_ONLY_DETAIL =
    "absolute wall comparison report-only (task-23); REGRESSION_SUSPECT above 2.50x, " \
    "warn above #{format("%.2f", DEFAULT_GATE_WALL_TOLERANCE)}x"
  GATE_RESOURCES_REPORT_ONLY_DETAIL =
    "absolute resources comparison report-only (task-23); REGRESSION_SUSPECT above 2.50x, " \
    "warn above rss #{format("%.2f", DEFAULT_GATE_RSS_TOLERANCE)}x / io " \
    "#{format("%.2f", DEFAULT_GATE_IO_TOLERANCE)}x"

  # task-666: --gate is a pure comparison between a fresh report and a committed
  # baseline. Keeping the rules as functions over the two JSON documents lets the
  # spec drive every failure path without running the benchmark. Rule order is
  # fixed: contract delta, structural ratios (report-only), wall/resources
  # (report-only), fast-path semantics, unmeasured cap, scenario coverage.
  def self.gate_rule_results(report, baseline, wall_tolerance: DEFAULT_GATE_WALL_TOLERANCE,
                             rss_tolerance: DEFAULT_GATE_RSS_TOLERANCE,
                             io_tolerance: DEFAULT_GATE_IO_TOLERANCE,
                             skip_wall: false, cross_platform: false,
                             wall_report_only: false, resources_report_only: false)
    # task-23: the two `*_report_only` parameters are retained for CLI
    # compatibility but are now the default policy, so they no longer change
    # behavior. `skip_wall` is likewise a legacy cross-platform spelling and
    # only produces the SKIP line.
    if cross_platform
      # task-671: contract gap counts, wall medians and resource medians are all
      # platform-dependent measurements. Comparing a Linux report against the
      # Windows baseline produced a red gate for the platform change itself, not
      # for a regression. Only the platform-invariant invariants stay enforced;
      # every skipped rule prints its own SKIP line naming both platforms.
      reason = gate_cross_platform_reason(report, baseline)
      return [
        gate_skip_rule("contract", reason),
        gate_no_change_rule(report),
        gate_skip_rule("wall", reason),
        gate_skip_rule("resources", reason),
        gate_fast_path_semantics_rule(report),
        gate_unmeasured_cap_rule(report),
        gate_coverage_rule(report, baseline),
      ]
    end
    rules = [
      gate_contract_rule(report, baseline),
      gate_no_change_rule(report),
      skip_wall ? gate_skip_wall_rule : gate_wall_rule(report, baseline, wall_tolerance),
      gate_resource_rule(report, baseline, rss_tolerance, io_tolerance),
    ]
    # task-23: the cap counts declared unmeasured metrics plus every metric the
    # report-only rules had to record as implicit unmeasured (missing sample or
    # baseline comparison), so silent data loss cannot hide inside a PASS.
    implicit = rules.flat_map { |rule| Array(rule["implicit_unmeasured"]) }
    rules << gate_fast_path_semantics_rule(report)
    rules << gate_unmeasured_cap_rule(report, implicit: implicit)
    rules << gate_coverage_rule(report, baseline)
    rules
  end

  def self.gate_platform(document)
    host = document["host"]
    platform = host.is_a?(Hash) ? host["platform"] : nil
    platform.is_a?(String) ? platform : "unknown"
  end

  def self.gate_cross_platform_reason(report, baseline)
    "SKIP (cross-platform: report #{gate_platform(report)} vs baseline #{gate_platform(baseline)})"
  end

  def self.gate_skip_rule(name, reason)
    {
      "name" => name,
      "pass" => true,
      "skipped" => true,
      "detail" => reason,
      "violations" => [],
      "warnings" => [],
    }
  end

  # task-669: omitted wall budgeting is still a passing rule, but the skip is
  # explicit rather than a silent disappearance of the evidence. Cross-
  # platform comparisons must never be faked as real wall comparisons.
  def self.gate_skip_wall_rule
    {
      "name" => "wall",
      "pass" => true,
      "skipped" => true,
      "detail" => "SKIP (cross-platform)",
      "violations" => [],
      "warnings" => [],
    }
  end

  # task-23: a report-only rule never fails the gate. Everything it measured is
  # still visible: REGRESSION_SUSPECT entries above the hard threshold, warn
  # entries in the structured warning list, and implicit-unmeasured metric names
  # that feed the unmeasured cap rule. `implicit unmeasured` here means a metric
  # the contract requires (baseline has a value) but the current report neither
  # measures nor declares: those names are printed in the rule detail and counted
  # by gate_unmeasured_cap_rule (GATE_UNMEASURED_LIMIT=2); structured warnings
  # stay reserved for ratio tiers so the cap cannot be mistaken for a warning.
  def self.gate_report_only_rule(name, pass_detail, suspects: [], warnings: [], implicit_unmeasured: [])
    detail = pass_detail
    detail += "; REGRESSION_SUSPECT: #{suspects.join("; ")}" unless suspects.empty?
    detail += "; implicit unmeasured: #{implicit_unmeasured.join(", ")}" unless implicit_unmeasured.empty?
    {
      "name" => name,
      "pass" => true,
      "report_only" => true,
      "detail" => detail,
      "violations" => [],
      "suspects" => suspects,
      "warnings" => warnings,
      "implicit_unmeasured" => implicit_unmeasured,
    }
  end

  def self.gate_scenario_index(document)
    Array(document["scenarios"]).each_with_object({}) do |scenario, index|
      next unless scenario.is_a?(Hash) && scenario["id"].is_a?(String)

      index[scenario["id"]] = scenario
    end
  end

  def self.gate_median(scenario, metric)
    return nil unless scenario.is_a?(Hash)

    value = scenario.dig("stats", metric, "median")
    value.is_a?(Numeric) ? value.to_f : nil
  end

  def self.gate_unmeasured_metrics(scenario)
    Array(scenario.is_a?(Hash) ? scenario["unmeasured"] : []).filter_map do |entry|
      entry["metric"] if entry.is_a?(Hash)
    end
  end

  def self.gate_failed_names(document)
    Array(document["scenarios"]).flat_map do |scenario|
      next [] unless scenario.is_a?(Hash)

      Array(scenario["assertions"]).filter_map do |assertion|
        next unless assertion.is_a?(Hash)
        next unless assertion["expectation"] == "pass" && assertion["pass"] != true

        "#{scenario["id"]}.#{assertion["id"]}"
      end
    end
  end

  def self.gate_known_gap_names(document)
    Array(document["known_gaps"]).filter_map do |gap|
      next unless gap.is_a?(Hash)

      "#{gap["scenario"]}.#{gap["name"]}"
    end
  end

  def self.gate_names_detail(names)
    unique = names.compact.uniq.sort
    unique.empty? ? "" : " (#{unique.join(", ")})"
  end

  # task-729: a warning is structured evidence, not prose: CI and specs read
  # metric/ratio/threshold from the same JSON document that carries the
  # violations. Warnings never affect `pass` or the process exit code.
  def self.gate_warning(metric, ratio, threshold, message)
    {
      "metric" => metric,
      "ratio" => ratio,
      "threshold" => threshold,
      "message" => message,
    }
  end

  def self.gate_rule(name, violations, pass_detail, warnings: [])
    {
      "name" => name,
      "pass" => violations.empty?,
      "detail" => violations.empty? ? pass_detail : violations.join("; "),
      "violations" => violations,
      "warnings" => warnings,
    }
  end

  # Rule a: a satisfied contract, and no growth in failed/known_gap counts.
  # A new known_gap is a regression even when the old gaps stayed red.
  def self.gate_contract_rule(report, baseline)
    violations = []
    current = report["assertions"].is_a?(Hash) ? report["assertions"] : {}
    reference = baseline["assertions"].is_a?(Hash) ? baseline["assertions"] : {}
    unless report.dig("contract", "satisfied") == true
      violations << "contract.satisfied=#{report.dig("contract", "satisfied").inspect} (must be true)"
    end
    failed = current["failed"].to_i
    failed_ref = reference["failed"].to_i
    if failed > failed_ref
      new_names = gate_failed_names(report) - gate_failed_names(baseline)
      violations << "failed #{failed_ref} -> #{failed}#{gate_names_detail(new_names)}"
    end
    known_gap = current["known_gap"].to_i
    known_gap_ref = reference["known_gap"].to_i
    if known_gap > known_gap_ref
      new_names = gate_known_gap_names(report) - gate_known_gap_names(baseline)
      violations << "known_gap #{known_gap_ref} -> #{known_gap}#{gate_names_detail(new_names)}"
    end
    gate_rule("contract", violations,
              "satisfied; failed #{failed} <= #{failed_ref}; known_gap #{known_gap} <= #{known_gap_ref}")
  end

  # Rule b (task-23: report-only): the no-change paths must never be slower
  # than the reference path in the same run. A ratio above 1.0 is still the
  # strongest in-run regression signal, but S5d-class dual-mode paths swing
  # between 0.05s and 0.45s on the same runner, so a structural-ratio breach is
  # printed as REGRESSION_SUSPECT and never flips the exit code.
  def self.gate_no_change_rule(report)
    index = gate_scenario_index(report)
    suspects = []
    implicit = []
    comparisons = []
    GATE_NO_CHANGE_PAIRS.each do |target_id, reference_id|
      target = index[target_id]
      reference = index[reference_id]
      if target.nil? || reference.nil?
        suspects << "missing #{target.nil? ? target_id : reference_id}"
        next
      end
      target_wall = gate_median(target, "wall_s")
      reference_wall = gate_median(reference, "wall_s")
      if target_wall.nil? || reference_wall.nil?
        implicit << "#{target_id}.wall_s/#{reference_id}.wall_s"
        next
      end
      ratio = reference_wall.zero? ? (target_wall.zero? ? 1.0 : Float::INFINITY) : target_wall / reference_wall
      if ratio > 1.0
        suspects << format("%s.wall %.4fs > %s.wall %.4fs (%.3fx > 1.000x)",
                           target_id, target_wall, reference_id, reference_wall, ratio)
        next
      end
      comparisons << format("%s %.4fs <= %s %.4fs (%.3fx)", target_id, target_wall, reference_id, reference_wall, ratio)
    end
    pass = "#{comparisons.size}/#{GATE_NO_CHANGE_PAIRS.size} structural pairs within 1.000x" \
           "#{comparisons.empty? ? "" : " (#{comparisons.join("; ")})"}; same-run ratios report-only (task-23)"
    gate_report_only_rule("no_change", pass, suspects: suspects, implicit_unmeasured: implicit)
  end

  # Rule c (task-23: report-only): per-scenario wall median vs the committed
  # baseline. Everything is measured and printed; a >hard_tolerance breach is a
  # REGRESSION_SUSPECT and a >tolerance breach a warn entry, but neither can
  # fail the gate. A nil median is an implicit unmeasured metric feeding the cap
  # rule.
  def self.gate_wall_rule(report, baseline, tolerance,
                          hard_tolerance: GATE_ABSOLUTE_HARD_TOLERANCE)
    index = gate_scenario_index(report)
    suspects = []
    warnings = []
    implicit = []
    ratios = []
    gate_scenario_index(baseline).each do |id, scenario|
      current = index[id]
      next if current.nil? # coverage rule fails the missing scenario

      base_wall = gate_median(scenario, "wall_s")
      next if base_wall.nil? || base_wall.zero?

      current_wall = gate_median(current, "wall_s")
      if current_wall.nil?
        implicit << "#{id}.wall_s"
        next
      end
      ratio = current_wall / base_wall
      ratios << [id, ratio]
      if ratio > hard_tolerance
        suspects << format("%s %.4fs vs baseline %.4fs (%.3fx > %.2fx)",
                           id, current_wall, base_wall, ratio, hard_tolerance)
      elsif ratio > tolerance
        warnings << gate_warning(
          "#{id}.wall_s", ratio, tolerance,
          format("%s.wall_s %.4fs vs baseline %.4fs (%.3fx > %.2fx warn, hard %.2fx)",
                 id, current_wall, base_wall, ratio, tolerance, hard_tolerance)
        )
      end
    end
    worst = ratios.max_by { |_id, ratio| ratio }
    pass = "#{ratios.size} scenarios compared against baseline; absolute wall comparison " \
           "report-only (task-23)" \
           "#{worst ? " (max #{worst[0]} #{format("%.3f", worst[1])}x)" : ""}"
    gate_report_only_rule("wall", pass, suspects: suspects, warnings: warnings,
                                      implicit_unmeasured: implicit)
  end

  # Rule d (task-23: report-only): resource medians vs the committed baseline.
  # A declared-unmeasured metric is listed as a skip; an UNDECLARED nil metric
  # is now recorded as implicit unmeasured (visible, counted by the cap rule)
  # instead of failing the gate — the collector gap is not a product
  # regression. A >hard_tolerance ratio is REGRESSION_SUSPECT only.
  def self.gate_resource_rule(report, baseline, rss_tolerance, io_tolerance,
                              hard_tolerance: GATE_ABSOLUTE_HARD_TOLERANCE)
    index = gate_scenario_index(report)
    tolerances = { "rss_peak_kb" => rss_tolerance, "read_bytes" => io_tolerance, "write_bytes" => io_tolerance }
    suspects = []
    warnings = []
    skipped = []
    implicit = []
    compared = 0
    gate_scenario_index(baseline).each do |id, scenario|
      current = index[id]
      next if current.nil?

      GATE_RESOURCE_METRICS.each do |metric|
        base_value = gate_median(scenario, metric)
        next if base_value.nil? || base_value.zero?

        tolerance = tolerances.fetch(metric)
        current_value = gate_median(current, metric)
        if current_value.nil?
          if gate_unmeasured_metrics(current).include?(metric)
            skipped << "#{id}.#{metric}"
          else
            implicit << "#{id}.#{metric}"
          end
          next
        end
        compared += 1
        ratio = current_value / base_value
        if ratio > hard_tolerance
          suspects << format("%s.%s %.1f vs baseline %.1f (%.3fx > %.2fx)",
                             id, metric, current_value, base_value, ratio, hard_tolerance)
        elsif ratio > tolerance
          warnings << gate_warning(
            "#{id}.#{metric}", ratio, tolerance,
            format("%s.%s %.1f vs baseline %.1f (%.3fx > %.2fx warn, hard %.2fx)",
                   id, metric, current_value, base_value, ratio, tolerance, hard_tolerance)
          )
        end
      end
    end
    pass = "#{compared} measurements compared; absolute resources comparison report-only " \
           "(task-23); skipped #{skipped.size} declared-unmeasured" \
           "#{skipped.empty? ? "" : " (#{skipped.join(", ")})"}"
    gate_report_only_rule("resources", pass, suspects: suspects, warnings: warnings,
                                          implicit_unmeasured: implicit)
  end

  # Rule e (task-23, HARD): fast-path semantics are the product contract, not a
  # timing measurement. Every S5d-class scenario must show, per sample, exit 0,
  # 0 bridge RPC, 0 Ruby processes and (where the scenario measures the fast
  # path) a real hit. Wall/ratio noise cannot bypass this rule.
  def self.gate_fast_path_semantics_rule(report)
    index = gate_scenario_index(report)
    violations = []
    checked = 0
    GATE_FAST_PATH_SCENARIOS.each do |id|
      scenario = index[id]
      if scenario.nil?
        violations << "missing scenario #{id}"
        next
      end
      samples = Array(scenario["samples"]).select { |sample| sample.is_a?(Hash) }
      if samples.empty?
        violations << "#{id}.samples missing (fast-path semantics unverified)"
        next
      end
      samples.each_with_index do |sample, position|
        checked += 1
        label = "#{id} sample ##{position + 1}"
        exit_code = sample["exit_code"]
        violations << "#{label}: exit=#{exit_code.inspect} (must be 0)" unless exit_code == 0
        # S5a/S6d report the bridge counters merged into the fast_path object
        # (see run_s5a: fast_path_report.merge(bridge_stats)), while S5d/S5f/S5l
        # carry a separate bridge hash. Read both shapes without double-counting.
        bridge = sample["bridge"]
        fast_path = sample["fast_path"]
        counters = bridge.is_a?(Hash) ? bridge : (fast_path.is_a?(Hash) ? fast_path : nil)
        unless counters.is_a?(Hash)
          violations << "#{label}: bridge counters missing"
          next
        end
        rpc = counters["rpc"]
        procs = counters["procs"]
        violations << "#{label}: rpc=#{rpc.inspect} (must be 0)" unless rpc == 0
        violations << "#{label}: procs=#{procs.inspect} (must be 0)" unless procs == 0
        if fast_path.is_a?(Hash) && fast_path["hit"] != true
          violations << "#{label}: fast-path hit=#{fast_path["hit"].inspect} (must be true)"
        end
      end
    end
    gate_rule("fast_path_semantics", violations,
              "#{checked} samples across #{GATE_FAST_PATH_SCENARIOS.size} scenarios: " \
              "exit=0, rpc=0, procs=0, fast-path hit where measured")
  end

  def self.gate_declared_unmeasured_names(report)
    names = []
    Array(report["unmeasured"]).each do |entry|
      case entry
      when Hash
        metric = entry["metric"]
        names << metric.to_s unless metric.nil?
      when String
        names << entry
      end
    end
    gate_scenario_index(report).each do |id, scenario|
      gate_unmeasured_metrics(scenario).each { |metric| names << "#{id}.#{metric}" }
    end
    names
  end

  # Rule f (task-23, HARD): at most GATE_UNMEASURED_LIMIT metrics per run may be
  # unmeasured, counting both declared capability gaps and the implicit ones the
  # report-only rules recorded. Exceeding the cap means data loss is no longer
  # an exception and must fail.
  def self.gate_unmeasured_cap_rule(report, implicit: [])
    names = (gate_declared_unmeasured_names(report) + implicit).uniq
    if names.size > GATE_UNMEASURED_LIMIT
      gate_rule("unmeasured",
                ["unmeasured #{names.size} > limit #{GATE_UNMEASURED_LIMIT} (#{names.join(", ")})"],
                "")
    else
      gate_rule("unmeasured", [],
                "#{names.size}/#{GATE_UNMEASURED_LIMIT} unmeasured#{names.empty? ? " (none)" : " (#{names.join(", ")})"}")
    end
  end

  # Rule g: a scenario in the baseline but not in the report is a failure; an
  # extra scenario is a warning only, because the baseline may predate a new
  # scenario. The warning is printed in the PASS detail.
  def self.gate_coverage_rule(report, baseline)
    current_ids = gate_scenario_index(report).keys
    baseline_ids = gate_scenario_index(baseline).keys
    missing = baseline_ids - current_ids
    extra = current_ids - baseline_ids
    violations = missing.map { |id| "missing scenario #{id}" }
    detail = "all #{baseline_ids.size} baseline scenarios present"
    detail += "; extra #{extra.size}: #{extra.join(", ")} (warning)" unless extra.empty?
    gate_rule("coverage", violations, detail)
  end

  def self.gate_line(rule)
    # A skipped rule still prints (the evidence gap must stay visible) but it is
    # not a PASS: the detail already carries the SKIP wording.
    return "gate #{rule["name"]}: #{rule["detail"]}" if rule["skipped"]
    # task-23: report-only rules print their name and every measured value, but
    # the word REPORT-ONLY prevents reading them as an enforced PASS.
    return "gate #{rule["name"]}: REPORT-ONLY #{rule["detail"]}" if rule["report_only"]

    "gate #{rule["name"]}: #{rule["pass"] ? "PASS" : "FAIL"} #{rule["detail"]}"
  end

  def self.run_gate(report, baseline_path, wall_tolerance: DEFAULT_GATE_WALL_TOLERANCE,
                    rss_tolerance: DEFAULT_GATE_RSS_TOLERANCE, io_tolerance: DEFAULT_GATE_IO_TOLERANCE,
                    skip_wall: false, cross_platform: false,
                    wall_report_only: false, resources_report_only: false)
    baseline = JSON.parse(File.read(baseline_path))
    rules = gate_rule_results(report, baseline, wall_tolerance: wall_tolerance,
                                                    rss_tolerance: rss_tolerance, io_tolerance: io_tolerance,
                                                    skip_wall: skip_wall, cross_platform: cross_platform,
                                                    wall_report_only: wall_report_only,
                                                    resources_report_only: resources_report_only)
    rules.each { |rule| puts gate_line(rule) }
    # task-23: warnings and REGRESSION_SUSPECT entries are printed as GitHub
    # annotations (::warning::) so a variance-driven regression stays visible in
    # CI without failing the step. Neither is ever counted as a violation.
    warnings = rules.flat_map { |rule| Array(rule["warnings"]) }
    warnings.each { |warning| puts "::warning::gate #{warning["message"]}" }
    suspects = rules.flat_map { |rule| Array(rule["suspects"]) }
    suspects.each { |suspect| puts "::warning::gate REGRESSION_SUSPECT #{suspect}" }
    violations = rules.sum { |rule| rule["violations"].size }
    skipped = rules.count { |rule| rule["skipped"] }
    summary = "gate: #{violations.zero? ? "PASS" : "FAIL"} (#{violations} violations, #{skipped} skipped rules"
    summary += ", #{suspects.size} report-only suspect#{suspects.size == 1 ? "" : "s"}" unless suspects.empty?
    summary += ", #{warnings.size} warning#{warnings.size == 1 ? "" : "s"}" unless warnings.empty?
    puts "#{summary})"
    violations.zero? ? 0 : 1
  rescue JSON::ParserError, Errno::ENOENT => error
    warn "gate: FAIL #{error.message}"
    1
  end

  # task-669: CI gates an artifact produced by an earlier step instead of
  # re-running the benchmark, so `--gate PATH --report PATH` must not need a
  # fresh report object.
  def self.run_saved_gate(report_path, baseline_path, wall_tolerance: DEFAULT_GATE_WALL_TOLERANCE,
                          rss_tolerance: DEFAULT_GATE_RSS_TOLERANCE, io_tolerance: DEFAULT_GATE_IO_TOLERANCE,
                          skip_wall: false, cross_platform: false,
                          wall_report_only: false, resources_report_only: false)
    report = JSON.parse(File.read(report_path))
    run_gate(report, baseline_path, wall_tolerance: wall_tolerance,
                                   rss_tolerance: rss_tolerance, io_tolerance: io_tolerance,
                                   skip_wall: skip_wall, cross_platform: cross_platform,
                                   wall_report_only: wall_report_only,
                                   resources_report_only: resources_report_only)
  rescue JSON::ParserError, Errno::ENOENT => error
    warn "gate: FAIL #{error.message}"
    1
  end

  def self.run_cli(argv)
    options = {
      runs: DEFAULT_RUNS,
      sample_ms: DEFAULT_SAMPLE_MS,
      artifact_dir: DEFAULT_ARTIFACT_DIR,
      bundler_ref: DEFAULT_BUNDLER_REF,
      require_measured: [],
      gate: nil,
      write_baseline: nil,
      gate_report: nil,
      gate_skip_wall: false,
      gate_cross_platform: false,
      gate_wall_report_only: false,
      gate_resources_report_only: false,
      gate_wall_tolerance: DEFAULT_GATE_WALL_TOLERANCE,
      gate_rss_tolerance: DEFAULT_GATE_RSS_TOLERANCE,
      gate_io_tolerance: DEFAULT_GATE_IO_TOLERANCE,
    }
    evaluate_path = nil
    positional = []
    until argv.empty?
      argument = argv.shift
      case argument
      when "--runs"
        options[:runs] = Integer(argv.shift)
      when "--sample-ms"
        options[:sample_ms] = Integer(argv.shift)
      when "--artifact-dir"
        options[:artifact_dir] = File.expand_path(argv.shift)
      when "--bundler-ref"
        options[:bundler_ref] = parse_bundler_ref(argv.shift)
      when "--require-measured"
        raw = argv.shift.to_s
        options[:require_measured].concat(raw.split(","))
      when "--gate"
        options[:gate] = File.expand_path(argv.shift.to_s)
      when "--write-baseline"
        options[:write_baseline] = argv.shift.to_s
      when "--report"
        options[:gate_report] = File.expand_path(argv.shift.to_s)
      when "--gate-skip-wall"
        options[:gate_skip_wall] = true
      when "--gate-cross-platform"
        options[:gate_cross_platform] = true
      when "--gate-wall-report-only"
        options[:gate_wall_report_only] = true
      when "--gate-resources-report-only"
        options[:gate_resources_report_only] = true
      when "--gate-wall-tolerance"
        options[:gate_wall_tolerance] = Float(argv.shift)
      when "--gate-rss-tolerance"
        options[:gate_rss_tolerance] = Float(argv.shift)
      when "--gate-io-tolerance"
        options[:gate_io_tolerance] = Float(argv.shift)
      when "--list-scenarios"
        puts JSON.pretty_generate(scenario_matrix(bundler_ref: options[:bundler_ref]))
        return 0
      when "--evaluate"
        evaluate_path = argv.shift
      when "--selftest-collector"
        return selftest_collector(options)
      when "--help", "-h"
        puts <<~TEXT
          Usage: ruby script/bench_m9.rb [options]

            --runs N              measured samples per scenario (default #{DEFAULT_RUNS})
            --sample-ms N         Windows sampling interval (default #{DEFAULT_SAMPLE_MS})
            --artifact-dir PATH   JSON/log/scratch root (default .tmp-scratch/bench-m9)
            --bundler-ref VERSION reference Bundler release to emulate (default #{DEFAULT_BUNDLER_REF};
                                  #{BUNDLER_REF_272} also sets CELERITE_PROFILE_BUNDLER_VERSION and the 2.7.2 lib)
            --list-scenarios      print the scenario matrix as JSON
            --evaluate PATH       re-check assertions from a saved report
            --require-measured M  evaluate fails when metric M has no Numeric sample in any scenario
                                  (comma-separated list accepted; default: no gate)
            --gate PATH           fail when the fresh/evaluated report regresses vs baseline PATH
            --write-baseline PATH after a normal run, also save this run's report JSON to PATH as a baseline
            --report PATH         (with --gate) gate against a saved report instead of running the bench
            --gate-skip-wall      omit cross-platform wall budgeting explicitly (prints a visible SKIP)
            --gate-cross-platform enforces only platform-invariant gate rules (contract/wall/resources print SKIP)
            --gate-wall-report-only
                                  fully disable the absolute wall comparison, violations and
                                  warn tier alike, as a visible report-only SKIP (task-702/729;
                                  same-run structural ratios stay enforced)
            --gate-resources-report-only
                                  fully disable the absolute resource comparison, violations and
                                  warn tier alike, as a visible report-only SKIP (task-702/729)
            --gate-wall-tolerance R
                                  scenario wall median budget vs baseline (default #{DEFAULT_GATE_WALL_TOLERANCE})
            --gate-rss-tolerance R
                                  rss_peak_kb budget vs baseline (default #{DEFAULT_GATE_RSS_TOLERANCE})
            --gate-io-tolerance R
                                  read_bytes/write_bytes budget vs baseline (default #{DEFAULT_GATE_IO_TOLERANCE})
            --selftest-collector  prove that missing metrics are null, not zero
        TEXT
        return 0
      else
        positional << argument
      end
    end
    raise ArgumentError, "unexpected arguments: #{positional.join(" ")}" unless positional.empty?
    raise ArgumentError, "--runs must be positive" unless options[:runs].positive?

    # task-684: --write-baseline is a fresh-run mode. It is mutually exclusive
    # with the saved-report modes; combining it would either skip the fresh
    # run that produces the baseline or gate a run that its caller clearly
    # asked to record instead of enforce.
    if options[:write_baseline] && (evaluate_path || options[:gate] || options[:gate_report])
      warn "--write-baseline cannot be combined with --evaluate/--gate/--report"
      return 1
    end

    # task-669: `--report` exists so CI can gate the artifact an earlier step
    # produced. Without `--gate` it has no comparison target and must not fall
    # through to a plain bench run.
    if options[:gate_report]
      unless options[:gate]
        warn "--report requires --gate (a saved report needs a baseline to compare against)"
        return 1
      end
      return run_saved_gate(options[:gate_report], options[:gate],
                            wall_tolerance: options[:gate_wall_tolerance],
                            rss_tolerance: options[:gate_rss_tolerance],
                            io_tolerance: options[:gate_io_tolerance],
                            skip_wall: options[:gate_skip_wall],
                            cross_platform: options[:gate_cross_platform],
                            wall_report_only: options[:gate_wall_report_only],
                            resources_report_only: options[:gate_resources_report_only])
    end

    if evaluate_path
      report = JSON.parse(File.read(evaluate_path))
      evaluate_status = 0
      begin
        evaluate_report!(report)
        missing_required = missing_required_metrics(report, options[:require_measured])
        unless missing_required.empty?
          warn "evaluate: FAIL missing required measured metrics: #{missing_required.join(", ")}"
          evaluate_status = 1
        end
      rescue AssertionError => error
        warn "evaluate: FAIL #{error.message}"
        evaluate_status = 1
      end
      if evaluate_status.zero?
        assertions = report["scenarios"].flat_map { |scenario| scenario["assertions"].to_a }
        counts = assertion_counts(assertions)
        puts "evaluate: PASS (#{evaluate_path}; passed=#{counts["passed"]} known_gap=#{counts["known_gap"]} failed=#{counts["failed"]} unexpected_pass=#{counts["unexpected_pass"]} unmeasured=#{Array(report["unmeasured"]).size})"
      end
      gate_status =
        if options[:gate]
          run_gate(report, options[:gate], wall_tolerance: options[:gate_wall_tolerance],
                                           rss_tolerance: options[:gate_rss_tolerance],
                                           io_tolerance: options[:gate_io_tolerance],
                                           skip_wall: options[:gate_skip_wall],
                            cross_platform: options[:gate_cross_platform],
                            wall_report_only: options[:gate_wall_report_only],
                            resources_report_only: options[:gate_resources_report_only])
        else
          0
        end
      return evaluate_status.zero? && gate_status.zero? ? 0 : 1
    end

    runner_options = options.reject do |key, _value|
      %i[require_measured gate write_baseline gate_report gate_skip_wall gate_cross_platform gate_wall_report_only gate_resources_report_only gate_wall_tolerance gate_rss_tolerance gate_io_tolerance].include?(key)
    end
    runner = Runner.new(**runner_options)
    status = runner.run
    # task-669: the fresh-run path must keep --require-measured semantics: a
    # benchmark with every sample unmeasured is not credible evidence even
    # when its assertion counts somehow look satisfied.
    missing_required = missing_required_metrics(runner.report, options[:require_measured])
    unless missing_required.empty?
      warn "evaluate: FAIL missing required measured metrics: #{missing_required.join(", ")}"
      status = 1
    end
    if options[:gate]
      gate_status = run_gate(runner.report, options[:gate],
                             wall_tolerance: options[:gate_wall_tolerance],
                             rss_tolerance: options[:gate_rss_tolerance],
                             io_tolerance: options[:gate_io_tolerance],
                             skip_wall: options[:gate_skip_wall],
                            cross_platform: options[:gate_cross_platform],
                            wall_report_only: options[:gate_wall_report_only],
                            resources_report_only: options[:gate_resources_report_only])
      status = 1 unless gate_status.zero?
    end
    if options[:write_baseline]
      # task-684: a baseline artifact must be the fresh report exactly as the
      # run produced it (host/assertions/scenarios uncut), in LF with no BOM,
      # so later same-platform gate runs can consume it directly.
      baseline_path = File.expand_path(options[:write_baseline])
      FileUtils.mkdir_p(File.dirname(baseline_path))
      payload = JSON.pretty_generate(runner.report)
      # "wb" (not text mode) so pretty_generate's LF stays LF on Windows too.
      File.open(baseline_path, "wb") { |file| file.write(payload) }
      git_head = runner.report.dig("host", "git_head") || "unknown"
      puts "baseline: wrote #{baseline_path} (#{payload.bytesize} bytes, " \
           "scenarios=#{Array(runner.report["scenarios"]).size}, git_head=#{git_head})"
    end
    status
  rescue AssertionError => error
    warn "evaluate: FAIL #{error.message}"
    1
  end

  def self.selftest_collector(options)
    collector = NullCollector.new(reason: "selftest forces the null collector")
    dir = File.join(options[:artifact_dir], "selftest")
    FileUtils.mkdir_p(dir)
    metrics = collector.run(
      [RbConfig.ruby, "-e", "exit 0"],
      env: { "RUBYOPT" => "" },
      chdir: dir,
      stdout_path: File.join(dir, "out.txt"),
      stderr_path: File.join(dir, "err.txt"),
      timeout_s: 30
    )
    puts JSON.pretty_generate(metrics)
    numeric = %w[cpu_user_s cpu_system_s rss_peak_kb read_bytes write_bytes process_count ruby_process_count]
    null_ok = numeric.all? { |key| metrics[key].nil? } && metrics["unmeasured"].size == numeric.size
    wall_ok = metrics["wall_s"].is_a?(Numeric)
    null_ok && wall_ok ? 0 : 1
  end
end

exit(BenchM9.run_cli(ARGV)) if $PROGRAM_NAME == __FILE__
