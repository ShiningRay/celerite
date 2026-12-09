require "./spec_helper"

# M10 measurement spike (task-719): `CELERITE_BRIDGE_TRACE` is a pure
# diagnostics switch around the single RPC funnel (`request`). These examples
# pin the three properties the spike relies on:
#   1. the switch is invisible to the evaluation-cache environment signature;
#   2. when on, every real RPC leaves one parseable per-op timing line;
#   3. when off (unset or "0"), no line is written and a command's output is
#      byte-identical to the unset run.
private TRACE_LINE = /^celerite-trace: ([a-z_]+) (\d+\.\d{3})$/

private def with_bridge_trace(value : String?, &)
  previous = ENV["CELERITE_BRIDGE_TRACE"]?
  if value
    ENV["CELERITE_BRIDGE_TRACE"] = value
  else
    ENV.delete("CELERITE_BRIDGE_TRACE")
  end
  begin
    yield
  ensure
    if previous
      ENV["CELERITE_BRIDGE_TRACE"] = previous
    else
      ENV.delete("CELERITE_BRIDGE_TRACE")
    end
  end
end

private def with_trace_io(io : IO, &)
  previous = Celerite::Bridge::BridgeTrace.io
  Celerite::Bridge::BridgeTrace.io = io
  begin
    yield
  ensure
    Celerite::Bridge::BridgeTrace.io = previous
  end
end

private def with_bridge_trace_project(project : String, &)
  previous = {
    "HOME"                   => ENV["HOME"]?,
    "USERPROFILE"            => ENV["USERPROFILE"]?,
    "BUNDLE_PATH"            => ENV["BUNDLE_PATH"]?,
    "CELERITE_BRIDGE_SERVER" => ENV["CELERITE_BRIDGE_SERVER"]?,
  }
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["BUNDLE_PATH"] = File.join(project, ".bundle-test")
  ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
  begin
    yield
  ensure
    previous.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def trace_lock_gemfile : String
  <<-GEMFILE
  source "#{file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))}"

  gem "json_pure"
  GEMFILE
end

describe Celerite::Bridge::BridgeTrace do
  it "is ignored by the evaluation-cache environment signature" do
    Celerite::Bridge::EvaluationCache::IGNORED_ENVIRONMENT.should contain("CELERITE_BRIDGE_TRACE")
    with_bridge_trace("1") do
      traced = Celerite::Bridge::EvaluationCache.environment_signature
      with_bridge_trace(nil) do
        Celerite::Bridge::EvaluationCache.environment_signature.should eq(traced)
      end
    end
  end

  it "writes one parseable line per real RPC when enabled" do
    pending! "ruby not available" unless ruby_available?
    output = IO::Memory.new
    with_trace_io(output) do
      with_bridge_trace("1") do
        with_client do |client|
          client.ping
          client.ruby_environment
        end
      end
    end
    lines = output.to_s.lines
    ops = lines.map do |line|
      match = line.match(TRACE_LINE)
      match.should_not be_nil
      match.not_nil![1]
    end
    ops.should eq(["ping", "ruby_environment"])
  end

  it "stays silent and byte-identical when disabled" do
    outputs = {} of String => {Int32, String, String}
    with_project({"Gemfile" => trace_lock_gemfile}) do |project|
      with_bridge_trace_project(project) do
        {"unset", "0"}.each do |mode|
          # Same project and same starting state for both runs so the only
          # difference is the switch itself.
          File.delete("Gemfile.lock") if File.exists?("Gemfile.lock")
          with_bridge_trace(mode == "unset" ? nil : mode) do
            outputs[mode] = run_cli(["lock"])
          end
        end
      end
    end
    unset = outputs["unset"]
    zero = outputs["0"]
    unset[0].should eq(0)
    zero[0].should eq(unset[0])
    zero[1].should eq(unset[1])
    zero[2].should eq(unset[2])
    (unset[1] + unset[2]).should_not contain("celerite-trace:")
    (zero[1] + zero[2]).should_not contain("celerite-trace:")
  end
end
