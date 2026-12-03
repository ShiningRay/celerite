require "./spec_helper"

private TASK391_ROOT = File.expand_path(File.join(__DIR__, ".."))
private TASK391_TMP  = File.join(TASK391_ROOT, ".tmp-t391")

private TASK391_FIXTURES = [
  {"fixtures/gem-index/gems/json_pure-2.6.0.gem", "json_pure"},
  {"fixtures/gem-index-locked-deps/gems/net-smtp-0.5.1.gem", "net-smtp"},
  {"spec/fixtures/build-args/gems/build-args-demo-1.0.0.gem", "build-args-demo"},
]

# `pkg/` is gitignored and the spec suite does not build release gems, so a
# clean checkout has no packaged celerite gem. The three checked-in fixtures
# cover the static path in CI; this artifact is asserted when present.
private TASK391_PKG_GEM = File.join(TASK391_ROOT, "pkg", "celerite-0.1.0-x64-mingw-ucrt.gem")

private def task391_path(relative : String) : String
  File.join(TASK391_ROOT, relative)
end

private def task391_tmp_path(name : String) : String
  Dir.mkdir_p(TASK391_TMP)
  File.join(TASK391_TMP, name)
end

private def task391_fallback(path : String, expected_code : String, limit : Int32 = 10 * 1024 * 1024) : Celerite::GemPackage::Fallback
  package = Celerite::GemPackage.read_metadata(path, limit: limit)
  package.status.should eq(Celerite::GemPackage::Status::Fallback), "expected Fallback for #{path}"
  package.metadata_yaml.should be_nil, "expected no metadata_yaml for #{path}"
  details = package.fallback || fail("expected fallback details for #{path}")
  details.code.should eq(expected_code), "unexpected fallback code for #{path}"
  details
end

# Builds a valid ustar header. Only the fields read by Celerite::Tar are
# meaningful; the checksum keeps the synthetic fixture a well-formed tar.
private def task391_tar_header(name : String, size : Int64, typeflag : Char = '0') : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  "0000644".to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size_field = size.to_s(8).rjust(11, '0')
  size_field.to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = typeflag.ord.to_u8
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = 0x30_u8
  header[264] = 0x30_u8
  header[148, 8].fill(0x20_u8)
  checksum = 0_u64
  header.each { |byte| checksum += byte }
  checksum_field = checksum.to_s(8).rjust(6, '0')
  checksum_field.to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = 0x20_u8
  header
end

private def task391_write_tar(path : String, entries : Array(Tuple(String, String))) : Nil
  File.open(path, "wb") do |io|
    entries.each do |name, payload|
      io.write(task391_tar_header(name, payload.bytesize.to_i64))
      io.write(payload.to_slice)
      padding = (512 - (payload.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

private def task391_remove(path : String) : Nil
  File.delete(path) if File.exists?(path)
end

describe Celerite::GemPackage do
  it "reads metadata.gz from the checked-in .gem fixtures" do
    TASK391_FIXTURES.each do |relative, name|
      path = task391_path(relative)
      File.exists?(path).should be_true, "missing fixture #{relative}"
      package = Celerite::GemPackage.read_metadata(path)
      package.status.should eq(Celerite::GemPackage::Status::Static), "expected Static for #{relative}"
      package.fallback.should be_nil, "expected no fallback for #{relative}"
      yaml = package.metadata_yaml || fail("expected metadata_yaml for #{relative}")
      yaml.starts_with?("--- !ruby/object:Gem::Specification").should be_true, "unexpected metadata prologue for #{relative}"
      yaml.lines.any? { |line| line == "name: #{name}" }.should be_true, "expected name: #{name} in #{relative}"
    end
  end

  if File.exists?(TASK391_PKG_GEM)
    it "reads metadata.gz from the packaged celerite gem" do
      package = Celerite::GemPackage.read_metadata(TASK391_PKG_GEM)
      package.status.should eq(Celerite::GemPackage::Status::Static)
      package.fallback.should be_nil
      yaml = package.metadata_yaml || fail("expected metadata_yaml from #{TASK391_PKG_GEM}")
      yaml.starts_with?("--- !ruby/object:Gem::Specification").should be_true
      yaml.lines.any? { |line| line == "name: celerite" }.should be_true
    end
  end

  it "falls back with metadata_too_large when metadata.gz exceeds the limit" do
    path = task391_path("fixtures/gem-index/gems/json_pure-2.6.0.gem")
    task391_fallback(path, "metadata_too_large", limit: 64)
    # The uncompressed metadata is larger than 64 bytes as well; the entry
    # size check must reject it before the payload is read.
    File.size(path).should be > 64
  end

  it "falls back with io_error for a missing file" do
    path = task391_path(File.join(".tmp-t391", "missing-391.gem"))
    task391_fallback(path, "io_error")
  end

  it "falls back with corrupt_tar for non-tar bytes" do
    path = task391_tmp_path("garbage-391.bin")
    begin
      random = Random.new(391_u64)
      bytes = Bytes.new(200) { random.rand(256).to_u8 }
      File.write(path, bytes)
      task391_fallback(path, "corrupt_tar")
    ensure
      task391_remove(path)
    end
  end

  it "falls back with missing_metadata when only data.tar.gz is present" do
    path = task391_tmp_path("missing-metadata-391.tar")
    begin
      task391_write_tar(path, [{"data.tar.gz", "payload without metadata"}])
      task391_fallback(path, "missing_metadata")
    ensure
      task391_remove(path)
    end
  end

  it "falls back with duplicate_metadata when metadata.gz appears twice" do
    path = task391_tmp_path("duplicate-metadata-391.tar")
    begin
      task391_write_tar(path, [{"metadata.gz", "not gzip"}, {"metadata.gz", "not gzip"}])
      task391_fallback(path, "duplicate_metadata")
    ensure
      task391_remove(path)
    end
  end

  it "falls back with corrupt_gzip when metadata.gz is not a gzip stream" do
    path = task391_tmp_path("corrupt-gzip-391.tar")
    begin
      task391_write_tar(path, [{"metadata.gz", "not a gzip stream"}])
      task391_fallback(path, "corrupt_gzip")
    ensure
      task391_remove(path)
    end
  end
end
