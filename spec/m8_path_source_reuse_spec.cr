require "./spec_helper"
require "digest/sha256"

# M8 task-572 (roadmap L93/B2, slice B): a `path:` source re-resolves only when
# the `(name, version, platform)` set or a retained spec's runtime dependency
# set changes (reference `Bundler::Definition#specs_for_source_changed?`,
# `vendor/reference/v4.0.24/definition.rb:942-950`, which delegates to
# `Index#dependencies_eql?`; `dependencies_eql?` is not vendored in this repo).
# A pure gemspec body change keeps the lock byte-identical and exits 0, and the
# candidate-set digest produced in slice A is bound into the fast-path reuse key
# without entering the `celerite-eval-v1` document digest.
#
# Pinned here:
# * C1: content-only edit -> reuse, byte-identical lock, exit 0, no "Resolving";
# * C4: one added runtime dependency -> re-resolve and a new lock dependency line;
# * C7: a new glob-matched sibling gemspec -> fingerprint moves, reuse refused,
#   lock unchanged;
# * C10: a locked platform row the candidate set no longer exposes -> stale;
# * N1: a GEM-only evaluation document stays byte-identical (no digest pollution).
#
# The fixtures use the *inline* form (`gem "foo", path: "pkgs/foo"`). The block
# form (`path "pkgs/foo" { gem "foo" }`) is deliberately not exercised end to
# end: `assets/bridge/server.rb:897-918` only proves a block deterministic when
# every declaration inside it is static, and a `path` block is not on that list,
# so it evaluates as `unknown:unproven-static`. The evaluation cache never
# persists such a run and slice B would observe nothing; the inline form is the
# shape that reaches the cache and the reuse path.
private REUSE_SERVER_PATH = File.expand_path("../assets/bridge/server.rb", __DIR__)

private REUSE_ENV_NAMES = %w[
  HOME USERPROFILE BUNDLE_PATH BUNDLE_GEMFILE CELERITE_BRIDGE_SERVER
  CELERITE_BRIDGE_STATS
]

private def with_reuse_project(files : Hash(String, String), & : String ->) : Nil
  with_project(files) do |project|
    saved = {} of String => String?
    REUSE_ENV_NAMES.each { |name| saved[name] = ENV[name]? }
    ENV["HOME"] = project
    ENV["USERPROFILE"] = project
    ENV["BUNDLE_PATH"] = File.join(project, "bundle")
    ENV.delete("BUNDLE_GEMFILE")
    ENV.delete("CELERITE_BRIDGE_STATS")
    ENV["CELERITE_BRIDGE_SERVER"] = REUSE_SERVER_PATH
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

private def reuse_gemspec(name : String, version : String = "1.0.0",
                          summary : String = "path source fixture",
                          platform : String? = nil,
                          dependencies : Array({String, String}) = [] of {String, String}) : String
  platform_line = platform ? %(  spec.platform = "#{platform}"\n) : ""
  dependency_lines = dependencies.map do |(dep, requirement)|
    %(  spec.add_dependency "#{dep}", "#{requirement}"\n)
  end.join
  <<-SPEC
  Gem::Specification.new do |spec|
    spec.name = "#{name}"
    spec.version = "#{version}"
    spec.summary = "#{summary}"
    spec.authors = ["celerite"]
  #{platform_line}#{dependency_lines}end
  SPEC
end

private def reuse_gemfile(path : String = "pkgs/foo", gem_name : String = "foo") : String
  <<-GEMFILE
  source "https://rubygems.org"

  gem "#{gem_name}", path: "#{path}"
  GEMFILE
end

private def reuse_two_source_gemfile : String
  <<-GEMFILE
  source "https://rubygems.org"

  gem "foo", path: "pkgs/foo"
  gem "bar", path: "pkgs/bar"
  GEMFILE
end

private def reuse_wire(project : String) : Celerite::Bridge::EvalFingerprint
  client = Celerite::Bridge::Client.new(server_path: REUSE_SERVER_PATH)
  begin
    client.evaluate_batch(File.join(project, "Gemfile"), ["fingerprint"]).fingerprint.not_nil!
  ensure
    client.close
  end
end

private def reuse_candidate_digest(project : String) : String
  Celerite::EvalFingerprint.source_gemspecs_digest(reuse_wire(project).verify)
end

private def reuse_runtime(document : Celerite::EvalFingerprint::Document) : Celerite::EvalFingerprint::Runtime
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

private def reuse_record(label : String, code : Int32, stdout : String,
                         stderr : String, project : String) : Nil
  lock = File.join(project, "Gemfile.lock")
  lock_sha = File.exists?(lock) ? Digest::SHA256.hexdigest(File.read(lock)) : "-"
  puts "[reuse] #{label} exit=#{code} resolving=#{stdout.includes?("Resolving dependencies")} " \
       "stderr=#{stderr.inspect} lock_sha256=#{lock_sha}"
end

describe "M8 path-source reuse by identity and dependency set (task-572)" do
  it "reuses the lock when only the gemspec body changes (C1)" do
    pending! "ruby not available" unless ruby_available?
    with_reuse_project({
      "Gemfile"              => reuse_gemfile,
      "pkgs/foo/foo.gemspec" => reuse_gemspec("foo"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C1 first", code, stdout, stderr, project)
      code.should eq(0)
      before = File.read(File.join(project, "Gemfile.lock"))

      File.write(File.join(project, "pkgs/foo/foo.gemspec"),
        reuse_gemspec("foo", summary: "body edited, identity unchanged"))
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C1 second", code, stdout, stderr, project)
      code.should eq(0)
      stdout.should_not contain("Resolving dependencies")
      File.read(File.join(project, "Gemfile.lock")).should eq(before)
    end
  end

  it "re-resolves when a retained spec gains a runtime dependency (C4)" do
    pending! "ruby not available" unless ruby_available?
    with_reuse_project({
      "Gemfile"              => reuse_two_source_gemfile,
      "pkgs/foo/foo.gemspec" => reuse_gemspec("foo"),
      "pkgs/bar/bar.gemspec" => reuse_gemspec("bar"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C4 first", code, stdout, stderr, project)
      code.should eq(0)
      File.read(File.join(project, "Gemfile.lock")).should_not contain("bar (~> 1.0)")

      File.write(File.join(project, "pkgs/foo/foo.gemspec"),
        reuse_gemspec("foo", dependencies: [{"bar", "~> 1.0"}]))
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C4 second", code, stdout, stderr, project)
      code.should eq(0)
      stdout.should contain("Resolving dependencies")
      File.read(File.join(project, "Gemfile.lock")).should contain("bar (~> 1.0)")
    end
  end

  it "moves the candidate digest and refuses reuse for a new sibling gemspec (C7)" do
    pending! "ruby not available" unless ruby_available?
    with_reuse_project({
      "Gemfile"              => reuse_gemfile,
      "pkgs/foo/foo.gemspec" => reuse_gemspec("foo"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C7 first", code, stdout, stderr, project)
      code.should eq(0)
      before_lock = File.read(File.join(project, "Gemfile.lock"))
      before_wire = reuse_wire(project)
      before_digest = Celerite::EvalFingerprint.source_gemspecs_digest(before_wire.verify)
      before_document = Celerite::EvalFingerprint::Document.parse(
        before_wire.text, before_wire.digest, before_wire.verify).not_nil!

      # Matched by the source glob (`pkgs/foo{,*,*/*}.gemspec`) but not selected:
      # the shallower `foo.gemspec` still wins for the name `foo`.
      Dir.mkdir_p(File.join(project, "pkgs/foo/sub"))
      File.write(File.join(project, "pkgs/foo/sub/sib.gemspec"),
        reuse_gemspec("sib"))
      after_wire = reuse_wire(project)
      Celerite::EvalFingerprint.source_gemspecs_digest(after_wire.verify)
        .should_not eq(before_digest)

      # A cache holding the *old* document must refuse it: the recorded
      # candidate set no longer matches the directory, even though no lock line
      # moves.
      before_document.verify(project, reuse_runtime(before_document))
        .to_s.should contain("source_gemspec")

      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C7 second", code, stdout, stderr, project)
      code.should eq(0)
      stdout.should_not contain("Resolving dependencies")
      File.read(File.join(project, "Gemfile.lock")).should eq(before_lock)
    end
  end

  # The evaluation-cache decision is `Document#verify`: a persisted evaluation is
  # reused only when the recorded verify blob still matches the project, which is
  # where `source_gemspec:changed:<path>` is produced. This is the end-to-end
  # shape of the cache hit/miss pair: the first run pins the digest, the second
  # run over an unchanged project still verifies (hit), a body edit no longer
  # does (miss) while the lock itself stays reusable.
  it "keeps a cached evaluation valid until a gemspec body edit makes it miss (eval-cache)" do
    pending! "ruby not available" unless ruby_available?
    with_reuse_project({
      "Gemfile"              => reuse_gemfile,
      "pkgs/foo/foo.gemspec" => reuse_gemspec("foo"),
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C1+ first", code, stdout, stderr, project)
      code.should eq(0)
      lock = File.read(File.join(project, "Gemfile.lock"))

      first_wire = reuse_wire(project)
      document = Celerite::EvalFingerprint::Document.parse(
        first_wire.text, first_wire.digest, first_wire.verify).not_nil!
      runtime = reuse_runtime(document)
      document.verify(project, runtime).to_s.should be_empty
      # A second identical evaluation reuses the same digest (cache hit).
      reuse_wire(project).digest.should eq(first_wire.digest)

      File.write(File.join(project, "pkgs/foo/foo.gemspec"),
        reuse_gemspec("foo", summary: "changed only the body"))
      changed = document.verify(project, runtime).to_s
      changed.should contain("source_gemspec:changed:")
      Celerite::EvalFingerprint.source_gemspecs_digest(reuse_wire(project).verify)
        .should_not eq(Celerite::EvalFingerprint.source_gemspecs_digest(first_wire.verify))

      # The visible semantics still reuse the lock: no re-resolution, exit 0 and
      # the lock is byte-identical.
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C1+ second", code, stdout, stderr, project)
      code.should eq(0)
      stdout.should_not contain("Resolving dependencies")
      File.read(File.join(project, "Gemfile.lock")).should eq(lock)
    end
  end

  it "treats a locked platform the candidate set no longer exposes as stale (C10)" do
    pending! "ruby not available" unless ruby_available?
    stale_lock = <<-LOCK
    PATH
      remote: pkgs/bar
      specs:
        bar (1.0.0)

    PATH
      remote: pkgs/foo
      specs:
        foo (1.0.0-#{foreign_lock_platform})

    GEM
      remote: https://rubygems.org/
      specs:

    PLATFORMS
      #{host_lock_platform}

    DEPENDENCIES
      bar!
      foo!

    BUNDLED WITH
       4.0.24
    LOCK
    with_reuse_project({
      "Gemfile"              => reuse_two_source_gemfile,
      "pkgs/foo/foo.gemspec" => reuse_gemspec("foo"),
      "pkgs/bar/bar.gemspec" => reuse_gemspec("bar"),
      "Gemfile.lock"         => stale_lock,
    }) do |project|
      code, stdout, stderr = run_cli(["lock"])
      reuse_record("C10 lock", code, stdout, stderr, project)
      code.should eq(0)
      stdout.should contain("Resolving dependencies")
      File.read(File.join(project, "Gemfile.lock")).should_not contain("foo (1.0.0-#{foreign_lock_platform})")
      File.read(File.join(project, "Gemfile.lock")).should contain("foo (1.0.0)")
    end
  end

  it "keeps a GEM-only evaluation document byte-identical (N1)" do
    pending! "ruby not available" unless ruby_available?
    with_reuse_project({
      "Gemfile" => %(source "https://rubygems.org"\n\ngem "rake", "~> 13.0"\n),
    }) do |project|
      first = reuse_wire(project)
      second = reuse_wire(project)
      first.text.should eq(second.text)
      first.digest.should eq(second.digest)
      first.digest.should eq(Digest::SHA256.hexdigest(first.text))
      first.text.should_not contain("source_gemspec")
      Celerite::EvalFingerprint::MAGIC.should eq("celerite-eval-v1")
      Celerite::EvalFingerprint::FORMAT.should eq("1")
      # The candidate-set key is separate and empty for a project without PATH
      # sources, so it cannot widen the evaluation digest above.
      Celerite::EvalFingerprint.source_gemspecs_digest(first.verify)
        .should eq(Celerite::FastPathStore::EMPTY_SOURCE_GEMSPECS_DIGEST)
    end
  end
end
