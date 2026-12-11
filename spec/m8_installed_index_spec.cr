require "./spec_helper"

# M8 (roadmap:166, task-248/task-296-C): the read-only commands reuse a
# disk-only index of the installed gems (`Celerite::InstalledIndex`) instead of
# asking the Ruby bridge "which gems are installed?" (`installed_specs`,
# `default_gem_spec`). RubyGems stores name/version/platform in the *file name*
# of every specification file, so the answer needs no Ruby process.
#
# What these specs pin:
#   1. the index derives identity from those file names (`parse_full_name`,
#      `load`), including `specifications/default/`, versions and platforms;
#   2. default gems and exact non-default full names resolve with zero processes
#      and zero RPC from the index (`BridgeStats.procs`/`rpc`);
#   3. `check`/`info` agree with the reference for a default gem without a
#      bridge, while an index miss still uses the old direct/bridge fallback and
#      a genuinely missing gem is never reported as satisfied.
#
# The in-process tests point `GEM_HOME` at a synthetic RubyGems root, so they
# do not depend on which gems this machine has installed. `RuntimeFacts` reads
# `GEM_HOME` for the default gem dir (`runtime_facts.cr:344`), which is how a
# run without a bridge learns where to look; when no interpreter is reachable,
# these tests are skipped rather than weakened (the same requirement every
# bridge-backed spec in this family has).
PROBE_GEM     = "grapefruitprobe"
PROBE_VERSION = "1.0.0"

# `check` only stays silent when the locked platform covers the host; a pinned
# Windows platform made POSIX runs add the local platform and print an extra
# `Resolving dependencies...` line.
private def probe_locked_platform : String
  {% if flag?(:win32) %}
    "x64-mingw-ucrt"
  {% else %}
    "ruby"
  {% end %}
end

private PROBE_LOCKFILE = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    #{PROBE_GEM} (#{PROBE_VERSION})

PLATFORMS
  #{probe_locked_platform}

DEPENDENCIES
  #{PROBE_GEM}

BUNDLED WITH
   4.0.24
LOCK

private OTHER_LOCKFILE = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:

PLATFORMS
  ruby

DEPENDENCIES

BUNDLED WITH
   4.0.24
LOCK

PLAIN_GEM     = "plainprobe"
PLAIN_VERSION = "2.0.0"

private PLAIN_LOCKFILE = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    #{PLAIN_GEM} (#{PLAIN_VERSION})

PLATFORMS
  ruby

DEPENDENCIES
  #{PLAIN_GEM}

BUNDLED WITH
   4.0.24
LOCK

# A RubyGems root that has one *default* gem (`specifications/default/`) and one
# ordinary installed gem, laid out the way `gem install` leaves them.
private def mi_gem_home(& : String ->) : Nil
  root = File.tempname("celerite-m8-index", "gemhome")
  Dir.mkdir_p(File.join(root, "specifications", "default"))
  Dir.mkdir_p(File.join(root, "specifications"))
  Dir.mkdir_p(File.join(root, "gems", "#{PROBE_GEM}-#{PROBE_VERSION}"))
  Dir.mkdir_p(File.join(root, "gems", "plainprobe-2.0.0"))
  File.write(File.join(root, "specifications", "default", "#{PROBE_GEM}-#{PROBE_VERSION}.gemspec"),
    "Gem::Specification.new do |s|\n  s.name = \"#{PROBE_GEM}\"\n  s.version = \"#{PROBE_VERSION}\"\n  s.summary = \"probe summary\"\n  s.homepage = \"https://example.com/probe\"\nend\n")
  File.write(File.join(root, "specifications", "plainprobe-2.0.0.gemspec"),
    "Gem::Specification.new do |s|\n  s.name = \"plainprobe\"\n  s.version = \"2.0.0\"\nend\n")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

# Runs the block with `GEM_HOME`/`GEM_PATH` pointing at `root` and no bridge
# configured, restoring the environment afterwards.
private def mi_with_gem_home(root : String, &) : Nil
  names = %w(GEM_HOME GEM_PATH CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB CELERITE_BRIDGE_STATS)
  saved = {} of String => String?
  names.each { |name| saved[name] = ENV[name]? }
  begin
    ENV["GEM_HOME"] = root
    ENV["GEM_PATH"] = root
    ENV.delete("CELERITE_BRIDGE_SERVER")
    ENV.delete("CELERITE_REFERENCE_BUNDLER_LIB")
    ENV.delete("CELERITE_BRIDGE_STATS")
    yield
  ensure
    names.each do |name|
      if value = saved[name]
        ENV[name] = value
      else
        ENV.delete(name)
      end
    end
  end
end

# task-357: each of GEM_PATH/HOME/USERPROFILE must individually invalidate the
# production InstalledIndex cache. The observable consequence is the indexed
# spec count: a newly-written gemspec on disk only becomes visible after a
# rebuild. We also pin the negative case (no key change -> no rebuild) so the
# test proves the key, not an always-rebuilding cache.
private def mi_environment_cache_probe(key : String) : Nil
  root = File.tempname("celerite-m8-cache-#{key.downcase}", "gemhome")
  Dir.mkdir_p(File.join(root, "specifications"))
  previous = ENV[key]?
  begin
    File.write(File.join(root, "specifications", "cacheprobe-1.0.0.gemspec"), "Gem::Specification.new\n")
    mi_with_gem_home(root) do
      Celerite::Commands.installed_index([root]).size.should eq(1), "#{key} seed"

      # Mutate the on-disk state without changing the cache-signature key.
      # The cached index must keep serving the old count.
      File.write(File.join(root, "specifications", "cacheprobe-2.0.0.gemspec"), "Gem::Specification.new\n")
      Celerite::Commands.installed_index([root]).size.should eq(1),
        "#{key} negative control: unchanged cache signature must not rebuild"

      # Now change exactly this environment key. The production cache signature
      # includes it, so the next lookup must rebuild and observe the new spec.
      ENV[key] = File.join(root, "changed-#{key.downcase}")
      Celerite::Commands.installed_index([root]).size.should eq(2),
        "#{key} positive control: changed cache signature must rebuild"
    end
  ensure
    if previous
      ENV[key] = previous
    else
      ENV.delete(key)
    end
    FileUtils.rm_rf(root)
  end
end

private def mi_capture(&block : (IO, IO) -> Int32) : {Int32, String, String}
  output = IO::Memory.new
  errors = IO::Memory.new
  code = yield output, errors
  {code, output.to_s, errors.to_s}
end

private def mi_project_files(lockfile : String, gemfile : String) : Hash(String, String)
  {
    "Gemfile"        => gemfile,
    "Gemfile.lock"   => lockfile,
    ".bundle/config" => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
  }
end

private def mi_bundle_abi : String
  facts = Celerite::RuntimeFacts.detect.not_nil!
  Celerite::InstallPaths.ruby_abi_for(facts.ruby_version.value.not_nil!)
end

private def mi_write_bundle_gem(project_root : String, full_name : String) : String
  abi_root = File.join(project_root, "vendor", "bundle", "ruby", mi_bundle_abi)
  spec_path = File.join(abi_root, "specifications", "#{full_name}.gemspec")
  Dir.mkdir_p(File.dirname(spec_path))
  Dir.mkdir_p(File.join(abi_root, "gems", full_name))
  File.write(spec_path, "Gem::Specification.new\n")
  spec_path
end

private def mi_plain_gemfile : String
  "source \"https://rubygems.org\"\n\ngem \"#{PLAIN_GEM}\"\n"
end

# A project that installs into the system gem dir (`GEM_HOME` in these tests),
# so the locked gem is present and only the *queried* name needs the
# default-gem fallback.
private def mi_system_project_files(lockfile : String, gemfile : String) : Hash(String, String)
  {
    "Gemfile"      => gemfile,
    "Gemfile.lock" => lockfile,
  }
end

# The interpreter facts the fallback needs (`RuntimeFacts`); a machine without a
# reachable Ruby cannot exercise the no-bridge path at all.
private def mi_index_usable? : Bool
  !Celerite::RuntimeFacts.detect.nil?
end

describe Celerite::InstalledIndex do
  describe ".parse_full_name" do
    it "splits name, version and platform like RubyGems" do
      Celerite::InstalledIndex.parse_full_name("json_pure-2.8.1").should eq({"json_pure", "2.8.1", nil})
      Celerite::InstalledIndex.parse_full_name("json_pure-2.8.1-java").should eq({"json_pure", "2.8.1", "java"})
      Celerite::InstalledIndex.parse_full_name("nokogiri-1.17.2-x86_64-linux").should eq({"nokogiri", "1.17.2", "x86_64-linux"})
      Celerite::InstalledIndex.parse_full_name("nokogiri-1.17.2-x86_64-linux-gnu").should eq({"nokogiri", "1.17.2", "x86_64-linux-gnu"})
      Celerite::InstalledIndex.parse_full_name("json-2.15.1").should eq({"json", "2.15.1", nil})
    end

    it "refuses names it cannot attribute to a version" do
      Celerite::InstalledIndex.parse_full_name("json_pure").should be_nil
      Celerite::InstalledIndex.parse_full_name("-1.0").should be_nil
      Celerite::InstalledIndex.parse_full_name("2.8.1").should be_nil
      Celerite::InstalledIndex.parse_full_name("json_pure-").should be_nil
    end
  end

  describe ".load" do
    it "reads both specifications dirs and derives gem_dir from the file name" do
      mi_gem_home do |root|
        index = Celerite::InstalledIndex.load([root])
        index.size.should eq(2)

        default_entry = index.default_gem(PROBE_GEM).not_nil!
        default_entry.version.should eq(PROBE_VERSION)
        default_entry.platform.should be_nil
        default_entry.full_name.should eq("#{PROBE_GEM}-#{PROBE_VERSION}")
        default_entry.default_gem.should be_true
        default_entry.gem_dir.gsub('\\', "/").should end_with("/gems/#{PROBE_GEM}-#{PROBE_VERSION}")

        plain = index.find("plainprobe").not_nil!
        plain.default_gem.should be_false
        plain.gem_dir.gsub('\\', "/").should end_with("/gems/plainprobe-2.0.0")
      end
    end

    it "treats malformed specification names as safe misses" do
      root = File.tempname("celerite-m8-malformed", "gemhome")
      Dir.mkdir_p(File.join(root, "specifications"))
      begin
        File.write(File.join(root, "specifications", "not-a-version.gemspec"), "Gem::Specification.new\n")
        index = Celerite::InstalledIndex.load([root])
        index.empty?.should be_true
        index.find_full_name("not-a-version").should be_nil
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "treats a missing root as an empty index instead of failing" do
      index = Celerite::InstalledIndex.load([File.join(File.tempname("celerite-m8-absent", "root"), "none")])
      index.empty?.should be_true
      index.default_gem(PROBE_GEM).should be_nil
    end

    it "keeps the newest version of a duplicated default gem" do
      root = File.tempname("celerite-m8-dup", "gemhome")
      Dir.mkdir_p(File.join(root, "specifications", "default"))
      begin
        %w(1.0.0 2.0.0 1.9.9).each do |version|
          File.write(File.join(root, "specifications", "default", "dup-#{version}.gemspec"), "Gem::Specification.new\n")
        end
        Celerite::InstalledIndex.load([root]).default_gem("dup").not_nil!.version.should eq("2.0.0")
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "prefers the plain-Ruby platform when both variants are installed" do
      root = File.tempname("celerite-m8-plat", "gemhome")
      Dir.mkdir_p(File.join(root, "specifications"))
      begin
        File.write(File.join(root, "specifications", "both-1.0.0-java.gemspec"), "Gem::Specification.new\n")
        Celerite::InstalledIndex.load([root]).find("both").not_nil!.platform.should eq("java")
        File.write(File.join(root, "specifications", "both-1.0.0.gemspec"), "Gem::Specification.new\n")
        Celerite::InstalledIndex.load([root]).find("both").not_nil!.platform.should be_nil
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "keeps exact full names across versions and platforms" do
      root = File.tempname("celerite-m8-exact", "gemhome")
      Dir.mkdir_p(File.join(root, "specifications"))
      begin
        %w(1.0.0 2.0.0 2.0.0-x86_64-linux-gnu).each do |suffix|
          File.write(File.join(root, "specifications", "exactprobe-#{suffix}.gemspec"), "Gem::Specification.new\n")
        end
        index = Celerite::InstalledIndex.load([root])
        index.find_full_name("exactprobe-1.0.0").not_nil!.version.should eq("1.0.0")
        index.find_full_name("exactprobe-2.0.0").not_nil!.platform.should be_nil
        index.find_full_name("exactprobe-2.0.0-x86_64-linux-gnu").not_nil!.platform.should eq("x86_64-linux-gnu")
        index.find_full_name("exactprobe-2.0.0-java").should be_nil
      ensure
        FileUtils.rm_rf(root)
      end
    end
    it "keeps first-root precedence for duplicate exact full names" do
      first = File.tempname("celerite-m8-first", "gemhome")
      second = File.tempname("celerite-m8-second", "gemhome")
      Dir.mkdir_p(File.join(first, "specifications"))
      Dir.mkdir_p(File.join(second, "specifications"))
      begin
        File.write(File.join(first, "specifications", "shared-1.0.0.gemspec"), "Gem::Specification.new\n")
        File.write(File.join(second, "specifications", "shared-1.0.0.gemspec"), "Gem::Specification.new\n")
        entry = Celerite::InstalledIndex.load([first, second]).find_full_name("shared-1.0.0").not_nil!
        entry.gem_dir.gsub('\\', "/").should start_with(first.gsub('\\', "/"))
      ensure
        FileUtils.rm_rf(first)
        FileUtils.rm_rf(second)
      end
    end
  end
end

describe "M8 installed gem index" do
  it "indexes the installed specs with zero processes and zero RPC" do
    mi_gem_home do |root|
      ENV["CELERITE_BRIDGE_STATS"] = "1"
      begin
        Celerite::Bridge::BridgeStats.begin_run
        index = Celerite::InstalledIndex.load([root])
        index.default_gem(PROBE_GEM).not_nil!.version.should eq(PROBE_VERSION)
        Celerite::Bridge::BridgeStats.procs.should eq(0)
        Celerite::Bridge::BridgeStats.rpc.should eq(0)
      ensure
        ENV.delete("CELERITE_BRIDGE_STATS")
      end
    end
  end

  it "resolves a locked default gem through the index without the bridge" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    mi_gem_home do |root|
      mi_with_gem_home(root) do
        mi_project_files(PROBE_LOCKFILE, "source \"https://rubygems.org\"\n\ngem \"#{PROBE_GEM}\"\n").tap do |files|
          with_project(files) do
            definition = Celerite::Definition.build
            lockfile = definition.lockfile!
            spec = lockfile.specs.find(&.name.==(PROBE_GEM)).not_nil!
            ENV["CELERITE_BRIDGE_STATS"] = "1"
            begin
              Celerite::Bridge::BridgeStats.begin_run
              gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
              gem_dir.should_not be_nil
              gem_dir.not_nil!.gsub('\\', "/").should end_with("/gems/#{PROBE_GEM}-#{PROBE_VERSION}")
              Celerite::Commands.installed_spec_dir?(definition, spec, lockfile).should be_true
              # The default-gem answer came from the disk index: no Ruby process
              # was started and no RPC was sent while resolving it.
              Celerite::Bridge::BridgeStats.procs.should eq(0)
              Celerite::Bridge::BridgeStats.rpc.should eq(0)
            ensure
              ENV.delete("CELERITE_BRIDGE_STATS")
            end
          end
        end
      end
    end
  end

  it "keys the production index cache by roots and RubyGems environment" do
    root = File.tempname("celerite-m8-cache", "gemhome")
    other = File.tempname("celerite-m8-cache-other", "gemhome")
    Dir.mkdir_p(File.join(root, "specifications"))
    Dir.mkdir_p(File.join(other, "specifications"))
    begin
      File.write(File.join(root, "specifications", "cacheprobe-1.0.0.gemspec"), "Gem::Specification.new\n")
      File.write(File.join(other, "specifications", "cacheprobe-1.0.0.gemspec"), "Gem::Specification.new\n")
      mi_with_gem_home(root) do
        Celerite::Commands.installed_index([root]).size.should eq(1)
        File.write(File.join(root, "specifications", "cacheprobe-2.0.0.gemspec"), "Gem::Specification.new\n")
        Celerite::Commands.installed_index([root]).size.should eq(1)
        ENV["GEM_HOME"] = File.join(root, "changed")
        Celerite::Commands.installed_index([root]).size.should eq(2)
        Celerite::Commands.installed_index([other]).find_full_name("cacheprobe-1.0.0").not_nil!.gem_dir.gsub('\\', "/").should contain(other.gsub('\\', "/"))
      end
    ensure
      FileUtils.rm_rf(root)
      FileUtils.rm_rf(other)
    end
  end

  it "rebuilds the production index cache when GEM_PATH changes" do
    mi_environment_cache_probe("GEM_PATH")
  end

  it "rebuilds the production index cache when HOME changes" do
    mi_environment_cache_probe("HOME")
  end

  it "rebuilds the production index cache when USERPROFILE changes" do
    mi_environment_cache_probe("USERPROFILE")
  end

  it "resolves a non-default bundle spec from the cached disk index" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    full_name = "#{PLAIN_GEM}-#{PLAIN_VERSION}"
    with_project(mi_project_files(PLAIN_LOCKFILE, mi_plain_gemfile)) do |project_root|
      spec_path = mi_write_bundle_gem(project_root, full_name)
      abi_root = File.dirname(File.dirname(spec_path))
      definition = Celerite::Definition.build
      lockfile = definition.lockfile!
      spec = lockfile.specs.find(&.name.==(PLAIN_GEM)).not_nil!
      ENV["CELERITE_BRIDGE_STATS"] = "1"
      begin
        index = Celerite::Commands.installed_index([abi_root])
        index.find_full_name(full_name).not_nil!.default_gem.should be_false
        # The direct fallback can no longer answer after this removal. The
        # production call must therefore be consuming the primed index entry.
        File.delete(spec_path)
        Celerite::Bridge::BridgeStats.begin_run
        gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
        gem_dir.should eq(File.join(abi_root, "gems", full_name))
        Celerite::Commands.installed_spec_dir?(definition, spec, lockfile).should be_true
        Celerite::Bridge::BridgeStats.procs.should eq(0)
        Celerite::Bridge::BridgeStats.rpc.should eq(0)
      ensure
        ENV.delete("CELERITE_BRIDGE_STATS")
      end
    end
  end

  it "does not discover system roots before a default bundle path index hit" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    full_name = "#{PLAIN_GEM}-#{PLAIN_VERSION}"
    server = File.expand_path("../assets/bridge/server.rb", __DIR__)
    with_project({"Gemfile" => mi_plain_gemfile, "Gemfile.lock" => PLAIN_LOCKFILE}) do |project_root|
      saved = {"HOME" => ENV["HOME"]?, "USERPROFILE" => ENV["USERPROFILE"]?,
               "CELERITE_BRIDGE_SERVER" => ENV["CELERITE_BRIDGE_SERVER"]?,
               "CELERITE_BRIDGE_STATS" => ENV["CELERITE_BRIDGE_STATS"]?}
      begin
        ENV["HOME"] = File.join(project_root, "home")
        ENV["USERPROFILE"] = ENV["HOME"]
        abi_root = File.join(ENV["HOME"], ".bundle", "ruby", mi_bundle_abi)
        spec_path = File.join(abi_root, "specifications", "#{full_name}.gemspec")
        Dir.mkdir_p(File.dirname(spec_path))
        Dir.mkdir_p(File.join(abi_root, "gems", full_name))
        File.write(spec_path, "Gem::Specification.new\n")
        ENV["CELERITE_BRIDGE_SERVER"] = server
        ENV["CELERITE_BRIDGE_STATS"] = "1"
        definition = Celerite::Definition.build
        lockfile = definition.lockfile!
        spec = lockfile.specs.find(&.name.==(PLAIN_GEM)).not_nil!
        Celerite::Bridge::BridgeStats.begin_run
        gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
        gem_dir.should eq(File.join(abi_root, "gems", full_name))
        Celerite::Bridge::BridgeStats.procs.should eq(0)
        Celerite::Bridge::BridgeStats.rpc.should eq(0)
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
  end

  it "keeps a stale bundle index miss on the direct path before system discovery" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    full_name = "#{PLAIN_GEM}-#{PLAIN_VERSION}"
    server = File.expand_path("../assets/bridge/server.rb", __DIR__)
    with_project({"Gemfile" => mi_plain_gemfile, "Gemfile.lock" => PLAIN_LOCKFILE}) do |project_root|
      saved = {"HOME" => ENV["HOME"]?, "USERPROFILE" => ENV["USERPROFILE"]?,
               "CELERITE_BRIDGE_SERVER" => ENV["CELERITE_BRIDGE_SERVER"]?,
               "CELERITE_BRIDGE_STATS" => ENV["CELERITE_BRIDGE_STATS"]?}
      begin
        ENV["HOME"] = File.join(project_root, "home")
        ENV["USERPROFILE"] = ENV["HOME"]
        abi_root = File.join(ENV["HOME"], ".bundle", "ruby", mi_bundle_abi)
        Dir.mkdir_p(abi_root)
        Celerite::Commands.installed_index([abi_root]).empty?.should be_true
        spec_path = File.join(abi_root, "specifications", "#{full_name}.gemspec")
        Dir.mkdir_p(File.dirname(spec_path))
        Dir.mkdir_p(File.join(abi_root, "gems", full_name))
        File.write(spec_path, "Gem::Specification.new\n")
        ENV["CELERITE_BRIDGE_SERVER"] = server
        ENV["CELERITE_BRIDGE_STATS"] = "1"
        definition = Celerite::Definition.build
        lockfile = definition.lockfile!
        spec = lockfile.specs.find(&.name.==(PLAIN_GEM)).not_nil!
        Celerite::Bridge::BridgeStats.begin_run
        gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
        gem_dir.should eq(File.join(abi_root, "gems", full_name))
        Celerite::Bridge::BridgeStats.procs.should eq(0)
        Celerite::Bridge::BridgeStats.rpc.should eq(0)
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
  end

  it "falls back to the direct bundle path when the cached index misses" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    full_name = "#{PLAIN_GEM}-#{PLAIN_VERSION}"
    with_project(mi_project_files(PLAIN_LOCKFILE, mi_plain_gemfile)) do |project_root|
      abi_root = File.join(project_root, "vendor", "bundle", "ruby", mi_bundle_abi)
      Dir.mkdir_p(abi_root)
      Celerite::Commands.installed_index([abi_root]).empty?.should be_true
      spec_path = mi_write_bundle_gem(project_root, full_name)
      definition = Celerite::Definition.build
      lockfile = definition.lockfile!
      spec = lockfile.specs.find(&.name.==(PLAIN_GEM)).not_nil!
      gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
      gem_dir.should eq(File.join(abi_root, "gems", full_name))
      File.file?(spec_path).should be_true
    end
  end

  it "resolves an ordinary installed system gem through the index" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    mi_gem_home do |root|
      mi_with_gem_home(root) do
        with_project(mi_system_project_files(PLAIN_LOCKFILE, mi_plain_gemfile)) do
          definition = Celerite::Definition.build
          lockfile = definition.lockfile!
          spec = lockfile.specs.find(&.name.==(PLAIN_GEM)).not_nil!
          gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
          gem_dir.not_nil!.gsub('\\', "/").should end_with("/gems/#{PLAIN_GEM}-#{PLAIN_VERSION}")
        end
      end
    end
  end

  it "keeps an ordinary missing gem failing without changing the lockfile" do
    with_project(mi_project_files(PLAIN_LOCKFILE, mi_plain_gemfile)) do |project_root|
      lock_path = File.join(project_root, "Gemfile.lock")
      before = File.read(lock_path)
      code, out, err = mi_capture { |o, e| Celerite::Commands.check(o, e, [] of String) }
      code.should eq(1)
      out.should be_empty
      err.should contain("The following gems are missing")
      err.should contain("#{PLAIN_GEM} (#{PLAIN_VERSION})")
      File.read(lock_path).should eq(before)
    end
  end

  it "reports check as satisfied when the index answers the locked default gem" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    mi_gem_home do |root|
      mi_with_gem_home(root) do
        with_project(mi_project_files(PROBE_LOCKFILE, "source \"https://rubygems.org\"\n\ngem \"#{PROBE_GEM}\"\n")) do
          code, out, err = mi_capture { |o, e| Celerite::Commands.check(o, e, [] of String) }
          code.should eq(0)
          out.should eq("The Gemfile's dependencies are satisfied\n")
          err.should be_empty
        end
      end
    end
  end

  it "still reports a gem the index cannot see as missing" do
    # Safety gate: an empty/unreadable index must not degrade into "nothing is
    # missing" (which would make `check` exit 0 forever).
    mi_gem_home do |root|
      empty_root = File.join(root, "empty")
      Dir.mkdir_p(empty_root)
      mi_with_gem_home(empty_root) do
        with_project(mi_project_files(PROBE_LOCKFILE, "source \"https://rubygems.org\"\n\ngem \"#{PROBE_GEM}\"\n")) do
          code, out, err = mi_capture { |o, e| Celerite::Commands.check(o, e, [] of String) }
          code.should eq(1)
          out.should be_empty
          err.should contain("The following gems are missing")
          err.should contain("#{PROBE_GEM} (#{PROBE_VERSION})")
        end
      end
    end
  end

  it "prints the default gem block for info without the bridge" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    mi_gem_home do |root|
      mi_with_gem_home(root) do
        # The probe is *not* in this project's lockfile, which is when the
        # reference falls back to the interpreter's default gem for the name
        # (`cli/common.rb:68-101`).
        with_project(mi_system_project_files(OTHER_LOCKFILE, "source \"https://rubygems.org\"\n")) do
          code, out, err = mi_capture { |o, e| Celerite::Commands.show_info("info", o, e, [PROBE_GEM]) }
          code.should eq(0), "out=#{out.inspect} err=#{err.inspect}"
          err.should be_empty
          out.should contain("  * #{PROBE_GEM} (#{PROBE_VERSION})\n")
          out.should contain("\tPath: ")
          out.should contain("/gems/#{PROBE_GEM}-#{PROBE_VERSION}\n")
          out.should contain("\tDefault Gem: yes\n")
        end
      end
    end
  end

  it "prints the default gem path for show without the bridge" do
    pending!("needs a reachable Ruby for RuntimeFacts") unless mi_index_usable?
    mi_gem_home do |root|
      mi_with_gem_home(root) do
        with_project(mi_system_project_files(OTHER_LOCKFILE, "source \"https://rubygems.org\"\n")) do
          code, out, err = mi_capture { |o, e| Celerite::Commands.show_info("show", o, e, [PROBE_GEM]) }
          code.should eq(0)
          err.should be_empty
          out.gsub('\\', "/").should contain("/gems/#{PROBE_GEM}-#{PROBE_VERSION}\n")
        end
      end
    end
  end
end
