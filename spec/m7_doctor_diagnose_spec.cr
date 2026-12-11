require "./spec_helper"

# M7: `bundle doctor` is a Thor subcommand class (`cli/doctor.rb:6-20`,
# `cli.rb:589-602`, `:669-671`). `diagnose` is the default subcommand; a
# subcommand `--help` becomes `bundle help doctor <sub>` and is rejected as an
# argument; unknown options are leftover arguments of `diagnose`.
def doctor_spec_gemspec(name : String, version : String) : String
  <<-SPEC
    Gem::Specification.new do |s|
      s.name = "#{name}"
      s.version = "#{version}"
      s.summary = "fixture"
      s.authors = ["Celerite"]
      s.files = ["lib/#{name}.rb"]
    end
    SPEC
end

# `fixtures/differential/doctor-broken-bundle/`: a path-source gem whose
# `lib/probe.bundle` is not a loadable dynamic library. The fixture also ships
# a dangling symlink under `extra/bundle/dangling` for the reference run;
# `with_project` cannot write symlinks, so the dangling-link example recreates
# it with `File.symlink` and skips where the host forbids that.
def broken_extension_name : String
  # A native extension is only attempted for the platform's extension suffix;
  # a `probe.bundle` file is invisible to `require` on Linux/macOS.
  {% if flag?(:win32) %}
    "probe.bundle"
  {% else %}
    "probe.so"
  {% end %}
end

def broken_bundle_project(index_url : String) : Hash(String, String)
  fixture = File.expand_path("../fixtures/differential/doctor-broken-bundle", __DIR__)
  # The gemspec lists only `lib/probe.bundle`; doctor inspects the extension
  # files the spec declares, so the platform's suffix must be in that list.
  gemspec = File.read(File.join(fixture, "extra/probe/probe.gemspec"))
    .gsub("lib/probe.bundle", "lib/#{broken_extension_name}")
  {
    "Gemfile"                            => %(source "#{index_url}"\n\ngem "probe", path: "probe"\n),
    ".bundle/config"                     => %(---\nBUNDLE_PATH: "vendor/bundle"\n),
    "probe/probe.gemspec"                => gemspec,
    "probe/lib/probe.rb"                 => File.read(File.join(fixture, "extra/probe/lib/probe.rb")),
    "probe/lib/#{broken_extension_name}" => File.read(File.join(fixture, "extra/probe/lib/probe.bundle")),
  }
end

# Runs the block with `THOR_COLUMNS` pinned; Thor's terminal width (used by
# Bundler's `word_wrap`) and Celerite's `CLI.terminal_width` read it.
def with_thor_columns(columns : Int32, &)
  previous = ENV["THOR_COLUMNS"]?
  ENV["THOR_COLUMNS"] = columns.to_s
  begin
    yield
  ensure
    if previous
      ENV["THOR_COLUMNS"] = previous
    else
      ENV.delete("THOR_COLUMNS")
    end
  end
end

# Runs the block with an isolated RubyGems environment: `bundle exec` sets
# GEM_PATH to the bundle directory, which hides Ruby's bundled `fiddle` gem
# even though the library still ships inside the interpreter.
def with_bridge_gem_isolation(&)
  keys = {"GEM_HOME", "GEM_PATH", "RUBYOPT"}
  previous = keys.map { |key| {key, ENV[key]?} }
  empty = File.tempname("celerite-spec", "gems")
  Dir.mkdir_p(empty)
  ENV["GEM_HOME"] = empty
  ENV["GEM_PATH"] = empty
  ENV["RUBYOPT"] = ""
  begin
    yield
  ensure
    previous.each do |(key, value)|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
    FileUtils.rm_rf(empty)
  end
end

describe "M7 doctor subcommand surface" do
  before_each do
    ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
    ENV["CELERITE_PROFILE_BUNDLER_VERSION"] = "4.0.24"
  end

  after_each do
    ENV.delete("CELERITE_BRIDGE_SERVER")
    ENV.delete("CELERITE_PROFILE_BUNDLER_VERSION")
    ENV.delete("BUNDLE_GEMFILE")
  end

  index_url = file_source_url(File.expand_path("../fixtures/gem-index-legacy", __DIR__))

  it "prints the doctor manpage for `doctor --help`" do
    code, stdout, stderr = run_cli(["doctor", "--help"])
    code.should eq(0)
    stderr.should eq("")
    stdout.should start_with("bundle-doctor(1) -- Checks the bundle for common problems")
    stdout.should contain("## SYNOPSIS")
    stdout.should contain("`bundle doctor [diagnose]` [--quiet]")
    stdout.should contain("`bundle doctor ssl` [--host=HOST]")
    stdout.chomp.should end_with("  Accepted values are: `CLIENT_ONCE`, `FAIL_IF_NO_PEER_CERT`, `NONE`, `PEER`.")
  end

  it "rejects a subcommand help as a `bundle help` argument" do
    code, stdout, stderr = run_cli(["doctor", "diagnose", "--help"])
    code.should eq(15)
    stdout.should eq("")
    stderr.should contain(%(ERROR: "bundle help" was called with arguments ["doctor", "diagnose"]))
    stderr.should contain(%(Usage: "bundle help [COMMAND]"))
  end

  it "reports unknown options as leftover arguments of diagnose" do
    code, _, stderr = run_cli(["doctor", "nosuchsub"])
    code.should eq(15)
    stderr.should contain(%(ERROR: "bundle doctor diagnose" was called with arguments ["nosuchsub"]))
    stderr.should contain(%(Usage: "bundle doctor diagnose [OPTIONS]"))
  end

  it "prints nothing for `doctor --quiet` when the bundle is satisfied" do
    with_project({
      "Gemfile"                                                         => %(source "#{index_url}"\n\ngem "json_pure"\n),
      ".bundle/config"                                                  => %(---\nBUNDLE_PATH: "vendor/bundle"\n),
      "vendor/bundle/ruby/4.0.0/specifications/json_pure-2.8.1.gemspec" => doctor_spec_gemspec("json_pure", "2.8.1"),
      "vendor/bundle/ruby/4.0.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
    }) do |_dir|
      code, stdout, stderr = run_cli(["doctor", "--quiet"])
      code.should eq(0)
      stdout.should eq("")
      stderr.should eq("")
    end
  end

  # `diagnose.rb:86-107`: a loader failure is fatal (ProductionError, status
  # 16) and the report lists the gem name and the failing file.
  it "reports gems whose extension bundle cannot be loaded" do
    pending! "the fixture's loader failure is only reached through Windows .bundle resolution" unless host_lock_platform == "x64-mingw-ucrt"
    with_project(broken_bundle_project(index_url)) do |_dir|
      # The reference wraps the error to the terminal width, so a temporary
      # path longer than 80 columns breaks the ` * name: path` line.  Both
      # implementations honour THOR_COLUMNS (Thor::Shell::Basic#terminal_width
      # and CLI.terminal_width), so pin a wide terminal to assert the raw text.
      code, stdout, stderr = with_thor_columns(500) { run_cli(["doctor"]) }
      code.should eq(16)
      stderr.should contain("The following gems are missing OS dependencies:")
      stderr.should contain(" * probe: ")
      stderr.should contain(broken_extension_name)
      stdout.should_not contain("No issues found with the installed bundle")
    end
  end

  # `--quiet` only raises the reference UI threshold (`diagnose.rb:77-79`);
  # errors still print and the exit code is unchanged.
  it "keeps the failing exit code for `doctor --quiet`" do
    pending! "the fixture's loader failure is only reached through Windows .bundle resolution" unless host_lock_platform == "x64-mingw-ucrt"
    with_project(broken_bundle_project(index_url)) do |_dir|
      code, _, stderr = with_thor_columns(500) { run_cli(["doctor", "--quiet"]) }
      code.should eq(16)
      stderr.should contain(" * probe: ")
    end
  end

  # Ruby 4.0 ships `fiddle` as a bundled gem, which `bundle exec`'s isolated
  # GEM_PATH hides. The bridge must still load the interpreter's own copy
  # (server.rb `load_fiddle!`) instead of failing the whole diagnose.
  it "loads fiddle when GEM_PATH hides the bundled gem" do
    bundle = File.expand_path(
      "../fixtures/differential/doctor-broken-bundle/extra/probe/lib/probe.bundle", __DIR__)
    with_bridge_gem_isolation do
      with_client do |client|
        result = client.doctor_bundle_check([{name: "probe", path: bundle}])
        result.size.should eq(1)
        result.first[:name].should eq("probe")
        result.first[:error].should_not be_nil
        result.first[:error].not_nil!.should contain("Fiddle::DLError")
      end
    end
  end

  # `diagnose.rb:121-141`: a dangling symlink under the install path warns and
  # suppresses the clean-bundle line, but does not change the exit code.
  it "warns about dangling symlinks in the bundle home" do
    with_project({
      "Gemfile"                                                         => %(source "#{index_url}"\n\ngem "json_pure"\n),
      ".bundle/config"                                                  => %(---\nBUNDLE_PATH: "vendor/bundle"\n),
      "vendor/bundle/ruby/4.0.0/specifications/json_pure-2.8.1.gemspec" => doctor_spec_gemspec("json_pure", "2.8.1"),
      "vendor/bundle/ruby/4.0.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
    }) do |dir|
      link = File.join(dir, "vendor/bundle/ruby/4.0.0/gems/json_pure-2.8.1/lib/dangling")
      begin
        File.symlink("missing-target", link)
      rescue ex
        pending! "host cannot create symlinks: #{ex.message}"
      end
      code, stdout, stderr = run_cli(["doctor"])
      code.should eq(0)
      stderr.should contain("Broken links exist in the Bundler home. Please report them to the offending gem's upstream repo. These files are:")
      stderr.should contain(" - #{link.gsub('\\', "/")}")
      stdout.should_not contain("No issues found with the installed bundle")
    end
  end

  # `diagnose.rb:108-109`: a satisfied bundle with no findings prints the
  # success line and nothing on stderr.
  it "reports a clean bundle with one success line" do
    with_project({
      "Gemfile"                                                         => %(source "#{index_url}"\n\ngem "json_pure"\n),
      ".bundle/config"                                                  => %(---\nBUNDLE_PATH: "vendor/bundle"\n),
      "vendor/bundle/ruby/4.0.0/specifications/json_pure-2.8.1.gemspec" => doctor_spec_gemspec("json_pure", "2.8.1"),
      "vendor/bundle/ruby/4.0.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
    }) do |_dir|
      code, stdout, stderr = run_cli(["doctor"])
      code.should eq(0)
      stdout.should contain("No issues found with the installed bundle")
      stderr.should eq("")
    end
  end
end
