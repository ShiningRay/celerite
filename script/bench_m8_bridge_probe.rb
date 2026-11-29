#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"

# Transparent JSONL sidecar used as CELERITE_BRIDGE_SERVER by the M8 L161
# benchmark. It never speaks the bridge protocol itself: the real server owns
# stdout, stderr, locking, and the exit status.
module M8BridgeProbe
  SOLVE_SCHEMA = "celerite.solve_batch/3"
  READ_SIZE = 64 * 1024
  WRITE_SIZE = 64 * 1024
  MAX_LINE_BYTES = 64 * 1024 * 1024
  MAX_BUFFER_BYTES = MAX_LINE_BYTES + READ_SIZE
  MAX_PENDING_REQUESTS = 1024
  SELECT_TIMEOUT = 0.1
  TERMINATE_GRACE_SECONDS = 2.0
  EXIT_SOFTWARE = 70
  SIGNAL_EXIT_CODES = { "TERM" => 143, "INT" => 130 }.freeze
  TRACE_KEYS = %w[
    error_category id op request_bytes request_sha256 response_bytes
    response_sha256 schema ok
  ].freeze

  class ProbeError < StandardError; end

  module Metadata
    module_function

    def request(line, digest)
      return if blank_line?(line)

      parsed = JSON.parse(line)
      request = parsed.is_a?(Hash) ? parsed : {}
      payload = request["payload"]
      payload = {} unless payload.is_a?(Hash)

      {
        "id" => safe_id(request["id"]),
        "op" => safe_token(request["op"]),
        "schema" => safe_schema(payload["schema"]),
        "request_bytes" => line.bytesize,
        "request_sha256" => digest
      }
    rescue JSON::ParserError, EncodingError, ArgumentError
      {
        "id" => nil,
        "op" => nil,
        "schema" => nil,
        "request_bytes" => line.bytesize,
        "request_sha256" => digest
      }
    end

    def response(line, request, digest)
      request ||= {}
      parsed = begin
        JSON.parse(line)
      rescue JSON::ParserError, EncodingError, ArgumentError
        nil
      end
      response = parsed.is_a?(Hash) ? parsed : {}
      response_id = safe_id(response["id"])
      request_id = request["id"]

      row = {
        "id" => request_id || response_id,
        "op" => request["op"],
        "request_bytes" => request["request_bytes"],
        "response_bytes" => line.bytesize,
        "request_sha256" => request["request_sha256"],
        "response_sha256" => digest
      }

      unless parsed.is_a?(Hash)
        return row.merge(
          "ok" => false,
          "error_category" => "invalid_response",
          "schema" => request["schema"]
        )
      end

      outer_ok = response["ok"] == true
      error = response["error"]
      error_class = error.is_a?(Hash) ? safe_token(error["class"]) : nil

      if request["op"] == "solve_batch"
        solver = response["result"]
        solver = {} unless solver.is_a?(Hash)
        response_schema = safe_schema(solver["schema"])
        schema = response_schema || request["schema"]

        if outer_ok && response_schema == SOLVE_SCHEMA
          ok = solver["ok"] == true
          if ok
            category = nil
          else
            failure = solver["result"]
            failure = {} unless failure.is_a?(Hash)
            failure = failure["failure"] if failure["failure"].is_a?(Hash)
            category = safe_token(failure["category"]) || safe_token(failure["class"]) || "solve_failed"
          end
        else
          ok = false
          category = error_class || "invalid_solve_response"
        end
      else
        schema = safe_schema(response["schema"])
        ok = outer_ok
        category = ok ? nil : (error_class || "response_error")
      end

      if request_id && response_id != request_id
        ok = false
        category = "response_id_mismatch"
      end

      row.merge("ok" => ok, "error_category" => category, "schema" => schema)
    end

    def blank_line?(line)
      line.each_byte.all? { |byte| byte == 9 || byte == 10 || byte == 13 || byte == 32 }
    end

    def safe_id(value)
      value if value.is_a?(Integer) && value.between?(-2_147_483_648, 2_147_483_647)
    end

    def safe_token(value)
      return unless value.is_a?(String) && value.valid_encoding?
      return value if value.match?(/\A[A-Za-z][A-Za-z0-9_.:-]{0,79}\z/)

      nil
    end

    def safe_schema(value)
      return unless value.is_a?(String) && value.valid_encoding?
      return value if value.match?(/\Acelerite\.[A-Za-z0-9_.:\/-]{0,79}\z/)

      nil
    end
  end

  # Incrementally hashes JSONL records while retaining at most one bounded
  # line. The callback receives only the raw line long enough to extract safe
  # metadata; raw request/response content is never placed in the trace.
  class LineObserver
    def initialize(max_line_bytes: MAX_LINE_BYTES, &callback)
      @max_line_bytes = max_line_bytes
      @callback = callback
      @line = +"".b
      @digest = Digest::SHA256.new
    end

    def feed(chunk)
      offset = 0
      while (newline = chunk.byteindex("\n", offset))
        append(chunk.byteslice(offset, newline + 1 - offset))
        complete
        offset = newline + 1
      end
      append(chunk.byteslice(offset, chunk.bytesize - offset)) if offset < chunk.bytesize
    end

    def finish
      complete unless @line.empty?
    end

    private

    def append(chunk)
      @line << chunk
      if @line.bytesize > @max_line_bytes
        raise ProbeError, "JSONL line exceeds #{@max_line_bytes} bytes"
      end
      @digest.update(chunk)
    end

    def complete
      line = @line
      digest = @digest.hexdigest
      @line = +"".b
      @digest = Digest::SHA256.new
      @callback.call(line, digest)
    end
  end

  # One direction of a nonblocking pipe relay. The output buffer is bounded;
  # partial writes and backpressure are retained without re-encoding bytes.
  class Relay
    attr_reader :source, :destination

    def initialize(source, destination, close_destination_on_eof: false, observer: nil,
                   max_buffer_bytes: MAX_BUFFER_BYTES)
      @source = source
      @destination = destination
      @close_destination_on_eof = close_destination_on_eof
      @observer = observer
      @max_buffer_bytes = max_buffer_bytes
      @buffer = +"".b
      @offset = 0
      @source_eof = false
      @destination_closed = false
    end

    def eof?
      @source_eof
    end

    def readable?
      !@source_eof && !@destination_closed
    end

    def pending?
      @offset < @buffer.bytesize
    end

    def destination_closed?
      @destination_closed
    end

    def append(chunk)
      compact
      if @buffer.bytesize + chunk.bytesize > @max_buffer_bytes
        raise ProbeError, "relay buffer exceeds #{@max_buffer_bytes} bytes"
      end
      @buffer << chunk
    end

    def read
      chunk = @source.read_nonblock(READ_SIZE)
      if chunk.empty?
        mark_eof
        return
      end
      append(chunk)
      @observer&.feed(chunk)
    rescue EOFError
      mark_eof
    end

    def flush
      while pending?
        slice = @buffer.byteslice(@offset, [WRITE_SIZE, @buffer.bytesize - @offset].min)
        written = @destination.write_nonblock(slice)
        raise ProbeError, "relay write made no progress" unless written.positive?

        @offset += written
      end
      compact
      close_destination if @source_eof && @close_destination_on_eof
    rescue IO::WaitWritable
      nil
    end

    def close_destination
      return if @destination_closed

      @destination.close
      @destination_closed = true
    end

    private

    def mark_eof
      return if @source_eof

      @source_eof = true
      @observer&.finish
      close_destination if @close_destination_on_eof && !pending?
    end

    def compact
      return if @offset.zero?

      if @offset == @buffer.bytesize
        @buffer = +"".b
      elsif @offset >= READ_SIZE
        @buffer = @buffer.byteslice(@offset, @buffer.bytesize - @offset)
      else
        return
      end
      @offset = 0
    end
  end

  class Runner
    def initialize(env: ENV, stdin: $stdin, stdout: $stdout, stderr: $stderr)
      @env = env
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
      @trace = nil
      @pipes = []
      @relays = []
      @pending_requests = []
      @received_signal = nil
      @previous_signal_handlers = {}
      @child_pid = nil
      @child_status = nil
      @child_waiter = nil
    end

    def run
      @stdin.binmode
      @stdout.binmode
      @stderr.binmode
      install_signal_handlers
      open_trace
      spawn_child

      loop do
        break if @received_signal

        wait_for_child
        if @child_status
          @stdin_relay.close_destination
          if @stdin_relay.pending?
            raise ProbeError, "child exited with pending stdin bytes"
          end
          break if @stdout_relay.eof? && !@stdout_relay.pending?
        end

        readers = @relays.select(&:readable?)
        readers.reject! { |relay| relay.equal?(@stdin_relay) } if @child_status
        writers = @relays.select { |relay| relay.pending? && !relay.destination_closed? }
        ready = IO.select(readers.map(&:source), writers.map(&:destination), nil, SELECT_TIMEOUT)
        unless ready
          # Some Windows pipe handles do not report EOF through IO.select. Poll
          # nonblocking on timeout so stdin closes the child and stdout can drain.
          @relays.each do |relay|
            next if relay.eof?
            next if relay.equal?(@stdin_relay) && @child_status

            begin
              relay.read
            rescue IO::WaitReadable
              nil
            end
          end
          @relays.each(&:flush)
          next
        end

        ready[0].each do |source|
          relay = @relays.find { |candidate| candidate.source.equal?(source) }
          relay&.read
        end
        @relays.each(&:flush)
      rescue Errno::EINTR
        next
      end

      if @received_signal
        terminate_child
        return SIGNAL_EXIT_CODES.fetch(@received_signal)
      end

      wait_for_child
      raise ProbeError, "bridge child has no exit status" unless @child_status

      close_trace
      exit_code(@child_status)
    ensure
      cleanup_child
      close_trace
      close_pipes
      restore_signal_handlers
    end

    private

    def open_trace
      path = @env["M8_SOLVER_TRACE"]
      return if path.nil?

      @trace = File.open(path, "a")
      @trace.binmode
      @trace.sync = true
    end

    def spawn_child
      override = @env["M8_BRIDGE_PROBE_REAL_SERVER"]
      @real_server = if override.nil? || override.empty?
                       File.expand_path("../assets/bridge/server.rb", __dir__)
                     else
                       File.expand_path(override)
                     end

      @child_stdin_read, @child_stdin_write = IO.pipe
      @child_stdout_read, @child_stdout_write = IO.pipe
      @pipes = [
        @child_stdin_read, @child_stdin_write,
        @child_stdout_read, @child_stdout_write
      ]
      @pipes.each(&:binmode)

      # Inherit stderr exactly as the Crystal client does; only protocol stdout
      # needs a relay so response metadata can be observed without re-encoding.
      @child_pid = Process.spawn(
        RbConfig.ruby, @real_server,
        in: @child_stdin_read,
        out: @child_stdout_write,
        err: STDERR,
        close_others: true
      )
      # Windows returns a nil status from waitpid(WNOHANG). A dedicated blocking
      # waiter preserves the real exit status without polling or losing reaping.
      pid = @child_pid
      @child_waiter = Thread.new { Process.waitpid2(pid) }
      @child_stdin_read.close
      @child_stdout_write.close

      request_observer = if @trace
                           LineObserver.new { |line, digest| enqueue_request(line, digest) }
                         end
      response_observer = if @trace
                            LineObserver.new { |line, digest| record_response(line, digest) }
                          end
      @stdin_relay = Relay.new(
        @stdin, @child_stdin_write,
        close_destination_on_eof: true, observer: request_observer
      )
      @stdout_relay = Relay.new(@child_stdout_read, @stdout, observer: response_observer)
      @relays = [@stdin_relay, @stdout_relay]
    end

    def enqueue_request(line, digest)
      metadata = Metadata.request(line, digest)
      return unless metadata
      if @pending_requests.length >= MAX_PENDING_REQUESTS
        raise ProbeError, "pending request queue exceeds #{MAX_PENDING_REQUESTS} entries"
      end

      @pending_requests << metadata
    end

    def record_response(line, digest)
      request = @pending_requests.shift
      row = Metadata.response(line, request, digest)
      payload = JSON.generate(row) + "\n"
      written = @trace.write(payload)
      raise ProbeError, "trace write made no progress" unless written == payload.bytesize
    end

    def wait_for_child
      return @child_status if @child_status
      return unless @child_waiter
      return if @child_waiter.alive?

      _reaped, status = @child_waiter.value
      @child_pid = nil
      @child_status = status
    end

    def terminate_child
      return @child_status unless @child_pid

      pid = @child_pid
      begin
        Process.kill("TERM", pid)
      rescue Errno::ESRCH
        # The waiter still reaps a child that exited between detection and kill.
      rescue Errno::EINVAL
        # Windows Ruby cannot deliver TERM to another process; KILL is its
        # supported termination primitive and still guarantees reaping.
        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH
          nil
        end
      end

      unless @child_waiter.join(TERMINATE_GRACE_SECONDS)
        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH
          # Already exited; the waiter still reaps it.
        end
        @child_waiter.join
      end

      _reaped, status = @child_waiter.value
      @child_pid = nil
      @child_status = status
      status
    end

    def cleanup_child
      terminate_child if @child_pid
    end

    def close_trace
      return unless @trace

      trace = @trace
      @trace = nil
      trace.close
    end

    def close_pipes
      @pipes.each { |pipe| pipe.close unless pipe.closed? }
      @stdin_relay&.close_destination
    end

    def install_signal_handlers
      SIGNAL_EXIT_CODES.each_key do |signal|
        @previous_signal_handlers[signal] = Signal.trap(signal) { @received_signal ||= signal }
      end
    end

    def restore_signal_handlers
      @previous_signal_handlers.each do |signal, previous|
        Signal.trap(signal, previous)
      end
      @previous_signal_handlers.clear
    end

    def exit_code(status)
      return 0 if status.success?

      status.exitstatus || (128 + status.termsig.to_i)
    end
  end

  def self.run
    Runner.new.run
  rescue StandardError => error
    $stderr.puts "m8 bridge probe: #{error.class}: #{error.message}"
    EXIT_SOFTWARE
  end

  exit M8BridgeProbe.run if $PROGRAM_NAME == __FILE__
end
