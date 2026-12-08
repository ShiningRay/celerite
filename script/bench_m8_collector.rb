#!/usr/bin/env ruby
# frozen_string_literal: true

require "etc"
require "fileutils"
require "json"
require "securerandom"
require "tmpdir"

module BenchM8
  class CollectionError < StandardError; end

  # Linux-only process-tree collector. Root CPU/RSS come from GNU time's wait4
  # rusage for the measured command. When a private cgroup v2 can be created and
  # delegated, tree CPU/RSS/IO come from cgroup cpu.stat/memory.peak/io.stat for
  # exact process-group coverage (short-lived descendants included). Otherwise
  # the collector falls back to /proc sampling with pid+starttime identities;
  # missed descendants are counted and reported as lower-bound coverage, not
  # silently fabricated. Missing observations stay nil. Only expected
  # disappearance/permission/race errors are degraded; malformed data and other
  # exceptions remain visible.
  class LinuxCollector
    Stat = Struct.new(:pid, :starttime, :state, :utime, :stime, :rss_pages, keyword_init: true)
    IO_KEYS = %i[rchar wchar syscr syscw read_bytes write_bytes cancelled_write_bytes].freeze
    REQUIRED_METRICS = %i[
      wall_s root_cpu_user_s root_cpu_system_s tree_cpu_user_s tree_cpu_system_s
      root_rss_peak_kb tree_rss_peak_kb
    ].freeze

    attr_reader :last_result

    def initialize(poll_ms: 20, time_exe: "/usr/bin/time")
      @poll_ms = poll_ms
      @time_exe = time_exe
      @clock_ticks = Etc.sysconf(Etc::SC_CLK_TCK)
      @page_size = Etc.sysconf(Etc::SC_PAGESIZE)
      raise CollectionError, "Linux collector requires /proc" unless File.directory?("/proc")
      raise CollectionError, "GNU time is required at #{@time_exe}" unless File.executable?(@time_exe)
      @cgroup = CgroupV2Probe.new
    end

    def self.self_test(poll_ms: 20, ruby: RbConfig.ruby)
      collector = new(poll_ms: poll_ms)
      Dir.mktmpdir("celerite-m8-collector-selftest") do |dir|
        io_path = File.join(dir, "child-io.bin")
        child = <<~'RUBY'
          path = ARGV.fetch(0)
          data = "x" * (4 * 1024 * 1024)
          2_000.times { data << "y" }
          File.binwrite(path, data)
          2.times { raise "short read" unless File.binread(path).bytesize == data.bytesize }
          sum = 0
          300_000.times { |i| sum += i % 97 }
          raise "impossible" unless sum.positive?
          sleep 0.35
        RUBY
        parent = <<~RUBY
          child = #{child.dump}
          pid = Process.spawn(#{ruby.dump}, "-e", child, ARGV.fetch(0))
          sleep 0.35
          Process.wait(pid)
        RUBY
        stdout = File.join(dir, "stdout.txt")
        stderr = File.join(dir, "stderr.txt")
        begin
          result = collector.run(
            [ruby, "-e", parent, io_path],
            env: { "RUBYOPT" => "", "LC_ALL" => "C" },
            chdir: dir,
            stdout_path: stdout,
            stderr_path: stderr,
            timeout_s: 15
          )
        rescue StandardError => error
          diagnostics = self_test_diagnostics(collector.last_result, stderr, "#{stdout}.time")
          raise CollectionError, "self-test collector raised #{error.class}: #{error.message}\n#{diagnostics}"
        end
        errors = self_test_errors(result)
        unless errors.empty?
          diagnostics = self_test_diagnostics(collector.last_result, stderr, "#{stdout}.time")
          raise CollectionError, "#{errors.join('; ')}\n#{diagnostics}"
        end

        result.slice(:wall_s, :root_cpu_user_s, :root_cpu_system_s, :tree_cpu_user_s,
          :tree_cpu_system_s, :root_rss_peak_kb, :tree_rss_peak_kb, :root_io, :tree_io,
          :collector_complete, :missing_metrics, :collector_kind, :collector_coverage,
          :collector_exact, :missed_descendants, :cgroup_path, :exit_status, :timed_out)
      end
    end

    def self.self_test_errors(result)
      errors = []
      errors << "self-test command failed" unless result[:exit_status] == 0 && !result[:timed_out]
      errors << "self-test collector incomplete: #{result[:missing_metrics].join(', ')}" unless result[:collector_complete]
      if [result[:root_cpu_user_s], result[:root_cpu_system_s],
          result[:tree_cpu_user_s], result[:tree_cpu_system_s]].any?(&:nil?)
        errors << "self-test CPU metrics missing"
      else
        root_cpu = result[:root_cpu_user_s] + result[:root_cpu_system_s]
        tree_cpu = result[:tree_cpu_user_s] + result[:tree_cpu_system_s]
        errors << "tree CPU #{tree_cpu} below root CPU #{root_cpu}" unless tree_cpu >= root_cpu
      end
      if result[:root_rss_peak_kb].nil? || result[:tree_rss_peak_kb].nil?
        errors << "self-test RSS metrics missing"
      else
        errors << "tree RSS did not exceed root RSS" unless result[:tree_rss_peak_kb] > result[:root_rss_peak_kb]
      end
      %i[rchar wchar syscr syscw].each do |key|
        root_io = result.dig(:root_io, key)
        tree_io = result.dig(:tree_io, key)
        errors << "missing #{key} IO" if root_io.nil? || tree_io.nil?
        errors << "tree #{key} IO did not exceed root" if root_io && tree_io && tree_io <= root_io
      end
      %i[read_bytes write_bytes].each do |key|
        errors << "missing #{key} IO" if result.dig(:root_io, key).nil? || result.dig(:tree_io, key).nil?
      end
      errors
    end
    private_class_method :self_test_errors

    def self.self_test_diagnostics(result, stderr_path, time_path)
      "collector.last_result=#{JSON.pretty_generate(result || {})}\n" \
        "gnu_time_stderr=#{diagnostic_file(stderr_path)}\n" \
        "gnu_time_output=#{diagnostic_file(time_path)}"
    end
    private_class_method :self_test_diagnostics

    def self.diagnostic_file(path)
      return "<missing: #{path}>" unless File.file?(path)

      bytes = File.binread(path)
      bytes.empty? ? "<empty: #{path}>" : bytes.inspect
    end
    private_class_method :diagnostic_file

    def run(command, env:, chdir:, stdout_path:, stderr_path:, timeout_s:)
      time_path = "#{stdout_path}.time"
      format = "%e %U %S %M %x"
      wrapped = [@time_exe, "-f", format, "-o", time_path, *command]
      sampler = TreeSampler.new(clock_ticks: @clock_ticks, page_size: @page_size)
      stdout = File.open(stdout_path, "wb")
      stderr = File.open(stderr_path, "wb")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      pid = nil
      reaped = false
      timed_out = false
      identity_changed = false
      @cgroup.prepare
      begin
        pid = Process.spawn(env, *wrapped, chdir: chdir, out: stdout, err: stderr, pgroup: true)
        @cgroup.attach(pid)
        root_pid = nil
        loop do
          root_pid ||= discover_root(pid)
          if root_pid
            root_stat = read_stat(root_pid)
            if root_stat
              identity_changed = true if sampler.root_identity && sampler.root_identity != [root_pid, root_stat.starttime]
              sampler.root_identity = [root_pid, root_stat.starttime]
              sampler.sample(root_stat)
            end
          end

          if Process.waitpid(pid, Process::WNOHANG)
            reaped = true
            break
          end
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= timeout_s
            timed_out = true
            begin
              Process.kill("KILL", -pid)
            rescue Errno::ESRCH
              nil
            end
            begin
              Process.waitpid(pid)
              reaped = true
            rescue Errno::ECHILD
              nil
            end
            break
          end
          sleep(@poll_ms / 1000.0)
        end
      ensure
        stdout.close
        stderr.close
        if pid && !reaped
          begin
            Process.kill("KILL", -pid)
          rescue Errno::ESRCH
            nil
          end
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
        end
      end

      ended = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      root_values = parse_time_file(time_path)
      status = $?
      tree_metrics = normalize_tree_metrics(sampler, root_values)
      result = {
        wall_s: ended - started,
        root_cpu_user_s: root_values[:user],
        root_cpu_system_s: root_values[:system],
        root_rss_peak_kb: root_values[:rss_kb],
        **tree_metrics,
        root_io: sampler.root_io,
        exit_status: status&.exitstatus,
        signal: status&.termsig,
        timed_out: timed_out,
        identity_changed: identity_changed,
        root_pid: sampler.root_identity&.first,
        root_starttime: sampler.root_identity&.last,
        observed_process_count: sampler.observed_count,
        ruby_process_count: sampler.ruby_process_count,
        poll_ms: @poll_ms,
        collector: "linux-proc-tree+gnu-time",
        coverage: "sampled descendants + root lower-bound normalization; short-lived processes may be missed"
      }
      cgroup_metrics = @cgroup.capture
      tree_metrics = merge_cgroup_metrics(tree_metrics, cgroup_metrics, result[:root_io])
      result.merge!(tree_metrics)
      result[:missing_metrics] = missing_metrics(result)
      result[:collector_kind] = cgroup_metrics[:kind]
      result[:collector_coverage] = cgroup_metrics[:coverage]
      result[:missed_descendants] = sampler.missed_descendants
      result[:cgroup_path] = cgroup_metrics[:path]
      result[:collector] = cgroup_metrics[:kind]
      result[:coverage] = cgroup_metrics[:coverage]
      # task-640: a null CPU/RSS/ruby count caused by an empty sampling window
      # or an incomplete tree is a measurement capability gap, not a contract
      # failure. Declare it here so the harness can derive the expectation from
      # this sample instead of guessing from a global POSIX switch.
      result[:capabilities] = self.class.unavailable_sampling_capabilities(result, sampler)
      exact = cgroup_metrics[:complete] ? cgroup_metrics[:exact] == true : sampler.exact?
      result[:collector_exact] = exact
      unless exact
        # Disclosed lower bound: metrics may be present, but we cannot prove
        # every short-lived descendant was observed. Do not fabricate zeros.
        result[:coverage_note] = "lower-bound"
      end
      # Accepted when required metrics are present and no structural poison.
      # missed_descendants are disclosed; they do not fail a lower-bound sample
      # that has complete required metrics.
      result[:collector_complete] = result[:missing_metrics].empty? && !timed_out && !identity_changed
      @last_result = result
      result
    ensure
      @cgroup.cleanup
    end

    # task-640: after the cgroup merge and GNU-time root fallback, declare every
    # required sampling metric that is still nil. Do not infer from a flag: a
    # nil remains a gap whether the window saw nothing, the tree is incomplete,
    # or root accounting was unavailable.
    def self.unavailable_sampling_capabilities(result, sampler)
      {
        "cpu_user_s" => result[:tree_cpu_user_s] || result[:root_cpu_user_s],
        "cpu_system_s" => result[:tree_cpu_system_s] || result[:root_cpu_system_s],
        "rss_peak_kb" => result[:tree_rss_peak_kb] || result[:root_rss_peak_kb],
        "ruby_process_count" => result[:ruby_process_count],
      }.filter_map do |metric, value|
        next if value.is_a?(Numeric)

        reason =
          if sampler.observed_count.zero?
            "no process samples were observed in the sampling window"
          elsif sampler.tree_incomplete
            "process tree incomplete; descendant processes were missed"
          elsif result[:root_cpu_user_s].nil? || result[:root_cpu_system_s].nil? || result[:root_rss_peak_kb].nil?
            "GNU time root accounting was unavailable and the sampler produced no usable value"
          else
            "sampling produced no usable value for #{metric}"
          end
        {
          "metric" => metric,
          "status" => "capability_unavailable",
          "reason" => "#{reason}; #{metric} cannot be attributed from this sample",
        }
      end
    end

    private

    def missing_metrics(result)
      missing = REQUIRED_METRICS.select { |key| result[key].nil? }
      missing << "root_io" unless complete_io?(result[:root_io])
      missing << "tree_io" unless complete_io?(result[:tree_io])
      missing
    end

    def complete_io?(io)
      io.is_a?(Hash) && IO_KEYS.all? { |key| io[key].is_a?(Numeric) }
    end

    # Sampling can miss a root's active interval. GNU time's wait4 CPU/RSS and
    # sampled root IO are conservative aggregate lower bounds, not child CPU.
    def normalize_tree_metrics(sampler, root_values)
      sampled_io = sampler.tree_io
      root_io = sampler.root_io
      normalized_io = if complete_io?(sampled_io) && complete_io?(root_io)
        IO_KEYS.each_with_object({}) do |key, io|
          io[key] = lower_bound(sampled_io.fetch(key), root_io.fetch(key))
        end
      end
      {
        tree_cpu_user_s: lower_bound(sampler.tree_cpu_user, root_values[:user]),
        tree_cpu_system_s: lower_bound(sampler.tree_cpu_system, root_values[:system]),
        tree_rss_peak_kb: lower_bound(sampler.tree_rss_peak_kb, root_values[:rss_kb]),
        tree_io: normalized_io
      }
    end

    def merge_cgroup_metrics(tree_metrics, cgroup_metrics, root_io)
      return tree_metrics unless cgroup_metrics[:complete]

      io = merge_cgroup_io(tree_metrics[:tree_io], cgroup_metrics[:tree_io], root_io)
      tree_metrics.merge(
        tree_cpu_user_s: cgroup_metrics[:tree_cpu_user_s],
        tree_cpu_system_s: cgroup_metrics[:tree_cpu_system_s],
        tree_rss_peak_kb: cgroup_metrics[:tree_rss_peak_kb],
        tree_io: io
      )
    end

    # cgroup v2 io.stat provides rbytes/wbytes only. Keep sampled rchar/wchar/
    # syscr/syscw/cancelled_write_bytes as disclosed lower bounds when present;
    # never fabricate them. Prefer sampled tree IO; fall back to root IO.
    def merge_cgroup_io(sampled_io, cgroup_io, root_io)
      return sampled_io unless complete_io?(cgroup_io)

      base = if complete_io?(sampled_io)
        sampled_io
      elsif complete_io?(root_io)
        root_io
      else
        nil
      end
      return sampled_io unless base

      base.merge(
        read_bytes: cgroup_io[:read_bytes],
        write_bytes: cgroup_io[:write_bytes]
      )
    end

    def lower_bound(sampled, root)
      return unless sampled.is_a?(Numeric) && root.is_a?(Numeric)

      [sampled, root].max
    end

    def parse_time_file(path)
      return {} unless File.file?(path)

      values = File.read(path).strip.split
      return {} unless values.length == 5
      return {} unless values.all? { |value| value.match?(/\A\d+(?:\.\d+)?\z/) }

      {
        wall: values[0].to_f,
        user: values[1].to_f,
        system: values[2].to_f,
        rss_kb: values[3].to_i,
        time_exit: values[4]&.to_i
      }
    rescue StandardError
      {}
    end

    def discover_root(time_pid)
      children = []
      Dir.glob("/proc/#{time_pid}/task/*/children").each do |path|
        children.concat(File.read(path).split.map(&:to_i))
      rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
        nil
      end
      children.find { |child| File.directory?("/proc/#{child}") }
    rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
      nil
    end

    def read_stat(pid)
      self.class.parse_stat(pid, File.read("/proc/#{pid}/stat"))
    rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
      nil
    end

    def self.parse_stat(pid, text)
      close_paren = text.rindex(")")
      return nil unless close_paren

      fields = text[(close_paren + 2)..].split
      required = [11, 12, 19, 21]
      return nil unless required.all? { |index| fields[index]&.match?(/\A\d+\z/) }

      Stat.new(
        pid: pid,
        starttime: fields[19].to_i,
        state: fields[0],
        utime: fields[11].to_i,
        stime: fields[12].to_i,
        rss_pages: fields[21].to_i
      )
    end

    # cgroup v2 private scope: move the measured process group into a fresh
    # child cgroup, read cpu.stat/memory.peak/io.stat after exit, then remove
    # the child cgroup. When delegation is unavailable, callers fall back to
    # the /proc lower-bound sampler and record coverage explicitly.
    class CgroupV2Probe
      CONTROLLERS = %w[cpu memory io].freeze

      attr_reader :path, :reason

      def initialize
        @path = nil
        @reason = nil
        @prepared = false
        @available = false
      end

      def available?
        @prepared ? @available : prepare
      end

      def prepare
        return @available if @prepared

        @prepared = true
        @available = false
        begin
          mount = "/sys/fs/cgroup"
          unless File.file?(File.join(mount, "cgroup.controllers"))
            @reason = "cgroup v2 controllers file missing"
            return false
          end
          controllers = File.read(File.join(mount, "cgroup.controllers")).split
          missing = CONTROLLERS - controllers
          unless missing.empty?
            @reason = "missing cgroup controllers: #{missing.join(',')}"
            return false
          end
          self_path = process_cgroup_path
          unless self_path
            @reason = "process cgroup path unavailable"
            return false
          end
          base = File.join(mount, self_path.delete_prefix("/"))
          unless File.directory?(base)
            @reason = "process cgroup directory missing"
            return false
          end
          enable_controllers(base)
          child = File.join(base, "bench-m8-#{Process.pid}-#{SecureRandom.hex(6)}")
          Dir.mkdir(child)
          File.write(File.join(child, "cgroup.procs"), "#{Process.pid}\n")
          @path = child
          @available = true
          @reason = nil
          true
        rescue StandardError => error
          @reason = "#{error.class}: #{error.message}"
          cleanup
          @available = false
          false
        end
      end

      def attach(pid)
        return false unless available?

        File.write(File.join(@path, "cgroup.procs"), "#{pid}\n")
        true
      rescue StandardError => error
        @reason = "#{error.class}: #{error.message}"
        @available = false
        false
      end

      def capture
        unless @available && @path && File.directory?(@path)
          return unavailable_result
        end

        cpu = read_key_value_file(File.join(@path, "cpu.stat"))
        mem_current = read_scalar(File.join(@path, "memory.current"))
        mem_peak = read_scalar(File.join(@path, "memory.peak"))
        io = read_io_stat(File.join(@path, "io.stat"))

        unless cpu["usage_usec"] && cpu["user_usec"] && cpu["system_usec"] && (mem_peak || mem_current)
          @reason = "cgroup metrics incomplete"
          return unavailable_result
        end

        user_s = cpu.fetch("user_usec").to_f / 1_000_000.0
        system_s = cpu.fetch("system_usec").to_f / 1_000_000.0
        rss_peak_kb = ((mem_peak || mem_current).to_f / 1024.0).ceil
        result = {
          complete: true,
          exact: true,
          kind: "linux-cgroup-v2+gnu-time",
          coverage: "cgroup v2 cpu.stat/memory.peak/io.stat for the measured process group; root CPU/RSS remain GNU time lower-bound maxima",
          path: @path,
          tree_cpu_user_s: user_s,
          tree_cpu_system_s: system_s,
          tree_rss_peak_kb: rss_peak_kb,
          tree_io: io
        }
        result[:complete] = false unless io
        result
      rescue StandardError => error
        @reason = "#{error.class}: #{error.message}"
        unavailable_result
      end

      def cleanup
        return unless @path

        begin
          File.write(File.join(File.dirname(@path), "cgroup.procs"), "#{Process.pid}\n")
        rescue StandardError
          nil
        end
        begin
          Dir.rmdir(@path)
        rescue StandardError
          nil
        end
        @path = nil
      end

      private

      def unavailable_result
        {
          complete: false,
          exact: false,
          kind: "linux-proc-tree+gnu-time",
          coverage: "sampled /proc pid+starttime process tree with GNU time lower-bound normalization; short-lived descendants may be missed; cgroup v2 unavailable: #{@reason || 'unknown'}",
          path: @path
        }
      end

      def process_cgroup_path
        File.foreach("/proc/self/cgroup") do |line|
          # cgroup v2 unified hierarchy: 0::/path
          if line.start_with?("0::")
            return line.strip.split("::", 2)[1]
          end
        end
        nil
      rescue StandardError
        nil
      end

      def enable_controllers(base)
        controllers_path = File.join(base, "cgroup.controllers")
        subtree_path = File.join(base, "cgroup.subtree_control")
        controllers = File.exist?(controllers_path) ? File.read(controllers_path).split : []
        needed = CONTROLLERS & controllers
        return if needed.empty?

        desired = "+#{needed.join(' +')}"
        File.write(subtree_path, desired)
      rescue StandardError
        # Best-effort: the controllers may already be enabled or delegation may
        # not allow changing subtree_control; capture() will report availability.
      end

      def read_key_value_file(path)
        values = {}
        File.foreach(path) do |line|
          key, value = line.strip.split(/\s+/, 2)
          next unless key && value && value.match?(/\A\d+\z/)

          values[key] = value.to_i
        end
        values
      rescue StandardError
        {}
      end

      def read_scalar(path)
        value = File.read(path).strip
        return nil unless value.match?(/\A\d+\z/)

        value.to_i
      rescue StandardError
        nil
      end

      def read_io_stat(path)
        totals = Hash.new(0)
        seen = false
        File.foreach(path) do |line|
          seen = true
          line.strip.split(/\s+/).drop(1).each do |pair|
            key, value = pair.split("=", 2)
            next unless key && value && value.match?(/\A\d+\z/)

            totals[key] += value.to_i
          end
        end
        return nil unless seen

        {
          rchar: 0,
          wchar: 0,
          syscr: 0,
          syscw: 0,
          read_bytes: totals["rbytes"],
          write_bytes: totals["wbytes"],
          cancelled_write_bytes: 0
        }
      rescue StandardError
        nil
      end
    end

    # task-637: classify processes from /proc/<pid>/comm and exe so the Linux
    # collector can report a real ruby_process_count. The helpers are plain
    # functions over an injectable proc_root, so specs can use a fake /proc.
    def self.ruby_process_name?(comm, exe)
      return true if comm.to_s.strip.match?(/\Aruby/i)

      File.basename(exe.to_s).match?(/ruby/i)
    end

    def self.ruby_process?(pid, proc_root: "/proc")
      dir = File.join(proc_root.to_s, pid.to_s)
      comm = begin
        File.read(File.join(dir, "comm"))
      rescue SystemCallError, IOError
        ""
      end
      exe = begin
        File.readlink(File.join(dir, "exe"))
      rescue SystemCallError, IOError
        ""
      end
      ruby_process_name?(comm, exe)
    end

    class TreeSampler
      attr_accessor :root_identity
      attr_reader :observed_count, :missed_descendants, :tree_incomplete

      def initialize(clock_ticks:, page_size:, classifier: nil)
        @classifier = classifier || ->(pid) { LinuxCollector.ruby_process?(pid) }
        @clock_ticks = clock_ticks
        @page_size = page_size
        @ruby_pids = {}
        @classified = {}
        @cpu_user = Hash.new(0)
        @cpu_system = Hash.new(0)
        @io = {}
        @seen_pids = {}
        @io_incomplete = false
        @tree_incomplete = false
        @rss_peak_kb = 0
        @root_io = nil
        @observed_count = 0
        @missed_descendants = 0
      end

      def sample(root_stat)
        queue = [root_stat]
        visited = {}
        rss_kb = 0
        while (stat = queue.shift)
          identity = [stat.pid, stat.starttime]
          next if visited[identity]

          visited[identity] = true
          @seen_pids[stat.pid] = true
          @observed_count += 1
          unless @classified.key?(stat.pid)
            @classified[stat.pid] = true
            @ruby_pids[stat.pid] = true if @classifier.call(stat.pid)
          end
          @cpu_user[identity] = [@cpu_user[identity], stat.utime].max
          @cpu_system[identity] = [@cpu_system[identity], stat.stime].max
          io = read_io(stat.pid)
          if io
            @io[identity] = merge_io(@io[identity], io)
            @root_io = merge_io(@root_io, io) if root_identity == identity
          elsif !@io.key?(identity)
            # Missed a process before /proc/<pid>/io became readable. Keep the
            # observed lower bound and report coverage separately; cgroup v2 can
            # still provide exact tree IO for the whole process group.
            @missed_descendants += 1
          end
          rss_kb += stat.rss_pages * @page_size / 1024
          queue.concat(child_stats(stat.pid))
        end
        @rss_peak_kb = [@rss_peak_kb, rss_kb].max
      end

      # task-637: distinct Ruby pids seen while sampling. nil means no process
      # was sampled at all (unknown), never a fabricated zero.
      def ruby_process_count
        return nil if @observed_count.zero?

        @ruby_pids.size
      end

      def tree_cpu_user
        return nil if @tree_incomplete || @cpu_user.empty?

        @cpu_user.values.sum.to_f / @clock_ticks
      end

      def tree_cpu_system
        return nil if @tree_incomplete || @cpu_system.empty?

        @cpu_system.values.sum.to_f / @clock_ticks
      end

      def tree_rss_peak_kb
        return nil if @tree_incomplete
        @rss_peak_kb.positive? ? @rss_peak_kb : nil
      end

      # Strict sampled completeness: every required metric present and no
      # missed descendants/unreadable process trees. missed_descendants is still
      # reported for coverage disclosure; cgroup v2 exact capture can satisfy the
      # final gate even when /proc sampling missed short-lived descendants.
      # Lower-bound complete: required tree metrics are present and no
      # structural incompleteness was observed. missed_descendants>0 means
      # short-lived /proc descendants were unobserved; the sample remains a
      # disclosed lower bound (collector_exact=false) rather than exact.
      def complete?
        !@tree_incomplete && !@io_incomplete &&
          !tree_cpu_user.nil? && !tree_cpu_system.nil? && !tree_rss_peak_kb.nil? && !tree_io.nil?
      end

      def exact?
        complete? && @missed_descendants.zero?
      end

      def root_io
        @root_io
      end

      def tree_io
        return nil if @tree_incomplete || @io_incomplete || @io.empty?

        IO_KEYS.each_with_object({}) do |key, result|
          values = @io.values.filter_map { |io| io[key] }
          result[key] = values.sum unless values.empty?
        end
      end

      private

      def child_stats(pid)
        children = []
        Dir.glob("/proc/#{pid}/task/*/children").each do |path|
          children.concat(File.read(path).split.map(&:to_i))
        rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
          @missed_descendants += 1 unless @seen_pids.key?(pid)
        end
        children.filter_map do |child|
          stat = read_stat(child)
          if stat
            @seen_pids[child] = true
            stat
          else
            @missed_descendants += 1
            nil
          end
        end
      rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
        @missed_descendants += 1 unless @seen_pids.key?(pid)
        []
      end

      def read_stat(pid)
        LinuxCollector.parse_stat(pid, File.read("/proc/#{pid}/stat"))
      rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
        nil
      end

      def read_io(pid)
        values = {}
        File.foreach("/proc/#{pid}/io") do |line|
          key, value = line.split(":", 2)
          next unless key && value

          raw = value.strip
          return nil unless raw.match?(/\A\d+\z/)

          values[key.to_sym] = raw.to_i
        end
        values if IO_KEYS.all? { |key| values.key?(key) }
      rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
        nil
      end

      def merge_io(left, right)
        return right unless left
        return left unless right

        IO_KEYS.each_with_object({}) { |key, result| result[key] = [left[key], right[key]].compact.max }
      end
    end
  end
end
