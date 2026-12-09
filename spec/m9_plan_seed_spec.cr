require "./spec_helper"

# task-660 (supersedes task-655 fabricated seed): an install plan can be
# seeded from the gemspec the Ruby bridge already parsed. The seed must come
# from real `op_read_gem_spec` output (RubyGems `spec.to_yaml`), not from the
# package's `metadata.gz` YAML -- those two serializations differ on this
# fixture (metadata.gz keeps `autorequire:` at offset 144 and is 1389 bytes;
# real `spec.to_yaml` omits it and is 1341 bytes). `Installer#stage_install`
# must then call `StaticGemspec.seeded`, never `from_gem`; both plans must
# agree field by field, and the parse log (`CELERITE_PLAN_PARSE_LOG`) is the
# observable counter for which reader ran.
private T655_GEM = File.expand_path("../fixtures/gem-index/gems/json_pure-2.8.1.gem", __DIR__)

private def t655_require_ruby! : Nil
  return if ruby_available?
  fail("task-660: ruby is required on PATH to read real bridge op_read_gem_spec output (Ruby 4.0.6+ expected)")
end

private def t655_real_info(client : Celerite::Bridge::Client, gem_file : String) : Celerite::Bridge::GemSpecInfo
  Celerite::Bridge::GemSpecInfo.from_json(client.read_gem_spec(gem_file).to_json)
end

private def t655_metadata_gz_yaml(gem_file : String) : String
  package = Celerite::GemPackage.read_metadata(gem_file)
  package.metadata_yaml || fail("expected metadata YAML for #{gem_file}")
end

# Rebuilds a GemSpecInfo from a real bridge result with one field swapped.
# Used only for negative cases (missing/tampered metadata_yaml) so the rest
# of the shape still comes from real `op_read_gem_spec` output.
private def t655_info_with_yaml(info : Celerite::Bridge::GemSpecInfo, metadata_yaml : String?) : Celerite::Bridge::GemSpecInfo
  json = JSON.build do |builder|
    builder.object do
      builder.field "name", info.name
      builder.field "version", info.version
      builder.field "platform", info.platform
      builder.field "full_name", info.full_name
      builder.field "executables", info.executables
      builder.field "bindir", info.bindir
      builder.field "required_ruby_version", info.required_ruby_version
      builder.field "required_rubygems_version", info.required_rubygems_version
      builder.field "extensions", info.extensions
      builder.field "licenses", info.licenses || [] of String
      builder.field "metadata_yaml", metadata_yaml if metadata_yaml
      builder.field "require_paths", info.require_paths
      builder.field "original_platform", info.original_platform
      builder.field "all_dependencies" do
        builder.array do
          (info.all_dependencies || [] of Celerite::Bridge::GemSpecInfo::AllDependency).each do |dep|
            builder.object do
              builder.field "name", dep.name
              builder.field "requirement", dep.requirement
              builder.field "type", dep.type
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
  it "uses the real bridge seed and never calls from_gem" do
    t655_require_ruby!
    dir = File.tempname("m9seed-bridge", "spec")
    Dir.mkdir_p(dir)
    log = File.join(dir, "parse.log")
    begin
      t655_with_log(log) do
        with_client do |client|
          info = t655_real_info(client, T655_GEM)

          # Distinguishes real bridge spec.to_yaml from metadata.gz YAML (task-660 P1):
          # metadata.gz keeps a legacy `autorequire:` key and a truncated date; real
          # spec.to_yaml omits `autorequire:` and uses a full-precision date.
          real_yaml = info.metadata_yaml.not_nil!
          metadata_gz_yaml = t655_metadata_gz_yaml(T655_GEM)
          real_yaml.should_not eq(metadata_gz_yaml)
          real_yaml.includes?("\nautorequire:\n").should be_false
          metadata_gz_yaml.includes?("\nautorequire:\n").should be_true
          real_yaml.bytesize.should eq(1341)
          metadata_gz_yaml.bytesize.should eq(1389)

          installer = t655_installer(dir, client)
          staged = installer.stage_gem("json_pure", "2.8.1", "ruby", nil,
            gem_file: T655_GEM, plan_seed: info)
          staged.should_not be_nil
          plan = installer.last_install_plan.not_nil!
          plan.provenance.should eq("bridge")
          plan.schema_version.should eq(Celerite::InstallPlan::SCHEMA_VERSION)

          # End-to-end gate: publish the staged install and confirm the gemspec lands on disk.
          installer.publish_install(staged.not_nil!)
          File.exists?(File.join(dir, "install", "specifications", "json_pure-2.8.1.gemspec")).should be_true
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
    t655_require_ruby!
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

  it "produces a seeded plan equal to the from_gem plan field by field on real bridge output" do
    t655_require_ruby!
    reference = Celerite::StaticGemspec.from_gem(T655_GEM).plan.not_nil!
    with_client do |client|
      info = t655_real_info(client, T655_GEM)
      seed = Celerite::Installer.seed_from(info)
      seed ||= fail("expected the real bridge fields to seed a plan")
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

      # metadata_yaml differs by representation (real bridge uses spec.to_yaml;
      # from_gem reads metadata.gz). They must be semantically equivalent, and the
      # real bridge form must be the to_yaml form (not metadata.gz).
      real_yaml = seeded.metadata_yaml.not_nil!
      metadata_gz_yaml = reference.metadata_yaml.not_nil!
      real_yaml.should_not eq(metadata_gz_yaml)
      real_yaml.includes?("\nautorequire:\n").should be_false
      metadata_gz_yaml.includes?("\nautorequire:\n").should be_true
      real_yaml.bytesize.should eq(1341)
      metadata_gz_yaml.bytesize.should eq(1389)
      real_from_yaml = Celerite::StaticGemspec.parse(real_yaml).plan.not_nil!
      gz_from_yaml = Celerite::StaticGemspec.parse(metadata_gz_yaml).plan.not_nil!
      real_from_yaml.name.should eq(gz_from_yaml.name)
      real_from_yaml.version.should eq(gz_from_yaml.version)
      real_from_yaml.platform.should eq(gz_from_yaml.platform)
      real_from_yaml.full_name.should eq(gz_from_yaml.full_name)
      real_from_yaml.bindir.should eq(gz_from_yaml.bindir)
      real_from_yaml.executables.should eq(gz_from_yaml.executables)
      real_from_yaml.extensions.should eq(gz_from_yaml.extensions)
      real_from_yaml.require_paths.should eq(gz_from_yaml.require_paths)
      real_from_yaml.dependencies.should eq(gz_from_yaml.dependencies)
      real_from_yaml.required_ruby_version.should eq(gz_from_yaml.required_ruby_version)
      real_from_yaml.required_rubygems_version.should eq(gz_from_yaml.required_rubygems_version)
      real_from_yaml.licenses.should eq(gz_from_yaml.licenses)

      # The only intended provenance difference: provenance names the reader.
      seeded.provenance.should eq("bridge")
      reference.provenance.should eq("crystal")
    end
  end

  it "falls back fail-closed when real bridge metadata_yaml is tampered" do
    t655_require_ruby!
    with_client do |client|
      info = t655_real_info(client, T655_GEM)
      real_yaml = info.metadata_yaml.not_nil!
      tampered_yaml = real_yaml.sub("version: 2.8.1", "version: 9.9.9")
      tampered_yaml.should_not eq(real_yaml)

      tampered = t655_info_with_yaml(info, tampered_yaml)
      seed = Celerite::Installer.seed_from(tampered)
      seed ||= fail("expected tampered real-yaml seed to be constructable")
      result = Celerite::StaticGemspec.seeded(T655_GEM, seed)

      result.status.fallback?.should be_true
      result.plan.should be_nil
      result.fallback.not_nil!.code.should eq("seed_mismatch")
    end
  end

  it "falls back instead of crashing when metadata_yaml is missing from real bridge output" do
    t655_require_ruby!
    with_client do |client|
      info = t655_real_info(client, T655_GEM)
      missing = t655_info_with_yaml(info, nil)
      Celerite::Installer.seed_from(missing).should be_nil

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
    t655_require_ruby!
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
