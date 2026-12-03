require "./spec_helper"

private def payload_root : String
  File.join(Dir.tempdir, "celerite-t399-root")
end

private def payload_root_path : Path
  Path[File.expand_path(payload_root)]
end

private def expect_payload_rejection(entry_name : String, destination : String = payload_root) : Nil
  error = expect_raises(Celerite::Error) do
    Celerite::Installer.payload_destination(destination, entry_name)
  end
  error.message.should eq("path traversal in gem payload: #{entry_name}")
end

private def expect_inside_payload_root(entry_name : String) : String
  resolved = Celerite::Installer.payload_destination(payload_root, entry_name)
  relative = Path[resolved].relative_to?(payload_root_path)
  relative.should_not be_nil
  relative.not_nil!.parts.first?.should_not eq("..")
  resolved
end

describe Celerite::Installer do
  describe ".payload_destination" do
    it "accepts a nested payload path" do
      resolved = expect_inside_payload_root("lib/demo.rb")
      resolved.should eq(File.expand_path(File.join(payload_root, "lib", "demo.rb")))
    end

    it "accepts a payload path with a ./ prefix" do
      resolved = expect_inside_payload_root("./lib/demo.rb")
      resolved.should eq(File.expand_path(File.join(payload_root, "lib", "demo.rb")))
    end

    it "accepts a payload path written with Windows separators" do
      resolved = expect_inside_payload_root("lib\\demo.rb")
      resolved.should eq(File.expand_path("lib\\demo.rb", payload_root))
    end

    it "accepts a deeper nested payload path" do
      resolved = expect_inside_payload_root("lib/demo/version.rb")
      resolved.should eq(File.expand_path(File.join(payload_root, "lib", "demo", "version.rb")))
    end

    it "accepts a path that normalizes back inside the root" do
      resolved = expect_inside_payload_root("lib/../lib/demo.rb")
      resolved.should eq(File.expand_path(File.join(payload_root, "lib", "demo.rb")))
    end

    it "accepts a directory entry inside the root" do
      resolved = expect_inside_payload_root("lib/")
      resolved.should eq(File.expand_path("lib/", payload_root))
    end

    it "accepts a sibling-looking name that is really inside the root" do
      resolved = expect_inside_payload_root("lib/demo-1.0-evil/payload.rb")
      resolved.should eq(File.expand_path(File.join(payload_root, "lib", "demo-1.0-evil", "payload.rb")))
    end

    it "accepts the root itself as the '.' entry" do
      resolved = expect_inside_payload_root(".")
      resolved.should eq(File.expand_path(payload_root))
    end

    it "accepts the root itself as the empty entry name" do
      resolved = expect_inside_payload_root("")
      resolved.should eq(File.expand_path(payload_root))
    end

    it "rejects a parent-directory escape" do
      expect_payload_rejection("../escape.rb")
    end

    it "rejects a parent-directory escape buried under a subdirectory" do
      expect_payload_rejection("a/../../x.rb")
    end

    it "rejects a case-variant sibling of the root" do
      # `Path#relative_to?` folds case on Windows, so a `../DEMO-1.0/x.rb`
      # entry escaped a `demo-1.0` root before the case-sensitive string check
      # was added; that check must reject it on Windows and Linux alike.
      destination = File.join(Dir.tempdir, "celerite-t400", "gems", "demo-1.0")
      expect_payload_rejection("../DEMO-1.0/x.rb", destination)
    end

    it "rejects an absolute payload path" do
      expect_payload_rejection("/etc/passwd")
    end

    it "rejects a sibling directory that only shares the root's string prefix" do
      expect_payload_rejection("../demo-1.0-evil/payload.rb")
    end

    it "rejects a deeper parent-directory escape" do
      expect_payload_rejection("../../outside.rb")
    end

    {% if flag?(:windows) %}
      it "rejects a Windows-separator parent-directory escape" do
        expect_payload_rejection("..\\escape.rb")
      end

      it "rejects an absolute Windows drive path" do
        expect_payload_rejection("C:/Windows/win.ini")
      end
    {% end %}
  end
end
