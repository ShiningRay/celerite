require "./spec_helper"
require "../src/celerite/bridge/resident_worker"

# K4.3 resident worker (docs/roadmap-evidence/M10-k43-worker.md). Each spec gets
# its own fingerprint so a leftover worker from a previous run cannot answer for
# it, and every worker is started with a short idle TTL so the suite cannot
# leave a process behind.
private alias Worker = Celerite::Bridge::ResidentWorker

private def k43_fingerprint(tag : String) : String
  ENV["BUNDLE_K43_SPEC"] = tag
  Worker.fingerprint(Dir.current, nil)
end

private def k43_json(pairs : Hash(String, String)) : JSON::Any
  JSON.parse(JSON.build do |json|
    json.object { pairs.each { |key, value| json.field key, value } }
  end)
end

private def k43_wait_until(limit_ms : Int32, & : -> Bool) : Bool
  deadline = Time.instant + limit_ms.milliseconds
  while Time.instant < deadline
    return true if yield
    sleep 25.milliseconds
  end
  yield
end

describe "M10 K4.3 resident worker" do
  it "serves a warm hit with zero extra handshakes" do
    fingerprint = k43_fingerprint("warm")
    before = Worker::Stats.snapshot
    first = Worker.shared(fingerprint, idle_ms: 2_000)
    first.ping["ruby"]?.should_not be_nil
    second = Worker.shared(fingerprint, idle_ms: 2_000)
    second.ping
    second.installed_specs
    after = Worker::Stats.snapshot

    first.same?(second).should be_true
    (after[:spawns] - before[:spawns]).should eq(1)
    (after[:handshakes] - before[:handshakes]).should eq(1)
    Worker.release_all
  end

  it "alternates two projects without leaking state between requests" do
    fingerprint = k43_fingerprint("alternate")
    root = File.join(Dir.tempdir, "k43-projects-#{Process.pid}")
    FileUtils.rm_rf(root)
    {a: "rake", b: "json"}.each do |name, gem|
      path = File.join(root, name.to_s)
      Dir.mkdir_p(path)
      File.write(File.join(path, "Gemfile"), "source \"https://rubygems.org\"\n\ngem \"#{gem}\"\n")
    end

    session = Worker.shared(fingerprint, idle_ms: 2_000)
    evaluate = ->(name : String) do
      gemfile = File.join(root, name, "Gemfile")
      session.request("evaluate_gemfile", k43_json({"gemfile" => gemfile})).not_nil!
    end

    a_first = evaluate.call("a")
    b_first = evaluate.call("b")
    a_second = evaluate.call("a")
    b_second = evaluate.call("b")

    a_second.should eq(a_first)
    b_second.should eq(b_first)
    a_first.should_not eq(b_first)
    Worker.release_all
    FileUtils.rm_rf(root)
  end

  it "reports a crashed worker explicitly instead of falling back silently" do
    fingerprint = k43_fingerprint("crash")
    session = Worker.shared(fingerprint, idle_ms: 2_000)
    pid = session.pid.not_nil!
    session.ping
    Worker.terminate(pid)
    sleep 250.milliseconds

    error = begin
      session.request("ping")
      nil
    rescue caught : Worker::Error
      caught
    end
    error.should_not be_nil
    ["worker_eof", "io_failed", "worker_error"].should contain(error.not_nil!.reason)
    Worker.release_all
  end

  it "exits on its idle TTL and leaves no socket or discovery file behind" do
    fingerprint = k43_fingerprint("ttl")
    session = Worker::Session.open(fingerprint, idle_ms: 400)
    socket_path = session.path
    pid = session.pid
    session.close
    File.exists?(socket_path).should be_true

    gone = k43_wait_until(4_000) { !File.exists?(socket_path) && !File.exists?("#{socket_path}.json") }
    gone.should be_true
    begin
      Worker.terminate(pid.not_nil!)
    rescue
      # already gone: the TTL path removed the process, not the client
    end
  end
end
