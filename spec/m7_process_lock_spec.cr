require "./spec_helper"
require "../src/celerite"

# ProcessLock roundtrip on a writable temp dir. Guards the install/update
# ensure path (`lock.try(&.close)`) against a nil-masking regression: the lock
# must be acquirable and releasable, and a second acquire after close must reuse
# the stable cache inode without leaving bundler.lock in the bundle path.
describe "ProcessLock" do
  it "acquires and releases an exclusive lock on a temp bundle path, re-acquirable" do
    root = File.tempname("celerite-process-lock", "dir")
    Dir.mkdir_p(root)
    bundle_path = File.join(root, "bundle")
    cache = File.join(root, "cache")
    previous = ENV["CELERITE_CACHE_DIR"]?
    ENV["CELERITE_CACHE_DIR"] = cache
    begin
      first = Celerite::Commands::ProcessLock.lock(bundle_path)
      first_path = first.path
      first.close
      first.close

      second = Celerite::Commands::ProcessLock.lock(bundle_path)
      begin
        second.path.should eq(first_path)
      ensure
        second.close
      end

      File.file?(first_path).should be_true
      File.exists?(File.join(bundle_path, "bundler.lock")).should be_false
    ensure
      if previous
        ENV["CELERITE_CACHE_DIR"] = previous
      else
        ENV.delete("CELERITE_CACHE_DIR")
      end
      FileUtils.rm_rf(root)
    end
  end
end
