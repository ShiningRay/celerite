require "./spec_helper"
require "../src/celerite/bridge/resident_worker"

# M10 K5 (docs/roadmap.md:194) failure-behavior audit spec.
#
# `CELERITE_BRIDGE_WORKER_FALLBACK` is the opt-in switch for the resident
# worker fallback (src/celerite/bridge/resident_worker.cr:181-184). Without it
# a worker failure propagates verbatim (resident_worker.cr:355-367) - never a
# silent cold spawn. The K4.3 spec only asserted the warm hit
# (spec/m10_k43_worker_spec.cr:31-43), so the fallback and refusal paths and
# the two counters that document them were unasserted; this spec covers both
# paths and the Stats counters they must move.
#
# Both behavioral examples force the worker start to fail by pointing `RUBY`
# at a path that does not exist, so the example never depends on a Ruby
# interpreter being installed on the machine running the suite.

private alias Worker = Celerite::Bridge::ResidentWorker

private def with_env(key : String, value : String?, &) : Nil
  previous = ENV[key]?
  if value.nil?
    ENV.delete(key)
  else
    ENV[key] = value
  end
  begin
    yield
  ensure
    if previous.nil?
      ENV.delete(key)
    else
      ENV[key] = previous
    end
  end
end

private def with_worker_fallback(value : String?, &) : Nil
  with_env("CELERITE_BRIDGE_WORKER_FALLBACK", value) { yield }
end

private def with_missing_ruby(&) : Nil
  with_env("RUBY", File.join(Dir.tempdir, "celerite-k5-no-such-ruby")) { yield }
end

describe "M10 K5 worker fallback" do
  it "treats unset, empty and 0 as off and anything else as on" do
    with_worker_fallback(nil) { Worker.fallback_enabled?.should be_false }
    with_worker_fallback("") { Worker.fallback_enabled?.should be_false }
    with_worker_fallback("0") { Worker.fallback_enabled?.should be_false }
    with_worker_fallback("1") { Worker.fallback_enabled?.should be_true }
    with_worker_fallback("true") { Worker.fallback_enabled?.should be_true }
  end

  it "runs the caller's fallback and counts it when opted in" do
    with_missing_ruby do
      with_worker_fallback("1") do
        Worker::Stats.reset
        fingerprint = "k5-fallback-#{Process.pid}-#{Time.utc.to_unix_ms}"
        result = Worker.installed_specs(fingerprint, -> { JSON::Any.new("fallback-sentinel") })
        result.as_s.should eq("fallback-sentinel")
        Worker::Stats.snapshot[:fallbacks].should eq(1)
        Worker::Stats.snapshot[:fallback_refusals].should eq(0)
      end
    end
  end

  it "propagates the worker failure and counts the refusal without opt-in" do
    with_missing_ruby do
      with_worker_fallback(nil) do
        Worker::Stats.reset
        fingerprint = "k5-refusal-#{Process.pid}-#{Time.utc.to_unix_ms}"
        expect_raises(Worker::Error) do
          Worker.installed_specs(fingerprint, -> { JSON::Any.new("must-not-run") })
        end
        Worker::Stats.snapshot[:fallback_refusals].should eq(1)
        Worker::Stats.snapshot[:fallbacks].should eq(0)
      end
    end
  end
end
