require "http/server"
require "./spec_helper"

# L107b S2b: the compact index answers 403, the reference swallows it
# (`fetcher/compact_index.rb` L9-23) and retries the source with the legacy
# index (`fetcher.rb` L265-280). The legacy fetcher then reports its own 403
# with the full source URI (`fetcher/index.rb` L14-19). A 401 is never retried:
# `AuthenticationRequiredError`/`BadAuthenticationError` are fatal in the
# compact fetcher (`fetcher.rb` FAIL_ERRORS), and a corrupt compact payload is a
# hard error, not an availability signal.
private def fallback_fixture(name : String = "") : String
  root = File.join(__DIR__, "fixtures", "gem-index-legacy")
  name.empty? ? root : File.join(root, name)
end

private def with_fallback_bridge(&)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
  begin
    yield
  ensure
    if previous
      ENV["CELERITE_BRIDGE_SERVER"] = previous
    else
      ENV.delete("CELERITE_BRIDGE_SERVER")
    end
  end
end

# Isolates the compact index cache (keyed by remote, but HOME keeps the red/green
# runs from sharing state) and the gem paths, like the other M7 HTTP specs.
private def with_fallback_env(dir : String, &)
  names = ["HOME", "USERPROFILE", "GEM_HOME", "GEM_PATH", "BUNDLE_PATH"]
  saved = {} of String => String?
  names.each { |name| saved[name] = ENV[name]? }
  gem_home = File.join(dir, "gem-home")
  ENV["HOME"] = dir
  ENV["USERPROFILE"] = dir
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = gem_home
  ENV.delete("BUNDLE_PATH")
  begin
    yield
  ensure
    saved.each do |name, value|
      if value
        ENV[name] = value
      else
        ENV.delete(name)
      end
    end
  end
end

# `/versions` and `/info/*` answer `compact_status`; every other path is served
# from the S2a legacy fixture unless `legacy_status` overrides it (403) or the
# file really is absent (404). `versions_body`/`info_body` let a test simulate a
# corrupt compact payload while the transport itself stays healthy.
private def with_fallback_server(requests : Array(String),
                                 compact_status : Int32,
                                 legacy_status : Int32 = 200,
                                 versions_body : String? = nil,
                                 info_body : String? = nil,
                                 & : Int32 ->) : Nil
  root = fallback_fixture
  compact_root = File.join(__DIR__, "..", "fixtures", "gem-index")
  server = HTTP::Server.new do |context|
    path = context.request.path
    requests << path
    if path == "/versions"
      context.response.status_code = compact_status
      if compact_status == 200
        context.response.content_type = "text/plain"
        context.response.print(versions_body || File.read(File.join(compact_root, "versions")))
      end
    elsif path.starts_with?("/info/")
      context.response.status_code = compact_status
      context.response.print(info_body || "")
    elsif legacy_status == 200
      file = File.join(root, path.lchop('/'))
      if File.file?(file)
        context.response.content_type = "application/octet-stream"
        context.response.write(File.read(file).to_slice)
      else
        context.response.status_code = 404
      end
    else
      context.response.status_code = legacy_status
    end
  end
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  begin
    yield address.port
  ensure
    server.close
  end
end

private def fallback_gemfile(port : Int32) : String
  %(source "http://127.0.0.1:#{port}/"\n\ngem "legacy_demo"\n)
end

private def legacy_requested?(requests : Array(String)) : Bool
  requests.any? { |path| path == "/specs.4.8.gz" || path.starts_with?("/quick/") }
end

describe "L107b S2b compact index fallback" do
  it "locks through the legacy index after the compact index answers 403" do
    requests = [] of String
    with_fallback_bridge do
      with_fallback_server(requests, compact_status: 403) do |port|
        with_project({"Gemfile" => fallback_gemfile(port)}) do |dir|
          with_fallback_env(dir) do
            code, out, err = run_cli(["lock", "--verbose"])
            code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}\nrequests: #{requests}"
            # The fallback is a debug line, like the reference's dependency
            # fetcher (`fetcher/dependency.rb` L40), and the legacy fetch logs
            # its own line before succeeding.
            out.should contain("could not fetch from the compact index, trying the full index")
            out.should contain("Fetching source index from http://127.0.0.1:#{port}/")
            lock = File.read(File.join(dir, "Gemfile.lock"))
            lock.should contain("    json_pure (2.8.1)")
            lock.should contain("    legacy_demo (1.0.0)")
            lock.should contain("      json_pure (~> 2.8)")
            lock.should contain("DEPENDENCIES\n  legacy_demo")
          end
        end
      end
    end

    # The compact index was tried and rejected, then the legacy assets served
    # the whole install; no `/info` succeeded.
    requests.should contain("/versions")
    requests.should contain("/specs.4.8.gz")
    requests.should contain("/quick/Marshal.4.8/legacy_demo-1.0.0.gemspec.rz")
    requests.any?(&.starts_with?("/info/")).should be_false
  end

  it "does not fall back when the compact index answers 401" do
    requests = [] of String
    with_fallback_bridge do
      with_fallback_server(requests, compact_status: 401) do |port|
        with_project({"Gemfile" => fallback_gemfile(port)}) do |dir|
          with_fallback_env(dir) do
            code, _out, err = run_cli(["lock"])
            code.should eq(17)
            err.should contain("Authentication is required for 127.0.0.1.")
            err.should_not contain("Access token could not be authenticated")
          end
        end
      end
    end

    requests.should contain("/versions")
    legacy_requested?(requests).should be_false
  end

  it "names both sources when the compact index answers 403 and the legacy index has no assets" do
    requests = [] of String
    with_fallback_bridge do
      with_fallback_server(requests, compact_status: 403, legacy_status: 404) do |port|
        with_project({"Gemfile" => fallback_gemfile(port)}) do |dir|
          with_fallback_env(dir) do
            code, _out, err = run_cli(["lock"])
            code.should eq(17)
            # Normalize whitespace defensively; the combined message stays flat.
            flat = err.gsub(/\s+/, " ")
            flat.should contain("compact index returned 403 for http://127.0.0.1:#{port}/;")
            flat.should contain("legacy index unavailable: Could not fetch spec from http://127.0.0.1:#{port}/: specs.4.8.gz was not found")
            # `C-M7-5-015`: the source URI still attributes the failure.
            err.should contain("http://127.0.0.1:#{port}/")
          end
        end
      end
    end

    requests.should contain("/specs.4.8.gz")
  end

  it "never asks the compact index under --full-index" do
    requests = [] of String
    with_fallback_bridge do
      with_fallback_server(requests, compact_status: 403) do |port|
        with_project({"Gemfile" => fallback_gemfile(port)}) do |dir|
          with_fallback_env(dir) do
            code, out, err = run_cli(["lock", "--full-index"])
            code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}\nrequests: #{requests}"
            out.should contain("Fetching source index from http://127.0.0.1:#{port}/")
            File.read(File.join(dir, "Gemfile.lock")).should contain("legacy_demo (1.0.0)")
          end
        end
      end
    end

    requests.should contain("/specs.4.8.gz")
    requests.should_not contain("/versions")
    requests.any?(&.starts_with?("/info/")).should be_false
  end

  it "treats a corrupt compact /info payload as a hard error, not a fallback" do
    requests = [] of String
    with_fallback_bridge do
      # A checksum entry makes the cache fetch `/info`; the body itself is then
      # corrupted (the compact index analogue of unparsable JSON).
      with_fallback_server(requests, compact_status: 200,
        versions_body: "legacy_demo 1.0.0 00000000000000000000000000000000\n",
        info_body: "notaversion deadbeef\n") do |port|
        with_project({"Gemfile" => fallback_gemfile(port)}) do |dir|
          with_fallback_env(dir) do
            code, _out, err = run_cli(["lock"])
            code.should eq(20)
            err.should contain("bad compact index data for legacy_demo")
            err.should contain("Malformed version number string")
            err.should contain("\"notaversion\"")
          end
        end
      end
    end

    requests.should contain("/versions")
    requests.should contain("/info/legacy_demo")
    legacy_requested?(requests).should be_false
  end

  it "names both sources when the legacy index also answers 403" do
    requests = [] of String
    with_fallback_bridge do
      with_fallback_server(requests, compact_status: 403, legacy_status: 403) do |port|
        with_project({"Gemfile" => fallback_gemfile(port)}) do |dir|
          with_fallback_env(dir) do
            code, _out, err = run_cli(["lock"])
            code.should eq(17)
            flat = err.gsub(/\s+/, " ")
            flat.should contain("compact index returned 403 for http://127.0.0.1:#{port}/;")
            flat.should contain("legacy index unavailable: Access token could not be authenticated for http://127.0.0.1:#{port}/.")
          end
        end
      end
    end

    requests.should contain("/specs.4.8.gz")
  end
end
