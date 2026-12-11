require "socket"
require "json"
require "digest/sha256"
require "file_utils"

module Celerite
  module Bridge
    # K4.3 resident Ruby worker client (docs/roadmap-evidence/M10-k43-worker.md).
    #
    # K4.1 proved that in-process embedding is not viable on this host, so the
    # remaining lever on the process-boundary cost is to stop paying it per
    # invocation: `asset/bridge/server.rb` is started once, kept warm, and
    # reached over an AF_UNIX socket (verified to work on Windows with Ruby
    # 4.0.6 and Crystal 1.22.1, so the transport does not need a per-OS
    # variant). The existing `Bridge::Client` subprocess path is untouched and
    # stays the default; nothing here is wired into it implicitly.
    #
    # Failure is explicit: every error carries a `reason`, the worker's own
    # errors are surfaced verbatim, and a fallback only runs when the caller
    # supplies one *and* `CELERITE_BRIDGE_WORKER_FALLBACK` opts in. Fallback
    # and failure counts are kept in `Stats` so the rate can be reported.
    #
    # Isolation: one worker per environment/project fingerprint (the key covers
    # GEM_HOME, GEM_PATH, BUNDLE_*, RUBYOPT, PATH, the working directory and the
    # lockfile mtime), and the worker refuses a request whose fingerprint does
    # not match its own. Windows has no fork, so requests against one worker
    # are serialised by the server loop; two projects therefore never share a
    # worker.
    module ResidentWorker
      PROTOCOL        =     2
      DEFAULT_IDLE_MS = 5_000
      DEFAULT_WAIT_MS = 6_000
      SOCKET_DIR      = "celerite-bridge-k43"

      # Raised for every failure. `reason` is stable and machine-readable
      # (`spawn_failed`, `timeout`, `worker_eof`, `worker_error`, `io_failed`,
      # `worker_unavailable`, `worker_script_missing`); `detail` carries the
      # worker's own error class when the failure came from a request.
      class Error < Exception
        getter reason : String
        getter detail : String?

        def initialize(@reason : String, message : String? = nil, @detail : String? = nil)
          super(message || @reason)
        end
      end

      # Counters for the evidence document: hits (attach), spawns, handshakes,
      # explicit failures by reason, and fallbacks (only when opted in).
      module Stats
        @@lock = Mutex.new
        @@hits = 0
        @@spawns = 0
        @@handshakes = 0
        @@fallbacks = 0
        @@fallback_refusals = 0
        @@failures = Hash(String, Int32).new(0)

        def self.hit : Nil
          @@lock.synchronize { @@hits += 1 }
        end

        def self.spawn : Nil
          @@lock.synchronize { @@spawns += 1 }
        end

        def self.handshake : Nil
          @@lock.synchronize { @@handshakes += 1 }
        end

        def self.fallback : Nil
          @@lock.synchronize { @@fallbacks += 1 }
        end

        def self.fallback_refusal : Nil
          @@lock.synchronize { @@fallback_refusals += 1 }
        end

        def self.failure(reason : String) : Nil
          @@lock.synchronize { @@failures[reason] = @@failures[reason] + 1 }
        end

        def self.reset : Nil
          @@lock.synchronize do
            @@hits = 0
            @@spawns = 0
            @@handshakes = 0
            @@fallbacks = 0
            @@fallback_refusals = 0
            @@failures.clear
          end
        end

        def self.snapshot : NamedTuple(hits: Int32, spawns: Int32, handshakes: Int32,
          fallbacks: Int32, fallback_refusals: Int32,
          failures: Hash(String, Int32))
          @@lock.synchronize do
            {hits: @@hits, spawns: @@spawns, handshakes: @@handshakes,
             fallbacks: @@fallbacks, fallback_refusals: @@fallback_refusals,
             failures: @@failures.dup}
          end
        end

        def self.line : String
          value = snapshot
          failures = value[:failures].map { |reason, count| "#{reason}=#{count}" }.sort.join(",")
          "celerite-bridge-worker: hits=#{value[:hits]} spawns=#{value[:spawns]} " \
          "handshakes=#{value[:handshakes]} fallbacks=#{value[:fallbacks]} " \
          "fallback_refusals=#{value[:fallback_refusals]} failures=#{failures}"
        end
      end

      # Crystal 1.22 exposes no portable `Process.kill` on this host, so the
      # worker is terminated through the platform tool: `taskkill` on Windows,
      # `kill` elsewhere. Only used for the crash/timeout paths.
      def self.terminate(pid : Int32) : Bool
        {% if flag?(:win32) %}
          Process.run("taskkill", ["/F", "/PID", pid.to_s],
            output: Process::Redirect::Close,
            error: Process::Redirect::Close).success?
        {% else %}
          Process.run("kill", ["-TERM", pid.to_s],
            output: Process::Redirect::Close,
            error: Process::Redirect::Close).success?
        {% end %}
      end

      # Environment keys that pick the Ruby toolchain the worker will serve.
      ENV_KEYS = %w[GEM_HOME GEM_PATH RUBYOPT PATH]

      # Stable key: process-level Ruby state cannot be shared across projects,
      # so the key must change whenever the toolchain, the project or its
      # lockfile does.
      def self.fingerprint(cwd : String = Dir.current, lockfile : String? = nil,
                           env = ENV) : String
        parts = [] of String
        ENV_KEYS.each { |key| parts << "#{key}=#{env[key]?}" }
        bundle = [] of String
        env.each do |key, value|
          bundle << "#{key}=#{value}" if key.starts_with?("BUNDLE_")
        end
        bundle.sort!
        parts.concat(bundle)
        parts << "cwd=#{cwd}"
        if lock = lockfile
          mtime = File.exists?(lock) ? File.info(lock).modification_time.to_unix : 0
          parts << "lock=#{lock}:#{mtime}"
        end
        Digest::SHA256.hexdigest(parts.join("\n"))
      end

      def self.socket_dir : String
        File.join(Dir.tempdir, SOCKET_DIR)
      end

      def self.socket_path(fingerprint : String) : String
        Dir.mkdir_p(socket_dir)
        File.join(socket_dir, "#{fingerprint[0, 24]}.sock")
      end

      # Resolution mirrors `Bridge::Client.locate_server`: explicit override,
      # then the repository checkout, then the compiled-in source tree.
      def self.worker_script : String
        if override = ENV["CELERITE_K43_WORKER"]?
          return override unless override.empty?
        end
        candidates = [
          File.expand_path("script/k43_ruby_worker.rb", Dir.current),
          File.expand_path("../../../script/k43_ruby_worker.rb", __DIR__),
        ]
        candidates.each { |path| return path if File.exists?(path) }
        raise Error.new("worker_script_missing",
          "k43 worker script not found; set CELERITE_K43_WORKER")
      end

      def self.ruby : String
        value = ENV["RUBY"]?
        value.nil? || value.empty? ? "ruby" : value
      end

      def self.fallback_enabled? : Bool
        value = ENV["CELERITE_BRIDGE_WORKER_FALLBACK"]?
        !(value.nil? || value.empty? || value == "0")
      end

      # CLI wiring (task-18): `CELERITE_BRIDGE_RESIDENT=1` routes ops through a
      # warm worker; unset, empty or `0` keeps the subprocess path, which stays
      # the default. The switch is read per client construction, so a command
      # runs entirely on one transport.
      def self.enabled? : Bool
        value = ENV["CELERITE_BRIDGE_RESIDENT"]?
        !(value.nil? || value.empty? || value == "0")
      end

      @@fallback_io : IO = STDERR

      # Where the explicit fallback line goes. STDERR in production; the specs
      # point it at an `IO::Memory` instead of redirecting the process.
      def self.fallback_io : IO
        @@fallback_io
      end

      def self.fallback_io=(io : IO) : IO
        @@fallback_io = io
      end

      # A counted, visible fallback: the caller drops the resident transport and
      # continues on the subprocess path. Never silent — the line names the
      # reason, and `Stats.fallbacks` carries the total.
      def self.report_fallback(reason : String) : Nil
        Stats.fallback
        @@fallback_io.puts "celerite-bridge-resident: fallback reason=#{reason}"
        @@fallback_io.flush
      end

      # One diagnostics line on the CLI exit point, only while the switch is on.
      def self.report(io : IO) : Nil
        return unless enabled?
        io.puts Stats.line
        io.flush
      end

      class Session
        getter fingerprint : String
        getter path : String
        getter pid : Int32?
        getter idle_ms : Int32
        getter? spawned : Bool
        getter? closed : Bool

        @next_id = 0

        def initialize(@fingerprint : String, @path : String, @socket : UNIXSocket,
                       @idle_ms : Int32, @spawned : Bool, @pid : Int32?)
          @closed = false
        end

        # Attaches to the resident worker for `fingerprint`, starting one when
        # none answers. `spawn: false` turns a missing worker into an explicit
        # `worker_unavailable` failure instead.
        def self.open(fingerprint : String, idle_ms : Int32 = DEFAULT_IDLE_MS,
                      wait_ms : Int32 = DEFAULT_WAIT_MS, spawn : Bool = true) : Session
          path = ResidentWorker.socket_path(fingerprint)
          if socket = connect(path)
            ResidentWorker::Stats.hit
            return new(fingerprint, path, socket, idle_ms, false, nil)
          end
          # A socket file that nobody answers on is a leftover from a killed
          # worker; removing it is what lets the respawn bind the same path.
          begin
            File.delete(path) if File.exists?(path)
          rescue
          end
          unless spawn
            ResidentWorker::Stats.failure("worker_unavailable")
            raise Error.new("worker_unavailable",
              "no resident worker for #{fingerprint[0, 12]} and spawn is disabled")
          end
          spawn_worker(fingerprint, path, idle_ms, wait_ms)
        end

        private def self.connect(path : String) : UNIXSocket?
          return nil unless File.exists?(path)
          UNIXSocket.new(path)
        rescue
          nil
        end

        private def self.spawn_worker(fingerprint : String, path : String,
                                      idle_ms : Int32, wait_ms : Int32) : Session
          script = ResidentWorker.worker_script
          args = ["--socket=#{path}", "--fingerprint=#{fingerprint}",
                  "--idle-ms=#{idle_ms}"]
          process = begin
            Process.new(ResidentWorker.ruby, [script] + args,
              input: Process::Redirect::Close,
              output: Process::Redirect::Close,
              error: Process::Redirect::Inherit)
          rescue error
            ResidentWorker::Stats.failure("spawn_failed")
            raise Error.new("spawn_failed",
              "could not start k43 worker: #{error.message}")
          end
          ResidentWorker::Stats.spawn
          deadline = Time.instant + wait_ms.milliseconds
          loop do
            if socket = connect(path)
              ResidentWorker::Stats.handshake
              return new(fingerprint, path, socket, idle_ms, true, process.pid.to_i32)
            end
            if Time.instant > deadline
              begin
                ResidentWorker.terminate(process.pid.to_i32)
              rescue
              end
              ResidentWorker::Stats.failure("timeout")
              raise Error.new("timeout",
                "resident worker did not accept within #{wait_ms} ms")
            end
            sleep 20.milliseconds
          end
        end

        # One JSON line in, one JSON line out 鈥?the bridge server's own
        # envelope, so no op translation is involved.
        def request(op : String, payload : JSON::Any? = nil,
                    timeout_ms : Int32 = 10_000) : JSON::Any
          raise Error.new("worker_closed", "resident worker session is closed") if @closed
          @next_id += 1
          line = JSON.build do |json|
            json.object do
              json.field "id", @next_id
              json.field "proto", PROTOCOL
              json.field "op", op
              json.field "payload", payload || JSON::Any.new(nil)
              json.field "fingerprint", @fingerprint
            end
          end
          @socket.write_timeout = timeout_ms.milliseconds
          @socket.read_timeout = timeout_ms.milliseconds
          @socket.puts line
          response = @socket.gets(chomp: true)
          if response.nil?
            ResidentWorker::Stats.failure("worker_eof")
            raise Error.new("worker_eof",
              "resident worker closed the connection during #{op}")
          end
          parsed = JSON.parse(response)
          ok = parsed["ok"]?.try(&.as_bool?)
          unless ok
            error = parsed["error"]?
            klass = error.try { |value| value["class"]?.try(&.as_s?) } || "WorkerError"
            message = error.try { |value| value["message"]?.try(&.as_s?) } || "unknown error"
            ResidentWorker::Stats.failure(klass)
            raise Error.new("worker_error", "#{klass}: #{message}", klass)
          end
          result = parsed["result"]?
          if result.nil?
            ResidentWorker::Stats.failure("missing_result")
            raise Error.new("worker_error", "response for #{op} carried no result")
          end
          result
        rescue error : Error
          raise error
        rescue error : IO::Error | IO::TimeoutError
          ResidentWorker::Stats.failure("io_failed")
          raise Error.new("io_failed", "#{op}: #{error.message}")
        end

        def installed_specs : JSON::Any
          request("installed_specs").not_nil!
        end

        def ping : JSON::Any
          request("ping").not_nil!
        end

        def close : Nil
          return if @closed
          @closed = true
          begin
            @socket.close
          rescue
          end
        end
      end

      @@pool = {} of String => Session
      @@pool_lock = Mutex.new

      # Shared session per fingerprint: repeated calls inside one process (and
      # across processes, via the same socket path) cost zero handshakes.
      def self.shared(fingerprint : String, idle_ms : Int32 = DEFAULT_IDLE_MS) : Session
        @@pool_lock.synchronize do
          if session = @@pool[fingerprint]?
            return session unless session.closed?
            @@pool.delete(fingerprint)
          end
          session = Session.open(fingerprint, idle_ms)
          @@pool[fingerprint] = session
          session
        end
      end

      def self.release_all : Nil
        @@pool_lock.synchronize do
          @@pool.each_value(&.close)
          @@pool.clear
        end
      end

      # Hot-path helper with an explicit, counted fallback. Without a block, or
      # without `CELERITE_BRIDGE_WORKER_FALLBACK` set, the failure propagates 鈥?      # never a silent cold spawn.
      def self.installed_specs(fingerprint : String,
                               fallback : Proc(JSON::Any)? = nil) : JSON::Any
        shared(fingerprint).installed_specs
      rescue error : Error
        if fallback && fallback_enabled?
          Stats.fallback
          return fallback.call
        end
        Stats.fallback_refusal if fallback
        raise error
      end
    end
  end
end
