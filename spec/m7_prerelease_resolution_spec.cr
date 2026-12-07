require "./spec_helper"
require "../src/celerite"
require "http/server"

# End-to-end coverage for prerelease candidate selection on the compact-index
# resolution path (task-582, L65 slice 2).
#
# Reference behavior was measured first with Bundler 4.0.24 over the same
# fixture (loopback HTTP, `predemo` 1.0.0.beta1 / 1.0.0 / 1.1.0.rc1):
#   * default resolution selects 1.0.0;
#   * `update --pre` selects 1.1.0.rc1;
#   * a requirement naming a prerelease (`>= 1.1.0.pre` or `1.1.0.rc1`)
#     selects 1.1.0.rc1 without `--pre`;
#   * a locked prerelease row is kept by `install` (`unlock = false`);
#   * the lockfile records the full `1.1.0.rc1` form.
private class PrereleaseIndexServer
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

private def prerelease_index_root : String
  File.expand_path(File.join(__DIR__, "fixtures", "gem-index-prerelease"))
end

private def with_prerelease_index(& : String ->) : Nil
  server = PrereleaseIndexServer.new(prerelease_index_root)
  begin
    yield "http://127.0.0.1:#{server.port}"
  ensure
    server.close
  end
end

# Mirrors the legacy index path used by `bundle lock` / `bundle update` /
# `bundle install`: the Gemfile is evaluated through the pinned Ruby bridge and
# candidate collection goes through `index_specs_from_remote`.
private def resolve_with_prerelease(remote : String, gemfile : String,
                                    lockfile : String? = nil,
                                    unlock : Bool | Array(String) = false,
                                    prerelease : Bool = false,
                                    & : Celerite::Resolution ->) : Nil
  bridge_path = File.expand_path("../assets/bridge/server.rb", __DIR__)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = bridge_path
  files = {"Gemfile" => gemfile}
  files["Gemfile.lock"] = lockfile if lockfile
  begin
    with_project(files) do
      with_client do |client|
        resolution = Celerite::Resolution.new(Celerite::Definition.build, unlock, client)
        resolution.progress = IO::Memory.new
        resolution.bridge_bundler_version = "4.0.24"
        resolution.prerelease = prerelease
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

private def predemo_gemfile(remote : String, requirement : String? = nil) : String
  if requirement
    %(source "#{remote}"\n\ngem "predemo", "#{requirement}"\n)
  else
    %(source "#{remote}"\n\ngem "predemo"\n)
  end
end

# Lock written by Bundler 4.0.24 / 4.0.6 for the same fixture; `remote` is
# rebuilt per server port.
private def locked_predemo(remote : String, version : String,
                           requirement : String? = nil) : String
  dependency = requirement ? "predemo (#{requirement})" : "predemo"
  <<-LOCK
  GEM
    remote: #{remote}/
    specs:
      predemo (#{version})

  PLATFORMS
    ruby

  DEPENDENCIES
    #{dependency}

  BUNDLED WITH
     4.0.24
  LOCK
end

private def selected_version(resolution : Celerite::Resolution, name : String) : String
  spec = resolution.resolve!.find { |candidate| candidate.name == name }
  spec.should_not be_nil
  spec.not_nil!.version.to_s
end

# Runs the real `lock` command against the loopback fixture. The bridge script
# is resolved before `with_project` chdirs into the temporary project.
private def with_lock_project(remote : String, lockfile : String?, & : String ->) : Nil
  server = File.expand_path("../assets/bridge/server.rb", __DIR__)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = server
  files = {"Gemfile" => predemo_gemfile(remote)}
  files["Gemfile.lock"] = lockfile if lockfile
  begin
    with_project(files) { |dir| yield dir }
  ensure
    if previous
      ENV["CELERITE_BRIDGE_SERVER"] = previous
    else
      ENV.delete("CELERITE_BRIDGE_SERVER")
    end
  end
end

describe "prerelease resolution" do
  it "ignores prerelease versions by default and selects the stable one" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      resolve_with_prerelease(remote, predemo_gemfile(remote)) do |resolution|
        selected_version(resolution, "predemo").should eq("1.0.0")
        resolution.generated_lockfile.to_lock.should contain("predemo (1.0.0)")
      end
    end
  end

  it "selects a prerelease when the requirement itself names a prerelease" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      resolve_with_prerelease(remote, predemo_gemfile(remote, ">= 1.1.0.pre")) do |resolution|
        selected_version(resolution, "predemo").should eq("1.1.0.rc1")
      end
    end
  end

  it "selects an exactly pinned prerelease requirement without --pre" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      resolve_with_prerelease(remote, predemo_gemfile(remote, "1.1.0.rc1")) do |resolution|
        selected_version(resolution, "predemo").should eq("1.1.0.rc1")
        lock = resolution.generated_lockfile.to_lock
        lock.should contain("predemo (1.1.0.rc1)")
        lock.should contain("predemo (= 1.1.0.rc1)")
      end
    end
  end

  it "selects the prerelease for update --pre (reference: update --pre predemo)" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      lockfile = locked_predemo(remote, "1.0.0")
      resolve_with_prerelease(remote, predemo_gemfile(remote), lockfile,
        unlock: ["predemo"], prerelease: true) do |resolution|
        selected_version(resolution, "predemo").should eq("1.1.0.rc1")
        resolution.generated_lockfile.to_lock.should contain("predemo (1.1.0.rc1)")
      end
    end
  end

  it "writes the full prerelease version into the lockfile" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      resolve_with_prerelease(remote, predemo_gemfile(remote, "1.1.0.rc1")) do |resolution|
        lock = resolution.generated_lockfile.to_lock
        # Full `1.1.0.rc1` spelling, never a truncated `1.1.0` form.
        lock.lines.map(&.strip).should contain("predemo (1.1.0.rc1)")
        lock.should_not contain("predemo (1.1.0)")
      end
    end
  end

  it "keeps a locked prerelease version on install without unlocking" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      lockfile = locked_predemo(remote, "1.1.0.rc1")
      resolve_with_prerelease(remote, predemo_gemfile(remote), lockfile) do |resolution|
        selected_version(resolution, "predemo").should eq("1.1.0.rc1")
        resolution.generated_lockfile.to_lock.should contain("predemo (1.1.0.rc1)")
      end
    end
  end

  it "prefers the stable version when both stable and prerelease satisfy the requirement" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      resolve_with_prerelease(remote, predemo_gemfile(remote, ">= 1.0.0")) do |resolution|
        selected_version(resolution, "predemo").should eq("1.0.0")
        resolution.generated_lockfile.to_lock.should contain("predemo (1.0.0)")
      end
    end
  end
end

# `cli/lock.rb:47` calls `configure_gem_version_promoter` only when `--update`
# is given, and the 4.0.24 help for `--pre` reads "If updating, ...". Measured
# on Bundler 4.0.24 against the same fixture: bare `lock --pre` keeps 1.0.0,
# `lock --update --pre` selects 1.1.0.rc1, and a prerelease already in the
# lockfile survives a plain `lock --pre`.
describe "lock --pre gating" do
  it "ignores --pre without --update and selects the stable version" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      with_lock_project(remote, nil) do |dir|
        code, _out, err = run_cli(["lock", "--pre"])
        code.should eq(0), err
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain("predemo (1.0.0)")
        lock.should_not contain("predemo (1.1.0.rc1)")
      end
    end
  end

  it "keeps the stable version for lock without --pre" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      with_lock_project(remote, nil) do |dir|
        code, _out, err = run_cli(["lock"])
        code.should eq(0), err
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain("predemo (1.0.0)")
        lock.should_not contain("predemo (1.1.0.rc1)")
      end
    end
  end

  it "honours --pre together with --update and selects the prerelease" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      with_lock_project(remote, nil) do |dir|
        code, _out, err = run_cli(["lock", "--update", "--pre"])
        code.should eq(0), err
        File.read(File.join(dir, "Gemfile.lock")).should contain("predemo (1.1.0.rc1)")
      end
    end
  end

  it "keeps a locked stable version for lock --pre without --update" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      with_lock_project(remote, locked_predemo(remote, "1.0.0")) do |dir|
        code, _out, err = run_cli(["lock", "--pre"])
        code.should eq(0), err
        File.read(File.join(dir, "Gemfile.lock")).should contain("predemo (1.0.0)")
      end
    end
  end

  it "keeps a locked prerelease for lock --pre without --update" do
    pending! "ruby not available" unless ruby_available?
    with_prerelease_index do |remote|
      with_lock_project(remote, locked_predemo(remote, "1.1.0.rc1")) do |dir|
        code, _out, err = run_cli(["lock", "--pre"])
        code.should eq(0), err
        File.read(File.join(dir, "Gemfile.lock")).should contain("predemo (1.1.0.rc1)")
      end
    end
  end
end
