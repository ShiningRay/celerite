require "./spec_helper"

# task-453: the install path publishes the checksum the plan already carries
# (`InstallPlan#checksum`) instead of re-reading the whole `.gem` for CHECKSUMS.
# These examples pin the decision `Installer.installed_checksum` makes for the
# publish step; the real install path (worker fetch -> plan -> published
# CHECKSUMS) is covered by the fast-path specs and by the parent/child install
# evidence in `docs/compat-evidence/2026-12-03.md`.
private def t453_package(body : String) : String
  path = File.join(Dir.tempdir, "celerite-t453-#{Process.pid}-#{Time.utc.to_unix_ms}.gem")
  File.write(path, body)
  path
end

describe Celerite::Installer do
  describe ".installed_checksum" do
    it "reuses the plan checksum without reading the package" do
      package = t453_package("bytes that are not the planned digest")
      begin
        planned = Digest::SHA256.hexdigest("different bytes")
        Celerite::Installer.installed_checksum(planned, package).should eq(planned)
      ensure
        File.delete(package) if File.exists?(package)
      end
    end

    it "digests the package when no plan checksum reached the install path" do
      package = t453_package("payload")
      begin
        expected = Digest::SHA256.hexdigest("payload")
        Celerite::Installer.installed_checksum(nil, package).should eq(expected)
      ensure
        File.delete(package) if File.exists?(package)
      end
    end

    it "returns nil when neither a plan checksum nor a package file exists" do
      Celerite::Installer.installed_checksum(nil, nil).should be_nil
      missing = File.join(Dir.tempdir, "celerite-t453-missing-#{Process.pid}.gem")
      Celerite::Installer.installed_checksum(nil, missing).should be_nil
    end
  end
end
