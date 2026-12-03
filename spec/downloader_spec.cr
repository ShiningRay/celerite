require "./spec_helper"
require "../src/celerite"
require "../src/celerite/downloader"

def fixture_index_remote : String
  "file:///" + File.expand_path(File.join(__DIR__, "..", "fixtures", "gem-index")).gsub(/\\/, "/")
end

private TASK389_TMP          = File.expand_path(File.join(__DIR__, "..", ".tmp-t389"))
private TASK389_EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

private def task389_index_root(name : String) : {String, String, String}
  root = File.join(TASK389_TMP, name)
  index_root = File.join(root, "index")
  cache_root = File.join(root, "cache")
  Dir.mkdir_p(File.join(index_root, "gems"))
  {root, index_root, cache_root}
end

private def task389_cleanup(root : String) : Nil
  FileUtils.rm_rf(root)
  Dir.delete(TASK389_TMP) if Dir.exists?(TASK389_TMP) && Dir.children(TASK389_TMP).empty?
end

private def task389_write_gem(path : String, size : Int32) : Nil
  random = Random.new(389_u64)
  buffer = Bytes.new(64 * 1024)
  remaining = size
  File.open(path, "wb") do |io|
    while remaining > 0
      chunk = Math.min(remaining, buffer.size)
      slice = buffer[0, chunk]
      random.random_bytes(slice)
      io.write(slice)
      remaining -= chunk
    end
  end
end

module Celerite
  describe Downloader do
    it "downloads and caches gem packages from a file:// index" do
      cache_root = File.tempname("celerite-dl", "cache")
      downloader = Downloader.new(fixture_index_remote, cache_root)

      path = downloader.fetch("json_pure", "2.8.1", nil, nil)
      File.file?(path).should be_true
      path.should end_with("json_pure-2.8.1.gem")

      # second fetch returns the same cache entry
      downloader.fetch("json_pure", "2.8.1", nil, nil).should eq(path)

      # gem payload parses: tar contains metadata.gz + data.tar.gz
      names = [] of String
      File.open(path, "rb") do |io|
        Tar.each_entry(io) do |entry, _|
          names << entry.name
        end
      end
      names.should contain("metadata.gz")
      names.should contain("data.tar.gz")
      FileUtils.rm_rf(cache_root)
    end

    it "rejects a mismatching checksum and leaves no usable artifact" do
      cache_root = File.tempname("celerite-dl", "cache")
      downloader = Downloader.new(fixture_index_remote, cache_root)
      bad_checksum = "sha256=" + ("ab" * 32)

      expect_raises(Downloader::ChecksumMismatchError) do
        downloader.fetch("json_pure", "2.8.1", nil, bad_checksum)
      end

      # no usable artifact in the cache
      Dir.children(File.join(cache_root, "downloads")).select(&.ends_with?(".gem")).should be_empty
      FileUtils.rm_rf(cache_root)
    end

    it "verifies matching hex checksums" do
      cache_root = File.tempname("celerite-dl", "cache")
      downloader = Downloader.new(fixture_index_remote, cache_root)
      good = Digest::SHA256.hexdigest(
        File.read(File.join(__DIR__, "..", "fixtures", "gem-index", "gems", "json_pure-2.8.1.gem"))
      )
      path = downloader.fetch("json_pure", "2.8.1", nil, good)
      File.file?(path).should be_true
      FileUtils.rm_rf(cache_root)
    end

    it "returns the verified hex from fetch_with_checksum on fresh and cached paths" do
      root, index_root, cache_root = task389_index_root("with-checksum")
      source = File.join(index_root, "gems", "checksum_probe-1.0.gem")
      begin
        File.write(source, "checksum probe artifact\n")
        expected = Digest::SHA256.hexdigest(File.read(source))
        downloader = Downloader.new(file_source_url(index_root), cache_root, 0)

        fresh_path, fresh_checksum = downloader.fetch_with_checksum(
          "checksum_probe", "1.0", nil, "sha256=" + expected.upcase
        )
        fresh_path.should eq(downloader.cached_path("checksum_probe", "1.0", nil))
        fresh_checksum.should eq(expected)

        # Cache hit: delete the source so a re-download would fail; the cached
        # artifact must still produce the verified hex (not just the path).
        File.delete(source)
        cached_path, cached_checksum = downloader.fetch_with_checksum("checksum_probe", "1.0", nil, expected)
        cached_path.should eq(fresh_path)
        cached_checksum.should eq(expected)

        # No checksum supplied: nothing was verified, so no value is invented.
        plain_path, plain_checksum = downloader.fetch_with_checksum("checksum_probe", "1.0", nil, nil)
        plain_path.should eq(fresh_path)
        plain_checksum.should be_nil
      ensure
        task389_cleanup(root)
      end
    end

    it "uses the configured mirror when the original remote is unreachable" do
      cache_root = File.tempname("celerite-dl", "cache")
      missing = file_source_url(File.expand_path(File.join(__DIR__, "..", "fixtures", "no-such-index")))
      downloader = Downloader.new(missing, cache_root, 0, fixture_index_remote)

      path = downloader.fetch("json_pure", "2.8.1", nil, nil)
      File.file?(path).should be_true
      FileUtils.rm_rf(cache_root)
    end

    it "falls back to the original remote when the mirror fails" do
      cache_root = File.tempname("celerite-dl", "cache")
      missing = file_source_url(File.expand_path(File.join(__DIR__, "..", "fixtures", "no-such-index")))
      downloader = Downloader.new(fixture_index_remote, cache_root, 0, missing)

      path = downloader.fetch("json_pure", "2.8.1", nil, nil)
      File.file?(path).should be_true
      FileUtils.rm_rf(cache_root)
    end

    it "keeps the retry count configurable" do
      cache_root = File.tempname("celerite-dl", "cache")
      Downloader.new(fixture_index_remote, cache_root, 0).retries.should eq(0)
      Downloader.new(fixture_index_remote, cache_root, -5).retries.should eq(0)
      Downloader.new(fixture_index_remote, cache_root, 7).retries.should eq(7)
      FileUtils.rm_rf(cache_root)
    end

    it "streams SHA-256 for an 8 MiB artifact and matches the whole-file digest" do
      root, index_root, cache_root = task389_index_root("large")
      source = File.join(index_root, "gems", "stream_probe-1.0.gem")
      size = 8 * 1024 * 1024 + 12_345
      begin
        task389_write_gem(source, size)
        expected = Digest::SHA256.hexdigest(File.read(source))
        downloader = Downloader.new(file_source_url(index_root), cache_root, 0)

        path = downloader.fetch("stream_probe", "1.0", nil, expected)

        File.file?(path).should be_true
        File.size(path).should eq(size)
        Digest::SHA256.hexdigest(File.read(path)).should eq(expected)
        File.read(path).should eq(File.read(source))
      ensure
        task389_cleanup(root)
      end
    end

    it "keeps ChecksumMismatchError status 37 when the artifact is tampered" do
      root, index_root, cache_root = task389_index_root("tampered")
      source = File.join(index_root, "gems", "tamper_probe-1.0.gem")
      begin
        File.write(source, "expected artifact bytes\n")
        expected = Digest::SHA256.hexdigest(File.read(source))
        File.write(source, "tampered artifact bytes\n")
        downloader = Downloader.new(file_source_url(index_root), cache_root, 0)

        error = expect_raises(Downloader::ChecksumMismatchError) do
          downloader.fetch("tamper_probe", "1.0", nil, expected)
        end
        error.status_code.should eq(37)
        error.message.should eq(
          "SHA256 mismatch for tamper_probe-1.0: downloaded artifact does not match the compact index checksum"
        )
        Dir.glob(File.join(cache_root, "downloads", "*.gem")).should be_empty
        Dir.glob(File.join(cache_root, "downloads", "*.tmp")).should be_empty
      ensure
        task389_cleanup(root)
      end
    end

    it "verifies the empty artifact against the known SHA-256" do
      root, index_root, cache_root = task389_index_root("empty")
      source = File.join(index_root, "gems", "empty_probe-1.0.gem")
      begin
        File.write(source, "")
        downloader = Downloader.new(file_source_url(index_root), cache_root, 0)

        path = downloader.fetch("empty_probe", "1.0", nil, TASK389_EMPTY_SHA256)

        File.file?(path).should be_true
        File.size(path).should eq(0)
        Digest::SHA256.hexdigest(File.read(path)).should eq(TASK389_EMPTY_SHA256)
      ensure
        task389_cleanup(root)
      end
    end
  end
end
