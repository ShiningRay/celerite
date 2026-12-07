require "./spec_helper"
require "../src/celerite"
require "http/server"

# Deterministic end-to-end coverage for the 4.0.24 `cooldown` setting on the
# compact-index resolution path (task-577).
#
# `file:` sources deliberately disable cooldown (resolution.cr:892), so the
# fixture is served over loopback HTTP. The clock is injected through
# `Resolution#cooldown_now`; published timestamps never move.
private COOLDOWN_NOW = 1_768_435_200_i64 # 2026-01-15 00:00:00 UTC

private class CooldownIndexServer
  getter port : Int32
  @server : HTTP::Server

  def initialize(@root : String)
    @server = HTTP::Server.new do |context|
      path = context.request.path
      file = File.join(@root, path.lstrip("/"))
      if File.file?(file)
        context.response.content_type = "text/plain"
        context.response.print File.read(file)
      else
        context.response.status_code = 404
        context.response.print "not found"
      end
    end
    @port = @server.bind_tcp("127.0.0.1", 0).port
    spawn { @server.listen }
    sleep 20.milliseconds
  end

  def close : Nil
    @server.close
  end
end

private def cooldown_index_root : String
  File.expand_path(File.join(__DIR__, "fixtures", "gem-index-cooldown"))
end

private def with_cooldown_index(& : String ->) : Nil
  server = CooldownIndexServer.new(cooldown_index_root)
  begin
    yield "http://127.0.0.1:#{server.port}"
  ensure
    server.close
  end
end

# Builds the project in an isolated directory, evaluates the Gemfile through
# the pinned Ruby bridge and resolves with the legacy index path so candidate
# collection goes through `index_specs_from_remote` (where cooldown filters).
private def resolve_with_cooldown(remote : String, gemfile : String, config : String? = nil,
                                  lockfile : String? = nil,
                                  unlock : Bool | Array(String) = ["__legacy_path__"],
                                  & : Celerite::Resolution ->) : Nil
  bridge_path = File.expand_path("../assets/bridge/server.rb", __DIR__)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = bridge_path
  files = {"Gemfile" => gemfile}
  files[".bundle/config"] = config if config
  files["Gemfile.lock"] = lockfile if lockfile
  begin
    with_project(files) do
      with_client do |client|
        definition = Celerite::Definition.build
        resolution = Celerite::Resolution.new(definition, unlock, client)
        resolution.progress = IO::Memory.new
        resolution.bridge_bundler_version = "4.0.24"
        resolution.cooldown_now = COOLDOWN_NOW
        yield resolution
      end
    end
  ensure
    if previous
      ENV["CELERITE_BRIDGE_SERVER"] = previous
    else
      ENV.delete("CELERITE_BRIDGE_SERVER")
    end
  end
end

private def cooldemo_gemfile(remote : String) : String
  %(source "#{remote}"\n\ngem "cooldemo"\n)
end

private def locked_cooldemo(remote : String, version : String = "2.0.0") : String
  <<-LOCK
  GEM
    remote: #{remote}/
    specs:
      cooldemo (#{version})

  PLATFORMS
    ruby

  DEPENDENCIES
    cooldemo

  BUNDLED WITH
     4.0.24
  LOCK
end

describe "cooldown resolution" do
  it "excludes a version published inside the window and selects an older one" do
    pending! "ruby not available" unless ruby_available?
    with_cooldown_index do |remote|
      resolve_with_cooldown(remote, cooldemo_gemfile(remote)) do |resolution|
        resolution.cooldown_days = 30
        specs = resolution.resolve!
        chosen = specs.find { |spec| spec.name == "cooldemo" }
        chosen.should_not be_nil
        chosen.not_nil!.version.to_s.should eq("1.0.0")
        resolution.cooldown_skipped_summary.should eq(
          [{"cooldemo", "2.0.0", "1.0.0", 20}]
        )
      end
    end
  end

  it "retains a locked in-window version when the gem was not explicitly unlocked" do
    pending! "ruby not available" unless ruby_available?
    with_cooldown_index do |remote|
      resolve_with_cooldown(remote, cooldemo_gemfile(remote),
        lockfile: locked_cooldemo(remote)) do |resolution|
        resolution.cooldown_days = 30
        specs = resolution.resolve!
        specs.find { |spec| spec.name == "cooldemo" }.not_nil!.version.to_s.should eq("2.0.0")
        lock = resolution.generated_lockfile.to_lock
        lock.should contain("cooldemo (2.0.0)")
      end
    end
  end

  it "applies the .bundle/config cooldown when no CLI value is given" do
    pending! "ruby not available" unless ruby_available?
    with_cooldown_index do |remote|
      resolve_with_cooldown(remote, cooldemo_gemfile(remote),
        config: "---\nBUNDLE_COOLDOWN: \"30\"\n") do |resolution|
        specs = resolution.resolve!
        specs.find { |spec| spec.name == "cooldemo" }.not_nil!.version.to_s.should eq("1.0.0")
      end
    end
  end

  it "lets the CLI-level cooldown override the configured value" do
    pending! "ruby not available" unless ruby_available?
    with_cooldown_index do |remote|
      resolve_with_cooldown(remote, cooldemo_gemfile(remote),
        config: "---\nBUNDLE_COOLDOWN: \"30\"\n") do |resolution|
        # commands_surface.cr:228-229 assigns the parsed `--cooldown` value to
        # this property; 0 is the documented "cooldown off" value.
        resolution.cooldown_days = 0
        specs = resolution.resolve!
        specs.find { |spec| spec.name == "cooldemo" }.not_nil!.version.to_s.should eq("2.0.0")
        resolution.cooldown_skipped_summary.should be_empty
      end
    end
  end

  it "prints the skipped versions in the shared cooldown summary" do
    pending! "ruby not available" unless ruby_available?
    with_cooldown_index do |remote|
      resolve_with_cooldown(remote, cooldemo_gemfile(remote)) do |resolution|
        resolution.cooldown_days = 30
        resolution.resolve!
        output = IO::Memory.new
        Celerite::Commands.print_cooldown_summary(resolution, output)
        output.to_s.should eq(
          "The following gem versions were skipped by the cooldown setting:\n" \
          "  * cooldemo 2.0.0 (available in 20 days), resolved 1.0.0 instead\n"
        )
      end
    end
  end
end
