require "./spec_helper"

private T454_ROOT    = File.expand_path(File.join(__DIR__, ".."))
private T454_TMP     = File.join(T454_ROOT, ".tmp-t454-spec")
private T454_FIXTURE = File.join(T454_ROOT, "fixtures/gem-index/gems/json_pure-2.6.0.gem")

private def t454_tmp_path(name : String) : String
  Dir.mkdir_p(T454_TMP)
  File.join(T454_TMP, name)
end

# Counts bytes handed back by reads. A single container pass reads every byte
# exactly once; the former structural pass plus extraction pass read the
# metadata body twice.
private class T454CountingIO < IO
  getter bytes_read : Int64 = 0_i64
  getter read_calls : Int32 = 0

  def initialize(@io : IO)
  end

  def read(slice : Bytes) : Int32
    read = @io.read(slice)
    @bytes_read += read
    @read_calls += 1 if read > 0
    read
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("read-only stream")
  end

  def pos : Int64
    @io.pos.to_i64
  end

  def close : Nil
    @io.close
  end
end

# Builds a valid ustar header; only the fields Celerite::Tar reads matter.
private def t454_tar_header(name : String, size : Int64, typeflag : Char = '0') : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  "0000644".to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size.to_s(8).rjust(11, '0').to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = typeflag.ord.to_u8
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

private def t454_write_tar(path : String, entries : Array(Tuple(String, String))) : Nil
  File.open(path, "wb") do |io|
    entries.each do |name, payload|
      io.write(t454_tar_header(name, payload.bytesize.to_i64))
      io.write(payload.to_slice)
      padding = (512 - (payload.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

# Runs both overloads over the same bytes and asserts identical results. The
# IO overload must not invent diagnostics: the shared-descriptor path is a
# performance change only.
private def t454_compare_with_path(path : String, limit : Int32 = 10 * 1024 * 1024) : Celerite::GemPackage
  expected = Celerite::GemPackage.read_metadata(path, limit: limit)
  actual = File.open(path, "rb") do |io|
    Celerite::GemPackage.read_metadata(io, path, limit: limit)
  end
  actual.status.should eq(expected.status), "status mismatch for #{path}"
  actual.metadata_yaml.should eq(expected.metadata_yaml), "metadata mismatch for #{path}"
  actual.fallback.should eq(expected.fallback), "fallback mismatch for #{path}"
  expected
end

describe "Celerite::GemPackage single scan" do
  it "reads every byte of the container exactly once" do
    File.exists?(T454_FIXTURE).should be_true
    io = T454CountingIO.new(File.open(T454_FIXTURE, "rb"))
    begin
      package = Celerite::GemPackage.read_metadata(io, T454_FIXTURE)
      package.status.should eq(Celerite::GemPackage::Status::Static), "fallback: #{package.fallback}"
      package.fallback.should be_nil
      # The walk stops at the first zero header, so one pass ends just before
      # the trailing zero block. A rewind-and-rescan would read the headers
      # plus the metadata body a second time and exceed this bound.
      (io.bytes_read <= File.size(T454_FIXTURE).to_i64 - 512).should be_true
    ensure
      io.close
    end
  end

  it "returns the same Static result through a shared descriptor" do
    expected = t454_compare_with_path(T454_FIXTURE)
    expected.status.should eq(Celerite::GemPackage::Status::Static)
    expected.metadata_yaml.should_not be_nil
  end

  it "keeps metadata_too_large identical" do
    t454_compare_with_path(T454_FIXTURE, limit: 64).fallback.not_nil!.code.should eq("metadata_too_large")
  end

  it "keeps corrupt_tar identical for non-tar bytes" do
    path = t454_tmp_path("garbage-454.bin")
    begin
      random = Random.new(454_u64)
      File.write(path, Bytes.new(200) { random.rand(256).to_u8 })
      t454_compare_with_path(path).fallback.not_nil!.code.should eq("corrupt_tar")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "keeps missing_metadata identical" do
    path = t454_tmp_path("missing-metadata-454.tar")
    begin
      t454_write_tar(path, [{"data.tar.gz", "payload without metadata"}])
      t454_compare_with_path(path).fallback.not_nil!.code.should eq("missing_metadata")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "keeps duplicate_metadata identical" do
    path = t454_tmp_path("duplicate-metadata-454.tar")
    begin
      t454_write_tar(path, [{"metadata.gz", "not gzip"}, {"metadata.gz", "not gzip"}])
      t454_compare_with_path(path).fallback.not_nil!.code.should eq("duplicate_metadata")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "keeps corrupt_gzip identical" do
    path = t454_tmp_path("corrupt-gzip-454.tar")
    begin
      t454_write_tar(path, [{"metadata.gz", "not a gzip stream"}])
      t454_compare_with_path(path).fallback.not_nil!.code.should eq("corrupt_gzip")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "keeps io_error identical for a missing file" do
    path = t454_tmp_path("missing-454.gem")
    File.delete(path) if File.exists?(path)
    package = Celerite::GemPackage.read_metadata(path)
    package.status.should eq(Celerite::GemPackage::Status::Fallback)
    package.fallback.not_nil!.code.should eq("io_error")
    package.fallback.not_nil!.detail.should start_with("cannot open #{path}:")
  end
end
