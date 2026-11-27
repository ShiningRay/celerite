require "./spec_helper"
require "../src/celerite/cli"

private def with_process_lock_dirs(& : String, String ->) : Nil
  root = File.tempname("celerite-process-lock", "dir")
  Dir.mkdir_p(root)
  bundle = File.join(root, "bundle")
  cache = File.join(root, "cache")
  previous = ENV["CELERITE_CACHE_DIR"]?
  ENV["CELERITE_CACHE_DIR"] = cache
  begin
    yield bundle, cache
  ensure
    if previous
      ENV["CELERITE_CACHE_DIR"] = previous
    else
      ENV.delete("CELERITE_CACHE_DIR")
    end
    FileUtils.rm_rf(root)
  end
end

private def wait_for_process_lock_signal(path : String) : Nil
  deadline = Time.utc + 30.seconds
  until File.exists?(path)
    raise "Timed out waiting for process-lock signal #{path}" if Time.utc >= deadline
    sleep 10.milliseconds
  end
end

private def wait_for_either_process_lock_signal(first : String, second : String) : String
  deadline = Time.utc + 30.seconds
  until File.exists?(first) || File.exists?(second)
    raise "Timed out waiting for one of #{first} or #{second}" if Time.utc >= deadline
    sleep 10.milliseconds
  end
  File.exists?(first) ? first : second
end

private def spawn_process_lock_contender(holder_binary : String, lock_path : String, prefix : String) : Process
  Process.new(
    holder_binary,
    ["contend", lock_path, prefix],
    input: :inherit, output: :inherit, error: :inherit,
  )
end

# Exact pre-task-292 close protocol, kept only as a regression witness. It
# unlocks/closes and then unlinks, and its broad rescue mirrors the old code.
private class LegacyUnlinkProcessLock
  getter file : File
  getter path : String

  def initialize(@file : File, @path : String)
  end

  def self.lock(path : String) : self
    file = File.open(path, "a+")
    file.flock_exclusive
    new(file, path)
  end

  def close : Nil
    @file.flock_unlock
    @file.close
    File.delete(@path) if File.file?(@path)
  rescue
    nil
  end
end

describe Celerite::Commands::ProcessLock do
  it "keeps one hashed cache inode, leaves no bundler.lock, and closes idempotently" do
    with_process_lock_dirs do |bundle, cache|
      first = Celerite::Commands::ProcessLock.lock(bundle)
      first_path = first.path
      begin
        File.dirname(first_path).should eq(File.join(cache, "process-locks"))
        File.basename(first_path).matches?(/\A[0-9a-f]{64}\.lock\z/).should be_true
        first_path.includes?(bundle).should be_false
        File.size(first_path).should eq(0)
        File.file?(File.join(bundle, "bundler.lock")).should be_false

        contender = File.open(first_path, "a+")
        begin
          expect_raises(IO::Error) { contender.flock_exclusive(false) }
          first.close
          contender.flock_exclusive(false)
          contender.flock_unlock
        ensure
          contender.close
        end
        File.read(first_path).should eq("")
      ensure
        first.close
      end

      first.file.closed?.should be_true
      first.close
      File.file?(first_path).should be_true
      File.file?(File.join(bundle, "bundler.lock")).should be_false

      second = Celerite::Commands::ProcessLock.lock(bundle)
      begin
        second.path.should eq(first_path)
      ensure
        second.close
      end
    end
  end

  it "canonicalizes relative roots and Windows path case to the same lock" do
    with_process_lock_dirs do |bundle, _cache|
      relative = File.basename(bundle)
      first = nil.as(Celerite::Commands::ProcessLock?)
      second = nil.as(Celerite::Commands::ProcessLock?)
      third = nil.as(Celerite::Commands::ProcessLock?)
      begin
        Dir.cd(File.dirname(bundle)) do
          first = Celerite::Commands::ProcessLock.lock(relative)
          first.not_nil!.close
          second = Celerite::Commands::ProcessLock.lock(bundle)
          second.not_nil!.path.should eq(first.not_nil!.path)
          second.not_nil!.close

          {% if flag?(:windows) %}
            third = Celerite::Commands::ProcessLock.lock(bundle.upcase)
            third.not_nil!.path.should eq(first.not_nil!.path)
            third.not_nil!.close
          {% end %}
        end
      ensure
        first.try(&.close)
        second.try(&.close)
        third.try(&.close)
      end
    end
  end

  it "defaults to HOME/.celerite/cache/process-locks when no override is set" do
    with_process_lock_dirs do |bundle, _cache|
      home = File.join(File.dirname(bundle), "home")
      Dir.mkdir_p(home)
      previous_home = ENV["HOME"]?
      ENV["HOME"] = home
      ENV.delete("CELERITE_CACHE_DIR")
      begin
        lock = Celerite::Commands::ProcessLock.lock(bundle)
        begin
          File.dirname(lock.path).should eq(File.join(home, ".celerite", "cache", "process-locks"))
        ensure
          lock.close
        end
      ensure
        if previous_home
          ENV["HOME"] = previous_home
        else
          ENV.delete("HOME")
        end
      end
    end
  end

  it "fails closed when neither a cache override nor a home directory exists" do
    with_process_lock_dirs do |bundle, _cache|
      names = %w(CELERITE_CACHE_DIR HOME USERPROFILE HOMEDRIVE HOMEPATH)
      saved = {} of String => String
      names.each { |name| saved[name] = ENV[name] if value = ENV[name]? }
      names.each { |name| ENV.delete(name) }
      begin
        error = expect_raises(Celerite::GenericSystemCallError) do
          Celerite::Commands::ProcessLock.lock(bundle)
        end
        error.message.should contain("no cache directory is available")
      ensure
        names.each { |name| ENV.delete(name) }
        saved.each { |name, value| ENV[name] = value }
      end
    end
  end

  it "preserves the bundle-path PathError and its scoped display path" do
    with_process_lock_dirs do |bundle, cache|
      File.write(bundle, "not a directory")
      error = expect_raises(Celerite::PathError) do
        Celerite::Commands::ProcessLock.lock(bundle, "vendor/bundle/ruby/3.3")
      end
      error.message.should eq(
        "Could not install to path `vendor/bundle/ruby/3.3` because a file already exists at that path. " \
        "Either remove or rename the file so the directory can be created.")
      File.exists?(cache).should be_false
    end
  end

  it "surfaces cache-directory failures instead of treating them as success" do
    with_process_lock_dirs do |bundle, cache|
      File.write(cache, "cache root blocker")
      raised = nil.as(Exception?)
      begin
        Celerite::Commands::ProcessLock.lock(bundle)
      rescue ex
        raised = ex
      end
      raised.should_not be_nil
      (raised.is_a?(File::Error) || raised.is_a?(Celerite::PermissionError)).should be_true
      File.read(cache).should eq("cache root blocker")
      File.file?(File.join(bundle, "bundler.lock")).should be_false
    end
  end

  it "serializes three OS processes through explicit open/acquire/release handshakes" do
    with_process_lock_dirs do |bundle, _cache|
      held = Celerite::Commands::ProcessLock.lock(bundle)
      lock_path = held.path
      holder_source = File.expand_path("fixtures/process_lock_holder.cr", __DIR__)
      holder_binary = File.join(bundle, "process_lock_holder")
      {% if flag?(:windows) %}
        holder_binary += ".exe"
      {% end %}
      build_status = Process.run(
        "crystal", ["build", holder_source, "-o", holder_binary],
        output: STDERR, error: STDERR)
      build_status.success?.should be_true
      second_prefix = File.join(bundle, "second")
      third_prefix = File.join(bundle, "third")
      processes = [] of Process
      waited = false
      begin
        second = spawn_process_lock_contender(holder_binary, lock_path, second_prefix)
        processes << second
        third = spawn_process_lock_contender(holder_binary, lock_path, third_prefix)
        processes << third

        # Both children have opened the stable inode before the holder releases
        # it. This is the exact window the old unlink protocol could split.
        wait_for_process_lock_signal("#{second_prefix}.opened")
        wait_for_process_lock_signal("#{third_prefix}.opened")
        held.close

        acquired = wait_for_either_process_lock_signal(
          "#{second_prefix}.acquired", "#{third_prefix}.acquired")
        winner = acquired.starts_with?(second_prefix) ? second_prefix : third_prefix
        loser = winner == second_prefix ? third_prefix : second_prefix
        File.exists?("#{loser}.acquired").should be_false

        probe = File.open(lock_path, "a+")
        begin
          expect_raises(IO::Error) { probe.flock_exclusive(false) }
        ensure
          probe.close
        end

        File.write("#{winner}.release", "release")
        wait_for_process_lock_signal("#{winner}.released")
        wait_for_process_lock_signal("#{loser}.acquired")

        probe = File.open(lock_path, "a+")
        begin
          expect_raises(IO::Error) { probe.flock_exclusive(false) }
        ensure
          probe.close
        end
        File.write("#{loser}.release", "release")
        wait_for_process_lock_signal("#{loser}.released")

        second_status = second.wait
        third_status = third.wait
        waited = true
        second_status.success?.should be_true
        third_status.success?.should be_true
        File.file?(lock_path).should be_true
        File.file?(File.join(bundle, "bundler.lock")).should be_false
      ensure
        held.close
        File.write("#{second_prefix}.release", "release") unless File.exists?("#{second_prefix}.release")
        File.write("#{third_prefix}.release", "release") unless File.exists?("#{third_prefix}.release")
        processes.each(&.wait) unless waited
      end
    end
  end

  it "witnesses the old unlink inode window on Unix and Windows sharing semantics" do
    dir = File.tempname("celerite-process-lock-legacy", "dir")
    Dir.mkdir_p(dir)
    path = File.join(dir, "bundler.lock")
    begin
      File.write(path, "old-inode")
      holder = LegacyUnlinkProcessLock.lock(path)
      waiter = File.open(path, "a+")
      begin
        holder.close
        if File.file?(path)
          # Some Windows sharing configurations retain the directory entry while
          # the waiter keeps the old handle. That configuration stays on one
          # inode and therefore still excludes a replacement handle.
          waiter.flock_exclusive(false)
          waiter.flock_unlock
          replacement = File.open(path, "a+")
          begin
            expect_raises(IO::Error) { replacement.flock_exclusive(false) }
          ensure
            replacement.close
          end
        else
          # A released, B opened the old inode, A unlinked it, and C created and
          # locked a new inode. B can now lock the old inode while C still holds
          # the new one: two critical sections overlap. Windows can reach this
          # branch too when its share-delete semantics permit unlinking.
          File.write(path, "new-inode")
          replacement = LegacyUnlinkProcessLock.lock(path)
          begin
            waiter.flock_exclusive(false)
            waiter.flock_unlock
            waiter.rewind
            waiter.gets_to_end.should eq("old-inode")
            replacement.file.rewind
            replacement.file.gets_to_end.should eq("new-inode")
          ensure
            replacement.close
          end
        end
      ensure
        waiter.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
