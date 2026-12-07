require "./spec_helper"
require "../src/celerite"
require "../src/celerite/compact_index/cache"
require "http/server"

# End-to-end coverage for yanked versions on the compact-index resolution and
# lock paths (task-591, L65 slice 3).
#
# Reference behavior was measured first with Bundler 4.0.24 over the same
# fixture (loopback HTTP, `/versions` carrying `- 1.1.0`):
#   * `/info/yankme` still listing 1.1.0 → `lock` selects 1.1.0, exit 0
#     (`/versions` yank lines only affect the "full" view, resolution reads
#     `/info`);
#   * `/info/yankme` without 1.1.0 → `lock` selects 1.0.0, exit 0;
#   * a lock holding `yankme (1.1.0)` with `/info` lacking 1.1.0 and
#     `install` without unlock → exit 7, `GemNotFound`, lock untouched
#     ("Your bundle is locked to yankme (1.1.0) ... but that version can no
#     longer be found in that source").
# celerite matches the first two and, for the third, trusts the lock and
# installs 1.1.0 (exit 0). The reference exits 7 with the message above; the
# divergence is registered as C-cross-016 in
# `docs/compat-claims/cross-cutting.md`, with the measured runs (reference
# exit 7 / celerite exit 0) transcribed in
# `docs/roadmap-evidence/M7-cooldown-prerelease-yank.md`; the example below
# pins celerite's actual behavior.
private class YankIndexServer
  getter port : Int32
  getter requests : Array(String)

  @server : HTTP::Server

  def initialize(@root : String, @stripped_info : String? = nil)
    @requests = [] of String
    @server = HTTP::Server.new do |context|
      path = context.request.path
      @requests << path
      if @stripped_info && path == "/info/yankme"
        context.response.content_type = "text/plain"
        context.response.print @stripped_info.not_nil!
      elsif File.file?(file = File.join(@root, path.lstrip("/")))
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

# `/info/yankme` as it looks after the author yanked 1.1.0: the version line
# is gone while `/versions` still carries the `- 1.1.0` marker.
private STRIPPED_INFO = "---\n1.0.0 |ruby:>= 2.7\n"

private def yank_index_root : String
  File.expand_path(File.join(__DIR__, "fixtures", "gem-index-yank-scenario"))
end

private def with_yank_index(strip_info : Bool = false, & : YankIndexServer ->) : Nil
  server = YankIndexServer.new(yank_index_root, strip_info ? STRIPPED_INFO : nil)
  begin
    yield server
  ensure
    server.close
  end
end

private def yankme_gemfile(remote : String) : String
  %(source "#{remote}"\n\ngem "yankme"\n)
end

# Lock written by Bundler 4.0.24 / 4.0.6 for the same fixture; `remote` is
# rebuilt per server port.
private def locked_yankme(remote : String, version : String) : String
  <<-LOCK
  GEM
    remote: #{remote}/
    specs:
      yankme (#{version})

  PLATFORMS
    ruby

  DEPENDENCIES
    yankme

  BUNDLED WITH
     4.0.24
  LOCK
end

# Runs a real CLI command against the loopback fixture. The bridge script path
# is resolved before `with_project` chdirs into the temporary project.
private def with_yank_project(remote : String, lockfile : String? = nil, & : String ->) : Nil
  bridge = File.expand_path("../assets/bridge/server.rb", __DIR__)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = bridge
  files = {"Gemfile" => yankme_gemfile(remote)}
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

# Mirrors the legacy index path used by `bundle lock` / `bundle update` /
# `bundle install`: the Gemfile is evaluated through the pinned Ruby bridge and
# candidate collection goes through `index_specs_from_remote`.
private def resolve_yank(remote : String, lockfile : String? = nil,
                         unlock : Bool | Array(String) = false,
                         & : Celerite::Resolution ->) : Nil
  with_yank_project(remote, lockfile) do
    with_client do |client|
      resolution = Celerite::Resolution.new(Celerite::Definition.build, unlock, client)
      resolution.progress = IO::Memory.new
      resolution.bridge_bundler_version = "4.0.24"
      yield resolution
    end
  end
end

describe "yank resolution" do
  # Measured reference (Bundler 4.0.24, loopback HTTP): exit 0 and
  # `yankme (1.1.0)` in the lock — `/info` is authoritative for resolution and
  # the `/versions` yank line is ignored.
  it "selects a version listed by /info even though /versions marks it yanked" do
    pending! "ruby not available" unless ruby_available?
    with_yank_index do |server|
      with_yank_project("http://127.0.0.1:#{server.port}") do |dir|
        code, _out, err = run_cli(["lock"])
        code.should eq(0), err
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain("yankme (1.1.0)")
        server.requests.should contain("/versions")
        server.requests.should contain("/info/yankme")
      end
    end
  end

  # Measured reference: exit 0 and `yankme (1.0.0)`; a yanked version missing
  # from `/info` is simply not a candidate, so resolution falls back instead of
  # raising `Could not find gem`.
  it "selects the older version once /info drops the yanked one" do
    pending! "ruby not available" unless ruby_available?
    with_yank_index(strip_info: true) do |server|
      with_yank_project("http://127.0.0.1:#{server.port}") do |dir|
        code, _out, err = run_cli(["lock"])
        code.should eq(0), err
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain("yankme (1.0.0)")
        lock.should_not contain("yankme (1.1.0)")
      end
    end
  end

  # celerite keeps the locked row: with `unlock = false` (the `install` path)
  # the lockfile is trusted, so 1.1.0 stays selected and written even though
  # `/info` no longer offers it. The pinned reference refuses this bundle with
  # exit 7 (`GemNotFound`: "Your bundle is locked to yankme (1.1.0) ... but
  # that version can no longer be found in that source"); the divergence is
  # registered, not hidden. `lock` with an explicit unlock does re-resolve.
  it "keeps a locked yanked version on install without unlocking" do
    pending! "ruby not available" unless ruby_available?
    with_yank_index(strip_info: true) do |server|
      remote = "http://127.0.0.1:#{server.port}"
      resolve_yank(remote, locked_yankme(remote, "1.1.0")) do |resolution|
        specs = resolution.resolve!
        chosen = specs.find { |spec| spec.name == "yankme" }
        chosen.should_not be_nil
        chosen.not_nil!.version.to_s.should eq("1.1.0")
        resolution.generated_lockfile.to_lock.should contain("yankme (1.1.0)")
      end
    end
  end

  # `/versions` is the "full" view: the yank marker only removes the entry there
  # (`CompactIndex::Client#versions`), while `/info` keeps listing the version
  # for resolution. The two views coexist on the same cache.
  it "hides the yanked version from /versions while /info still lists it" do
    with_yank_index do |server|
      remote = "http://127.0.0.1:#{server.port}"
      cache_root = File.tempname("celerite-ci", "yank-cache")
      client = Celerite::CompactIndex::Client.new(remote, cache_root)
      client.versions["yankme"].map(&.version).should eq(["1.0.0"])
      client.info("yankme").map(&.version).should eq(["1.0.0", "1.1.0"])
      server.requests.should contain("/versions")
      server.requests.should contain("/info/yankme")
    end
  end
end
