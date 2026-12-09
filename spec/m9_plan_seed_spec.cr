require "./spec_helper"

# task-655: an install plan can be seeded from the gemspec the Ruby bridge
# already parsed, so a vendor-cache install does not read the same `.gem`
# metadata a second time. `Installer#stage_install` must then call
# `StaticGemspec.seeded`, never `from_gem`; both plans must agree field by
# field, and the parse log (`CELERITE_PLAN_PARSE_LOG`) is the observable
# counter for which reader ran.
private T655_GEM = File.expand_path("../fixtures/gem-index/gems/json_pure-2.8.1.gem", __DIR__)

private def t655_metadata(gem_file : String) : String
  package = Celerite::GemPackage.read_metadata(gem_file)
  package.metadata_yaml || fail("expected metadata YAML for #{gem_file}")
end

private def t655_reference_plan(gem_file : String) : Celerite::InstallPlan
  plan = Celerite::StaticGemspec.parse(t655_metadata(gem_file)).plan
  plan || fail("expected a static plan for #{gem_file}")
end

# The JSON `op_read_gem_spec` now returns. The identity fields come from the
# reference plan; `metadata_yaml`, `require_paths`, `original_platform`, and
# `all_dependencies` are the task-655 additions.
private def t655_info(gem_file : String, include_metadata_yaml : Bool = true) : Celerite::Bridge::GemSpecInfo
  plan = t655_reference_plan(gem_file)
  json = JSON.build do |builder|
    builder.object do
      builder.field "name", plan.name
      builder.field "version", plan.version
      builder.field "platform", plan.platform
      builder.field "full_name", plan.full_name
      builder.field "executables", plan.executables
      builder.field "bindir", plan.bindir
      builder.field "required_ruby_version", plan.required_ruby_version || ">= 0"
      builder.field "required_rubygems_version", plan.required_rubygems_version || ">= 0"
      builder.field "extensions", plan.extensions
      builder.field "licenses", plan.licenses
      builder.field "metadata_yaml", plan.metadata_yaml if include_metadata_yaml
      builder.field "require_paths", plan.require_paths
      builder.field "original_platform", plan.original_platform
      builder.field "all_dependencies" do
        builder.array do
          plan.dependencies.each do |dependency|
            builder.object do
              builder.field "name", dependency.name
              builder.field "requirement", dependency.requirements.join(", ")
              builder.field "type", dependency.type
            end
          end
        end
      end
    end
  end
  Celerite::Bridge::GemSpecInfo.from_json(json)
end

private def t655_log_lines(path : String) : Array(JSON::Any)
  File.read_lines(path).map { |line| JSON.parse(line) }
end

private def t655_with_log(path : String, & : ->) : Nil
  previous = ENV["CELERITE_PLAN_PARSE_LOG"]?
  ENV["CELERITE_PLAN_PARSE_LOG"] = path
  begin
    yield
  ensure
    previous ? (ENV["CELERITE_PLAN_PARSE_LOG"] = previous) : ENV.delete("CELERITE_PLAN_PARSE_LOG")
  end
end

private def t655_installer(dir : String, client : Celerite::Bridge::Client) : Celerite::Installer
  Celerite::Installer.new(File.join(dir, "install"), "4.0.0", client,
    Celerite::Downloader.new("https://example.test", File.join(dir, "download-cache")),
    IO::Memory.new)
end

describe "task-655 install plan seed" do
  it "uses the bridge seed and never calls from_gem" do
    dir = File.tempname("m9seed-bridge", "spec")
    Dir.mkdir_p(dir)
    log = File.join(dir, "parse.log")
    begin
      info = t655_info(T655_GEM)
      t655_with_log(log) do
        with_client do |client|
          installer = t655_installer(dir, client)
          installer.stage_gem("json_pure", "2.8.1", "ruby", nil,
            gem_file: T655_GEM, plan_seed: info)
          plan = installer.last_install_plan.not_nil!
          plan.provenance.should eq("bridge")
          plan.schema_version.should eq(Celerite::InstallPlan::SCHEMA_VERSION)
        end
      end

      lines = t655_log_lines(log)
      lines.size.should eq(1)
      lines.count { |line| line["source"] == "crystal" }.should eq(0)
      lines.count { |line| line["source"] == "bridge" }.should eq(1)
      lines.first["full_name"].as_s.should eq("json_pure-2.8.1")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "falls back to from_gem and records it when no seed is available" do
    dir = File.tempname("m9seed-fallback", "spec")
    Dir.mkdir_p(dir)
    log = File.join(dir, "parse.log")
    begin
      t655_with_log(log) do
        with_client do |client|
          installer = t655_installer(dir, client)
          installer.stage_gem("json_pure", "2.8.1", "ruby", nil, gem_file: T655_GEM)
          plan = installer.last_install_plan.not_nil!
          plan.provenance.should eq("crystal")
        end
      end

      lines = t655_log_lines(log)
      lines.size.should eq(1)
      lines.count { |line| line["source"] == "crystal" }.should eq(1)
      lines.count { |line| line["source"] == "bridge" }.should eq(0)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "produces a seeded plan equal to the from_gem plan field by field" do
    reference = Celerite::StaticGemspec.from_gem(T655_GEM).plan.not_nil!
    seed = Celerite::Installer.seed_from(t655_info(T655_GEM))
    seed ||= fail("expected the bridge fields to seed a plan")
    seeded = Celerite::StaticGemspec.seeded(T655_GEM, seed).plan.not_nil!

    seeded.schema_version.should eq(reference.schema_version)
    seeded.name.should eq(reference.name)
    seeded.version.should eq(reference.version)
    seeded.platform.should eq(reference.platform)
    seeded.full_name.should eq(reference.full_name)
    seeded.bindir.should eq(reference.bindir)
    seeded.original_platform.should eq(reference.original_platform)
    seeded.require_paths.should eq(reference.require_paths)
    seeded.dependencies.should eq(reference.dependencies)
    seeded.executables.should eq(reference.executables)
    seeded.extensions.should eq(reference.extensions)
    seeded.payload_entries.should eq(reference.payload_entries)
    seeded.checksum.should eq(reference.checksum)
    seeded.required_ruby_version.should eq(reference.required_ruby_version)
    seeded.required_rubygems_version.should eq(reference.required_rubygems_version)
    seeded.licenses.should eq(reference.licenses)
    seeded.metadata_yaml.should eq(reference.metadata_yaml)
    # The only intended difference: provenance names the reader.
    seeded.provenance.should eq("bridge")
    reference.provenance.should eq("crystal")
  end

  it "falls back instead of crashing when metadata_yaml is missing" do
    info = t655_info(T655_GEM, include_metadata_yaml: false)
    Celerite::Installer.seed_from(info).should be_nil

    seed = Celerite::StaticGemspec::Seed.new(
      metadata_yaml: "",
      name: "json_pure",
      version: "2.8.1",
      platform: "ruby",
      bindir: "bin",
      executables: [] of String,
      extensions: [] of String,
      require_paths: ["lib"],
      original_platform: nil,
      dependencies: [] of Celerite::InstallPlan::Dependency,
      required_ruby_version: ">= 2.7",
      required_rubygems_version: ">= 0",
      licenses: [] of String,
    )
    result = Celerite::StaticGemspec.seeded(T655_GEM, seed)
    result.status.fallback?.should be_true
    result.plan.should be_nil
    result.fallback.not_nil!.code.should eq("seed_missing_metadata")
  end

  it "writes no parse log at all unless CELERITE_PLAN_PARSE_LOG is set" do
    dir = File.tempname("m9seed-quiet", "spec")
    Dir.mkdir_p(dir)
    log = File.join(dir, "parse.log")
    previous = ENV["CELERITE_PLAN_PARSE_LOG"]?
    ENV.delete("CELERITE_PLAN_PARSE_LOG")
    begin
      Celerite::StaticGemspec.from_gem(T655_GEM)
      File.exists?(log).should be_false

      ENV["CELERITE_PLAN_PARSE_LOG"] = log
      Celerite::StaticGemspec.from_gem(T655_GEM)
      File.exists?(log).should be_true
      File.read_lines(log).size.should eq(1)
    ensure
      previous ? (ENV["CELERITE_PLAN_PARSE_LOG"] = previous) : ENV.delete("CELERITE_PLAN_PARSE_LOG")
      FileUtils.rm_rf(dir)
    end
  end

  it "refuses a plan built under an older schema" do
    stale = Celerite::InstallPlan.new("json_pure", "2.8.1", schema_version: 4)
    dir = File.tempname("m9seed-stale", "spec")
    Dir.mkdir_p(dir)
    begin
      error = nil
      with_client do |client|
        installer = t655_installer(dir, client)
        begin
          installer.stage_install(T655_GEM, "json_pure", "2.8.1", "ruby", "json_pure-2.8.1",
            plan_override: stale)
        rescue ex
          error = ex
        end
      end

      failure = error || fail("expected the stale plan to be rejected")
      failure.should be_a(Celerite::Error)
      failure.message.to_s.should contain("stale install plan schema 4")
      failure.message.to_s.should contain("expected 5")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
