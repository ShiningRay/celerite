require "./spec_helper"
require "../src/celerite"

private COLD_LOCK_PLATFORMS = %w[
  aarch64-linux-gnu
  aarch64-linux-musl
  arm-linux-gnu
  arm-linux-musl
  arm64-darwin
  x86_64-darwin
  x86_64-linux-gnu
  x86_64-linux-musl
]

private def cold_lock_candidate(name : String, version : String, platform : String) : Celerite::Resolver::IndexSpec
  Celerite::Resolver::IndexSpec.new(
    name,
    Celerite::Gem::Version.new(version),
    Celerite::Gem::Platform.new(platform),
    [] of Celerite::Resolver::DepSpec,
    Celerite::Gem::Requirement.new,
    Celerite::Gem::Requirement.new,
    Digest::SHA256.hexdigest("#{name}-#{version}-#{platform}")
  )
end

private def cold_lock_resolved(name : String, version : String) : Celerite::Resolution::ResolvedSpec
  candidate = cold_lock_candidate(name, version, "x86_64-linux-gnu")
  Celerite::Resolution::ResolvedSpec.new(
    name,
    candidate.version,
    candidate.platform.to_s,
    [] of Celerite::Lockfile::SpecDependency,
    candidate.checksum,
    0,
    "GEM",
    nil,
    "https://rubygems.org"
  )
end

private def cold_lock_evaluation : Celerite::Bridge::GemfileEvaluation
  Celerite::Bridge::GemfileEvaluation.from_json(%({
    "gemfile":"Gemfile",
    "dependencies":[
      {"name":"nokogiri","requirements":["= 1.19.7"],"groups":["default"],"platforms":[],"autorequire":[],"force_ruby_platform":null,"gemspec_dev_dep":false,"source":null},
      {"name":"prism","requirements":["= 2.1.0"],"groups":["default"],"platforms":[],"autorequire":[],"force_ruby_platform":null,"gemspec_dev_dep":false,"source":null}
    ],
    "sources":[{"name":null,"type":"Rubygems","remotes":["https://rubygems.org"]}],
    "ruby":null,"ruby_version":null,"ruby_patchlevel":null,"ruby_engine":null,
    "ruby_engine_version":null,"bundler_version":"4.0.24",
    "gemfile_sha256":"#{"0" * 64}","warnings":[]
  }))
end

class ColdLockPlatformResolution < Celerite::Resolution
  property candidates : Hash(String, Array(Celerite::Resolver::IndexSpec)) = {} of String => Array(Celerite::Resolver::IndexSpec)

  def self.from_candidates(definition : Celerite::Definition,
                           evaluation : Celerite::Bridge::GemfileEvaluation,
                           bridge : Celerite::Bridge::Client,
                           candidates : Hash(String, Array(Celerite::Resolver::IndexSpec))) : ColdLockPlatformResolution
    specs = [cold_lock_resolved("nokogiri", "1.19.7"), cold_lock_resolved("prism", "2.1.0")]
    instance = new(definition, false, bridge, evaluation, specs,
      [] of Celerite::Resolution::ResolvedSpec, nil)
    instance.candidates = candidates
    instance.bundler_cache_path = nil
    instance
  end

  private def index_specs_for(name : String) : Array(Celerite::Resolver::IndexSpec)
    @candidates[name]? || [] of Celerite::Resolver::IndexSpec
  end
end

describe "Gem::Platform.generic" do
  [
    "aarch64-linux-gnu",
    "aarch64-linux-musl",
    "arm-linux-gnu",
    "arm-linux-musl",
    "arm64-darwin",
    "x86_64-darwin",
    "x86_64-linux",
    "x86_64-linux-gnu",
    "x86_64-linux-musl",
    "x86_64-darwin-24",
  ].each do |platform|
    it "maps #{platform} to the generic Ruby platform" do
      Celerite::Gem::Platform.generic(Celerite::Gem::Platform.new(platform)).ruby?.should be_true
    end
  end

  it "keeps MinGW on a non-Ruby generic platform" do
    generic = Celerite::Gem::Platform.generic(Celerite::Gem::Platform.new("x64-mingw-ucrt"))
    generic.ruby?.should be_false
    generic.to_s.should eq("universal-mingw")
  end
end

describe "task-329 cold lock platform parity" do
  it "emits every complete native platform, variant, and checksum while folding x86_64-linux" do
    with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
      with_client do |client|
        definition = Celerite::Definition.build
        candidates = {
          "nokogiri" => COLD_LOCK_PLATFORMS.map { |platform| cold_lock_candidate("nokogiri", "1.19.7", platform) },
          "prism"    => COLD_LOCK_PLATFORMS.map { |platform| cold_lock_candidate("prism", "2.1.0", platform) },
        }
        resolution = ColdLockPlatformResolution.from_candidates(definition, cold_lock_evaluation, client, candidates)
        resolution.add_checksums = true

        lock = resolution.generated_lockfile(Celerite::Gem::Platform.new("x86_64-linux"))
        parsed = Celerite::Lockfile::Parser.parse(lock.to_lock, "Gemfile.lock")

        parsed.platforms.should eq(COLD_LOCK_PLATFORMS)
        parsed.platforms.should_not contain("x86_64-linux")
        parsed.platforms.should_not contain("ruby")
        parsed.specs.size.should eq(16)
        parsed.specs.count(&.name.==("nokogiri")).should eq(8)
        parsed.specs.count(&.name.==("prism")).should eq(8)
        parsed.specs.select(&.name.==("nokogiri")).map(&.platform.not_nil!).sort.should eq(COLD_LOCK_PLATFORMS)
        parsed.specs.select(&.name.==("prism")).map(&.platform.not_nil!).sort.should eq(COLD_LOCK_PLATFORMS)
        parsed.checksums.size.should eq(16)
        parsed.checksums.count(&.name.==("nokogiri")).should eq(8)
        parsed.checksums.count(&.name.==("prism")).should eq(8)
      end
    end
  end
end
