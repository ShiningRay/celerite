require "json"
require "../src/celerite/bridge/resident_worker"

# K4.3 benchmark (docs/roadmap-evidence/M10-k43-worker.md §3).
#
# Two paths for the same bridge work:
#   cold  — spawn `server.rb`, handshake, run the op, exit (today's behavior:
#           one Ruby process per celerite invocation);
#   warm  — attach to the resident worker and run the op (no spawn, no
#           handshake).
# Medians over `K43_BENCH_N` iterations (default 5) on this host only.

private alias Worker = Celerite::Bridge::ResidentWorker

private N = (ENV["K43_BENCH_N"]? || "5").to_i

private HOST = {% if flag?(:win32) %} "win32" {% else %} "posix" {% end %}

private def mark : Time::Instant
  Time.instant
end

private def ms_since(start : Time::Instant) : Float64
  (Time.instant - start).total_milliseconds
end

private def median(values : Array(Float64)) : Float64
  sorted = values.sort
  middle = sorted.size // 2
  sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
end

private def cold_sequence(tag : String) : NamedTuple(start_ms: Float64, ping_ms: Float64,
  specs_ms: Float64, pid: Int32?)
  fingerprint = Worker.fingerprint(Dir.current, nil) + tag
  started = mark
  session = Worker::Session.open(fingerprint, idle_ms: 1_500)
  start_ms = ms_since(started)
  ping_mark = mark
  session.ping
  ping_ms = ms_since(ping_mark)
  specs_mark = mark
  session.installed_specs
  specs_ms = ms_since(specs_mark)
  pid = session.pid
  session.close
  Worker.terminate(pid.not_nil!) if pid
  sleep 50.milliseconds
  {start_ms: start_ms, ping_ms: ping_ms, specs_ms: specs_ms, pid: pid}
end

private def warm_sequence(tag : String) : NamedTuple(ping: Array(Float64), specs: Array(Float64))
  fingerprint = Worker.fingerprint(Dir.current, nil) + tag
  session = Worker::Session.open(fingerprint, idle_ms: 1_500)
  session.ping
  pings = [] of Float64
  specs = [] of Float64
  N.times do
    ping_mark = mark
    session.ping
    pings << ms_since(ping_mark)
  end
  N.times do
    specs_mark = mark
    session.installed_specs
    specs << ms_since(specs_mark)
  end
  pid = session.pid
  session.close
  Worker.terminate(pid.not_nil!) if pid
  {ping: pings, specs: specs}
end

puts "k43 resident worker bench: host=#{HOST} n=#{N} ruby=#{ENV["RUBY"]? || "ruby"}"

cold = [] of NamedTuple(start_ms: Float64, ping_ms: Float64, specs_ms: Float64, pid: Int32?)
N.times { |index| cold << cold_sequence("cold-#{index}") }

warm = warm_sequence("warm")

cold_start = cold.map(&.[:start_ms])
cold_ping = cold.map(&.[:ping_ms])
cold_specs = cold.map(&.[:specs_ms])
warm_ping = warm[:ping]
warm_specs = warm[:specs]

puts ""
puts "segment                       cold median   warm median   unit"
puts "process boundary + handshake  #{median(cold_start).round(1).to_s.rjust(12)}  #{0.0.to_s.rjust(12)}  ms"
puts "ping round trip               #{median(cold_ping).round(1).to_s.rjust(12)}  #{median(warm_ping).round(1).to_s.rjust(12)}  ms"
puts "installed_specs op            #{median(cold_specs).round(1).to_s.rjust(12)}  #{median(warm_specs).round(1).to_s.rjust(12)}  ms"
puts ""
puts "cold start samples: #{cold_start.map(&.round(1)).join(", ")}"
puts "cold specs samples: #{cold_specs.map(&.round(1)).join(", ")}"
puts "warm specs samples: #{warm_specs.map(&.round(1)).join(", ")}"

# The 34.4% estimate under test (roadmap :199, K4.1 spike-2) is
# (handshake 429.0 + process_boundary 109.5) / 1564.4 compat wall = 538.5 ms.
# This host's measured boundary+handshake is compared against the same wall.
m4_compat_wall = 1564.4
estimated_boundary = 538.5
measured = median(cold_start)
puts ""
puts "process boundary: measured #{measured.round(1)} ms vs estimate #{estimated_boundary} ms " \
     "(34.4% of the #{m4_compat_wall} ms compat wall)"
puts "share of M4 compat wall = #{measured.round(1)} / #{m4_compat_wall} = #{(measured / m4_compat_wall * 100.0).round(1)}%"
puts ""
puts Worker::Stats.line
