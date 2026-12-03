require "./spec_helper"

# M8 / roadmap L161 slice S2 (task-227): `evaluate_batch` answers in one request
# what `evaluate_gemfile` plus a second op answer in two. The contract is
# equivalence, not novelty, so every assertion below is made against the old
# ops rather than against a literal:
#
# * without `include`, the result bytes must be the `evaluate_gemfile` result
#   bytes (`docs/roadmap-evidence/M8-batch-protocol.md` §6 S2);
# * with `include: ["gemspecs"]`, the tree must be the `evaluate_gemfile` +
#   `gemspec_paths` pair, warnings in the same order;
# * the counters must show one RPC instead of two.
#
# The fixture is offline: the bridge only evaluates the DSL, it never resolves.
private BATCH_SERVER_PATH = File.expand_path("../assets/bridge/server.rb", __DIR__)

# Duplicate declarations produce the two warnings whose order the equality
# assertion covers (`bundler/lib/bundler/dsl.rb:307-323`); `gemspec` makes
# `gemspecs` non-empty (`dsl.rb:63-81`).
private BATCH_GEMFILE = <<-GEMFILE
  source "https://rubygems.org"

  gemspec

  gem "rake"
  gem "rake"
  gem "json"
  gem "json"
  GEMFILE

private BATCH_GEMSPEC = <<-RUBY
  Gem::Specification.new do |spec|
    spec.name = "batch_fixture"
    spec.version = "0.1.0"
    spec.summary = "evaluate_batch fixture"
    spec.authors = ["celerite"]
    spec.files = []
    spec.require_paths = ["lib"]
  end
  RUBY

# `.upstream-specs/` is machine-local (`.gitignore:8`), so a worktree does not
# carry it: the pinned reference Bundler lives in the checkout the worktree
# belongs to, which `git rev-parse --git-common-dir` names. Falling back to the
# machine's Bundler would silently describe a different release than the one in
# `docs/compat-matrix`, so this fails instead of guessing.
private def batch_reference_lib : String
  if value = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
    return value unless value.empty?
  end

  candidates = [] of String
  candidates << File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)

  output = IO::Memory.new
  status = Process.run(
    "git",
    ["-C", __DIR__, "rev-parse", "--path-format=absolute", "--git-common-dir"],
    output: output,
    error: Process::Redirect::Close,
  )
  if status.success?
    common = output.to_s.strip
    unless common.empty?
      candidates << File.join(File.dirname(common), ".upstream-specs", "v4.0.24", "bundler", "lib")
    end
  end

  candidates.each do |candidate|
    # `dsl.rb` is a file: probing it with `File.directory?` rejected every
    # candidate, so the spec only passed when `CELERITE_REFERENCE_BUNDLER_LIB`
    # was already exported. Probe the path for what it is.
    return candidate if File.file?(File.join(candidate, "bundler", "dsl.rb"))
  end

  raise "reference Bundler 4.0.24 not materialised; run script/upstream-specs"
end

# Runs the real bridge over a batch of request lines and returns the response
# lines, one per request, with their bytes intact: the byte-for-byte assertion
# below compares these strings, not re-serialized JSON.
private def batch_exchange(requests : Array(String)) : Array(String)
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(
    "ruby",
    [BATCH_SERVER_PATH],
    input: IO::Memory.new(requests.join('\n') + "\n"),
    output: output,
    error: errors,
  )
  status.success?.should be_true, "bridge failed: #{errors.to_s}"
  output.to_s.lines.reject(&.empty?)
end

# Envelope: {"proto":<echo>,"id":N,"ok":true,"result":{...}} (`server.rb:11-13`).
private BATCH_RESULT_MARK = %(,"ok":true,"result":)

private def batch_result_bytes(response : String) : String
  index = response.index(BATCH_RESULT_MARK)
  raise "unexpected bridge response: #{response}" if index.nil?
  start = index + BATCH_RESULT_MARK.size
  response[start, response.size - start - 1]
end

private def batch_request(id : Int32, op : String, gemfile : String, sections : Array(String)? = nil) : String
  payload = String.build do |io|
    io << %({"gemfile":)
    io << gemfile.to_json
    unless sections.nil?
      io << %(,"include":)
      io << sections.to_json
    end
    io << '}'
  end
  %({"proto":2,"id":#{id},"op":#{op.to_json},"payload":#{payload}})
end

# `plugin_gemfile_eval` names its payload key `gemfile_path` (not `gemfile`), so
# it cannot go through `batch_request` unchanged.
private def batch_plugin_request(id : Int32, gemfile : String) : String
  %({"proto":2,"id":#{id},"op":"plugin_gemfile_eval","payload":{"gemfile_path":#{gemfile.to_json}}})
end

# The plugin fixture is a directory, not an inline heredoc: the same Gemfile is
# fed to `evaluate_gemfile`/`evaluate_batch` and to `plugin_gemfile_eval`, and
# the broken variant must keep its own name (the bridge takes any path).
private BATCH_PLUGINS_FIXTURE = File.expand_path("fixtures/bridge/batch_plugins", __DIR__)

private def batch_plugin_fixture_files : Hash(String, String)
  files = {} of String => String
  Dir.children(BATCH_PLUGINS_FIXTURE).each do |name|
    path = File.join(BATCH_PLUGINS_FIXTURE, name)
    next unless File.file?(path)
    files[name] = File.read(path)
  end
  files
end

# Creates the fixture and runs the block with the environment the bridge needs:
# the pinned reference Bundler plus a HOME/BUNDLE_PATH inside the temp project,
# so no developer configuration leaks into the evaluation.
private def with_batch_fixture(& : String ->) : Nil
  with_batch_project({
    "Gemfile"               => BATCH_GEMFILE,
    "batch_fixture.gemspec" => BATCH_GEMSPEC,
  }) { |gemfile| yield gemfile }
end

private def with_plugin_fixture(& : String ->) : Nil
  with_batch_project(batch_plugin_fixture_files) { |gemfile| yield gemfile }
end

private def with_batch_project(files : Hash(String, String), & : String ->) : Nil
  with_project(files) do |project|
    names = %w[HOME USERPROFILE BUNDLE_PATH BUNDLE_GEMFILE BUNDLE_FROZEN CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB]
    previous = {} of String => String?
    names.each { |name| previous[name] = ENV[name]? }

    ENV["HOME"] = project
    ENV["USERPROFILE"] = project
    ENV["BUNDLE_PATH"] = File.join(project, "bundle")
    ENV.delete("BUNDLE_GEMFILE")
    ENV.delete("BUNDLE_FROZEN")
    ENV["CELERITE_BRIDGE_SERVER"] = BATCH_SERVER_PATH
    ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = batch_reference_lib
    begin
      yield File.join(project, "Gemfile")
    ensure
      previous.each do |name, value|
        if value
          ENV[name] = value
        else
          ENV.delete(name)
        end
      end
    end
  end
end

# The platform a payload reports is `Gem::Platform.local.to_s` in the reference
# interpreter (`server.rb` `bridge_platform_string`). Measured with the same two
# lines instead of assumed, so the assertion below fails loudly when the host
# platform differs from what the bridge actually printed.
private def batch_wire_platform : String
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(
    "ruby",
    ["-e", %(require "rubygems/platform"; print Gem::Platform.local.to_s)],
    output: output,
    error: errors,
  )
  status.success?.should be_true, "ruby failed: #{errors.to_s}"
  output.to_s
end

# Replays stored `evaluate_batch` result objects instead of evaluating a Gemfile:
# these cases are about what the client makes of a payload, so the payload is the
# input. The answers ride in a sibling file read through `__dir__`, so no Ruby
# string escaping is involved and the script stays readable.
private def with_scripted_bridge(results : Array(String), & : String ->) : Nil
  script = <<-RUBY
    require "json"

    answers = JSON.parse(File.read(File.join(__dir__, "answers.json")))
    served = 0
    while (line = $stdin.gets)
      request = JSON.parse(line)
      answer = answers[served] || answers.last
      served += 1
      $stdout.puts JSON.generate({"proto" => request["proto"], "id" => request["id"], "ok" => true, "result" => answer})
      $stdout.flush
    end
    RUBY
  with_project({"bridge.rb" => script, "answers.json" => "[#{results.join(",")}]"}) do |project|
    yield File.join(project, "bridge.rb")
  end
end

describe "M8 task-227 evaluate_batch" do
  it "returns the evaluate_gemfile bytes when include is absent" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      responses = batch_exchange([
        batch_request(1, "evaluate_gemfile", gemfile),
        batch_request(2, "evaluate_batch", gemfile),
      ])

      responses.each { |response| response.should contain(%("ok":true)) }
      # Same result bytes, key order included: the batch default is the old
      # answer, not a re-encoded look-alike.
      batch_result_bytes(responses[1]).should eq(batch_result_bytes(responses[0]))
    end
  end

  it "equals the evaluate_gemfile plus gemspec_paths pair when include is gemspecs" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      responses = batch_exchange([
        batch_request(1, "evaluate_gemfile", gemfile),
        batch_request(2, "gemspec_paths", gemfile),
        batch_request(3, "evaluate_batch", gemfile, ["gemspecs"]),
      ])

      evaluation = JSON.parse(responses[0])["result"]
      paths = JSON.parse(responses[1])["result"]
      batch = JSON.parse(responses[2])["result"]

      # Only appended: the old object survives byte for byte, then `gemspecs`.
      evaluation_bytes = batch_result_bytes(responses[0])
      batch_bytes = batch_result_bytes(responses[2])
      batch_bytes.starts_with?(evaluation_bytes[0, evaluation_bytes.size - 1]).should be_true
      batch_bytes.size.should be > evaluation_bytes.size

      batch.as_h.keys.each do |key|
        next if key == "gemspecs"
        batch[key].should eq(evaluation[key])
      end
      batch["gemspecs"].should eq(paths["gemspecs"])
      batch["warnings"].should eq(paths["warnings"])

      # The fixture raises two warnings, so the order assertion has teeth.
      warnings = batch["warnings"].as_a.map(&.as_s)
      warnings.size.should eq(2)
      warnings[0].should contain("rake")
      warnings[1].should contain("json")
      batch["warnings"].should eq(evaluation["warnings"])

      gemspecs = batch["gemspecs"].as_a.map(&.as_s)
      gemspecs.size.should eq(1)
      gemspecs.first.should end_with("batch_fixture.gemspec")
    end
  end

  it "costs one RPC where the two old ops cost two" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      previous_stats = ENV["CELERITE_BRIDGE_STATS"]?
      ENV["CELERITE_BRIDGE_STATS"] = "1"
      Celerite::Bridge::BridgeStats.begin_run
      Celerite::Bridge::EvaluationCache.begin_run
      client = Celerite::Bridge::Client.new(server_path: BATCH_SERVER_PATH)
      begin
        before = Celerite::Bridge::BridgeStats.rpc
        old = client.evaluate_gemfile(gemfile)
        paths = client.gemspec_paths(gemfile)
        pair = Celerite::Bridge::BridgeStats.rpc - before

        before = Celerite::Bridge::BridgeStats.rpc
        batch = client.evaluate_batch(gemfile, ["gemspecs"])
        single = Celerite::Bridge::BridgeStats.rpc - before

        pair.should eq(2)
        single.should eq(1)
        batch.evaluation.should eq(old)
        batch.gemspecs.should eq(paths)
      ensure
        client.close
        Celerite::Bridge::EvaluationCache.finish
        if previous_stats
          ENV["CELERITE_BRIDGE_STATS"] = previous_stats
        else
          ENV.delete("CELERITE_BRIDGE_STATS")
        end
      end
    end
  end

  it "equals the plugin_gemfile_eval names when include is plugins" do
    pending! "ruby not available" unless ruby_available?
    with_plugin_fixture do |gemfile|
      responses = batch_exchange([
        batch_request(1, "evaluate_gemfile", gemfile),
        batch_plugin_request(2, gemfile),
        batch_request(3, "evaluate_batch", gemfile),
        batch_request(4, "evaluate_batch", gemfile, ["plugins"]),
      ])

      responses.each { |response| response.should contain(%("ok":true)) }
      evaluation = JSON.parse(responses[0])["result"]
      standalone = JSON.parse(responses[1])["result"]
      control = JSON.parse(responses[2])["result"]
      batch = JSON.parse(responses[3])["result"]

      # The names are the standalone op's answer, not a re-derived guess.
      batch["plugins"].should eq(standalone["plugin_names"])
      batch["plugins"].as_a.map(&.as_s).should eq(["celerite-batch-plugin"])

      # Everything else is the answer of the same request without the section:
      # the second DSL pass must not leak its own warnings into the response or
      # change any other field (the side-effect check the slice plan asks for,
      # `docs/roadmap-evidence/M8-batch-protocol.md` §7).
      batch.as_h.keys.each do |key|
        next if key == "plugins"
        batch[key].should eq(control[key])
      end
      batch["warnings"].should eq(evaluation["warnings"])
      batch["warnings"].as_a.size.should eq(2)
    end
  end

  it "reports null when the plugin section fails but the evaluation succeeds" do
    pending! "ruby not available" unless ruby_available?
    with_plugin_fixture do |gemfile|
      broken = gemfile + ".plugin_error"
      responses = batch_exchange([
        batch_plugin_request(1, broken),
        batch_request(2, "evaluate_batch", broken),
        batch_request(3, "evaluate_batch", broken, ["plugins"]),
      ])

      # The standalone op reports the failure the reference would exit with...
      responses[0].should contain(%("ok":false))
      JSON.parse(responses[0])["error"]["status"].as_i.should eq(4)
      # ...while the same section inside the batch degrades to null instead of
      # failing the request (`M8-batch-protocol.md` §5).
      responses[2].should contain(%("ok":true))
      control = JSON.parse(responses[1])["result"]
      batch = JSON.parse(responses[2])["result"]

      batch.as_h.has_key?("plugins").should be_true
      batch["plugins"].raw.should be_nil
      batch.as_h.keys.each do |key|
        next if key == "plugins"
        batch[key].should eq(control[key])
      end
    end
  end

  it "costs one RPC where plugin_gemfile_eval costs a second request" do
    pending! "ruby not available" unless ruby_available?
    with_plugin_fixture do |gemfile|
      previous_stats = ENV["CELERITE_BRIDGE_STATS"]?
      ENV["CELERITE_BRIDGE_STATS"] = "1"
      Celerite::Bridge::BridgeStats.begin_run
      Celerite::Bridge::EvaluationCache.begin_run
      client = Celerite::Bridge::Client.new(server_path: BATCH_SERVER_PATH)
      begin
        before = Celerite::Bridge::BridgeStats.rpc
        evaluation = client.evaluate_gemfile(gemfile)
        names = client.plugin_gemfile_eval(gemfile)["plugin_names"].as_a.map(&.as_s)
        pair = Celerite::Bridge::BridgeStats.rpc - before

        before = Celerite::Bridge::BridgeStats.rpc
        batch = client.evaluate_batch(gemfile, ["plugins"])
        single = Celerite::Bridge::BridgeStats.rpc - before

        pair.should eq(2)
        single.should eq(1)
        batch.evaluation.should eq(evaluation)
        batch.plugins.should eq(names)
      ensure
        client.close
        Celerite::Bridge::EvaluationCache.finish
        if previous_stats
          ENV["CELERITE_BRIDGE_STATS"] = previous_stats
        else
          ENV.delete("CELERITE_BRIDGE_STATS")
        end
      end
    end
  end

  # Roadmap L161, task-385 S1/S2: the payload names its own version and the host
  # platform it was evaluated for, and the client surfaces both without inventing
  # them (nil on a hit or on an old bridge).
  it "declares the evaluate_batch schema and the evaluator platform" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      responses = batch_exchange([
        batch_request(1, "evaluate_gemfile", gemfile),
        batch_request(2, "evaluate_batch", gemfile),
      ])
      batch = JSON.parse(responses[1])["result"]

      # The literal is the contract (`server.rb` `BRIDGE_EVALUATE_BATCH_SCHEMA`),
      # not a value derived from the bridge that happens to agree with itself.
      batch["schema"].as_s.should eq("celerite.evaluate_batch/1")
      batch["platform"].as_s.should eq(batch_wire_platform)
      # Adding the fields kept the shared shape: the batch default is still the
      # `evaluate_gemfile` answer byte for byte.
      batch_result_bytes(responses[1]).should eq(batch_result_bytes(responses[0]))

      client = Celerite::Bridge::Client.new(server_path: BATCH_SERVER_PATH)
      begin
        evaluation = client.evaluate_batch(gemfile)
        evaluation.schema.should eq("celerite.evaluate_batch/1")
        evaluation.platform.should eq(batch_wire_platform)
      ensure
        client.close
      end
    end
  end

  it "refuses an unknown schema before reading any field" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      real = JSON.parse(batch_exchange([batch_request(1, "evaluate_batch", gemfile)])[0])["result"]
      forged = real.as_h.dup
      forged["schema"] = JSON::Any.new("celerite.evaluate_batch/999")
      # A field of the wrong type on purpose: if the schema were checked after
      # `from_json`, this answer would fail as a JSON parse error instead of a
      # protocol error. The difference is the fail-closed assertion.
      forged["gemfile"] = JSON::Any.new(12_i64)

      with_scripted_bridge([JSON::Any.new(forged).to_json]) do |server|
        client = Celerite::Bridge::Client.new(server_path: server)
        begin
          # No half-populated `BatchGemfileEvaluation` is returned: the call
          # raises, and it raises the same protocol error class `solve_batch`
          # uses for an unrecognized schema.
          expect_raises(Celerite::Bridge::SolveBatch::ProtocolError, "unsupported evaluate_batch schema") do
            client.evaluate_batch(gemfile)
          end
        ensure
          client.close
        end
      end
    end
  end

  it "reads a payload from a bridge that predates the schema and platform" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      real = JSON.parse(batch_exchange([batch_request(1, "evaluate_batch", gemfile)])[0])["result"]
      legacy = real.as_h.reject { |key, _| key == "schema" || key == "platform" }

      with_scripted_bridge([JSON::Any.new(legacy).to_json]) do |server|
        client = Celerite::Bridge::Client.new(server_path: server)
        begin
          batch = client.evaluate_batch(gemfile)
          batch.schema.should be_nil
          batch.platform.should be_nil
          # Absent keys are the only difference: every other field is still read
          # from the old payload, so backward compatibility is a full answer and
          # not a degraded one.
          batch.evaluation.gemfile.should eq(real["gemfile"].as_s)
          batch.evaluation.dependencies.size.should eq(real["dependencies"].as_a.size)
          batch.evaluation.bundler_version.should eq(real["bundler_version"].as_s)
          batch.evaluation.gemfile_sha256.should eq(real["gemfile_sha256"].as_s)
          batch.evaluation.warnings.should eq(real["warnings"].as_a.map(&.as_s))
          batch.gemspecs.should be_nil
        ensure
          client.close
        end
      end
    end
  end

  it "reports nil schema, platform and plugins on a cache hit" do
    pending! "ruby not available" unless ruby_available?
    with_batch_fixture do |gemfile|
      Celerite::Bridge::EvaluationCache.begin_run
      client = Celerite::Bridge::Client.new(server_path: BATCH_SERVER_PATH)
      begin
        first = client.evaluate_batch(gemfile, ["fingerprint"])
        first.schema.should eq("celerite.evaluate_batch/1")
        first.platform.should eq(batch_wire_platform)
        # Precondition for the hit below: only a deterministic evaluation is
        # stored, so a miss here would make the count assertion meaningless.
        first.fingerprint.not_nil!.state.should eq(Celerite::EvalFingerprint::State::Deterministic)

        hits = Celerite::Bridge::EvaluationCache.hits
        second = client.evaluate_batch(gemfile, ["fingerprint"])
        # The counters say this really was a hit: an assertion on the returned
        # nils alone would also pass if the second call had reached the bridge
        # and the bridge had answered without the new fields.
        Celerite::Bridge::EvaluationCache.hits.should eq(hits + 1)

        second.schema.should be_nil
        second.platform.should be_nil
        second.plugins.should be_nil
        second.gemspecs.should be_nil
        second.evaluation.should eq(first.evaluation)
        second.fingerprint.should_not be_nil
      ensure
        client.close
        Celerite::Bridge::EvaluationCache.finish
      end
    end
  end
end
