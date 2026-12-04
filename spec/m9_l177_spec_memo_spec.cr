require "./spec_helper"
require "../src/celerite/bridge/client"
require "file_utils"
require "json"

# task-430 (`M9 L177` slice S4): one install command must not read the same
# `.gem` twice. The resolver reads `vendor/cache/*.gem` (`resolution.cr:1038`)
# and the "Installing ... with native extensions" line reads the same package
# again (`commands_install.cr:873` -> `native_suffix` at `:129`); both land in
# `Bridge::Client#read_gem_spec`. The client memoizes the answer per path until
# the file's size or mtime changes.
#
# These cases spawn the real bridge (`assets/bridge/server.rb`) with `RUBYOPT`
# pointing at `spec/fixtures/bridge/gem_read_probe.rb`, which counts
# `Gem::Package#verify` and `File.open("*.gem")` inside that process -- one
# `verify` per `op_read_gem_spec` RPC, so the tally is the RPC count. No mocks.
private T430_PROBE     = File.expand_path("fixtures/bridge/gem_read_probe.rb", __DIR__)
private T430_SERVER    = File.expand_path("../assets/bridge/server.rb", __DIR__)
private T430_PLAIN_GEM = File.expand_path(
  "../fixtures/differential/install-local-vendor-cache/extra/vendor/cache/plain-gem-0.2.0.gem",
  __DIR__
)
private T430_EXT_GEM = File.expand_path(
  "../fixtures/differential/install-ext-jobs/extra/vendor/cache/ext-jobs-demo-1.0.0.gem",
  __DIR__
)
private T430_OTHER_GEM = File.expand_path("../fixtures/gem-index/gems/json_pure-2.6.0.gem", __DIR__)

private def t430_ruby_available? : Bool
  Process.run("ruby -v", shell: true).success?
rescue
  false
end

private def t430_with_probe(log_path : String, & : Celerite::Bridge::Client ->)
  old_rubyopt = ENV["RUBYOPT"]?
  old_log = ENV["CELERITE_GEM_READ_LOG"]?
  ENV["RUBYOPT"] = "-r#{T430_PROBE}"
  ENV["CELERITE_GEM_READ_LOG"] = log_path
  client = Celerite::Bridge::Client.new(server_path: T430_SERVER)
  begin
    yield client
  ensure
    client.close
    old_rubyopt ? (ENV["RUBYOPT"] = old_rubyopt) : ENV.delete("RUBYOPT")
    old_log ? (ENV["CELERITE_GEM_READ_LOG"] = old_log) : ENV.delete("CELERITE_GEM_READ_LOG")
  end
end

private def t430_reads(log_path : String, gem_file : String) : Hash(String, Int32)
  counts = {"open" => 0, "verify" => 0}
  return counts unless File.exists?(log_path)
  File.read_lines(log_path).each do |line|
    next if line.empty?
    event = JSON.parse(line)
    next unless event["path"].as_s == gem_file
    kind = event["kind"].as_s
    counts[kind] = counts[kind] + 1 if counts.has_key?(kind)
  end
  counts
end

# The fixture `.gem` files are read-only inputs for every other spec; each case
# works on a private copy so it may rewrite or re-stamp it.
private def t430_copy(source : String, destination : String) : String
  FileUtils.cp(source, destination)
  destination
end

describe "task-430 read_gem_spec memoization (M9 L177 S4)" do
  it "serves a repeated read of the same package with a single RPC" do
    pending! "ruby not available" unless t430_ruby_available?
    dir = File.tempname("m9-l177-s4-repeat", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t430_copy(T430_PLAIN_GEM, File.join(dir, "plain-gem-0.2.0.gem"))
      log = File.join(dir, "reads.log")

      first = nil
      second = nil
      t430_with_probe(log) do |client|
        first = client.read_gem_spec(gem_file)
        second = client.read_gem_spec(gem_file)
      end

      first.not_nil!["name"].as_s.should eq("plain-gem")
      # A cache hit returns the same value, not a re-parse of a changed file.
      second.not_nil!.to_json.should eq(first.not_nil!.to_json)

      reads = t430_reads(log, gem_file)
      reads["verify"].should eq(1), "repeated read issued #{reads["verify"]} package verifies: #{reads.inspect}"
      reads["open"].should eq(1), "repeated read opened the package #{reads["open"]} times: #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "re-reads after the package content changes (size differs)" do
    pending! "ruby not available" unless t430_ruby_available?
    dir = File.tempname("m9-l177-s4-rewrite", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t430_copy(T430_PLAIN_GEM, File.join(dir, "package.gem"))
      log = File.join(dir, "reads.log")
      plain_size = File.info(gem_file).size
      other_size = File.info(T430_OTHER_GEM).size
      plain_size.should_not eq(other_size), "fixture sizes must differ for this case"

      first_name = nil
      second_name = nil
      t430_with_probe(log) do |client|
        first_name = client.read_gem_spec(gem_file)["name"].as_s
        # Same path, different package: an install refreshing `vendor/cache`
        # in place must observe the new file, not the cached answer.
        FileUtils.cp(T430_OTHER_GEM, gem_file)
        second_name = client.read_gem_spec(gem_file)["name"].as_s
      end

      first_name.should eq("plain-gem")
      second_name.should eq("json_pure")

      reads = t430_reads(log, gem_file)
      reads["verify"].should eq(2), "expected one read per content, got #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "re-reads after the mtime changes even when the bytes are identical" do
    pending! "ruby not available" unless t430_ruby_available?
    dir = File.tempname("m9-l177-s4-mtime", "spec")
    Dir.mkdir_p(dir)
    begin
      gem_file = t430_copy(T430_PLAIN_GEM, File.join(dir, "plain-gem-0.2.0.gem"))
      log = File.join(dir, "reads.log")

      t430_with_probe(log) do |client|
        client.read_gem_spec(gem_file)["name"].as_s.should eq("plain-gem")
        stamp = File.info(gem_file).modification_time
        File.utime(stamp, stamp + 5.seconds, gem_file)
        # Same bytes, newer mtime: the cache key has to notice the stamp.
        client.read_gem_spec(gem_file)["name"].as_s.should eq("plain-gem")
      end

      reads = t430_reads(log, gem_file)
      reads["verify"].should eq(2), "mtime change did not invalidate the cache: #{reads.inspect}"
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps different packages in separate entries, one read each" do
    pending! "ruby not available" unless t430_ruby_available?
    dir = File.tempname("m9-l177-s4-distinct", "spec")
    Dir.mkdir_p(dir)
    begin
      plain = t430_copy(T430_PLAIN_GEM, File.join(dir, "plain-gem-0.2.0.gem"))
      ext = t430_copy(T430_EXT_GEM, File.join(dir, "ext-jobs-demo-1.0.0.gem"))
      log = File.join(dir, "reads.log")

      t430_with_probe(log) do |client|
        client.read_gem_spec(plain)["name"].as_s.should eq("plain-gem")
        client.read_gem_spec(ext)["name"].as_s.should eq("ext-jobs-demo")
        # Re-reading both must not issue further RPCs.
        client.read_gem_spec(plain)["name"].as_s.should eq("plain-gem")
        client.read_gem_spec(ext)["name"].as_s.should eq("ext-jobs-demo")
      end

      t430_reads(log, plain)["verify"].should eq(1), "plain package read more than once"
      t430_reads(log, ext)["verify"].should eq(1), "extension package read more than once"
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
