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

private def cold_lock_candidate(name : String, version : String, platform : String,
                                dependencies : Array(Celerite::Resolver::DepSpec) = [] of Celerite::Resolver::DepSpec) : Celerite::Resolver::IndexSpec
  Celerite::Resolver::IndexSpec.new(
    name,
    Celerite::Gem::Version.new(version),
    Celerite::Gem::Platform.new(platform),
    dependencies,
    Celerite::Gem::Requirement.new,
    Celerite::Gem::Requirement.new,
    Digest::SHA256.hexdigest("#{name}-#{version}-#{platform}")
  )
end

private def cold_lock_resolved(name : String, version : String,
                               platform : String = "x86_64-linux-gnu") : Celerite::Resolution::ResolvedSpec
  candidate = cold_lock_candidate(name, version, platform)
  Celerite::Resolution::ResolvedSpec.new(
    name,
    candidate.version,
    candidate.platform_ruby? ? nil : candidate.platform.to_s,
    [] of Celerite::Lockfile::SpecDependency,
    candidate.checksum,
    0,
    "GEM",
    nil,
    "https://rubygems.org"
  )
end

private def cold_lock_evaluation(primary_name : String = "nokogiri",
                                 primary_version : String = "1.19.7") : Celerite::Bridge::GemfileEvaluation
  Celerite::Bridge::GemfileEvaluation.from_json(%({
    "gemfile":"Gemfile",
    "dependencies":[
      {"name":"#{primary_name}","requirements":["= #{primary_version}"],"groups":["default"],"platforms":[],"autorequire":[],"force_ruby_platform":null,"gemspec_dev_dep":false,"source":null},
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
                           candidates : Hash(String, Array(Celerite::Resolver::IndexSpec)),
                           resolved_specs : Array(Celerite::Resolution::ResolvedSpec)? = nil) : ColdLockPlatformResolution
    specs = resolved_specs || [cold_lock_resolved("nokogiri", "1.19.7"), cold_lock_resolved("prism", "2.1.0")]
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

  it "keeps native extra platforms when a resolved gem depends on metadata-only bundler" do
    with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
      with_client do |client|
        definition = Celerite::Definition.build
        bundler_dependency = [
          Celerite::Resolver::DepSpec.new("bundler", Celerite::Gem::Requirement.new),
        ]
        candidates = {
          "rails" => COLD_LOCK_PLATFORMS.map { |platform|
            cold_lock_candidate("rails", "8.0.2", platform, bundler_dependency)
          },
          "prism" => COLD_LOCK_PLATFORMS.map { |platform|
            cold_lock_candidate("prism", "2.1.0", platform)
          },
        }
        resolved_specs = [
          cold_lock_resolved("rails", "8.0.2"),
          cold_lock_resolved("prism", "2.1.0"),
        ]
        resolution = ColdLockPlatformResolution.from_candidates(
          definition, cold_lock_evaluation("rails", "8.0.2"), client, candidates, resolved_specs
        )
        resolution.add_checksums = true

        parsed = Celerite::Lockfile::Parser.parse(
          resolution.generated_lockfile(Celerite::Gem::Platform.new("x86_64-linux")).to_lock,
          "Gemfile.lock"
        )

        parsed.platforms.should eq(COLD_LOCK_PLATFORMS)
        parsed.platforms.should_not contain("x86_64-linux")
        parsed.platforms.should_not contain("ruby")
        parsed.specs.size.should eq(16)
        parsed.specs.count(&.name.==("rails")).should eq(8)
        parsed.specs.count(&.name.==("prism")).should eq(8)
        parsed.specs.select(&.name.==("rails")).map(&.platform.not_nil!).sort.should eq(COLD_LOCK_PLATFORMS)
        parsed.specs.any?(&.name.==("bundler")).should be_false
        parsed.checksums.size.should eq(16)
      end
    end
  end

  it "rejects ruby when a selected ruby variant depends on an unresolved gem" do
    with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
      with_client do |client|
        definition = Celerite::Definition.build
        mini_portile_dependency = [
          Celerite::Resolver::DepSpec.new("mini_portile2", Celerite::Gem::Requirement.new),
        ]
        candidates = {
          "nokogiri" => COLD_LOCK_PLATFORMS.map { |platform|
            cold_lock_candidate("nokogiri", "1.19.7", platform)
          } + [cold_lock_candidate("nokogiri", "1.19.7", "ruby", mini_portile_dependency)],
          "prism" => COLD_LOCK_PLATFORMS.map { |platform|
            cold_lock_candidate("prism", "2.1.0", platform)
          } + [cold_lock_candidate("prism", "2.1.0", "ruby")],
        }
        resolution = ColdLockPlatformResolution.from_candidates(definition, cold_lock_evaluation, client, candidates)
        resolution.add_checksums = true

        parsed = Celerite::Lockfile::Parser.parse(
          resolution.generated_lockfile(Celerite::Gem::Platform.new("x86_64-linux")).to_lock,
          "Gemfile.lock"
        )

        parsed.platforms.should eq(COLD_LOCK_PLATFORMS)
        parsed.platforms.should_not contain("ruby")
        parsed.specs.size.should eq(16)
        parsed.checksums.size.should eq(16)
        parsed.specs.select { |spec| spec.name == "nokogiri" }.any?(&.platform.nil?).should be_false
        parsed.specs.select { |spec| spec.name == "prism" }.any?(&.platform.nil?).should be_false
        parsed.checksums.select { |entry| entry.name == "nokogiri" }.any?(&.platform.nil?).should be_false
        parsed.checksums.select { |entry| entry.name == "prism" }.any?(&.platform.nil?).should be_false
      end
    end
  end

  it "keeps ruby when every resolved gem has a complete ruby-only variant" do
    with_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do
      with_client do |client|
        definition = Celerite::Definition.build
        prism_dependency = [
          Celerite::Resolver::DepSpec.new("prism", Celerite::Gem::Requirement.new),
        ]
        candidates = {
          "nokogiri" => [cold_lock_candidate("nokogiri", "1.19.7", "ruby", prism_dependency)],
          "prism"    => [cold_lock_candidate("prism", "2.1.0", "ruby")],
        }
        ruby_specs = [
          cold_lock_resolved("nokogiri", "1.19.7", "ruby"),
          cold_lock_resolved("prism", "2.1.0", "ruby"),
        ]
        resolution = ColdLockPlatformResolution.from_candidates(
          definition, cold_lock_evaluation, client, candidates, ruby_specs
        )
        resolution.add_checksums = true
        # Isolate extra-platform admission: the resolved graph is ruby-only,
        # while the injected Linux row is explicitly removed from the lock.
        resolution.removed_platforms = ["x86_64-linux"]

        parsed = Celerite::Lockfile::Parser.parse(
          resolution.generated_lockfile(Celerite::Gem::Platform.new("x86_64-linux")).to_lock,
          "Gemfile.lock"
        )

        parsed.platforms.should eq(["ruby"])
        parsed.specs.size.should eq(2)
        parsed.checksums.size.should eq(2)
        parsed.specs.all?(&.platform.nil?).should be_true
        parsed.checksums.all?(&.platform.nil?).should be_true
      end
    end
  end
end
