require "./spec_helper"
require "digest/sha256"

# M8 task-562 (roadmap L93, slice B2 / slice A): a `path:` source loads its
# gemspecs from `Dir.glob(@glob)` on every command (`bundler/source/path.rb`),
# so adding, removing or editing a gemspec changes what the source can offer
# even when every file the evaluation fingerprint used to hash stays
# byte-identical. The bridge now records the path-source candidate set in
# `verify.sources` (never in `celerite-eval-v1` text) and `Document#verify`
# re-expands it before a cached evaluation is reused.
#
# The examples below pin:
# * the fingerprint stays stable when nothing changed (G1);
# * a summary-only edit and a new sibling candidate change the recorded
#   fingerprint while the lockfile stays byte-identical (C2, C3);
# * a locked `glob:` (not the Gemfile's) drives the expansion (C5);
# * Windows case folding keeps `X.GEMSPEC` a candidate (C8);
# * more than 256 candidates are reported as truncated instead of silently
#   dropping entries (C9);
# * a pure GEM project keeps the GEM evaluation text byte-identical (N1).
private SRC_SERVER_PATH = File.expand_path("../assets/bridge/server.rb", __DIR__)

private SRC_ENV_NAMES = %w[
  HOME USERPROFILE BUNDLE_PATH BUNDLE_GEMFILE CELERITE_BRIDGE_SERVER
  CELERITE_BRIDGE_STATS
]

private def with_src_project(files : Hash(String, String), & : String ->) : Nil
  with_project(files) do |project|
    saved = {} of String => String?
    SRC_ENV_NAMES.each { |name| saved[name] = ENV[name]? }
    ENV["HOME"] = project
    ENV["USERPROFILE"] = project
    ENV["BUNDLE_PATH"] = File.join(project, "bundle")
    ENV.delete("BUNDLE_GEMFILE")
    ENV.delete("CELERITE_BRIDGE_STATS")
    ENV["CELERITE_BRIDGE_SERVER"] = SRC_SERVER_PATH
    begin
      yield project
    ensure
      saved.each do |name, value|
        if value
          ENV[name] = value
        else
          ENV.delete(name)
        end
      end
    end
  end
end

private def src_client : Celerite::Bridge::Client
  Celerite::Bridge::Client.new(server_path: SRC_SERVER_PATH)
end

private def src_wire(client : Celerite::Bridge::Client,
                     gemfile : String) : Celerite::Bridge::EvalFingerprint
  client.evaluate_batch(gemfile, ["fingerprint"]).fingerprint.not_nil!
end

private def src_wire_for(project : String) : Celerite::Bridge::EvalFingerprint
  client = src_client
  begin
    src_wire(client, File.join(project, "Gemfile"))
  ensure
    client.close
  end
end

private def src_sources(wire : Celerite::Bridge::EvalFingerprint) : JSON::Any?
  wire.verify["sources"]?
end

private def src_digest(wire : Celerite::Bridge::EvalFingerprint) : String?
  src_sources(wire).try { |sources| Digest::SHA256.hexdigest(sources.to_json) }
end

private def src_entry_paths(wire : Celerite::Bridge::EvalFingerprint) : Array(String)
  sources = src_sources(wire)
  return [] of String if sources.nil?
  sources.as_a.flat_map do |source|
    source["entries"].as_a.map { |entry| entry["path"].as_s }
  end
end

private def src_lock_sha(project : String) : String
  Digest::SHA256.hexdigest(File.read(File.join(project, "Gemfile.lock")))
end

# Records the four values the design requires per example (stdout marker,
# stderr, exit code, lockfile hash) in the spec output.
private def src_record(label : String, code : Int32, stdout : String,
                       stderr : String, project : String) : Nil
  lock = File.join(project, "Gemfile.lock")
  lock_sha = File.exists?(lock) ? Digest::SHA256.hexdigest(File.read(lock)) : "-"
  puts "[src] #{label} exit=#{code} resolving=#{stdout.includes?("Resolving dependencies")} " \
       "stderr=#{stderr.inspect} lock_sha256=#{lock_sha}"
end

private def src_gemspec(name : String, version : String = "1.0.0",
                        summary : String = "path source fixture") : String
  <<-SPEC
  Gem::Specification.new do |spec|
    spec.name = "#{name}"
    spec.version = "#{version}"
    spec.summary = "#{summary}"
    spec.authors = ["celerite"]
  end
  SPEC
end

private def src_path_gemfile(path : String = "pkgs/foo", gem_name : String = "foo") : String
  <<-GEMFILE
  source "https://rubygems.org"

  path "#{path}" do
    gem "#{gem_name}"
  end
  GEMFILE
end

private def src_runtime(document : Celerite::EvalFingerprint::Document) : Celerite::EvalFingerprint::Runtime
  records = document.records
  Celerite::EvalFingerprint::Runtime.new(
    ruby_version: records["ruby.version"],
    patchlevel: records["ruby.patchlevel"],
    engine: records["ruby.engine"],
    engine_version: records["ruby.engine_version"],
    rubygems_version: records["rubygems.version"],
    bundler_version: records["bundler.version"],
    platform: records["platform"],
  )
end

private def src_document(wire : Celerite::Bridge::EvalFingerprint) : Celerite::EvalFingerprint::Document
  Celerite::EvalFingerprint::Document.parse(wire.text, wire.digest, wire.verify).not_nil!
end

describe "M8 path-source gemspec fingerprint (task-562)" do
  it "keeps the fingerprint stable when nothing changed" do
    pending! "ruby not available" unless ruby_available?
    with_src_project({
      "Gemfile"              => src_path_gemfile,
      "pkgs/foo/foo.gemspec" => src_gemspec("foo"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      src_record("G1 first", code, stdout, stderr, project)
      code.should eq(0)

      lock_sha = src_lock_sha(project)
      first = src_digest(src_wire_for(project))
      first.should_not be_nil, "no source_gemspecs digest recorded for a path source"

      code, stdout, stderr = run_cli(["lock"])
      src_record("G1 second", code, stdout, stderr, project)
      code.should eq(0)
      stdout.should_not contain("Resolving dependencies")
      src_lock_sha(project).should eq(lock_sha)
      src_digest(src_wire_for(project)).should eq(first)
    end
  end

  it "changes the fingerprint when only a gemspec summary changes" do
    pending! "ruby not available" unless ruby_available?
    with_src_project({
      "Gemfile"              => src_path_gemfile,
      "pkgs/foo/foo.gemspec" => src_gemspec("foo", summary: "one"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      src_record("C2 first", code, stdout, stderr, project)
      code.should eq(0)

      lock_sha = src_lock_sha(project)
      first = src_digest(src_wire_for(project))
      first.should_not be_nil, "no source_gemspecs digest recorded for a path source"

      File.write(File.join(project, "pkgs", "foo", "foo.gemspec"),
        src_gemspec("foo", summary: "two"))

      code, stdout, stderr = run_cli(["lock"])
      src_record("C2 second", code, stdout, stderr, project)
      code.should eq(0)
      src_lock_sha(project).should eq(lock_sha)
      src_digest(src_wire_for(project)).should_not eq(first)
    end
  end

  it "changes the fingerprint when a sibling gemspec appears" do
    pending! "ruby not available" unless ruby_available?
    with_src_project({
      "Gemfile"              => src_path_gemfile,
      "pkgs/foo/foo.gemspec" => src_gemspec("foo"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      src_record("C3 first", code, stdout, stderr, project)
      code.should eq(0)

      lock_sha = src_lock_sha(project)
      first = src_digest(src_wire_for(project))
      first.should_not be_nil, "no source_gemspecs digest recorded for a path source"

      Dir.mkdir_p(File.join(project, "pkgs", "foo", "sub2"))
      File.write(File.join(project, "pkgs", "foo", "sub2", "new.gemspec"),
        src_gemspec("brand_new"))

      code, stdout, stderr = run_cli(["lock"])
      src_record("C3 second", code, stdout, stderr, project)
      code.should eq(0)
      src_lock_sha(project).should eq(lock_sha)
      src_digest(src_wire_for(project)).should_not eq(first)
    end
  end

  it "expands the glob recorded in the lockfile instead of the Gemfile" do
    pending! "ruby not available" unless ruby_available?
    lock = <<-LOCK
    PATH
      remote: pkgs/foo
      glob: **/*.gemspec
      specs:
        foo (1.0.0)

    GEM
      remote: https://rubygems.org/
      specs:

    PLATFORMS
      #{host_lock_platform}

    DEPENDENCIES
      foo!

    BUNDLED WITH
       4.0.24
    LOCK
    with_src_project({
      "Gemfile"                         => src_path_gemfile,
      "Gemfile.lock"                    => lock,
      "pkgs/foo/foo.gemspec"            => src_gemspec("foo"),
      "pkgs/foo/deep/inner/baz.gemspec" => src_gemspec("baz"),
    }) do |project|
      wire = src_wire_for(project)
      sources = src_sources(wire)
      sources.should_not be_nil, "no source_gemspecs records for a path source"
      sources = sources.not_nil!.as_a
      sources.size.should eq(1)
      sources[0]["glob"].should eq("**/*.gemspec")
      src_entry_paths(wire).any?(&.ends_with?("/deep/inner/baz.gemspec")).should be_true
    end
  end

  it "counts an upper-case gemspec candidate on Windows" do
    pending! "ruby not available" unless ruby_available?
    {% if flag?(:windows) %}
      with_src_project({
        "Gemfile"                 => src_path_gemfile,
        "pkgs/foo/foo.gemspec"    => src_gemspec("foo"),
        "pkgs/foo/sub2/X.GEMSPEC" => src_gemspec("x"),
      }) do |project|
        wire = src_wire_for(project)
        src_entry_paths(wire).any?(&.ends_with?("/sub2/X.GEMSPEC")).should be_true
        document = src_document(wire)
        document.verify(File.dirname(File.join(project, "Gemfile")), src_runtime(document)).should be_nil
      end
    {% else %}
      pending! "case folding is a Windows behavior"
    {% end %}
  end

  it "reports more than 256 candidates as truncated and does not cache them" do
    pending! "ruby not available" unless ruby_available?
    files = {"Gemfile" => src_path_gemfile, "pkgs/foo/foo.gemspec" => src_gemspec("foo")}
    256.times { |index| files["pkgs/foo/c#{index}.gemspec"] = src_gemspec("c#{index}") }
    with_src_project(files) do |project|
      Celerite::Bridge::EvaluationCache.begin_run
      begin
        wire = src_wire_for(project)
        src_wire_for(project)
        document = src_document(wire)
        document.verify(File.dirname(File.join(project, "Gemfile")), src_runtime(document))
          .should eq("source_gemspec:truncated")
        Celerite::Bridge::EvaluationCache.hits.should eq(0)
        Celerite::Bridge::EvaluationCache.misses.should be >= 1
      ensure
        Celerite::Bridge::EvaluationCache.finish
      end
    end
  end

  it "keeps the GEM evaluation text byte-identical" do
    pending! "ruby not available" unless ruby_available?
    gemfile = "source \"https://rubygems.org\"\n\ngem \"rake\"\n"
    with_src_project({"Gemfile" => gemfile}) do |project|
      first = src_wire_for(project)
      first.text.should_not contain("source.")
      second = src_wire_for(project)
      second.text.should eq(first.text)
    end
  end
end
