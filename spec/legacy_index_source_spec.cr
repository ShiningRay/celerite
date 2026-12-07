require "./spec_helper"
require "http/server"
require "../src/celerite/legacy_index_source"

# Fixture produced from the legacy index layout only: `specs.4.8.gz` (one
# tuple per gem/platform, no dependencies) plus
# `quick/Marshal.4.8/<full_name>.gemspec.rz` for the dependency edges. There is
# no compact index (`versions`, `info/`, `names`) at all, so any code path that
# still asks for one fails loudly.
private def legacy_fixture(name : String = "") : String
  root = File.join(__DIR__, "fixtures", "gem-index-legacy")
  name.empty? ? root : File.join(root, name)
end

private def legacy_gemspec(name : String, version : String,
                           deps : Array(Tuple(String, String)) = [] of Tuple(String, String)) : Celerite::Bridge::LegacyGemspec
  payload = {
    "name"         => name,
    "version"      => version,
    "platform"     => "ruby",
    "full_name"    => "#{name}-#{version}",
    "dependencies" => deps.map { |dep|
      {"name" => dep[0], "requirement" => dep[1], "requirements" => [dep[1]]}
    },
    "required_ruby_version"     => ">= 2.7",
    "required_rubygems_version" => ">= 0",
  }
  Celerite::Bridge::LegacyGemspec.from_json(payload.to_json)
end

# Records every materialization so the in-process cache can be asserted.
private class FakeLegacyReader
  include Celerite::Bridge::LegacyGemspecReader

  getter calls = [] of Bytes

  def initialize(@gemspec : Celerite::Bridge::LegacyGemspec)
  end

  def read_legacy_gemspec(bytes : Bytes) : Celerite::Bridge::LegacyGemspec
    @calls << bytes
    @gemspec
  end
end

# `Bridge::Client` raises this class when the Ruby side cannot read a spec.
private class FailingLegacyReader
  include Celerite::Bridge::LegacyGemspecReader

  def read_legacy_gemspec(bytes : Bytes) : Celerite::Bridge::LegacyGemspec
    raise Celerite::Bridge::BridgeError.new("BridgeUnavailable", "ruby bridge unavailable")
  end
end

private def legacy_source(dir : String,
                          reader : Celerite::Bridge::LegacyGemspecReader) : Celerite::LegacyIndexSource
  Celerite::LegacyIndexSource.new(file_source_url(dir), reader,
    Celerite::CompactIndex::FileFetcher.new(dir))
end

private def with_bridge_env(&) : Nil
  server = File.expand_path("../assets/bridge/server.rb", __DIR__)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = server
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

private def with_index_server(requests : Array(String), & : Int32 ->) : Nil
  root = legacy_fixture
  server = HTTP::Server.new do |context|
    path = context.request.path
    requests << path
    file = File.join(root, path.lchop('/'))
    if File.file?(file)
      context.response.content_type = "application/octet-stream"
      context.response.write(File.read(file).to_slice)
    else
      context.response.status_code = 404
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

describe "L107b S2a legacy index source" do
  it "lists every legacy tuple with its platform and no compact index" do
    reader = FakeLegacyReader.new(legacy_gemspec("json_pure", "2.8.1"))
    source = legacy_source(legacy_fixture, reader)

    source.entries.map { |entry| {entry.name, entry.version, entry.platform} }.should eq([
      {"json_pure", "2.8.1", "ruby"},
      {"legacy_demo", "1.0.0", "ruby"},
    ])
    reader.calls.size.should eq(0)
  end

  it "materializes dependencies from the quick gemspec and caches by full name" do
    reader = FakeLegacyReader.new(
      legacy_gemspec("legacy_demo", "1.0.0", [{"json_pure", "~> 2.8"}]))
    source = legacy_source(legacy_fixture, reader)

    first = source.specs_for("legacy_demo")
    second = source.specs_for("legacy_demo")

    first.size.should eq(1)
    first[0].version.to_s.should eq("1.0.0")
    first[0].platform.ruby?.should be_true
    first[0].dependencies.map { |dep| {dep.name, dep.requirement.to_s} }
      .should eq([{"json_pure", "~> 2.8"}])
    second.size.should eq(1)
    # One bridge materialization per `name/version/platform`, reused after.
    reader.calls.size.should eq(1)
    # The bytes handed across the bridge are the zlib-deflated gemspec.rz.
    reader.calls[0][0].should eq(0x78_u8)
  end

  it "raises an explicit error when the quick gemspec is missing" do
    dir = File.tempname("celerite-legacy-index", "dir")
    FileUtils.cp_r(legacy_fixture, dir)
    File.delete(File.join(dir, "quick", "Marshal.4.8", "legacy_demo-1.0.0.gemspec.rz"))
    begin
      source = legacy_source(dir, FakeLegacyReader.new(legacy_gemspec("legacy_demo", "1.0.0")))
      expect_raises(Celerite::LegacyIndexSource::Error, /legacy_demo-1\.0\.0\.gemspec\.rz/) do
        source.specs_for("legacy_demo")
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "fails closed when the bridge cannot read the gemspec" do
    source = legacy_source(legacy_fixture, FailingLegacyReader.new)

    error = expect_raises(Celerite::LegacyIndexSource::Error, /legacy_demo-1\.0\.0/) do
      source.specs_for("legacy_demo")
    end
    error.message.not_nil!.should contain("ruby bridge unavailable")
    error.status_code.should eq(17)
  end

  it "locks a file source that only ships legacy assets" do
    gemfile = "source \"#{file_source_url(legacy_fixture)}\"\n\ngem \"legacy_demo\"\n"
    with_bridge_env do
      with_project({"Gemfile" => gemfile}) do |dir|
        code, out, err = run_cli(["lock"])

        code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}"
        out.should contain("Fetching source index from")
        out.should_not contain("Fetching gem metadata")
        lock = File.read(File.join(dir, "Gemfile.lock"))
        # Parity with `bundle lock` 4.0.24 over the same directory:
        #   json_pure (2.8.1)
        #   legacy_demo (1.0.0)
        #     json_pure (~> 2.8)
        lock.should contain("    json_pure (2.8.1)")
        lock.should contain("    legacy_demo (1.0.0)")
        lock.should contain("      json_pure (~> 2.8)")
        lock.should contain("DEPENDENCIES\n  legacy_demo")
      end
    end
  end

  it "reads the legacy index over http under --full-index" do
    requests = [] of String
    with_bridge_env do
      with_index_server(requests) do |port|
        gemfile = "source \"http://127.0.0.1:#{port}/\"\n\ngem \"legacy_demo\"\n"
        with_project({"Gemfile" => gemfile}) do |dir|
          code, out, err = run_cli(["lock", "--full-index"])
          code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}"
          out.should contain("Fetching source index from http://127.0.0.1:#{port}/")
          out.should_not contain("Fetching gem metadata")
          File.read(File.join(dir, "Gemfile.lock")).should contain("legacy_demo (1.0.0)")
        end
      end
    end

    requests.should contain("/specs.4.8.gz")
    requests.should contain("/quick/Marshal.4.8/legacy_demo-1.0.0.gemspec.rz")
    requests.should_not contain("/versions")
    requests.any?(&.starts_with?("/info/")).should be_false
  end

  it "keeps using the compact index without --full-index" do
    requests = [] of String
    with_bridge_env do
      with_index_server(requests) do |port|
        # The legacy fixture has no compact index; serve the compact fixture for
        # this control so only the request shape is under test.
        compact_root = File.join(__DIR__, "..", "fixtures", "gem-index")
        server = HTTP::Server.new do |context|
          path = context.request.path
          requests << path
          file = File.join(compact_root, path.lchop('/'))
          if File.file?(file)
            context.response.content_type = "application/octet-stream"
            context.response.write(File.read(file).to_slice)
          else
            context.response.status_code = 404
          end
        end
        address = server.bind_tcp("127.0.0.1", 0)
        spawn { server.listen }
        begin
          gemfile = "source \"http://127.0.0.1:#{address.port}/\"\n\ngem \"json_pure\"\n"
          with_project({"Gemfile" => gemfile}) do
            code, out, err = run_cli(["lock"])
            code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}\nrequests: #{requests}"
            out.should contain("Fetching gem metadata from")
          end
        ensure
          server.close
        end
      end
    end

    requests.should contain("/versions")
    requests.should_not contain("/specs.4.8.gz")
  end

  it "rejects a non-Specification Marshal payload through the real bridge" do
    payload = File.join(__DIR__, "fixtures", "legacy-quick-spec-not-a-specification.gemspec.rz")
    with_client do |client|
      ex = expect_raises(Celerite::Bridge::BridgeError) do
        client.read_legacy_gemspec(File.read(payload).to_slice)
      end
      message = ex.message || ""
      # Never reached Marshal.load: either the safe unmarshaller refused the
      # class, or the Ruby has no safe unmarshaller and the bridge refuses.
      (message.includes?("UnpermittedClass") || message.includes?("safe marshal")).should be_true, message
    end
  end

  it "reports a non-Specification quick spec as a legacy index error (exit 17)" do
    index = File.join(__DIR__, "fixtures", "gem-index-legacy-bad-spec")
    gemfile = %(source "#{file_source_url(index)}"\n\ngem "evil"\n)
    with_bridge_env do
      with_project({"Gemfile" => gemfile}) do
        code, _, err = run_cli(["lock", "--full-index"])
        code.should eq(17), err
        err.should contain("evil-1.0.0")
        err.should contain("UnpermittedClass")
        err.should_not contain("internal error")
      end
    end
  end

  it "wraps an invalid gzip index as a legacy index error (exit 17)" do
    index = File.tempname("celerite-corrupt-index", "dir")
    Dir.mkdir_p(index)
    File.write(File.join(index, "specs.4.8.gz"), "not a gzip file")
    begin
      gemfile = %(source "#{file_source_url(index)}"\n\ngem "demo"\n)
      with_bridge_env do
        with_project({"Gemfile" => gemfile}) do
          code, _, err = run_cli(["lock", "--full-index"])
          code.should eq(17), err
          err.should contain("specs.4.8.gz")
          err.should contain("gzip")
          err.should_not contain("internal error")
        end
      end
    ensure
      FileUtils.rm_rf(index)
    end
  end

  it "wraps an unavailable ruby bridge as a legacy index error (exit 17)" do
    index = File.join(__DIR__, "fixtures", "gem-index-legacy-promotion")
    gemfile = %(source "#{file_source_url(index)}"\n\ngem "demo"\n)
    with_bridge_env do
      with_project({"Gemfile" => gemfile}) do |dir|
        previous = ENV["CELERITE_RUBY"]?
        begin
          ENV["CELERITE_RUBY"] = File.join(dir, "missing-ruby.exe")
          code, _, err = run_cli(["lock", "--full-index"])
          code.should eq(17), err
          err.should contain("ruby bridge unavailable")
          err.should_not contain("internal error")
        ensure
          if previous.nil?
            ENV.delete("CELERITE_RUBY")
          else
            ENV["CELERITE_RUBY"] = previous
          end
        end
      end
    end
  end
end
