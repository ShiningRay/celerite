require "./spec_helper"
require "json"

# M7(2): installed-gem discovery must not report locked gems as missing when
# their extracted contents exist (RubyGems layouts may omit the installed
# .gemspec), and must still resolve PATH and GIT sources.
#
# These specs call command entry points directly (Celerite::Commands.check /
# list / show_info) instead of Celerite::CLI.run. The CLI dispatch pulls in the
# install/downloader chain, which links OpenSSL; the local MSYS2 toolchain ships
# OpenSSL 3.x without the legacy `EVP_MD_size` symbol this Crystal version
# binds, so run_cli-based specs cannot link here. Calling the module methods
# under test keeps the evidence runnable and exercises the same code paths.
LOCKFILE_TEXT = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    json_pure (2.8.1)

PLATFORMS
  #{host_lock_platform}

DEPENDENCIES
  json_pure

BUNDLED WITH
   4.0.24
LOCK

PATH_LOCKFILE_TEXT = <<-LOCK
PATH
  remote: vendor/local
  specs:
    localgem (0.1.0)

GEM
  remote: https://rubygems.org/
  specs:

PLATFORMS
  ruby

DEPENDENCIES
  localgem!

BUNDLED WITH
   4.0.24
LOCK

GIT_LOCKFILE_TEXT = <<-LOCK
GIT
  remote: https://example.com/example.git
  revision: abcdef1234567890abcdef1234567890abcdef12
  specs:
    example (0.1.0)

GEM
  remote: https://rubygems.org/
  specs:

PLATFORMS
  ruby

DEPENDENCIES
  example!

BUNDLED WITH
   4.0.24
LOCK

def capture_command(&block : (IO, IO) -> Int32) : {Int32, String, String}
  output_io = IO::Memory.new
  error_io = IO::Memory.new
  code = yield output_io, error_io
  {code, output_io.to_s, error_io.to_s}
end

private def project_files(lockfile : String, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  files = {
    "Gemfile"        => "source \"https://rubygems.org\"\n\ngem \"json_pure\"\n",
    "Gemfile.lock"   => lockfile,
    ".bundle/config" => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
  }
  files.merge(extra)
end

private def project_files_for(lockfile : String, gemfile : String, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  files = {
    "Gemfile"        => gemfile,
    "Gemfile.lock"   => lockfile,
    ".bundle/config" => "---\nBUNDLE_PATH: \"vendor/bundle\"\n",
  }
  files.merge(extra)
end

describe "M7 installed gem discovery" do
  it "check reports a gem dir without a specifications file as missing" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb" => "",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
      code.should eq(1)
      out.should eq("")
      err.should eq("The following gems are missing\n * json_pure (2.8.1)\nInstall missing gems with `bundle install`\n")
    end
  end

  it "list reports a gem dir without a specifications file as missing" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb" => "",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.list(o, e, [] of String) }
      code.should eq(1)
      out.should eq("")
      err.should eq("Could not find json_pure-2.8.1 in locally installed gems\nInstall missing gems with `bundle install`.\n")
    end
  end

  it "show reports a gem dir without a specifications file as missing" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb" => "",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["json_pure"]) }
      code.should eq(7)
      out.should eq("")
      err.should eq("Could not find json_pure-2.8.1 in locally installed gems\n")
    end
  end

  it "show --paths reports a gem dir without a specifications file as missing" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb" => "",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["--paths", "json_pure"]) }
      code.should eq(7)
      out.should eq("")
      err.should eq("Could not find json_pure-2.8.1 in locally installed gems\n")
    end
  end

  it "check treats a specifications file without its gem dir as installed" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
      code.should eq(0)
      out.should eq("The Gemfile's dependencies are satisfied\n")
      err.should eq("")
    end
  end

  it "show warns when the specification exists but the gem dir was deleted" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["json_pure"]) }
      code.should eq(0)
      out.should eq("")
      err.should contain("The gem json_pure is missing. It should be installed at ")
      err.should contain("/vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1, but was not found\n")
    end
  end

  it "info warns and keeps gemspec information when the spec exists but the gem dir was deleted" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.show_info("info", o, e, ["json_pure"]) }
      code.should eq(0)
      out.should eq("")
      err.should contain("The gem json_pure is missing. Gemspec information is still available though:\n")
      err.should contain("  * json_pure (2.8.1)\n")
      err.should contain("\tPath: ")

      path_code, path_out, path_err = capture_command { |o, e| Celerite::Commands.show_info("info", o, e, ["--path", "json_pure"]) }
      path_code.should eq(0)
      path_out.should eq("")
      path_err.should contain("The gem json_pure is missing. It should be installed at ")
    end
  end

  it "info --version prints the gemspec version when the gem dir was deleted" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.show_info("info", o, e, ["json_pure", "--version"]) }
      code.should eq(0)
      out.should eq("2.8.1\n")
      err.should eq("")
    end
  end
  it "check still reports a missing gem when neither dir nor specification exists" do
    with_project(project_files(LOCKFILE_TEXT)) do
      code, out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
      code.should eq(1)
      err.should contain("The following gems are missing")
      err.should contain("json_pure (2.8.1)")
      out.should eq("")
    end
  end

  it "check does not accept a specification for a different platform full_name" do
    with_project(project_files(LOCKFILE_TEXT, {
      "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1-x64-mingw-ucrt.gemspec" => "Gem::Specification.new\n",
    })) do
      code, _out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
      code.should eq(1)
      err.should contain("json_pure (2.8.1)")
    end
  end

  it "resolves a PATH source relative to the Gemfile" do
    with_project(project_files_for(PATH_LOCKFILE_TEXT, "gem \"localgem\", path: \"vendor/local\"\n", {
      "vendor/local/localgem.gemspec" => "Gem::Specification.new\n",
    })) do
      definition = Celerite::Definition.build
      lockfile = definition.lockfile!
      spec = lockfile.specs.find(&.name.==("localgem")).not_nil!
      gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
      gem_dir.should_not be_nil
      gem_dir.not_nil!.gsub('\\', '/').should end_with("/vendor/local")
      Celerite::Commands.installed_spec_dir?(definition, spec, lockfile).should be_true
    end
  end

  it "resolves a GIT source from the bundler/gems checkout" do
    with_project(project_files_for(GIT_LOCKFILE_TEXT, "gem \"example\", git: \"https://example.com/example.git\"\n", {
      "vendor/bundle/ruby/3.4.0/bundler/gems/example-abcdef123456/example.gemspec" => "Gem::Specification.new\n",
    })) do
      definition = Celerite::Definition.build
      lockfile = definition.lockfile!
      spec = lockfile.specs.find(&.name.==("example")).not_nil!
      gem_dir = Celerite::Commands.installed_gem_dir(definition, spec, lockfile)
      gem_dir.should_not be_nil
      gem_dir.not_nil!.gsub('\\', '/').should end_with("/bundler/gems/example-abcdef123456")
      Celerite::Commands.installed_spec_dir?(definition, spec, lockfile).should be_true
    end
  end

  it "lists GIT checkouts with the short revision and forward-slash paths" do
    with_project(project_files_for(GIT_LOCKFILE_TEXT, "gem \"example\", git: \"https://example.com/example.git\"\n", {
      "vendor/bundle/ruby/3.4.0/bundler/gems/example-abcdef123456/example.gemspec" => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |stdout, stderr| Celerite::Commands.list(stdout, stderr, [] of String) }
      code.should eq(0)
      err.should be_empty
      out.should contain("  * example (0.1.0 abcdef1)")

      code, out, err = capture_command do |stdout, stderr|
        Celerite::Commands.show_info("show", stdout, stderr, ["--paths", "example"])
      end
      code.should eq(0)
      err.should be_empty
      out.should contain("vendor/bundle/ruby/3.4.0/bundler/gems/example-abcdef123456")
      out.should_not contain("\\")
    end
  end

  it "returns nil for a GIT source without a checkout" do
    with_project(project_files_for(GIT_LOCKFILE_TEXT, "gem \"example\", git: \"https://example.com/example.git\"\n")) do
      definition = Celerite::Definition.build
      lockfile = definition.lockfile!
      spec = lockfile.specs.find(&.name.==("example")).not_nil!
      Celerite::Commands.installed_gem_dir(definition, spec, lockfile).should be_nil
      Celerite::Commands.installed_spec_dir?(definition, spec, lockfile).should be_false
    end
  end
end

GROUP_LOCKFILE_TEXT = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    json_pure (2.8.1)
    rake (13.4.2)

PLATFORMS
  #{host_lock_platform}

DEPENDENCIES
  json_pure
  rake

BUNDLED WITH
   4.0.24
LOCK

GROUP_GEMFILE = <<-GEMFILE
source "https://rubygems.org"

gem "json_pure"
gem "rake", group: :test
GEMFILE

MULTI_GROUP_LOCKFILE_TEXT = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    example (1.0.0)
    json_pure (2.8.1)
    rake (13.4.2)

PLATFORMS
  #{host_lock_platform}

DEPENDENCIES
  example
  json_pure
  rake

BUNDLED WITH
   4.0.24
LOCK

MULTI_GROUP_GEMFILE = <<-GEMFILE
source "https://rubygems.org"

gem "json_pure"
gem "rake", group: :test
gem "example", group: :development
GEMFILE

private def with_bridge_server(&)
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

describe "M7 group/with-without filtering" do
  it "check rejects the reference-unknown --without-group switch" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
      })) do
        code, out, err = capture_command { |o, e| Celerite::Commands.check(o, e, ["--without-group", "test"]) }
        code.should eq(15)
        out.should eq("")
        err.should eq("Unknown switches \"--without-group\"\n")
      end
    end
  end

  it "check rejects the reference-unknown --only-group switch" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
      })) do
        code, _out, err = capture_command { |o, e| Celerite::Commands.check(o, e, ["--only-group", "test"]) }
        code.should eq(15)
        err.should eq("Unknown switches \"--only-group\"\n")
      end
    end
  end

  it "check rejects --only-group even when the selected group is installed" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        "vendor/bundle/ruby/3.4.0/gems/rake-13.4.2/lib/rake.rb"       => "",
        "vendor/bundle/ruby/3.4.0/specifications/rake-13.4.2.gemspec" => "Gem::Specification.new\n",
      })) do
        code, _out, err = capture_command { |o, e| Celerite::Commands.check(o, e, ["--only-group", "test"]) }
        code.should eq(15)
        err.should eq("Unknown switches \"--only-group\"\n")
      end
    end
  end

  it "check honors BUNDLE_WITH=test and reports the missing optional gem" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        ".bundle/config"                                                  => "---\nBUNDLE_PATH: \"vendor/bundle\"\nBUNDLE_WITH: \"test\"\n",
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
      })) do
        code, _out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
        code.should eq(1)
        err.should contain("rake (13.4.2)")
      end
    end
  end

  it "check honors BUNDLE_WITH=test when the optional gem is installed" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        ".bundle/config"                                                  => "---\nBUNDLE_PATH: \"vendor/bundle\"\nBUNDLE_WITH: \"test\"\n",
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
        "vendor/bundle/ruby/3.4.0/gems/rake-13.4.2/lib/rake.rb"           => "",
        "vendor/bundle/ruby/3.4.0/specifications/rake-13.4.2.gemspec"     => "Gem::Specification.new\n",
      })) do
        code, out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
        err.should eq("")
        out.should eq("The Gemfile's dependencies are satisfied\n")
        code.should eq(0)
      end
    end
  end

  it "list accepts a space-separated multi-group --only-group list" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
        "vendor/bundle/ruby/3.4.0/gems/rake-13.4.2/lib/rake.rb"           => "",
        "vendor/bundle/ruby/3.4.0/specifications/rake-13.4.2.gemspec"     => "Gem::Specification.new\n",
      })) do
        code, out, err = capture_command { |o, e| Celerite::Commands.list(o, e, ["--only-group", "default", "test"]) }
        err.should eq("")
        out.should eq("Gems included by the bundle:\n  * json_pure (2.8.1)\n  * rake (13.4.2)\nUse `bundle info` to print more detailed information about a gem\n")
        code.should eq(0)
      end
    end
  end

  it "check rejects a space-separated multi-group --only-group list" do
    with_bridge_server do
      with_project(project_files_for(GROUP_LOCKFILE_TEXT, GROUP_GEMFILE, {
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
      })) do
        code, _out, err = capture_command { |o, e| Celerite::Commands.check(o, e, ["--only-group", "default", "test"]) }
        code.should eq(15)
        err.should eq("Unknown switches \"--only-group\"\n")
      end
    end
  end

  it "list accepts a space-separated multi-group --without-group list" do
    with_bridge_server do
      with_project(project_files_for(MULTI_GROUP_LOCKFILE_TEXT, MULTI_GROUP_GEMFILE, {
        "vendor/bundle/ruby/3.4.0/gems/json_pure-2.8.1/lib/json_pure.rb"  => "",
        "vendor/bundle/ruby/3.4.0/specifications/json_pure-2.8.1.gemspec" => "Gem::Specification.new\n",
      })) do
        code, out, err = capture_command { |o, e| Celerite::Commands.list(o, e, ["--without-group", "test", "development"]) }
        err.should eq("")
        out.should eq("Gems included by the bundle:\n  * json_pure (2.8.1)\nUse `bundle info` to print more detailed information about a gem\n")
        code.should eq(0)
      end
    end
  end
end

PLATFORM_LOCKFILE_TEXT = <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
    nokogiri (1.18.10-x64-mingw-ucrt)
      racc (~> 1.4)
    racc (1.8.1)

PLATFORMS
  #{host_lock_platform}

DEPENDENCIES
  nokogiri

BUNDLED WITH
   4.0.24
LOCK

PLATFORM_GEMFILE = <<-GEMFILE
source "https://rubygems.org"

gem "nokogiri"
GEMFILE

describe "M7 platform-specific installed gem discovery" do
  it "check and list resolve the platform-specific gem directory" do
    with_project(project_files_for(PLATFORM_LOCKFILE_TEXT, PLATFORM_GEMFILE, {
      "vendor/bundle/ruby/3.4.0/gems/nokogiri-1.18.10-x64-mingw-ucrt/lib/nokogiri.rb"   => "",
      "vendor/bundle/ruby/3.4.0/specifications/nokogiri-1.18.10-x64-mingw-ucrt.gemspec" => "Gem::Specification.new\n",
      "vendor/bundle/ruby/3.4.0/gems/racc-1.8.1/lib/racc.rb"                            => "",
      "vendor/bundle/ruby/3.4.0/specifications/racc-1.8.1.gemspec"                      => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.check(o, e, [] of String) }
      err.should eq("")
      out.should eq("The Gemfile's dependencies are satisfied\n")
      code.should eq(0)

      code, out, err = capture_command { |o, e| Celerite::Commands.list(o, e, [] of String) }
      err.should eq("")
      out.should eq("Gems included by the bundle:\n  * nokogiri (1.18.10)\n  * racc (1.8.1)\nUse `bundle info` to print more detailed information about a gem\n")
      code.should eq(0)
    end
  end

  it "info reports the platform-specific installed gem" do
    with_project(project_files_for(PLATFORM_LOCKFILE_TEXT, PLATFORM_GEMFILE, {
      "vendor/bundle/ruby/3.4.0/gems/nokogiri-1.18.10-x64-mingw-ucrt/lib/nokogiri.rb"   => "",
      "vendor/bundle/ruby/3.4.0/specifications/nokogiri-1.18.10-x64-mingw-ucrt.gemspec" => "Gem::Specification.new\n",
      "vendor/bundle/ruby/3.4.0/gems/racc-1.8.1/lib/racc.rb"                            => "",
      "vendor/bundle/ruby/3.4.0/specifications/racc-1.8.1.gemspec"                      => "Gem::Specification.new\n",
    })) do
      code, out, err = capture_command { |o, e| Celerite::Commands.show_info("info", o, e, ["nokogiri"]) }
      code.should eq(0)
      err.should eq("")
      out.should contain("  * nokogiri (1.18.10)")
      out.should contain("nokogiri-1.18.10-x64-mingw-ucrt")
    end
  end
end

private def m7_multiplatform_lock(local_platform : String, foreign_platforms : Array(String)) : String
  specs = ([local_platform] + foreign_platforms).sort.map do |platform|
    "    nokogiri (1.18.10-#{platform})"
  end.join("\n")
  platforms = ([local_platform] + foreign_platforms).sort.map { |p| "  #{p}" }.join("\n")
  <<-LOCK
GEM
  remote: https://rubygems.org/
  specs:
#{specs}

PLATFORMS
#{platforms}

DEPENDENCIES
  nokogiri

BUNDLED WITH
   4.0.24
LOCK
end

private def m7_multiplatform_gemfile : String
  "source \"https://rubygems.org\"\n\ngem \"nokogiri\"\n"
end

private def m7_foreign_platforms(local_platform : String) : Array(String)
  candidates = ["x86_64-linux-gnu", "aarch64-linux-gnu", "arm64-darwin-23", "x64-mingw-ucrt"]
  local = Celerite::Gem::Platform.new(local_platform)
  candidates.reject do |candidate|
    candidate == local_platform || Celerite::Gem::Platform.new(candidate).match?(local)
  end.first(2)
end

describe "M7 multi-platform lock convergence (task-368)" do
  it "list and show converge to the current platform variant" do
    local_platform = Celerite::Gem::Platform.local.to_s
    foreign = m7_foreign_platforms(local_platform)
    lockfile = m7_multiplatform_lock(local_platform, foreign)
    local_full_name = "nokogiri-1.18.10-#{local_platform}"

    with_project(project_files_for(lockfile, m7_multiplatform_gemfile, {
      "vendor/bundle/ruby/3.4.0/gems/#{local_full_name}/lib/nokogiri.rb"   => "",
      "vendor/bundle/ruby/3.4.0/specifications/#{local_full_name}.gemspec" => "Gem::Specification.new\n",
    })) do
      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.list(o, e, [] of String) }
      code.should eq(0)
      err.should eq("")
      stdout_text.should contain("  * nokogiri (1.18.10)")
      foreign.each { |p| stdout_text.should_not contain(p) }
      stdout_text.lines.count { |line| line.includes?("nokogiri") }.should eq(1)

      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["nokogiri"]) }
      code.should eq(0)
      err.should eq("")
      stdout_text.should contain(local_full_name)
    end
  end

  it "list and show report the missing current platform variant" do
    local_platform = Celerite::Gem::Platform.local.to_s
    foreign = m7_foreign_platforms(local_platform)
    lockfile = m7_multiplatform_lock(local_platform, foreign)
    local_full_name = "nokogiri-1.18.10-#{local_platform}"

    with_project(project_files_for(lockfile, m7_multiplatform_gemfile, {
      "vendor/bundle/ruby/3.4.0/gems/nokogiri-1.18.10-#{foreign.first}/lib/nokogiri.rb"   => "",
      "vendor/bundle/ruby/3.4.0/specifications/nokogiri-1.18.10-#{foreign.first}.gemspec" => "Gem::Specification.new\n",
    })) do
      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.list(o, e, [] of String) }
      code.should eq(1)
      stdout_text.should eq("")
      err.should contain("Could not find #{local_full_name} in locally installed gems")
      err.should_not contain(foreign.first)

      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["nokogiri"]) }
      code.should eq(7)
      stdout_text.should eq("")
      err.should contain("Could not find #{local_full_name} in locally installed gems")
    end
  end

  it "list and show report foreign-only lock variants instead of silently passing" do
    local_platform = Celerite::Gem::Platform.local.to_s
    foreign = m7_foreign_platforms(local_platform)
    lockfile = m7_multiplatform_lock(local_platform, foreign)
    # Keep only foreign variants in the lock (no local, no ruby row).
    foreign_only_lock = lockfile.lines.reject { |line|
      line.includes?("nokogiri (1.18.10-#{local_platform})") || line.strip == local_platform
    }.join("\n") + "\n"

    with_project(project_files_for(foreign_only_lock, m7_multiplatform_gemfile)) do
      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.list(o, e, [] of String) }
      code.should eq(1)
      stdout_text.should eq("")
      err.should contain("Could not find")
      err.should contain("nokogiri-1.18.10-#{foreign.first}")
      err.should contain("nokogiri-1.18.10-#{foreign.last}")

      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["nokogiri"]) }
      code.should eq(7)
      stdout_text.should eq("")
      err.should contain("Could not find")
      err.should contain("nokogiri-1.18.10-#{foreign.first}")
    end
  end

  it "list --format=json omits foreign platform variants" do
    local_platform = Celerite::Gem::Platform.local.to_s
    foreign = m7_foreign_platforms(local_platform)
    lockfile = m7_multiplatform_lock(local_platform, foreign)
    local_full_name = "nokogiri-1.18.10-#{local_platform}"

    with_project(project_files_for(lockfile, m7_multiplatform_gemfile, {
      "vendor/bundle/ruby/3.4.0/gems/#{local_full_name}/lib/nokogiri.rb"   => "",
      "vendor/bundle/ruby/3.4.0/specifications/#{local_full_name}.gemspec" => "Gem::Specification.new\n",
    })) do
      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.list(o, e, ["--format=json"]) }
      code.should eq(0)
      err.should eq("")
      json = JSON.parse(stdout_text)
      gems = json["gems"].as_a
      gems.size.should eq(1)
      gems.first["name"].as_s.should eq("nokogiri")
      gems.first["version"].as_s.should eq("1.18.10")
      stdout_text.should_not contain(foreign.first)
      stdout_text.should_not contain(foreign.last)
    end
  end

  it "prefers the current platform variant over the ruby fallback row" do
    local_platform = Celerite::Gem::Platform.local.to_s
    foreign = m7_foreign_platforms(local_platform)
    lockfile = m7_multiplatform_lock(local_platform, foreign)
    ruby_row_lock = lockfile.sub("    nokogiri (1.18.10-#{local_platform})",
      "    nokogiri (1.18.10)\n    nokogiri (1.18.10-#{local_platform})")
    local_full_name = "nokogiri-1.18.10-#{local_platform}"

    with_project(project_files_for(ruby_row_lock, m7_multiplatform_gemfile, {
      "vendor/bundle/ruby/3.4.0/gems/#{local_full_name}/lib/nokogiri.rb"   => "",
      "vendor/bundle/ruby/3.4.0/specifications/#{local_full_name}.gemspec" => "Gem::Specification.new\n",
    })) do
      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.list(o, e, [] of String) }
      code.should eq(0)
      err.should eq("")
      stdout_text.lines.count { |line| line.includes?("nokogiri") }.should eq(1)

      code, stdout_text, err = capture_command { |o, e| Celerite::Commands.show_info("show", o, e, ["nokogiri"]) }
      code.should eq(0)
      err.should eq("")
      stdout_text.should contain(local_full_name)
    end
  end
end
