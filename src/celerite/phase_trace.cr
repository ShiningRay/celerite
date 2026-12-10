module Celerite
  # Opt-in (CELERITE_PHASE_TRACE=1) timing of the M10 T4 phases. Every
  # interval is attributed to the innermost active phase, so the phases
  # partition the time between them instead of overlapping: entering a nested
  # phase (or the first bridge RPC) credits the elapsed time to the phase that
  # was active until that moment.
  #
  # Output is one `celerite-phase: <name> <elapsed_ms>` line per phase on
  # stderr plus a derived `unaccounted` line. `unaccounted` is wall time no
  # phase covered; it includes process start (before this module loads) and
  # teardown, so it is a derived remainder, not a measurement of either.
  module PhaseTrace
    SEGMENTS = %w[gemfile-eval candidate-fetch resolution install-plan bridge-handshake io-write]

    @@io : IO = STDERR
    @@stack = [] of String
    @@totals = Hash(String, Float64).new(0.0)
    @@current : String? = nil
    @@switched = Time.instant
    @@started = Time.instant
    @@finished = false
    @@handshake_seen = false

    def self.enabled? : Bool
      value = ENV["CELERITE_PHASE_TRACE"]?
      !value.nil? && !value.empty? && value != "0"
    end

    # Times one block. Nested blocks hand their time to the inner phase only.
    def self.measure(name : String, &)
      return yield unless enabled?
      enter(name)
      begin
        yield
      ensure
        leave(name)
      end
    end

    # Opens a phase for code that cannot be wrapped in a block (it would
    # change variable scope). `stop` closes it; `finish` closes leftovers.
    def self.start(name : String) : String?
      return nil unless enabled?
      enter(name)
      name
    end

    def self.stop(token : String?) : Nil
      return unless token
      return unless enabled?
      leave(token)
    end

    # The first bridge RPC is the handshake round trip; attribute it to the
    # handshake phase instead of whichever phase triggered it.
    def self.handshake(&)
      return yield unless enabled?
      return yield if @@handshake_seen
      @@handshake_seen = true
      measure("bridge-handshake") { yield }
    end

    def self.finish : Nil
      return unless enabled?
      return if @@finished
      @@finished = true
      until @@stack.empty?
        leave(@@stack.last)
      end
      wall = elapsed_ms(@@started)
      finalize = @@totals["finalize"]? || 0.0
      internal = SEGMENTS.sum { |name| @@totals[name]? || 0.0 }
      unaccounted = wall - internal - finalize
      SEGMENTS.each { |name| line(name, @@totals[name]? || 0.0) }
      line("finalize", finalize)
      line("unaccounted", unaccounted)
      @@io.puts "celerite-phase-note: unaccounted = wall - internal segments - finalize; derived, not measured; includes process start (before this module loaded) and teardown"
      @@io.flush
    end

    private def self.enter(name : String) : Nil
      account
      @@stack << name
      @@current = name
    end

    private def self.leave(name : String) : Nil
      account
      index = @@stack.rindex(name)
      @@stack.delete_at(index) if index
      @@current = @@stack.last?
    end

    private def self.account : Nil
      now = Time.instant
      if current = @@current
        @@totals[current] += (now - @@switched).total_milliseconds
      end
      @@switched = now
    end

    def self.format(name : String, ms : Float64) : String
      "celerite-phase: #{name} #{"%.3f" % ms}"
    end

    private def self.line(name : String, ms : Float64) : Nil
      @@io.puts format(name, ms)
    end

    private def self.elapsed_ms(started : Time::Instant) : Float64
      (Time.instant - started).total_milliseconds
    end
  end
end
