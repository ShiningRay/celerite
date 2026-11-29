require "./spec_helper"

private RELEASE_DATE_INDEX = File.expand_path("../fixtures/gem-index", __DIR__)
private BUNDLER_272_LIB    = "C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib"

private def release_date_gemfile(index : String) : String
  "source \"#{file_source_url(index)}\"\n\ngem \"json_pure\", \"2.6.0\"\n"
end

private def with_release_date_env(project : String, profile : String = "4.0.24", &) : Nil
  gem_home = File.join(project, "gemhome")
  Dir.mkdir_p(gem_home)
  names = [
    "HOME", "USERPROFILE", "GEM_HOME", "GEM_PATH", "BUNDLE_PATH",
    "BUNDLE_APP_CONFIG", "BUNDLE_USER_CONFIG", "BUNDLE_USER_CACHE",
    "BUNDLE_USER_PLUGIN", "CELERITE_BRIDGE_SERVER",
    "CELERITE_PROFILE_BUNDLER_VERSION", "CELERITE_REFERENCE_BUNDLER_VERSION",
    "CELERITE_REFERENCE_BUNDLER_LIB", "SOURCE_DATE_EPOCH",
  ]
  previous = names.to_h { |name| {name, ENV[name]?} }
  names.each { |name| ENV.delete(name) }
  begin
    ENV["HOME"] = project
    ENV["USERPROFILE"] = project
    ENV["GEM_HOME"] = gem_home
    ENV["GEM_PATH"] = gem_home
    ENV["BUNDLE_PATH"] = File.join(project, "bundle")
    ENV["BUNDLE_APP_CONFIG"] = File.join(project, ".bundle")
    ENV["BUNDLE_USER_CONFIG"] = File.join(project, "home-config")
    ENV["BUNDLE_USER_CACHE"] = File.join(project, "home-cache")
    ENV["BUNDLE_USER_PLUGIN"] = File.join(project, "home-plugin")
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
    ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = profile
    ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = profile
    if profile == "2.7.2"
      ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = BUNDLER_272_LIB
    end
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

private def rebuild_latest_with_default_epoch(index : String) : Nil
  source = File.join(index, "gems", "json_pure-2.8.1.gem")
  output = File.join(index, "default-epoch-build")
  Dir.mkdir_p(output)
  script = <<-'RUBY'
require "rubygems/package"
source = ARGV.fetch(0)
output = ARGV.fetch(1)
spec = Gem::Package.new(source).spec
spec.date = Time.at(Gem::DEFAULT_SOURCE_DATE_EPOCH).utc
spec.files = []
spec.test_files = []
spec.extra_rdoc_files = []
spec.extensions = []
spec.executables = []
Dir.chdir(output) { Gem::Package.build(spec) }
RUBY
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run("ruby", ["-e", script, source, output], output: stdout, error: stderr)
  status.success?.should be_true, "failed to build default-epoch fixture: #{stderr.to_s}"

  built = File.join(output, "json_pure-2.8.1.gem")
  FileUtils.cp(built, source)
  checksum = "0x" + Base64.strict_encode(Digest::SHA256.digest(File.read(source)))
  info_path = File.join(index, "info", "json_pure")
  info = File.read(info_path)
  latest = info.lines(chomp: true).find { |line| line.starts_with?("2.8.1 |checksum:") }.not_nil!
  old_checksum = latest.split("checksum:", 2)[1].split(",", 2)[0]
  File.write(info_path, info.sub(old_checksum, checksum))
end

describe "bundle outdated release date" do
  it "shows the latest release date when current and latest checksums differ" do
    pending! "ruby not available" unless ruby_available?
    with_project({"Gemfile" => release_date_gemfile(RELEASE_DATE_INDEX)}) do |dir|
      with_release_date_env(dir) do
        install_code, _, _ = run_cli(["install"])
        install_code.should eq(0)

        code, out, err = run_cli(["outdated", "json_pure"])
        code.should eq(1)
        err.should be_empty
        out.should contain("Release Date")
        row = out.lines(chomp: true).find { |line| line.starts_with?("json_pure") }.not_nil!
        row.should match(/\d{4}-\d{2}-\d{2}$/)

        code, out, _ = run_cli(["outdated", "--parseable", "json_pure"])
        code.should eq(1)
        out.should contain(", released ")
      end
    end
  end

  it "leaves the release date empty for Gem::DEFAULT_SOURCE_DATE_EPOCH" do
    pending! "ruby not available" unless ruby_available?
    with_project({"Gemfile" => ""}) do |dir|
      index = File.join(dir, "index")
      FileUtils.cp_r(RELEASE_DATE_INDEX, index)
      File.write(File.join(dir, "Gemfile"), release_date_gemfile(index))
      rebuild_latest_with_default_epoch(index)

      with_release_date_env(dir) do
        install_code, _, _ = run_cli(["install"])
        install_code.should eq(0)

        code, out, err = run_cli(["outdated", "json_pure"])
        code.should eq(1)
        err.should be_empty
        out.should contain("Release Date")
        row = out.lines(chomp: true).find { |line| line.starts_with?("json_pure") }.not_nil!
        row.should_not match(/\d{4}-\d{2}-\d{2}$/)

        code, out, _ = run_cli(["outdated", "--parseable", "json_pure"])
        code.should eq(1)
        out.should_not contain(", released ")
      end
    end
  end

  it "keeps the five-column output under Bundler 2.7.2" do
    pending! "ruby not available" unless ruby_available?
    pending! "bundler 2.7.2 reference not available" unless File.directory?(BUNDLER_272_LIB)
    with_project({"Gemfile" => release_date_gemfile(RELEASE_DATE_INDEX)}) do |dir|
      with_release_date_env(dir, "2.7.2") do
        install_code, _, _ = run_cli(["install"])
        install_code.should eq(0)

        code, out, err = run_cli(["outdated", "json_pure"])
        code.should eq(1)
        err.should be_empty
        out.should_not contain("Release Date")
        header = out.lines(chomp: true).find { |line| line.starts_with?("Gem") }.not_nil!
        header.split(/\s{2,}/).size.should eq(5)

        code, out, _ = run_cli(["outdated", "--parseable", "json_pure"])
        code.should eq(1)
        out.should_not contain(", released ")
      end
    end
  end
end
