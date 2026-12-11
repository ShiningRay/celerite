require "./spec_helper"

# task-459: `Installer.installed_checksum` used to hash the vendor-cache / local
# `.gem` fallback with `Digest::SHA256.hexdigest(File.read(path))`, i.e. one
# whole-package read per install. It now streams the same bytes through
# `Checksum.file_sha256_hex` in 64 KiB chunks. These examples pin the two
# contracts that must not drift:
#   * the streamed hex is byte-for-byte the whole-file hex (three real fixtures),
#   * the plan checksum still short-circuits before any file is touched, and the
#     `CELERITE_INSTALL_CHECKSUM_LOG` reuse/read trace is unchanged.
# The separate `C:\Temp` probe (not committed) counts whole-file `File.read`
# calls: parent 1, HEAD 0. Parent red for this spec is the missing
# `Checksum.file_sha256_hex` API (compile-time), recorded in
# `docs/compat-evidence/2026-12-03.md`.
private T459_FIXTURES = [
  "fixtures/gem-index/gems/json_pure-2.6.0.gem",
  "fixtures/gem-index/gems/json_pure-2.8.1.gem",
  "fixtures/gem-index/gems/thor-1.3.2.gem",
]

private def t459_path(relative : String) : String
  File.expand_path("../#{relative}", __DIR__)
end

private def t459_with_checksum_log(path : String, &)
  previous = ENV["CELERITE_INSTALL_CHECKSUM_LOG"]?
  ENV["CELERITE_INSTALL_CHECKSUM_LOG"] = path
  begin
    yield
  ensure
    previous ? (ENV["CELERITE_INSTALL_CHECKSUM_LOG"] = previous) : ENV.delete("CELERITE_INSTALL_CHECKSUM_LOG")
  end
end

describe Celerite::Checksum do
  describe ".file_sha256_hex" do
    it "matches the whole-file digest of every real package fixture" do
      T459_FIXTURES.each do |relative|
        fixture = t459_path(relative)
        File.file?(fixture).should be_true, "missing fixture #{fixture}"
        whole_file_hex = Digest::SHA256.hexdigest(File.read(fixture))
        Celerite::Checksum.file_sha256_hex(fixture).should eq(whole_file_hex)
        Celerite::Installer.installed_checksum(nil, fixture).should eq(whole_file_hex)
      end
    end

    it "raises the same IO error family as the whole-file read" do
      missing = File.join(Dir.tempdir, "celerite-t459-missing-#{Process.pid}.gem")
      File.delete(missing) if File.exists?(missing)
      expect_raises(File::Error) { Digest::SHA256.hexdigest(File.read(missing)) }
      expect_raises(File::Error) { Celerite::Checksum.file_sha256_hex(missing) }

      directory = File.join(Dir.tempdir, "celerite-t459-dir-#{Process.pid}")
      Dir.mkdir_p(directory)
      begin
        # POSIX `read(2)` on a directory raises IO::Error, not File::Error;
        # both are in the same family (File::Error < IO::Error).
        expect_raises(IO::Error) { Celerite::Checksum.file_sha256_hex(directory) }
      ensure
        Dir.delete(directory) if Dir.exists?(directory)
      end
    end
  end
end

describe Celerite::Installer do
  describe ".installed_checksum" do
    it "still reuses the plan checksum without opening the package" do
      fixture = t459_path(T459_FIXTURES.first)
      log = File.join(Dir.tempdir, "celerite-t459-trace-#{Process.pid}.log")
      begin
        t459_with_checksum_log(log) do
          planned = Digest::SHA256.hexdigest("planned bytes, not the package")
          Celerite::Installer.installed_checksum(planned, fixture).should eq(planned)
          Celerite::Installer.installed_checksum(nil, fixture).should eq(Digest::SHA256.hexdigest(File.read(fixture)))
        end
        File.read_lines(log).should eq(["reuse\t#{fixture}", "read\t#{fixture}"])
      ensure
        File.delete(log) if File.exists?(log)
      end
    end

    it "returns nil when no package file backs the fallback" do
      Celerite::Installer.installed_checksum(nil, nil).should be_nil
      Celerite::Installer.installed_checksum(nil, t459_path("fixtures/gem-index/gems")).should be_nil
    end
  end
end
