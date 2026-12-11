require "./spec_helper"
require "../src/celerite/bridge/resident_worker"

# K4.3b CLI wiring (task-18, docs/roadmap-evidence/M10-k43b-cli.md): the
# `CELERITE_BRIDGE_RESIDENT` switch selects the transport behind
# `Bridge::Client#request`; the default subprocess path must stay untouched,
# and a worker failure must be an explicit, counted fallback — never silence.
private alias Worker = Celerite::Bridge::ResidentWorker

private def k43b_worker_pid : Int32?
  Worker.shared(Worker.fingerprint).pid
end

private def k43b_restore(key : String, previous : String?) : Nil
  if previous
    ENV[key] = previous
  else
    ENV.delete(key)
  end
end

describe "M10 K4.3b resident CLI wiring" do
  it "routes ops through one warm worker when the switch is on" do
    previous = ENV["CELERITE_BRIDGE_RESIDENT"]?
    server_previous = ENV["CELERITE_BRIDGE_SERVER"]?
    ENV["CELERITE_BRIDGE_RESIDENT"] = "1"
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
    Worker::Stats.reset
    Celerite::Bridge::Client.shutdown
    begin
      first = Celerite::Bridge::Client.shared
      first.ping.ruby.should_not be_empty

      # A second command's client must attach to the same warm worker: one
      # spawn and one handshake for the pair, the rest are hits.
      Celerite::Bridge::Client.shutdown
      second = Celerite::Bridge::Client.shared
      second.installed_specs.as_a?.should_not be_nil

      snapshot = Worker::Stats.snapshot
      snapshot[:spawns].should eq(1)
      snapshot[:handshakes].should eq(1)
      snapshot[:hits].should be >= 1
    ensure
      Celerite::Bridge::Client.shutdown
      Worker.release_all
      k43b_restore("CELERITE_BRIDGE_RESIDENT", previous)
      k43b_restore("CELERITE_BRIDGE_SERVER", server_previous)
    end
  end

  it "keeps the default subprocess path when the switch is off" do
    previous = ENV["CELERITE_BRIDGE_RESIDENT"]?
    stats_previous = ENV["CELERITE_BRIDGE_STATS"]?
    server_previous = ENV["CELERITE_BRIDGE_SERVER"]?
    ENV.delete("CELERITE_BRIDGE_RESIDENT")
    ENV["CELERITE_BRIDGE_STATS"] = "1"
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
    Celerite::Bridge::BridgeStats.begin_run
    Celerite::Bridge::Client.shutdown
    begin
      Celerite::Bridge::Client.shared.ping
      Celerite::Bridge::BridgeStats.procs.should eq(1)
    ensure
      Celerite::Bridge::Client.shutdown
      k43b_restore("CELERITE_BRIDGE_RESIDENT", previous)
      k43b_restore("CELERITE_BRIDGE_STATS", stats_previous)
      k43b_restore("CELERITE_BRIDGE_SERVER", server_previous)
    end
  end

  it "falls back to the subprocess path explicitly when the worker dies" do
    previous = ENV["CELERITE_BRIDGE_RESIDENT"]?
    server_previous = ENV["CELERITE_BRIDGE_SERVER"]?
    tag_previous = ENV["BUNDLE_K43B_CRASH"]?
    ENV["CELERITE_BRIDGE_RESIDENT"] = "1"
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
    # A unique fingerprint guarantees this spec owns the worker it kills.
    ENV["BUNDLE_K43B_CRASH"] = Process.pid.to_s
    Worker::Stats.reset
    io = IO::Memory.new
    Worker.fallback_io = io
    Celerite::Bridge::Client.shutdown
    begin
      client = Celerite::Bridge::Client.shared
      client.ping

      pid = k43b_worker_pid.not_nil!
      Worker.terminate(pid).should be_true
      sleep 250.milliseconds

      # The request must still succeed, on the default transport, and say so.
      client.ping.ruby.should_not be_empty
      io.to_s.should contain("fallback reason=")
      Worker::Stats.snapshot[:fallbacks].should be >= 1
    ensure
      Celerite::Bridge::Client.shutdown
      Worker.release_all
      Worker.fallback_io = STDERR
      k43b_restore("CELERITE_BRIDGE_RESIDENT", previous)
      k43b_restore("CELERITE_BRIDGE_SERVER", server_previous)
      k43b_restore("BUNDLE_K43B_CRASH", tag_previous)
    end
  end
end
