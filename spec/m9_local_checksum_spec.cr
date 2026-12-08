require "./spec_helper"

# task-483 (L181): `celerite install --local` must verify a `vendor/cache`
# package against the lockfile CHECKSUMS before unpacking it. The reference
# hashes the package it is about to install and registers that digest against
# the lock entry (`source/rubygems.rb:213-214`,
# `rubygems_gem_installer.rb:159-161`), raising
# `Bundler::ChecksumMismatchError` (status 37) when they disagree
# (`checksum.rb:238-255`, `errors.rb:56-92`) -- so a tampered same-version
# repackage is never installed. These examples pin that end to end and keep a
# lock without CHECKSUMS on its old (accepting) path.

private def local_checksum_fixture : String
  File.expand_path("../fixtures/vendor-cache/plain-gem-0.2.0.gem", __DIR__)
end

private def local_checksum_remote : String
  file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
end

private def local_checksum_bridge(&)
  previous = ENV["CELERITE_BRIDGE_SERVER"]?
  ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
  yield
ensure
  if previous
    ENV["CELERITE_BRIDGE_SERVER"] = previous
  else
    ENV.delete("CELERITE_BRIDGE_SERVER")
  end
end

# Same isolation as `spec/m7_vendor_cache_spec.cr`: the install target and the
# Ruby side must not see the developer machine's gem home.
private def with_local_checksum_env(project : String, &)
  gem_home = File.join(project, "gemhome")
  Dir.mkdir_p(gem_home)
  names = ["HOME", "USERPROFILE", "GEM_HOME", "GEM_PATH", "BUNDLE_PATH"]
  previous = names.to_h { |name| {name, ENV[name]?} }
  ENV["HOME"] = project
  ENV["USERPROFILE"] = project
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = "#{gem_home};#{local_checksum_ruby_gem_dir}"
  ENV["BUNDLE_PATH"] = File.join(project, "bundle")
  begin
    yield
  ensure
    previous.each do |name, value|
      if value
        ENV[name] = value
      else
        ENV.delete(name)
      end
    end
  end
end

private def local_checksum_ruby_gem_dir : String
  output = IO::Memory.new
  Process.run("ruby", ["-e", "print Gem.default_dir"], output: output)
  output.to_s
end

private def local_checksum_abi : String
  output = IO::Memory.new
  Process.run("ruby", ["-e", "print Gem.ruby_api_version"], output: output)
  output.to_s
end

private def local_checksum_gemfile(remote : String) : String
  "source \"#{remote}\"\n\ngem \"plain-gem\"\n"
end

# `digest` nil leaves the CHECKSUMS section out entirely (the negative control
# for locks written before checksums were recorded).
private def local_checksum_lock(remote : String, digest : String?) : String
  lines = [
    "GEM",
    "  remote: #{remote}/",
    "  specs:",
    "    plain-gem (0.2.0)",
    "",
    "PLATFORMS",
    "  ruby",
    "",
    "DEPENDENCIES",
    "  plain-gem",
  ]
  if digest
    lines << ""
    lines << "CHECKSUMS"
    lines << "  plain-gem (0.2.0) sha256=#{digest}"
  end
  lines << ""
  lines << "BUNDLED WITH"
  lines << "   4.0.24"
  lines << ""
  lines.join("\n")
end

private def local_checksum_spec_path(dir : String) : String
  File.join(dir, "bundle", "ruby", local_checksum_abi, "specifications", "plain-gem-0.2.0.gemspec")
end

describe "M9 task-483 vendor/cache lockfile CHECKSUMS" do
  it "rejects a package that does not match the lock CHECKSUMS" do
    digest = Celerite::Checksum.file_sha256_hex(local_checksum_fixture)
    tampered = File.read(local_checksum_fixture) + "TAMPERED"
    tampered_digest = Digest::SHA256.hexdigest(tampered)
    lock = local_checksum_lock(local_checksum_remote, digest)
    line = lock.lines.index { |entry| entry.starts_with?("  plain-gem (0.2.0) sha256=") }.not_nil! + 1

    local_checksum_bridge do
      with_project({
        "Gemfile"                          => local_checksum_gemfile(local_checksum_remote),
        "Gemfile.lock"                     => lock,
        "vendor/cache/plain-gem-0.2.0.gem" => tampered,
      }) do |dir|
        with_local_checksum_env(dir) do
          code, _output, errors = run_cli(["install", "--local"])

          code.should eq(37)
          errors.should contain("Bundler found mismatched checksums. This is a potential security risk.")
          errors.should contain("sha256=#{digest}")
          errors.should contain("sha256=#{tampered_digest}")
          errors.should contain("from the lockfile CHECKSUMS at Gemfile.lock:#{line}:21")
          errors.should contain("disable_checksum_validation")
          File.file?(local_checksum_spec_path(dir)).should be_false
        end
      end
    end
  end

  it "installs a package that matches the lock CHECKSUMS" do
    digest = Celerite::Checksum.file_sha256_hex(local_checksum_fixture)
    lock = local_checksum_lock(local_checksum_remote, digest)

    local_checksum_bridge do
      with_project({
        "Gemfile"                          => local_checksum_gemfile(local_checksum_remote),
        "Gemfile.lock"                     => lock,
        "vendor/cache/plain-gem-0.2.0.gem" => File.read(local_checksum_fixture),
      }) do |dir|
        with_local_checksum_env(dir) do
          code, output, errors = run_cli(["install", "--local"])

          code.should eq(0)
          output.should contain("Installing plain-gem 0.2.0")
          errors.should be_empty
          File.file?(local_checksum_spec_path(dir)).should be_true
        end
      end
    end
  end

  it "keeps accepting a lock without CHECKSUMS" do
    lock = local_checksum_lock(local_checksum_remote, nil)

    local_checksum_bridge do
      with_project({
        "Gemfile"                          => local_checksum_gemfile(local_checksum_remote),
        "Gemfile.lock"                     => lock,
        "vendor/cache/plain-gem-0.2.0.gem" => File.read(local_checksum_fixture),
      }) do |dir|
        with_local_checksum_env(dir) do
          code, output, _errors = run_cli(["install", "--local"])

          code.should eq(0)
          output.should contain("Installing plain-gem 0.2.0")
          File.file?(local_checksum_spec_path(dir)).should be_true
        end
      end
    end
  end

  # task-628: a warm bundle (nothing left to install) whose `vendor/cache`
  # package was modified in place. `refresh_app_cache` used to copy the
  # install tree's package over it and exit 0; the reference exits 37 and
  # leaves the bytes alone.
  it "task-628 rejects a tampered warm vendor/cache and leaves it untouched" do
    digest = Celerite::Checksum.file_sha256_hex(local_checksum_fixture)
    lock = local_checksum_lock(local_checksum_remote, digest)
    tampered = File.read(local_checksum_fixture) + "TAMPERED"
    tampered_digest = Digest::SHA256.hexdigest(tampered)

    local_checksum_bridge do
      with_project({
        "Gemfile"                          => local_checksum_gemfile(local_checksum_remote),
        "Gemfile.lock"                     => lock,
        "vendor/cache/plain-gem-0.2.0.gem" => File.read(local_checksum_fixture),
      }) do |dir|
        with_local_checksum_env(dir) do
          code, _output, _errors = run_cli(["install", "--local"])
          code.should eq(0)

          cache_path = File.join(dir, "vendor", "cache", "plain-gem-0.2.0.gem")
          File.write(cache_path, tampered)

          code, _output, errors = run_cli(["install", "--local"])

          code.should eq(37)
          errors.should contain("Bundler found mismatched checksums. This is a potential security risk.")
          errors.should contain("sha256=#{digest}")
          errors.should contain("sha256=#{tampered_digest}")
          File.read(cache_path).should eq(tampered)
        end
      end
    end
  end

  it "task-628 rejects a tampered warm vendor/cache with the fast path disabled" do
    digest = Celerite::Checksum.file_sha256_hex(local_checksum_fixture)
    lock = local_checksum_lock(local_checksum_remote, digest)
    tampered = File.read(local_checksum_fixture) + "TAMPERED"
    tampered_digest = Digest::SHA256.hexdigest(tampered)

    local_checksum_bridge do
      with_project({
        "Gemfile"                          => local_checksum_gemfile(local_checksum_remote),
        "Gemfile.lock"                     => lock,
        "vendor/cache/plain-gem-0.2.0.gem" => File.read(local_checksum_fixture),
      }) do |dir|
        with_local_checksum_env(dir) do
          code, _output, _errors = run_cli(["install", "--local"])
          code.should eq(0)

          cache_path = File.join(dir, "vendor", "cache", "plain-gem-0.2.0.gem")
          File.write(cache_path, tampered)
          previous = ENV["CELERITE_FAST_PATH"]?
          ENV["CELERITE_FAST_PATH"] = "0"
          begin
            code, _output, errors = run_cli(["install", "--local"])
            code.should eq(37)
            errors.should contain("Bundler found mismatched checksums. This is a potential security risk.")
            errors.should contain("sha256=#{digest}")
            errors.should contain("sha256=#{tampered_digest}")
            File.read(cache_path).should eq(tampered)
          ensure
            if previous
              ENV["CELERITE_FAST_PATH"] = previous
            else
              ENV.delete("CELERITE_FAST_PATH")
            end
          end
        end
      end
    end
  end
end
