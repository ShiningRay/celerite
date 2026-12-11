require "./spec_helper"

# The legacy fixture carries demo 1.0.0/1.0.1/1.1.0/2.0.0 and nothing else, so
# the lock is the only place a promotion ceiling can come from. The reference
# (Bundler 4.0.24, `--full-index --update demo`) picks 1.0.1 for `--patch` and
# 1.1.0 for `--minor`; the legacy tuples used to bypass `promoted_out?` and
# resolved 2.0.0 for both (task-595 D2, fixed in task-598).
# Note `__DIR__` is the `spec` directory itself, so the fixture path has no
# extra `..` (unlike the http helpers, which expand from a nested file path).
private def legacy_promotion_index_url : String
  file_source_url(File.join(__DIR__, "fixtures", "gem-index-legacy-promotion"))
end

private def legacy_promotion_files : Hash(String, String)
  {
    "Gemfile"      => %(source "#{legacy_promotion_index_url}"\n\ngem "demo"\n),
    "Gemfile.lock" => <<-LOCK,
      GEM
        remote: #{legacy_promotion_index_url}/
        specs:
          demo (1.0.0)

      PLATFORMS
        #{host_lock_platform}

      DEPENDENCIES
        demo

      BUNDLED WITH
         4.0.24
      LOCK
  }
end

private def with_legacy_promotion_env(dir : String, &) : Nil
  keys = {"HOME", "USERPROFILE", "BUNDLE_APP_CONFIG", "BUNDLE_PATH", "CELERITE_BRIDGE_SERVER", "CELERITE_PROFILE_BUNDLER_VERSION"}
  saved = keys.map { |key| {key, ENV[key]?} }.to_h
  begin
    home = File.join(dir, "home")
    Dir.mkdir_p(File.join(home, "cfg"))
    ENV["HOME"] = home
    ENV["USERPROFILE"] = home
    ENV["BUNDLE_APP_CONFIG"] = File.join(home, "cfg")
    ENV["BUNDLE_PATH"] = File.join(home, "bundle")
    ENV["CELERITE_BRIDGE_SERVER"] = File.join(File.expand_path("..", __DIR__), "assets", "bridge", "server.rb")
    ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = "4.0.24"
    yield
  ensure
    saved.each do |key, value|
      if value.nil?
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
  end
end

describe "legacy index version promotion" do
  it "keeps a patch-level gem on its patch line under --full-index --patch" do
    with_project(legacy_promotion_files) do |dir|
      with_legacy_promotion_env(dir) do
        code, out, err = run_cli(["lock", "--full-index", "--update", "demo", "--patch"])
        code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}"
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain("demo (1.0.1)")
        lock.should_not contain("demo (2.0.0)")
        lock.should_not contain("demo (1.1.0)")
      end
    end
  end

  it "keeps a minor-level gem on its minor line under --full-index --minor" do
    with_project(legacy_promotion_files) do |dir|
      with_legacy_promotion_env(dir) do
        code, out, err = run_cli(["lock", "--full-index", "--update", "demo", "--minor"])
        code.should eq(0), "stdout:\n#{out}\nstderr:\n#{err}"
        lock = File.read(File.join(dir, "Gemfile.lock"))
        lock.should contain("demo (1.1.0)")
        lock.should_not contain("demo (2.0.0)")
      end
    end
  end
end
