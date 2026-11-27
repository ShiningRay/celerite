require "./spec_helper"

# `Gem::Installer#install` always creates build_info/doc/plugins/extensions
# under the gem home (installer.rb:902-918 `write_build_info_file`,
# :475-484 `generate_plugins` → `Gem.plugindir`), even for a pure-Ruby gem.
# The reference leaves no `bundler.lock` behind once a run finishes. Celerite's
# `Bundler::ProcessLock` now keeps one stable zero-byte hashed lock in
# `CELERITE_CACHE_DIR/process-locks`; closing the lock leaves that cache inode
# available for the next process instead of creating a bundle-root lockfile.
describe "bundle layout" do
  it "creates the RubyGems bookkeeping directories" do
    root = File.join(Dir.tempdir, "celerite-layout-#{Process.pid}-#{rand(1 << 30)}")
    begin
      Celerite::Installer.ensure_layout(root)
      %w[build_info doc plugins extensions].each do |name|
        Dir.exists?(File.join(root, name)).should be_true
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps existing content when the layout is ensured again" do
    root = File.join(Dir.tempdir, "celerite-layout-#{Process.pid}-#{rand(1 << 30)}")
    begin
      Celerite::Installer.ensure_layout(root)
      marker = File.join(root, "build_info", "keep")
      File.write(marker, "keep")
      Celerite::Installer.ensure_layout(root)
      File.read(marker).should eq("keep")
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps the hashed process lock in the cache when the lock closes" do
    root = File.join(Dir.tempdir, "celerite-lock-#{Process.pid}-#{rand(1 << 30)}")
    path = File.join(root, "bundle")
    cache = File.join(root, "cache")
    previous_cache = ENV["CELERITE_CACHE_DIR"]?
    ENV["CELERITE_CACHE_DIR"] = cache
    begin
      lock = Celerite::Commands::ProcessLock.lock(path)
      lock_path = lock.path
      begin
        File.dirname(lock_path).should eq(File.join(cache, "process-locks"))
        File.basename(lock_path).matches?(/\A[0-9a-f]{64}\.lock\z/).should be_true
        lock_path.includes?(path).should be_false
        File.size(lock_path).should eq(0)
        File.exists?(File.join(path, "bundler.lock")).should be_false

        lock.close
        lock.file.closed?.should be_true
        lock.close
        File.file?(lock_path).should be_true
        File.size(lock_path).should eq(0)
        File.exists?(File.join(path, "bundler.lock")).should be_false

        second = Celerite::Commands::ProcessLock.lock(path)
        begin
          second.path.should eq(lock_path)
        ensure
          second.close
        end
      ensure
        lock.close
      end
    ensure
      if previous_cache
        ENV["CELERITE_CACHE_DIR"] = previous_cache
      else
        ENV.delete("CELERITE_CACHE_DIR")
      end
      FileUtils.rm_rf(root)
    end
  end
end
