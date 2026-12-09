require "./spec_helper"

private TASK393_ROOT = File.expand_path(File.join(__DIR__, ".."))
private TASK393_TMP  = File.join(TASK393_ROOT, ".tmp-t393")

private TASK393_BASE_YAML = "--- !ruby/object:Gem::Specification\nname: demo\nversion: 1.0.0\n"

# Ruby truth measured on 2026-12-03 with Ruby 4.0.6 / RubyGems 4.0.24:
#
#   ruby -rrubygems/package -e 's = Gem::Package.new(ARGV[0]).spec;
#     p [s.name, s.version.to_s, s.platform.to_s, s.full_name, s.bindir,
#        s.executables, s.extensions, s.require_paths, s.dependencies.size,
#        s.required_ruby_version.to_s, s.required_rubygems_version.to_s,
#        s.licenses]' <fixture>
#
# The fixtures are checked in, so these values are stable. For
# build-args-demo the Ruby process that has the extension installed reports an
# absolute extension path prepended to `require_paths`; the plan must use the
# metadata value (`["lib"]`), not the local installation state.
private TASK393_FIXTURES = [
  {
    path:                      "fixtures/gem-index/gems/json_pure-2.6.0.gem",
    name:                      "json_pure",
    version:                   "2.6.0",
    platform:                  "ruby",
    full_name:                 "json_pure-2.6.0",
    bindir:                    "bin",
    executables:               [] of String,
    extensions:                [] of String,
    require_paths:             ["lib"],
    dependency_count:          0,
    required_ruby_version:     ">= 2.3",
    required_rubygems_version: ">= 0",
    licenses:                  ["Ruby"],
  },
  {
    path:                      "fixtures/gem-index-locked-deps/gems/net-smtp-0.5.1.gem",
    name:                      "net-smtp",
    version:                   "0.5.1",
    platform:                  "ruby",
    full_name:                 "net-smtp-0.5.1",
    bindir:                    "bin",
    executables:               [] of String,
    extensions:                [] of String,
    require_paths:             ["lib"],
    dependency_count:          1,
    required_ruby_version:     ">= 0",
    required_rubygems_version: ">= 0",
    licenses:                  [] of String,
  },
  {
    path:                      "spec/fixtures/build-args/gems/build-args-demo-1.0.0.gem",
    name:                      "build-args-demo",
    version:                   "1.0.0",
    platform:                  "ruby",
    full_name:                 "build-args-demo-1.0.0",
    bindir:                    "bin",
    executables:               [] of String,
    extensions:                ["ext/extconf.rb"],
    require_paths:             ["lib"],
    dependency_count:          0,
    required_ruby_version:     ">= 0",
    required_rubygems_version: ">= 0",
    licenses:                  [] of String,
  },
]

private def task393_path(relative : String) : String
  File.join(TASK393_ROOT, relative)
end

private def task393_tmp_path(name : String) : String
  Dir.mkdir_p(TASK393_TMP)
  File.join(TASK393_TMP, name)
end

private def task393_static(relative : String) : Celerite::InstallPlan
  path = task393_path(relative)
  File.exists?(path).should be_true, "missing fixture #{relative}"
  result = Celerite::StaticGemspec.from_gem(path)
  result.status.should eq(Celerite::StaticGemspec::Status::Static), "expected Static for #{relative}"
  result.fallback.should be_nil, "expected no fallback for #{relative}"
  result.plan || fail("expected an install plan for #{relative}")
end

private def task393_parse_fallback(yaml : String, code : String) : Nil
  result = Celerite::StaticGemspec.parse(yaml)
  result.status.should eq(Celerite::StaticGemspec::Status::Fallback), "expected Fallback for #{code}"
  result.plan.should be_nil, "expected no plan for #{code}"
  detail = result.fallback || fail("expected fallback detail for #{code}")
  detail.code.should eq(code), "expected #{code}, got #{detail.code}: #{detail.detail}"
end

private def task393_gem_fallback(path : String, code : String) : Nil
  result = Celerite::StaticGemspec.from_gem(path)
  result.status.should eq(Celerite::StaticGemspec::Status::Fallback), "expected Fallback for #{code}"
  result.plan.should be_nil, "expected no plan for #{code}"
  detail = result.fallback || fail("expected fallback detail for #{code}")
  detail.code.should eq(code), "expected #{code}, got #{detail.code}: #{detail.detail}"
end

# Builds a valid ustar header. Only the fields read by Celerite::Tar are
# meaningful; the checksum keeps the synthetic fixture a well-formed tar.
private def task393_tar_header(name : String, size : Int64) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  "0000644".to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size.to_s(8).rjust(11, '0').to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = '0'.ord.to_u8
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = 0x30_u8
  header[264] = 0x30_u8
  header[148, 8].fill(0x20_u8)
  checksum = 0_u64
  header.each { |byte| checksum += byte }
  checksum.to_s(8).rjust(6, '0').to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = 0x20_u8
  header
end

private def task393_write_tar(path : String, entries : Array(Tuple(String, String))) : Nil
  File.open(path, "wb") do |io|
    entries.each do |name, payload|
      io.write(task393_tar_header(name, payload.bytesize.to_i64))
      io.write(payload.to_slice)
      padding = (512 - (payload.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

private def task393_remove(path : String) : Nil
  File.delete(path) if File.exists?(path)
end

describe Celerite::StaticGemspec do
  it "parses the three checked-in gemspec fixtures into the RubyGems values" do
    TASK393_FIXTURES.each do |fixture|
      plan = task393_static(fixture[:path])

      plan.name.should eq(fixture[:name]), "name for #{fixture[:path]}"
      plan.version.should eq(fixture[:version]), "version for #{fixture[:path]}"
      plan.platform.should eq(fixture[:platform]), "platform for #{fixture[:path]}"
      plan.full_name.should eq(fixture[:full_name]), "full_name for #{fixture[:path]}"
      plan.bindir.should eq(fixture[:bindir]), "bindir for #{fixture[:path]}"
      plan.executables.should eq(fixture[:executables]), "executables for #{fixture[:path]}"
      plan.extensions.should eq(fixture[:extensions]), "extensions for #{fixture[:path]}"
      plan.require_paths.should eq(fixture[:require_paths]), "require_paths for #{fixture[:path]}"
      plan.dependencies.size.should eq(fixture[:dependency_count]), "dependency count for #{fixture[:path]}"
      plan.required_ruby_version.should eq(fixture[:required_ruby_version]), "required_ruby_version for #{fixture[:path]}"
      plan.required_rubygems_version.should eq(fixture[:required_rubygems_version]), "required_rubygems_version for #{fixture[:path]}"
      plan.licenses.should eq(fixture[:licenses]), "licenses for #{fixture[:path]}"
      plan.schema_version.should eq(Celerite::InstallPlan::SCHEMA_VERSION)
      plan.metadata_yaml.should_not be_nil
      plan.checksum.should be_nil
      plan.original_platform.should be_nil
    end
  end

  it "carries a legacy original_platform and a normalized checksum" do
    yaml = TASK393_BASE_YAML +
           "platform: ruby\n" +
           "original_platform: x86_64-linux\n"
    result = Celerite::StaticGemspec.parse(yaml, checksum: "sha256=" + "A" * 64)
    result.status.should eq(Celerite::StaticGemspec::Status::Static)
    plan = result.plan || fail("expected an install plan")

    plan.platform.should eq("ruby")
    plan.original_platform.should eq("x86_64-linux")
    plan.checksum.should eq("a" * 64)
    plan.schema_version.should eq(Celerite::InstallPlan::SCHEMA_VERSION)
    plan.metadata_yaml.should eq(yaml)

    empty = Celerite::StaticGemspec.parse(TASK393_BASE_YAML + "original_platform: \"\"\n").plan
    empty.should_not be_nil
    empty.not_nil!.original_platform.should be_nil
  end

  it "passes an explicit checksum through from_gem" do
    result = Celerite::StaticGemspec.from_gem(
      task393_path("fixtures/gem-index/gems/json_pure-2.6.0.gem"),
      checksum: "B" * 64,
    )
    result.status.should eq(Celerite::StaticGemspec::Status::Static)
    result.plan.not_nil!.checksum.should eq("b" * 64)
  end

  it "rejects a numeric original_platform with bad_type" do
    task393_parse_fallback(TASK393_BASE_YAML + "original_platform: 42\n", "bad_type")
  end

  it "rejects a mapping original_platform with unsupported_tag" do
    task393_parse_fallback(TASK393_BASE_YAML + "original_platform:\n  cpu: x86_64\n", "unsupported_tag")
  end

  it "normalizes the net-smtp runtime dependency" do
    plan = task393_static("fixtures/gem-index-locked-deps/gems/net-smtp-0.5.1.gem")
    plan.dependencies.size.should eq(1)
    dependency = plan.dependencies.first
    dependency.name.should eq("net-protocol")
    dependency.type.should eq("runtime")
    dependency.requirements.should eq([">= 0"])
  end

  it "reports native extensions from the gemspec" do
    task393_static("fixtures/gem-index/gems/json_pure-2.6.0.gem")
      .has_native_extensions.should be_false

    plan = task393_static("spec/fixtures/build-args/gems/build-args-demo-1.0.0.gem")
    plan.extensions.should eq(["ext/extconf.rb"])
    plan.has_native_extensions.should be_true
  end

  it "rejects a non-mapping root with not_mapping" do
    task393_parse_fallback("--- !ruby/object:Gem::Specification\n- 1\n", "not_mapping")
  end

  it "rejects a non-Specification root tag with unsupported_tag" do
    task393_parse_fallback("--- !ruby/object:Other\nname: demo\nversion: 1.0.0\n", "unsupported_tag")
  end

  it "rejects keys outside the whitelist with unknown_key" do
    task393_parse_fallback(TASK393_BASE_YAML + "evil_field: 1\n", "unknown_key")
  end

  it "rejects YAML aliases/anchors with alias_rejected" do
    yaml = "--- !ruby/object:Gem::Specification\nname: &demo_name demo\nversion: *demo_name\n"
    task393_parse_fallback(yaml, "alias_rejected")
  end

  it "rejects a wrong scalar type with bad_type" do
    task393_parse_fallback(TASK393_BASE_YAML + "executables: 42\n", "bad_type")
  end

  it "rejects a missing name with missing_field" do
    task393_parse_fallback("--- !ruby/object:Gem::Specification\nversion: 1.0.0\n", "missing_field")
  end

  it "rejects YAML nesting deeper than eight collections with too_deep" do
    yaml = TASK393_BASE_YAML +
           "metadata:\n" +
           "  a:\n" +
           "    b:\n" +
           "      c:\n" +
           "        d:\n" +
           "          e:\n" +
           "            f:\n" +
           "              g:\n" +
           "                h: i\n"
    task393_parse_fallback(yaml, "too_deep")
  end

  it "rejects a sequence with more than 4096 entries with too_large" do
    yaml = TASK393_BASE_YAML + "executables:\n" + ("  - x\n" * 4097)
    task393_parse_fallback(yaml, "too_large")
  end

  it "propagates io_error from GemPackage for a missing gem" do
    path = task393_tmp_path("missing-393.gem")
    task393_remove(path)
    task393_gem_fallback(path, "io_error")
  end

  it "propagates corrupt_tar from GemPackage for garbage bytes" do
    path = task393_tmp_path("garbage-393.gem")
    begin
      random = Random.new(393_u64)
      File.write(path, Bytes.new(200) { random.rand(256).to_u8 })
      task393_gem_fallback(path, "corrupt_tar")
    ensure
      task393_remove(path)
    end
  end

  it "propagates missing_metadata from GemPackage when metadata.gz is absent" do
    path = task393_tmp_path("missing-metadata-393.tar")
    begin
      task393_write_tar(path, [{"data.tar.gz", "payload without metadata"}])
      task393_gem_fallback(path, "missing_metadata")
    ensure
      task393_remove(path)
    end
  end

  it "propagates metadata_too_large from GemPackage before reading the payload" do
    path = task393_tmp_path("metadata-too-large-393.gem")
    begin
      File.open(path, "wb") do |io|
        io.write(task393_tar_header("metadata.gz", 10_i64 * 1024 * 1024 + 1))
      end
      task393_gem_fallback(path, "metadata_too_large")
    ensure
      task393_remove(path)
    end
  end

  it "propagates corrupt_gzip from GemPackage for a non-gzip metadata entry" do
    path = task393_tmp_path("corrupt-gzip-393.tar")
    begin
      task393_write_tar(path, [{"metadata.gz", "not a gzip stream"}])
      task393_gem_fallback(path, "corrupt_gzip")
    ensure
      task393_remove(path)
    end
  end

  it "propagates duplicate_metadata from GemPackage when metadata.gz appears twice" do
    path = task393_tmp_path("duplicate-metadata-393.tar")
    begin
      task393_write_tar(path, [{"metadata.gz", "not gzip"}, {"metadata.gz", "not gzip"}])
      task393_gem_fallback(path, "duplicate_metadata")
    ensure
      task393_remove(path)
    end
  end

  it "keeps InstallPlan arrays independent of the constructor arguments" do
    executables = ["bin/demo"]
    extensions = ["ext/extconf.rb"]
    require_paths = ["lib"]
    licenses = ["MIT"]
    dependency_requirements = [">= 1.0"]
    dependencies = [
      Celerite::InstallPlan::Dependency.new("dep", "runtime", dependency_requirements),
    ]

    plan = Celerite::InstallPlan.new(
      name: "demo",
      version: "1.0.0",
      executables: executables,
      extensions: extensions,
      require_paths: require_paths,
      licenses: licenses,
      dependencies: dependencies,
    )

    executables << "bin/mutated"
    extensions << "ext/mutated.cr"
    require_paths << "src"
    licenses << "Apache-2.0"
    dependency_requirements << "< 2.0"
    dependencies.clear

    plan.executables.should eq(["bin/demo"])
    plan.extensions.should eq(["ext/extconf.rb"])
    plan.require_paths.should eq(["lib"])
    plan.licenses.should eq(["MIT"])
    plan.dependencies.size.should eq(1)
    plan.dependencies.first.requirements.should eq([">= 1.0"])
    plan.has_native_extensions.should be_true
  end

  it "exposes value semantics and immutable array reads" do
    plan = task393_static("fixtures/gem-index-locked-deps/gems/net-smtp-0.5.1.gem")
    plan.is_a?(Celerite::InstallPlan).should be_true

    mapped = plan.dependencies.map(&.name)
    mapped.should eq(["net-protocol"])
    plan.dependencies.map(&.name).should eq(["net-protocol"])

    duplicated = plan.dependencies.dup
    duplicated.clear
    plan.dependencies.size.should eq(1)

    copy = plan
    copy.name.should eq("net-smtp")
    copy.schema_version.should eq(Celerite::InstallPlan::SCHEMA_VERSION)
  end

  it "applies the documented defaults and platform suffix" do
    plan = Celerite::InstallPlan.new(name: "demo", version: "1.0.0")
    plan.platform.should eq("ruby")
    plan.bindir.should eq("bin")
    plan.require_paths.should eq(["lib"])
    plan.executables.should eq([] of String)
    plan.extensions.should eq([] of String)
    plan.has_native_extensions.should be_false
    plan.full_name.should eq("demo-1.0.0")
    plan.required_ruby_version.should be_nil
    plan.required_rubygems_version.should be_nil

    native = Celerite::InstallPlan.new(name: "demo", version: "1.0.0", platform: "x86_64-linux")
    native.full_name.should eq("demo-1.0.0-x86_64-linux")
  end

  it "does not let callers mutate executables through the getter" do
    plan = Celerite::InstallPlan.new(
      name: "demo",
      version: "1.0.0",
      executables: ["bin/demo"],
    )

    returned = plan.executables
    returned << "bin/injected"

    plan.executables.should eq(["bin/demo"])

    first = plan.executables
    second = plan.executables
    first.object_id.should_not eq(second.object_id)
  end

  it "does not let callers mutate dependency requirements through the getter" do
    dependency = Celerite::InstallPlan::Dependency.new("dep", "runtime", [">= 1.0"])
    plan = Celerite::InstallPlan.new(name: "demo", version: "1.0.0", dependencies: [dependency])

    returned = plan.dependencies
    returned.first.requirements << ">= 9"
    returned.clear

    plan.dependencies.size.should eq(1)
    plan.dependencies.first.requirements.should eq([">= 1.0"])

    first = plan.dependencies.first.requirements
    second = plan.dependencies.first.requirements
    first.object_id.should_not eq(second.object_id)
  end

  it "keeps a struct copy from mutating the original through getters" do
    plan = Celerite::InstallPlan.new(
      name: "demo",
      version: "1.0.0",
      executables: ["bin/demo"],
      dependencies: [Celerite::InstallPlan::Dependency.new("dep", "runtime", [">= 1.0"])],
    )

    copy = plan
    copy.executables << "bin/copied"
    copy.dependencies.first.requirements << ">= 9"

    plan.executables.should eq(["bin/demo"])
    plan.dependencies.first.requirements.should eq([">= 1.0"])
    copy.executables.should eq(["bin/demo"])
    copy.dependencies.first.requirements.should eq([">= 1.0"])
  end
end
