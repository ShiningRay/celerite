require "./spec_helper"
require "file_utils"
require "random/secure"

# Task-493 S-A: `install` must mint the fast-path RuntimeRecord after a
# successful Ruby-path install, and the next no-op `install` (including
# `install --local`) must hit it. Every case runs the real binary in a throwaway
# project with an offline `file://` index; no Ruby is started on a hit
# (`bridge: procs=0`), and a tampered `vendor/cache` package must still fail
# instead of being masked by a cached record.
private MINT_INDEX  = file_source_url(File.expand_path("../fixtures/gem-index", __DIR__))
private MINT_BINARY = CeleriteSpec.binary_path
private MINT_RECORD = "celerite-fast-path/3"

private def mint_bin : String
  ENV["CELERITE_TEST_BINARY"]? || MINT_BINARY
end

private def mint_run(dir : String, args : Array(String), env : Hash(String, String)) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(mint_bin, args, chdir: dir, env: env, output: out_io, error: err_io)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

private def mint_path : String
  {% if flag?(:win32) %}
    "C:\\Ruby40-x64\\bin;" + (ENV["PATH"]? || "")
  {% else %}
    ENV["PATH"]? || ""
  {% end %}
end

private def mint_env(home : String, cache : String, switches : Bool) : Hash(String, String)
  env = {
    "HOME"                               => home,
    "USERPROFILE"                        => home,
    "BUNDLE_PATH"                        => File.join(home, "bundle"),
    "TMPDIR"                             => File.join(home, "tmp"),
    "TMP"                                => File.join(home, "tmp"),
    "TEMP"                               => File.join(home, "tmp"),
    "CELERITE_CACHE_DIR"                 => cache,
    "CELERITE_BRIDGE_STATS"              => "1",
    "CELERITE_BRIDGE_SERVER"             => File.expand_path("../assets/bridge/server.rb", __DIR__),
    "CELERITE_PROFILE_BUNDLER_VERSION"   => "4.0.24",
    "CELERITE_REFERENCE_BUNDLER_VERSION" => "4.0.24",
    "CELERITE_REFERENCE_BUNDLER_LIB"     => reference_bundler_lib_path("4.0.24") ||
                                        File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__),
    "PATH" => mint_path,
  } of String => String
  env["CELERITE_EVAL_CACHE"] = switches ? "1" : "0"
  env["CELERITE_FAST_PATH"] = switches ? "1" : "0"
  env["CELERITE_FAST_PATH_DEBUG"] = switches ? "1" : "0"
  env
end

private def mint_project : {String, String}
  root = File.expand_path("../.tmp-mint-#{Random::Secure.hex(8)}", __DIR__)
  Dir.mkdir_p(File.join(root, "bundle"))
  Dir.mkdir_p(File.join(root, "tmp"))
  File.write(File.join(root, "Gemfile"), %(source "#{MINT_INDEX}"\n\neval_gemfile "extra.rb"\n))
  File.write(File.join(root, "extra.rb"), %(gem "json_pure"\n))
  {root, File.join(root, "cache")}
end

# Dir.glob only expands `**` when the pattern uses `/` as separator; File.join
# yields `\` on Windows, so normalize before globbing.
private def mint_glob(path : String, pattern : String) : Array(String)
  Dir.glob(path.gsub('\\', '/') + pattern)
rescue
  [] of String
end

private def mint_records(cache : String) : Array(String)
  mint_glob(File.join(cache, "fast-path", "v2"), "/**/*.json").select do |path|
    File.read(path).includes?(MINT_RECORD)
  end
rescue
  [] of String
end

private def mint_pending! : Nil
  pending!("no celerite binary at #{mint_bin}")
end

describe "install fast-path mint" do
  it "mints a RuntimeRecord and hits it on the next install --local" do
    mint_pending! unless File.file?(mint_bin)
    project, cache = mint_project
    begin
      env = mint_env(project, cache, switches: true)

      first, out1, _ = mint_run(project, ["install"], env)
      first.should eq(0)
      out1.should contain("Bundle complete!")
      mint_records(cache).should_not be_empty

      second, out2, err2 = mint_run(project, ["install", "--local"], env)
      second.should eq(0)
      err2.should contain("fast-path: install hit (digest=")
      err2.should contain("bridge: procs=0")
      out2.should contain("Bundle complete!")
    ensure
      FileUtils.rm_rf(project)
    end
  end

  it "writes no record when both switches are off" do
    mint_pending! unless File.file?(mint_bin)
    project, cache = mint_project
    begin
      env = mint_env(project, cache, switches: false)

      first, _, _ = mint_run(project, ["install"], env)
      first.should eq(0)
      second, _, err2 = mint_run(project, ["install"], env)
      second.should eq(0)
      err2.should_not contain("fast-path:")
      Dir.exists?(File.join(cache, "fast-path")).should be_false
      mint_records(cache).should be_empty
    ensure
      FileUtils.rm_rf(project)
    end
  end

  it "mints and hits when the Gemfile is CRLF" do
    mint_pending! unless File.file?(mint_bin)
    project, cache = mint_project
    begin
      gemfile = File.join(project, "Gemfile")
      File.write(gemfile, File.read(gemfile).gsub("\n", "\r\n"))
      env = mint_env(project, cache, switches: true)

      first, _, _ = mint_run(project, ["install"], env)
      first.should eq(0)
      mint_records(cache).should_not be_empty

      second, out2, err2 = mint_run(project, ["install", "--local"], env)
      second.should eq(0)
      err2.should contain("fast-path: install hit (digest=")
      err2.should contain("bridge: procs=0")
      out2.should contain("Bundle complete!")
    ensure
      FileUtils.rm_rf(project)
    end
  end

  it "hits when vendor/cache holds every locked package with its locked digest" do
    mint_pending! unless File.file?(mint_bin)
    project, cache = mint_project
    begin
      env = mint_env(project, cache, switches: true)
      first, _, _ = mint_run(project, ["install"], env)
      first.should eq(0)
      mint_records(cache).should_not be_empty

      index = Celerite::FileURL.directory(MINT_INDEX)
      gems = mint_glob(File.join(index, "gems"), "/*.gem").sort
      gems.should_not be_empty
      vendored = File.join(project, "vendor", "cache")
      FileUtils.mkdir_p(vendored)
      gems.each { |gem| FileUtils.cp(gem, File.join(vendored, File.basename(gem))) }

      # task-496: a complete, checksum-matching vendor cache no longer forces
      # `miss (app-cache)`; the no-op install hits without starting Ruby.
      second, out2, err2 = mint_run(project, ["install", "--local"], env)
      second.should eq(0)
      err2.should contain("fast-path: install hit (digest=")
      err2.should contain("bridge: procs=0")
      out2.should contain("Bundle complete!")
    ensure
      FileUtils.rm_rf(project)
    end
  end

  it "does not mask a tampered vendor/cache package" do
    mint_pending! unless File.file?(mint_bin)
    project, cache = mint_project
    begin
      env = mint_env(project, cache, switches: true)

      first, _, _ = mint_run(project, ["install"], env)
      first.should eq(0)
      mint_records(cache).should_not be_empty

      index = Celerite::FileURL.directory(MINT_INDEX)
      gem = mint_glob(File.join(index, "gems"), "/json_pure-*.gem").sort.last?
      pending!("no json_pure fixture gem") if gem.nil?
      FileUtils.mkdir_p(File.join(project, "vendor", "cache"))
      File.write(File.join(project, "vendor", "cache", File.basename(gem)), File.read(gem) + "\0")
      # The tampered package only gets read when the gem is not already
      # installed, so drop the installed tree and keep the lockfile.
      FileUtils.rm_rf(File.join(project, "bundle"))

      status, _, err = mint_run(project, ["install", "--local"], env)
      # The cache guard refuses the hit by name, then the Ruby path still runs
      # the task-483 checksum gate and exits 37 instead of installing.
      status.should eq(37)
      err.should contain("fast-path: install miss (app-cache:sha256:")
      err.should_not contain("fast-path: install hit (digest=")
      err.should contain("Bundler found mismatched checksums")
    ensure
      FileUtils.rm_rf(project)
    end
  end
end
