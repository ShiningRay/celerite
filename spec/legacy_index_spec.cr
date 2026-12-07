require "./spec_helper"
require "../src/celerite/legacy_index"

private def legacy_index_fixture(name : String) : String
  File.join(__DIR__, "..", "fixtures", "gem-index", name)
end

private def legacy_index_bytes(payload : Bytes) : Bytes
  buffer = IO::Memory.new
  buffer.write_byte(4_u8)
  buffer.write_byte(8_u8)
  buffer.write(payload)
  buffer.to_slice
end

private def legacy_index_long(value : Int32) : Bytes
  return Bytes[0_u8] if value == 0
  return Bytes[(value + 5).to_u8] if value > 0 && value <= 122
  return Bytes[(256 + value - 5).to_u8] if value < 0 && value >= -123

  if value > 0
    magnitude = value.to_u32
    bytes = [] of UInt8
    4.times do
      break if magnitude == 0 && bytes.size > 0
      bytes << (magnitude & 0xff).to_u8
      magnitude >>= 8
      break if magnitude == 0
    end
    Bytes.new(([bytes.size.to_u8] + bytes).to_unsafe, bytes.size + 1)
  else
    # Negative multi-byte: encode as (2**(8*n) + value) in little-endian.
    count = 4
    magnitude = (1_i64 << (8 * count)) + value.to_i64
    bytes = [] of UInt8
    count.times do
      bytes << (magnitude & 0xff).to_u8
      magnitude >>= 8
    end
    # Trim trailing 0xff bytes? No — keep fixed width by count. Use minimal count.
    trimmed = bytes.dup
    while trimmed.size > 1 && trimmed.last == 0xff_u8
      # only trim if the sign bit of the remaining value is still set
      remaining = trimmed[0, trimmed.size - 1]
      sign_bit_set = (remaining.last & 0x80_u8) != 0_u8
      break unless sign_bit_set
      trimmed = remaining
    end
    Bytes.new(([(256 - trimmed.size).to_u8] + trimmed).to_unsafe, trimmed.size + 1)
  end
end

private def legacy_index_string(text : String) : Bytes
  content = text.to_slice
  ivar_name = Bytes[0x3a_u8]
  ivar_name = Bytes[ivar_name[0], legacy_index_long(1)[0], 'E'.ord.to_u8]

  IO::Memory.new.tap do |buffer|
    buffer.write_byte(0x49_u8) # I
    buffer.write_byte(0x22_u8) # "
    buffer.write(legacy_index_long(content.size))
    buffer.write(content)
    buffer.write(legacy_index_long(1)) # one ivar
    buffer.write(ivar_name)
    buffer.write_byte(0x54_u8) # T
  end.to_slice
end

private def legacy_index_array(items : Array(Bytes)) : Bytes
  IO::Memory.new.tap do |buffer|
    buffer.write_byte(0x5b_u8) # [
    buffer.write(legacy_index_long(items.size))
    items.each { |item| buffer.write(item) }
  end.to_slice
end

describe Celerite::LegacyIndex do
  it "parses specs.4.8.gz fixture with object links and platform values" do
    entries = Celerite::LegacyIndex.parse_gz(legacy_index_fixture("specs.4.8.gz"))

    entries.size.should eq(5)
    entries.map { |entry| {entry.name, entry.version, entry.platform} }.should eq([
      {"json_pure", "2.6.0", "ruby"},
      {"json_pure", "2.8.1", "ruby"},
      {"nokogiri", "1.17.2", "x86_64-linux"},
      {"racc", "1.8.1", "ruby"},
      {"thor", "1.3.2", "ruby"},
    ])
  end

  it "parses prerelease_specs.4.8.gz as an empty array" do
    entries = Celerite::LegacyIndex.parse_gz(legacy_index_fixture("prerelease_specs.4.8.gz"))

    entries.should be_empty
  end

  it "parses latest_specs.4.8.gz without crashing" do
    entries = Celerite::LegacyIndex.parse_gz(legacy_index_fixture("latest_specs.4.8.gz"))

    entries.size.should eq(4)
    entries.first.should eq(Celerite::LegacyIndex::Entry.new("json_pure", "2.8.1", "ruby"))
    entries[1].platform.should eq("x86_64-linux")
  end

  it "rejects bad gzip with an offset-free decompression error" do
    expect_raises(Celerite::LegacyIndexError, /cannot decompress/) do
      Celerite::LegacyIndex.parse_gz(legacy_index_fixture("specs.4.8"))
    end
  end

  it "rejects unknown marshal tags and reports the tag and offset" do
    payload = legacy_index_bytes(Bytes[0x6d_u8]) # 'm' is not a supported marshal tag

    error = expect_raises(Celerite::LegacyIndexError) do
      Celerite::LegacyIndex.parse(payload)
    end
    error.message.should eq("unsupported marshal tag 0x6d at offset 2")
  end

  it "rejects tuples whose arity is not 3 and reports the offset" do
    bad_tuple = legacy_index_array([
      legacy_index_string("json_pure"),
      legacy_index_string("ruby"),
    ] of Bytes)
    payload = legacy_index_bytes(legacy_index_array([bad_tuple] of Bytes))

    error = expect_raises(Celerite::LegacyIndexError) do
      Celerite::LegacyIndex.parse(payload)
    end
    error.message.should eq("expected 3-element tuple (got 2) at offset 4")
  end

  it "rejects a non-Array root and reports the offset" do
    payload = legacy_index_bytes(legacy_index_string("not-an-index"))

    error = expect_raises(Celerite::LegacyIndexError) do
      Celerite::LegacyIndex.parse(payload)
    end
    error.message.should eq("expected Array root at offset 2")
  end

  it "rejects an oversized entry count before materializing tuples" do
    # Array tag '[' followed by Marshal long 500001 (0x03, 0x21, 0xA1, 0x07 little-endian).
    payload = legacy_index_bytes(Bytes[0x5b_u8, 0x03_u8, 0x21_u8, 0xa1_u8, 0x07_u8])

    error = expect_raises(Celerite::LegacyIndexError) do
      Celerite::LegacyIndex.parse(payload)
    end
    error.message.should eq("array length 500001 exceeds limit 500000 at offset 2")
  end

  it "rejects trailing bytes after the root object" do
    payload = legacy_index_bytes(Bytes[0x5b_u8, 0x00_u8, 0x00_u8]) # empty array + trailing 0x00

    error = expect_raises(Celerite::LegacyIndexError) do
      Celerite::LegacyIndex.parse(payload)
    end
    error.message.should eq("trailing bytes after marshal root at offset 4")
  end

  it "rejects marshal version mismatches" do
    payload = Bytes[5_u8, 8_u8, 0x5b_u8, 0x00_u8]

    error = expect_raises(Celerite::LegacyIndexError) do
      Celerite::LegacyIndex.parse(payload)
    end
    error.message.should eq("unsupported marshal version 5.8 at offset 0")
  end
end
