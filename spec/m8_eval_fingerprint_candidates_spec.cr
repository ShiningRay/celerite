require "./spec_helper"
require "digest/sha256"

# M8 task-544 (roadmap L93, slice B1): the `gemspec` directive re-expands its
# candidate set on every evaluation (`bundler/dsl.rb:71` re-globs
# `{,*}.gemspec` in the gemspec directory, then rejects by `:name` and groups
# by name+version at `:72-73`). Adding or losing a candidate therefore changes
# whether the directive loads 0, 1 or several gemspecs (`:93-97`) while every
# file the fingerprint used to hash stays byte-identical.
#
# The cache must not answer such a project from a fingerprint that only covers
# the gemspecs that happened to be loaded. These specs cover two layers:
#
# * end to end through the bridge: a sibling gemspec appears / is renamed to
#   collide / an inactive candidate disappears or changes content; only then
#   may the second evaluation re-run and surface the reference's own outcome
#   (`There are multiple gemspecs at ...`);
# * the parsed document: the added `gemspec.candidate` records are structural
#   (`record:` misses, not `broken`), and `verify` re-expands the recorded roots
#   to report `candidate:extra` / `candidate:missing` before the cache is used.
#
# The last example pins the compatibility boundary: a Gemfile without a
# `gemspec` directive must keep a fingerprint with zero new records, i.e. the
# GEM evaluation path is byte-identical.
private CAND_SERVER_PATH = File.expand_path("../assets/bridge/server.rb", __DIR__)

private CAND_ENV_NAMES = %w[
  HOME USERPROFILE BUNDLE_PATH BUNDLE_GEMFILE CELERITE_BRIDGE_SERVER
  CELERITE_BRIDGE_STATS CELERITE_PROFILE_BUNDLER_VERSION
  CELERITE_REFERENCE_BUNDLER_VERSION
]

private CAND_CANDIDATE_ENV = "CELERITE_SPEC_CANDIDATE_VERSION"

# Same isolation contract as `with_f2_project` in
# `spec/m8_eval_fingerprint_cache_spec.cr`: one project, one HOME/BUNDLE_PATH,
# the repository's bridge server, and one cache lifetime.
private def with_cand_project(files : Hash(String, String), *,
                              stats : Bool = false, & : String ->) : Nil
  with_project(files) do |project|
    saved = {} of String => String?
    CAND_ENV_NAMES.each { |name| saved[name] = ENV[name]? }
    ENV["HOME"] = project
    ENV["USERPROFILE"] = project
    ENV["BUNDLE_PATH"] = File.join(project, "bundle")
    ENV.delete("BUNDLE_GEMFILE")
    ENV["CELERITE_BRIDGE_SERVER"] = CAND_SERVER_PATH
    ENV.delete("CELERITE_PROFILE_BUNDLER_VERSION")
    if stats
      ENV["CELERITE_BRIDGE_STATS"] = "1"
    else
      ENV.delete("CELERITE_BRIDGE_STATS")
    end
    begin
      Celerite::Bridge::BridgeStats.begin_run
      Celerite::Bridge::EvaluationCache.begin_run
      yield project
    ensure
      Celerite::Bridge::EvaluationCache.finish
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

private def cand_client : Celerite::Bridge::Client
  Celerite::Bridge::Client.new(server_path: CAND_SERVER_PATH)
end

private def cand_names(evaluation : Celerite::Bridge::GemfileEvaluation) : Array(String)
  evaluation.dependencies.map(&.name)
end

private def cand_runtime(document : Celerite::EvalFingerprint::Document) : Celerite::EvalFingerprint::Runtime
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

private def cand_forge(document : Celerite::EvalFingerprint::Document, key : String,
                       value : String) : Celerite::EvalFingerprint::Document
  text = document.text.sub(/\n#{Regex.escape(key)}\t[^\n]*/, "\n#{key}\t#{value}")
  Celerite::EvalFingerprint::Document.parse(text, Digest::SHA256.hexdigest(text), document.verify).not_nil!
end

private CAND_BARE_GEMFILE  = "source \"https://rubygems.org\"\n\ngemspec\n"
private CAND_NAMED_GEMFILE = "source \"https://rubygems.org\"\n\ngemspec name: \"foo\"\n"
private CAND_PLAIN_GEMFILE = "source \"https://rubygems.org\"\n\ngem \"rake\"\n"

private def cand_gemspec(name : String, version : String, footer : String = "") : String
  <<-SPEC
  Gem::Specification.new do |spec|
    spec.name = "#{name}"
    spec.version = "#{version}"
    spec.summary = "celerite gemspec candidate fixture"
    spec.authors = ["celerite"]
  #{footer}
  end
  SPEC
end

private def cand_files(gemfile : String, candidates : Hash(String, String)) : Hash(String, String)
  files = {"Gemfile" => gemfile}
  candidates.each { |path, body| files[path] = body }
  files
end

private def cand_wire(client : Celerite::Bridge::Client, gemfile : String) : Celerite::Bridge::EvalFingerprint
  client.evaluate_batch(gemfile, ["fingerprint"]).fingerprint.not_nil!
end

# The reference raises `Bundler::Dsl::DSLError` for `There are multiple
# gemspecs at <dir>` (`bundler/dsl.rb:93-97`) and the bridge surfaces that class
# name unchanged. A cache hit would return the earlier, still-valid evaluation
# instead, so requiring the raise is exactly the assertion that the candidate
# set entered the fingerprint.
private def cand_assert_multiple_gemspecs(&) : Nil
  error = expect_raises(Celerite::Bridge::BridgeError) { yield }
  error.error_class.should contain("DSLError")
  error.message.to_s.should contain("multiple gemspecs")
end

describe "M8 evaluation fingerprint gemspec candidates (task-544)" do
  it "re-evaluates when a sibling gemspec makes the directive ambiguous" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_BARE_GEMFILE, {"foo.gemspec" => cand_gemspec("foo", "0.1.0")})
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      first = cand_client
      begin
        cand_names(first.evaluate_gemfile(gemfile)).should eq(["foo"])
      ensure
        first.close
      end

      # `{,*}.gemspec` now yields two gemspecs and no `:name` filter is
      # present: the reference must stop with `There are multiple gemspecs`.
      File.write(File.join(project, "bar.gemspec"), cand_gemspec("bar", "0.2.0"))

      second = cand_client
      begin
        cand_assert_multiple_gemspecs do
          second.evaluate_gemfile(gemfile)
        end
        Celerite::Bridge::EvaluationCache.misses.should be >= 1
        Celerite::Bridge::EvaluationCache.hits.should eq(0)
      ensure
        second.close
      end
    end
  end

  it "re-evaluates when an inactive candidate starts colliding with the :name filter" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_NAMED_GEMFILE, {
      "foo.gemspec" => cand_gemspec("foo", "0.1.0"),
      "bar.gemspec" => cand_gemspec("bar", "0.2.0"),
    })
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      first = cand_client
      begin
        # `bar` is loaded and then rejected by `:name` (`bundler/dsl.rb:72`):
        # the candidate is inactive but still part of the directive's outcome.
        cand_names(first.evaluate_gemfile(gemfile)).should eq(["foo"])
      ensure
        first.close
      end

      # Renaming the inactive candidate to the selected name with a different
      # version leaves `foo.gemspec` and the Gemfile untouched, yet the
      # reference now groups two specs named `foo`.
      File.write(File.join(project, "bar.gemspec"), cand_gemspec("foo", "0.2.0"))

      second = cand_client
      begin
        cand_assert_multiple_gemspecs do
          second.evaluate_gemfile(gemfile)
        end
        Celerite::Bridge::EvaluationCache.misses.should be >= 1
      ensure
        second.close
      end
    end
  end

  it "re-evaluates when an inactive candidate disappears" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_NAMED_GEMFILE, {
      "foo.gemspec" => cand_gemspec("foo", "0.1.0"),
      "bar.gemspec" => cand_gemspec("bar", "0.2.0"),
    })
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      client = cand_client
      begin
        first = client.evaluate_gemfile(gemfile)
        cand_names(first).should eq(["foo"])
        Celerite::Bridge::EvaluationCache.misses.should eq(0)

        File.delete(File.join(project, "bar.gemspec"))
        second = client.evaluate_gemfile(gemfile)

        cand_names(second).should eq(["foo"])
        Celerite::Bridge::EvaluationCache.misses.should be >= 1
        Celerite::Bridge::EvaluationCache.hits.should eq(0)
      ensure
        client.close
      end
    end
  end

  it "re-evaluates when an inactive candidate's content changes" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_NAMED_GEMFILE, {
      "foo.gemspec" => cand_gemspec("foo", "0.1.0"),
      "bar.gemspec" => cand_gemspec("bar", "0.2.0"),
    })
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      client = cand_client
      begin
        first = client.evaluate_batch(gemfile, ["fingerprint"])
        first_wire = first.fingerprint.not_nil!
        first_document = Celerite::EvalFingerprint::Document.parse(
          first_wire.text, first_wire.digest, first_wire.verify).not_nil!
        first_document.records["gemspec.candidate.count"].should eq("2")
        first_document.records["gemspec.0.glob"].should eq("{,*}.gemspec")
        first_document.records["gemspec.0.root"].should eq(".")
        candidate_names = (0...2).map do |index|
          File.basename(first_document.records["gemspec.candidate.#{index}.path"])
        end
        candidate_names.should eq(["bar.gemspec", "foo.gemspec"])

        File.write(File.join(project, "bar.gemspec"), cand_gemspec("bar", "0.3.0"))
        second = client.evaluate_batch(gemfile, ["fingerprint"])

        second.fingerprint.not_nil!.digest.should_not eq(first_wire.digest)
        Celerite::Bridge::EvaluationCache.misses.should be >= 1
      ensure
        client.close
      end
    end
  end

  it "keeps a project whose candidate reads the environment unknown and never cached" do
    pending! "ruby not available" unless ruby_available?
    # The inactive candidate is still read by the reference's glob, so its
    # `ENV[...]` is evaluation-relevant even though the spec itself is rejected
    # by the `:name` filter.
    env_candidate = <<-SPEC
      Gem::Specification.new do |spec|
        spec.name = "bar"
        spec.version = ENV["#{CAND_CANDIDATE_ENV}"] || "0.2.0"
        spec.summary = "celerite gemspec candidate fixture"
        spec.authors = ["celerite"]
      end
      SPEC
    files = cand_files(CAND_NAMED_GEMFILE, {
      "foo.gemspec" => cand_gemspec("foo", "0.1.0"),
      "bar.gemspec" => env_candidate,
    })
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      ENV.delete(CAND_CANDIDATE_ENV)
      client = cand_client
      begin
        first = client.evaluate_batch(gemfile, ["fingerprint"])
        wire = first.fingerprint.not_nil!
        wire.state.should eq(Celerite::EvalFingerprint::State::Unknown)
        wire.state_reason.not_nil!.should contain("token:ENV")

        second = client.evaluate_batch(gemfile, ["fingerprint"])
        second.fingerprint.not_nil!.state.should eq(Celerite::EvalFingerprint::State::Unknown)
        second.fingerprint.not_nil!.text.should eq(wire.text)
        # The first evaluation is a cold run; the second is the lookup that
        # cannot be answered and is charged as a miss. Neither may hit.
        Celerite::Bridge::EvaluationCache.hits.should eq(0)
        Celerite::Bridge::EvaluationCache.misses.should eq(1)
      ensure
        ENV.delete(CAND_CANDIDATE_ENV)
        client.close
      end
    end
  end

  it "still hits when only the candidate's mtime changes" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_BARE_GEMFILE, {"foo.gemspec" => cand_gemspec("foo", "0.1.0")})
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      client = cand_client
      begin
        cand_names(client.evaluate_gemfile(gemfile)).should eq(["foo"])

        spec_path = File.join(project, "foo.gemspec")
        bumped = Time.utc + 10.seconds
        File.utime(bumped, bumped, spec_path)
        cand_names(client.evaluate_gemfile(gemfile)).should eq(["foo"])

        Celerite::Bridge::EvaluationCache.hits.should eq(1)
        Celerite::Bridge::EvaluationCache.misses.should eq(0)
      ensure
        client.close
      end
    end
  end

  it "still hits when a gemspec appears in a subdirectory of the directive root" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_BARE_GEMFILE, {"foo.gemspec" => cand_gemspec("foo", "0.1.0")})
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      client = cand_client
      begin
        cand_names(client.evaluate_gemfile(gemfile)).should eq(["foo"])

        # `{,*}.gemspec` never descends: `sub/bar.gemspec` is not a candidate of
        # this directive, so it must not invalidate the fingerprint (B2 owns the
        # path/git source `{,*,*/*}` expansion).
        Dir.mkdir_p(File.join(project, "sub"))
        File.write(File.join(project, "sub", "bar.gemspec"), cand_gemspec("bar", "0.2.0"))
        cand_names(client.evaluate_gemfile(gemfile)).should eq(["foo"])

        Celerite::Bridge::EvaluationCache.hits.should eq(1)
        Celerite::Bridge::EvaluationCache.misses.should eq(0)
      ensure
        client.close
      end
    end
  end

  it "treats a fingerprint without candidate records as a structural miss" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_NAMED_GEMFILE, {
      "foo.gemspec" => cand_gemspec("foo", "0.1.0"),
      "bar.gemspec" => cand_gemspec("bar", "0.2.0"),
    })
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      base = File.dirname(gemfile)
      client = cand_client
      begin
        wire = cand_wire(client, gemfile)
        document = Celerite::EvalFingerprint::Document.parse(wire.text, wire.digest, wire.verify).not_nil!
        runtime = cand_runtime(document)
        document.verify(base, runtime).should be_nil

        stripped = wire.text.sub(/gemspec\.candidate\.count\t[^\n]*\n/, "")
        stripped.should_not eq(wire.text)
        stripped_document = Celerite::EvalFingerprint::Document.parse(
          stripped, Digest::SHA256.hexdigest(stripped), wire.verify).not_nil!

        # Not a self-contradicting fingerprint: an older/unsupported record set
        # is an ordinary miss, so the reason must stay out of `broken_reason?`.
        stripped_document.integrity_reason.should eq("record:gemspec.candidate.count")
        Celerite::EvalFingerprint.broken_reason?("record:gemspec.candidate.count").should be_false
        stripped_document.verify(base, runtime).should eq("record:gemspec.candidate.count")
      ensure
        client.close
      end
    end
  end

  it "verifies candidate additions and removals against the recorded roots" do
    pending! "ruby not available" unless ruby_available?
    files = cand_files(CAND_NAMED_GEMFILE, {
      "foo.gemspec" => cand_gemspec("foo", "0.1.0"),
      "bar.gemspec" => cand_gemspec("bar", "0.2.0"),
    })
    with_cand_project(files) do |project|
      gemfile = File.join(project, "Gemfile")
      base = File.dirname(gemfile)
      client = cand_client
      begin
        wire = cand_wire(client, gemfile)
        document = Celerite::EvalFingerprint::Document.parse(wire.text, wire.digest, wire.verify).not_nil!
        runtime = cand_runtime(document)
        document.verify(base, runtime).should be_nil

        # A third `*.gemspec` in the same root is a candidate the fingerprint
        # does not cover.
        File.write(File.join(project, "baz.gemspec"), cand_gemspec("baz", "0.4.0"))
        document.verify(base, runtime).should eq("candidate:extra")

        # Re-pointing the recorded root at a directory without candidates turns
        # every recorded candidate into a missing one, again without touching
        # any hashed file.
        Dir.mkdir_p(File.join(project, "empty"))
        forged = cand_forge(document, "gemspec.0.root", "empty")
        forged.verify(base, runtime).should eq("candidate:missing")

        # A recorded root that cannot be listed fails closed rather than
        # silently matching.
        vanished = cand_forge(document, "gemspec.0.root", "does-not-exist")
        vanished.verify(base, runtime).should eq("missing:gemspec_candidate_root:does-not-exist")
      ensure
        client.close
      end
    end
  end

  it "keeps the fingerprint of a Gemfile without a gemspec directive unchanged" do
    pending! "ruby not available" unless ruby_available?
    with_cand_project({"Gemfile" => CAND_PLAIN_GEMFILE}, stats: true) do |project|
      gemfile = File.join(project, "Gemfile")
      client = cand_client
      begin
        first = client.evaluate_batch(gemfile, ["fingerprint"])
        wire = first.fingerprint.not_nil!
        Celerite::EvalFingerprint::Document.parse(wire.text, wire.digest, wire.verify)
          .not_nil!.records["gemspec.count"].should eq("0")
        wire.text.should contain("gemspec.count\t0\n")
        wire.text.should_not contain("gemspec.candidate")
        wire.text.should_not contain("gemspec.0.root")
        wire.text.should_not contain("gemspec.0.glob")

        second = client.evaluate_batch(gemfile, ["fingerprint"])
        second.fingerprint.not_nil!.text.should eq(wire.text)
        Celerite::Bridge::EvaluationCache.hits.should eq(1)
        Celerite::Bridge::EvaluationCache.misses.should eq(0)
      ensure
        client.close
      end
    end
  end
end
