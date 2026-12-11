require "./spec_helper"
require "http/client"

# M7(8) task-25: a lockfile with missing/empty CHECKSUMS entries must trigger a
# remote re-resolution and backfill `sha256=` (`definition.rb:630-659`,
# `empty_checksums_actionable?`). `--local` keeps the locked resolution because a
# local resolve cannot fill the entry. The reference writes the digest from the
# compact-index `checksum` field (`endpoint_specification.rb:175`,
# `checksum.rb:42-52`), which the fixtures' gem-index serves.
private def checksums_free_port : Int32
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  server.close
  port
end

private def with_http_index(& : Int32 ->) : Nil
  port = checksums_free_port
  script = File.expand_path("../script/http_index_server.js", __DIR__)
  index = File.expand_path("../fixtures/gem-index", __DIR__)
  process = Process.new("node", [script, index, port.to_s],
    output: Process::Redirect::Close, error: Process::Redirect::Close)
  begin
    deadline = Time.instant + 10.seconds
    loop do
      begin
        HTTP::Client.get("http://127.0.0.1:#{port}/versions") { |response| response.status_code }
        break
      rescue
        raise "http index server did not start" if Time.instant > deadline
        sleep 50.milliseconds
      end
    end
    yield port
  ensure
    process.terminate rescue nil
  end
end

private def checksums_lock(url : String) : String
  <<-LOCK
  GEM
    remote: #{url}/
    specs:
      json_pure (2.8.1)

  PLATFORMS
    #{host_lock_platform}

  DEPENDENCIES
    json_pure

  CHECKSUMS
    bundler (4.0.24)
    json_pure (2.8.1)

  BUNDLED WITH
     4.0.24
  LOCK
end

# A lockfile whose CHECKSUMS section carries no row at all for `json_pure`.
# The reference treats that as a *missing* entry, which makes it re-resolve for
# real (`definition.rb:641` + `:651-659`), so `resolver.rb:34` announces
# `Resolving dependencies...` on 4.0.24 too -- unlike the empty-value shape.
private def missing_checksums_lock(url : String) : String
  <<-LOCK
  GEM
    remote: #{url}/
    specs:
      json_pure (2.8.1)

  PLATFORMS
    #{host_lock_platform}

  DEPENDENCIES
    json_pure

  CHECKSUMS
    bundler (4.0.24)

  BUNDLED WITH
     4.0.24
  LOCK
end

private def no_checksums_lock(url : String) : String
  <<-LOCK
  GEM
    remote: #{url}/
    specs:
      json_pure (2.8.1)

  PLATFORMS
    #{host_lock_platform}

  DEPENDENCIES
    json_pure

  BUNDLED WITH
     4.0.24
  LOCK
end

private def with_bundle_path(path : String, & : ->) : Nil
  previous = ENV["BUNDLE_PATH"]?
  ENV["BUNDLE_PATH"] = path
  begin
    yield
  ensure
    if previous
      ENV["BUNDLE_PATH"] = previous
    else
      ENV.delete("BUNDLE_PATH")
    end
  end
end

private def json_pure_sha : String
  "json_pure (2.8.1) sha256=6a877929ba9d4fa0808ccc38656d1b15d138b2aa0aa32037ee05abea13427ace"
end

private def bundler_self_sha : String
  "bundler (4.0.24) sha256=16ca64e20816a0cf151a948fb141d788602996d2b4d73577b74388fe84fa98bc"
end

describe "M7 empty CHECKSUMS entries" do
  before_each do
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
  end

  after_each do
    ENV.delete("CELERITE_BRIDGE_SERVER")
  end

  it "backfills an already-installed lockfile on install" do
    pending! "ruby not available" unless ruby_available?
    with_http_index do |port|
      url = "http://127.0.0.1:#{port}"
      preset = File.expand_path("../fixtures/differential/check-no-lockfile-installed/bundle-preset", __DIR__)
      with_project({
        "Gemfile"      => %(source "#{url}/"\n\ngem "json_pure"\n),
        "Gemfile.lock" => checksums_lock(url),
      }) do |dir|
        bundle = File.join(dir, "bundle")
        FileUtils.cp_r(preset, bundle)
        with_bundle_path(bundle) do
          code, stdout, _stderr = run_cli(["install"])
          code.should eq(0)
          stdout.should contain("Fetching gem metadata from #{url}/.")
          File.read(File.join(dir, "Gemfile.lock")).should contain(json_pure_sha)
        end
      end
    end
  end

  # task-315: refreshing empty CHECKSUMS forces reuse=false, so install keeps
  # the fresh bridge evaluation instead of hydrating a cached plan. That path
  # must still discover the cached Bundler gem and write its 4.x self-checksum.
  it "writes the Bundler self-checksum on fresh-evaluation install from a file index" do
    pending! "ruby not available" unless ruby_available?
    url = file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
    preset = File.expand_path("../fixtures/differential/check-no-lockfile-installed/bundle-preset", __DIR__)
    with_project({
      "Gemfile" => %(source "#{url}"\n\ngem "json_pure"\n),
      # Keep the dependency digest so this case isolates the missing Bundler
      # self-checksum; the empty Bundler row still forces the fresh evaluation.
      "Gemfile.lock" => checksums_lock(url).sub("\n  json_pure (2.8.1)\n", "\n  #{json_pure_sha}\n"),
    }) do |dir|
      bundle = File.join(dir, "bundle")
      FileUtils.cp_r(preset, bundle)
      with_bundle_path(bundle) do
        code, _stdout, _stderr = run_cli(["install"])
        code.should eq(0)
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain(bundler_self_sha)
        lock.should contain(json_pure_sha)
      end
    end
  end

  it "keeps the Bundler self-checksum and transitive specs across lock then install" do
    pending! "ruby not available" unless ruby_available?
    url = file_source_url(File.expand_path("../fixtures/gem-index-locked-deps", __DIR__))
    with_project({
      "Gemfile"        => %(source "#{url}"\n\ngem "net-smtp"\n),
      ".bundle/config" => "BUNDLE_PATH: \"vendor/bundle\"\n",
    }) do |dir|
      code, _stdout, _stderr = run_cli(["lock"])
      code.should eq(0)
      locked = File.read(File.join(dir, "Gemfile.lock"))
      locked.should contain("    net-protocol (0.2.2)")
      locked.should contain("    net-smtp (0.5.1)\n      net-protocol\n")

      code, _stdout, _stderr = run_cli(["install"])
      code.should eq(0)
      installed = File.read(File.join(dir, "Gemfile.lock"))
      installed.should contain(bundler_self_sha)
      installed.should contain("    net-protocol (0.2.2)")
      installed.should contain("    net-smtp (0.5.1)\n      net-protocol\n")
    end
  end

  # task-116: the two shapes must stay distinct. A *missing* row makes the
  # reference re-resolve for real, so `Resolving dependencies...` is announced
  # (`resolver.rb:34`); an *empty* row only re-reads the index and stays quiet.
  # Pinning both directions keeps the fix from over-printing on the empty shape.
  it "announces the re-resolution when a CHECKSUMS entry is missing" do
    pending! "ruby not available" unless ruby_available?
    with_http_index do |port|
      url = "http://127.0.0.1:#{port}"
      preset = File.expand_path("../fixtures/differential/check-no-lockfile-installed/bundle-preset", __DIR__)
      with_project({
        "Gemfile"      => %(source "#{url}/"\n\ngem "json_pure"\n),
        "Gemfile.lock" => missing_checksums_lock(url),
      }) do |dir|
        bundle = File.join(dir, "bundle")
        FileUtils.cp_r(preset, bundle)
        with_bundle_path(bundle) do
          code, stdout, _stderr = run_cli(["install"])
          code.should eq(0)
          stdout.should contain("Resolving dependencies...")
          File.read(File.join(dir, "Gemfile.lock")).should contain(json_pure_sha)
        end
      end
    end
  end

  it "stays silent when the CHECKSUMS entry is present but empty" do
    pending! "ruby not available" unless ruby_available?
    with_http_index do |port|
      url = "http://127.0.0.1:#{port}"
      preset = File.expand_path("../fixtures/differential/check-no-lockfile-installed/bundle-preset", __DIR__)
      with_project({
        "Gemfile"      => %(source "#{url}/"\n\ngem "json_pure"\n),
        "Gemfile.lock" => checksums_lock(url),
      }) do |dir|
        bundle = File.join(dir, "bundle")
        FileUtils.cp_r(preset, bundle)
        with_bundle_path(bundle) do
          code, stdout, _stderr = run_cli(["install"])
          code.should eq(0)
          stdout.should_not contain("Resolving dependencies...")
          File.read(File.join(dir, "Gemfile.lock")).should contain(json_pure_sha)
        end
      end
    end
  end

  it "classifies a missing row as Missing and an empty row as Empty" do
    pending! "ruby not available" unless ruby_available?
    url = file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
    with_project({
      "Gemfile"      => %(source "#{url}"\n\ngem "json_pure"\n),
      "Gemfile.lock" => missing_checksums_lock(url),
    }) do
      reason = Celerite::Definition.build.checksums_need_refresh?(false)
      reason.should eq(Celerite::Definition::ChecksumsRefreshReason::Missing)
    end
    with_project({
      "Gemfile"      => %(source "#{url}"\n\ngem "json_pure"\n),
      "Gemfile.lock" => checksums_lock(url),
    }) do
      reason = Celerite::Definition.build.checksums_need_refresh?(false)
      reason.should eq(Celerite::Definition::ChecksumsRefreshReason::Empty)
    end
  end

  it "backfills the lockfile on lock" do
    pending! "ruby not available" unless ruby_available?
    with_http_index do |port|
      url = "http://127.0.0.1:#{port}"
      with_project({
        "Gemfile"      => %(source "#{url}/"\n\ngem "json_pure"\n),
        "Gemfile.lock" => checksums_lock(url),
      }) do |dir|
        code, stdout, _stderr = run_cli(["lock"])
        code.should eq(0)
        stdout.should contain("Fetching gem metadata from #{url}/.")
        File.read(File.join(dir, "Gemfile.lock")).should contain(json_pure_sha)
      end
    end
  end

  it "keeps the locked resolution under --local (no remote fetch can fill it)" do
    pending! "ruby not available" unless ruby_available?
    with_http_index do |port|
      url = "http://127.0.0.1:#{port}"
      with_project({
        "Gemfile"      => %(source "#{url}/"\n\ngem "json_pure"\n),
        "Gemfile.lock" => checksums_lock(url),
      }) do |dir|
        definition = Celerite::Definition.build
        definition.checksums_need_refresh?(true).should be_nil
        definition.checksums_need_refresh?(false).should eq(Celerite::Definition::ChecksumsRefreshReason::Empty)
        code, stdout, _stderr = run_cli(["lock", "--local"])
        code.should eq(0)
        stdout.should_not contain("Fetching gem metadata")
        File.read(File.join(dir, "Gemfile.lock")).should contain("  json_pure (2.8.1)\n")
      end
    end
  end

  it "computes checksums for a file source with --add-checksums" do
    pending! "ruby not available" unless ruby_available?
    url = file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
    preset = File.expand_path("../fixtures/differential/check-no-lockfile-installed/bundle-preset", __DIR__)
    with_project({
      "Gemfile"      => %(source "#{url}"\n\ngem "json_pure"\n),
      "Gemfile.lock" => no_checksums_lock(url),
    }) do |dir|
      bundle = File.join(dir, "bundle")
      FileUtils.cp_r(preset, bundle)
      with_bundle_path(bundle) do
        code, stdout, _stderr = run_cli(["lock", "--add-checksums"])
        code.should eq(0)
        stdout.should contain("Fetching source index from #{url}/")
        stdout.should contain("Fetching json_pure 2.8.1")
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain(json_pure_sha)
        lock.should contain("bundler (4.0.24) sha256=")
      end
    end
  end

  it "rejects an empty CHECKSUMS entry in frozen mode" do
    pending! "ruby not available" unless ruby_available?
    url = file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
    with_project({
      "Gemfile"      => %(source "#{url}"\n\ngem "json_pure"\n),
      "Gemfile.lock" => checksums_lock(url),
    }) do |dir|
      previous = ENV["BUNDLE_FROZEN"]?
      ENV["BUNDLE_FROZEN"] = "true"
      begin
        code, _stdout, stderr = run_cli(["install"])
        code.should eq(16)
        stderr.chomp.should eq(<<-ERR.chomp)
        Your lockfile has an empty CHECKSUMS entry for "json_pure", but can't be updated
        because frozen mode is set

        Run `bundle install` elsewhere and add the updated Gemfile.lock to version
        control.
        ERR
        File.read(File.join(dir, "Gemfile.lock")).should eq(checksums_lock(url))
      ensure
        if previous
          ENV["BUNDLE_FROZEN"] = previous
        else
          ENV.delete("BUNDLE_FROZEN")
        end
      end
    end
  end
end
