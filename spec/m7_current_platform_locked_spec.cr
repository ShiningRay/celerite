require "./spec_helper"
require "../src/celerite"

# task-319: Bundler 4.0.24 `Definition#add_current_platform` keeps a more
# specific compatible lock platform instead of appending `x86_64-linux` beside
# an existing `x86_64-linux-gnu` row (`definition.rb:844-857`). Exercise the
# decision with explicit local platforms so the Windows and third-platform
# cases do not depend on the host running the spec.
private def locked_platform_project(platforms : Array(String), force_ruby : Bool) : Hash(String, String)
  lock = String.build do |io|
    io << "GEM\n"
    io << "  remote: https://rubygems.org/\n"
    io << "  specs:\n\n"
    io << "PLATFORMS\n"
    platforms.each { |platform| io << "  #{platform}\n" }
    io << "\nDEPENDENCIES\n\n"
    io << "BUNDLED WITH\n  4.0.24\n"
  end
  {
    "Gemfile"        => "source \"https://rubygems.org\"\n",
    "Gemfile.lock"   => lock,
    ".bundle/config" => "---\nBUNDLE_FORCE_RUBY_PLATFORM: \"#{force_ruby}\"\n",
  }
end

private def rewrite_platforms(platforms : Array(String), local : Celerite::Gem::Platform,
                              force_ruby : Bool = false,
                              added : Array(String) = [] of String,
                              removed : Array(String) = [] of String,
                              normalize : Bool = false) : Array(String)
  pending! "ruby not available" unless ruby_available?
  result = [] of String
  with_project(locked_platform_project(platforms, force_ruby)) do
    with_client do |client|
      resolution = Celerite::Resolution.new(Celerite::Definition.build, false, client)
      resolution.progress = IO::Memory.new
      resolution.added_platforms = added
      resolution.removed_platforms = removed
      resolution.normalize_platforms = normalize
      text = resolution.lockfile_rewrite_text(local)
      result = Celerite::Lockfile::Parser.parse(text, "Gemfile.lock").platforms
    end
  end
  result
end

describe "task-319 current_platform_locked?" do
  it "matches the local platform against a more specific GNU Linux lock row" do
    Celerite::Resolution.current_platform_locked?(
      Celerite::Gem::Platform.new("x86_64-linux"), ["x86_64-linux-gnu"]
    ).should be_true
  end

  it "does not match an unrelated third platform" do
    Celerite::Resolution.current_platform_locked?(
      Celerite::Gem::Platform.new("x86_64-linux"), ["arm64-darwin-24"]
    ).should be_false
  end

  it "accepts ruby-only locks where the generic local platform is ruby" do
    Celerite::Resolution.current_platform_locked?(
      Celerite::Gem::Platform.new("x86_64-linux"), ["ruby"]
    ).should be_true
  end

  it "rejects ruby-only locks on Windows" do
    Celerite::Resolution.current_platform_locked?(
      Celerite::Gem::Platform.new("x64-mingw-ucrt"), ["ruby"]
    ).should be_false
  end

  it "matches the universal Windows platform" do
    Celerite::Resolution.current_platform_locked?(
      Celerite::Gem::Platform.new("x64-mingw-ucrt"), ["universal-mingw"]
    ).should be_true
  end
end

describe "task-319 lockfile platform emission" do
  it "does not append x86_64-linux when x86_64-linux-gnu already covers it" do
    rewrite_platforms(["x86_64-linux-gnu"], Celerite::Gem::Platform.new("x86_64-linux"))
      .should eq(["x86_64-linux-gnu"])
  end

  it "still appends the local platform when no lock row is compatible" do
    rewrite_platforms(["arm64-darwin-24"], Celerite::Gem::Platform.new("x86_64-linux"))
      .should eq(["arm64-darwin-24", "x86_64-linux"])
  end

  it "keeps a Linux ruby-only lock to one platform" do
    rewrite_platforms(["ruby"], Celerite::Gem::Platform.new("x86_64-linux"))
      .should eq(["ruby"])
  end

  it "adds the Windows native platform beside a ruby-only lock" do
    rewrite_platforms(["ruby"], Celerite::Gem::Platform.new("x64-mingw-ucrt"))
      .should eq(["ruby", "x64-mingw-ucrt"])
  end

  it "keeps universal-mingw without appending the concrete Windows platform" do
    rewrite_platforms(["universal-mingw"], Celerite::Gem::Platform.new("x64-mingw-ucrt"))
      .should eq(["universal-mingw"])
  end

  it "appends an unrelated third platform" do
    rewrite_platforms(["x86_64-linux-gnu"], Celerite::Gem::Platform.new("arm64-darwin-24"))
      .should eq(["arm64-darwin-24", "x86_64-linux-gnu"])
  end

  it "keeps force-ruby behavior without adding the native platform" do
    rewrite_platforms(["x86_64-linux-gnu"], Celerite::Gem::Platform.new("x86_64-linux"), force_ruby: true)
      .should eq(["ruby", "x86_64-linux-gnu"])
  end

  it "preserves add, remove, and normalize behavior around the compatibility check" do
    rewrite_platforms(
      ["x86_64-linux-gnu", "arm64-darwin-24"],
      Celerite::Gem::Platform.new("x86_64-linux"),
      added: ["x86_64-linux-musl"],
      removed: ["arm64-darwin-24"],
      normalize: true,
    ).should eq(["x86_64-linux-gnu", "x86_64-linux-musl"])
  end
end
