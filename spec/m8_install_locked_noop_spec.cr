require "./spec_helper"
require "http/server"
require "../src/celerite/cli/commands"

# A lock may contain variants for several platforms. A bare rerun after the
# local variant is installed must not turn the uninstalled foreign rows into
# remote compatibility or stale probes (`definition.rb:190-203`).
private def locked_noop_abi : String
  output = IO::Memory.new
  Process.run("ruby", ["-e", "print Gem.ruby_api_version"], output: output)
  output.to_s
end

private def locked_noop_lock(remote : String, local : String, foreign : String) : String
  checksum = "6a877929ba9d4fa0808ccc38656d1b15d138b2aa0aa32037ee05abea13427ace"
  <<-LOCK
  GEM
    remote: #{remote}/
    specs:
      json_pure (2.8.1-#{foreign})
      json_pure (2.8.1-#{local})

  PLATFORMS
    #{foreign}
    #{local}

  DEPENDENCIES
    json_pure (= 2.8.1)

  CHECKSUMS
    json_pure (2.8.1-#{foreign}) sha256=#{checksum}
    json_pure (2.8.1-#{local}) sha256=#{checksum}

  BUNDLED WITH
     4.0.24
  LOCK
end

describe "bare install with a multi-platform lock" do
  it "does not probe the remote or rewrite the lock when only the local variant is installed" do
    pending! "ruby not available" unless ruby_available?
    hits = Atomic(Int32).new(0)
    server = HTTP::Server.new do |context|
      hits.add(1)
      context.response.status_code = 404
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    begin
      remote = "http://127.0.0.1:#{address.port}"
      local = Celerite::Gem::Platform.local.to_s
      foreign = if local.includes?("linux")
                  local.includes?("musl") ? "x64-mingw-ucrt" : "x86_64-linux-musl"
                else
                  "x86_64-linux-gnu"
                end
      lock = locked_noop_lock(remote, local, foreign)

      with_project({
        "Gemfile"      => %(source "#{remote}"\n\ngem "json_pure", "2.8.1"\n),
        "Gemfile.lock" => lock,
      }) do |dir|
        gem_root = File.join(dir, "bundle", "ruby", locked_noop_abi)
        full_name = "json_pure-2.8.1-#{local}"
        Dir.mkdir_p(File.join(gem_root, "specifications"))
        Dir.mkdir_p(File.join(gem_root, "gems", full_name))
        File.write(File.join(gem_root, "specifications", "#{full_name}.gemspec"), "Gem::Specification.new\n")

        values = {
          "BUNDLE_PATH"                      => File.join(dir, "bundle"),
          "BUNDLE_APP_CONFIG"                => File.join(dir, ".bundle"),
          "CELERITE_BRIDGE_SERVER"           => File.expand_path("../assets/bridge/server.rb", __DIR__),
          "CELERITE_PROFILE_BUNDLER_VERSION" => "4.0.24",
        }
        previous = {} of String => String?
        values.each do |key, value|
          previous[key] = ENV[key]?
          ENV[key] = value
        end
        begin
          code, stdout, stderr = Dir.cd(dir) { run_cli(["install"]) }
          code.should eq(0), "stdout=#{stdout}\nstderr=#{stderr}"
          stdout.should_not contain("Fetching")
          stdout.should_not contain("Resolving")
          stdout.should_not contain("Installing")
          stderr.should eq("")
          File.read(File.join(dir, "Gemfile.lock")).should eq(lock)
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
      hits.get.should eq(0)
    ensure
      server.close
    end
  end
end
