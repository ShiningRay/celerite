require "./spec_helper"
require "../src/celerite"
require "digest/sha256"

# task-734: the S5abi bench edits the fast-path record's ABI. That ABI is part
# of the evaluation-fingerprint runtime the record is matched against, so
# `find_entry` rejects the record at entry level before
# `FastPathStore.decision` can compare the ABI facts
# (`src/celerite/fast_path_store.cr:473-485`). task-731 measured exactly that:
# `store_level_abi_reachable=[false]`, `observed_reasons=[entry]`.
#
# This spec feeds the store directly instead of going through the bench: the
# persisted evaluation fingerprint agrees with the record (entry-level
# `document.verify` returns nil), while the locally detected RuntimeFacts ABI
# disagrees with the record. The verdict must name the ABI field, never
# "entry". The last example pins the bench shape (record edited alone) so the
# difference between the two is documented rather than assumed.

private S5ABI_ENV = %w[
  HOME USERPROFILE CELERITE_RUBY CELERITE_CACHE_DIR CELERITE_EVAL_CACHE
  CELERITE_FAST_PATH GEM_HOME GEM_PATH BUNDLE_GEMS__EXAMPLE__COM
  BUNDLE_GEMFILE BUNDLE_APP_CONFIG CELERITE_BRIDGE_STATS
]

private def s5abi_with(& : String ->) : Nil
  with_project({"Gemfile" => %(source "https://example.invalid"\n)}) do |project|
    saved = {} of String => String?
    S5ABI_ENV.each { |key| saved[key] = ENV[key]? }
    ENV["HOME"] = project
    ENV["USERPROFILE"] = project
    ENV["CELERITE_CACHE_DIR"] = File.join(project, "cache")
    ENV["CELERITE_EVAL_CACHE"] = "1"
    ENV["CELERITE_FAST_PATH"] = "1"
    {"CELERITE_RUBY", "GEM_HOME", "GEM_PATH", "BUNDLE_GEMS__EXAMPLE__COM",
     "BUNDLE_GEMFILE", "BUNDLE_APP_CONFIG", "CELERITE_BRIDGE_STATS"}.each do |key|
      ENV.delete(key)
    end
    begin
      yield project
    ensure
      saved.each do |key, value|
        if value
          ENV[key] = value
        else
          ENV.delete(key)
        end
      end
    end
  end
end

# A synthetic Ruby install tree that RuntimeFacts can read: the executable
# under <root>/bin and a real rbconfig.rb under <root>/lib/ruby/<lib>/<arch>.
# No interpreter is executed; `detect` is pure file I/O.
private def s5abi_ruby(project : String, *, ruby_api : String = "4.0.0",
                       shared : String = "yes") : String
  root = File.join(project, ".ruby")
  bin = File.join(root, "bin")
  arch = File.join(root, "lib", "ruby", ruby_api, "x64-mingw-ucrt")
  Dir.mkdir_p(bin)
  Dir.mkdir_p(arch)
  exe = File.join(bin, {% if flag?(:win32) %} "ruby.exe" {% else %} "ruby" {% end %})
  File.write(exe, "synthetic-ruby")
  File.write(File.join(arch, "rbconfig.rb"), <<-RBCONFIG)
    CONFIG["MAJOR"] = "4"
    CONFIG["MINOR"] = "0"
    CONFIG["TEENY"] = "6"
    CONFIG["PATCHLEVEL"] = "0"
    CONFIG["arch"] = "x64-mingw-ucrt"
    CONFIG["ruby_version"] = "#{ruby_api}"
    CONFIG["ENABLE_SHARED"] = "#{shared}"
    CONFIG["rubylibprefix"] = "$(prefix)/lib/ruby"
    CONFIG["libdir"] = "$(exec_prefix)/lib"
    CONFIG["exec_prefix"] = "$(prefix)"
    RBCONFIG
  File.write(File.join(root, "lib", "ruby", ruby_api, "rubygems.rb"), %(VERSION = "4.0.16"\n))
  exe
end

private def s5abi_digest(project : String) : String
  Digest::SHA256.hexdigest("fingerprint:#{project}")
end

private def s5abi_lock : Celerite::CacheIdentity::LockIdentity
  Celerite::CacheIdentity::LockIdentity.new("Gemfile.lock", "a" * 64, 1_i64,
    "lf", "parser-1", "bundler-4", "b" * 64, ["x64-mingw-ucrt"])
end

private def s5abi_certificate(identity : Celerite::CacheIdentity::RubyIdentity,
                              lock : Celerite::CacheIdentity::LockIdentity,
                              command : String = "lock") : Celerite::CacheIdentity::SuccessCertificate
  Celerite::CacheIdentity::SuccessCertificate.new(Celerite::CacheIdentity::CERTIFICATE,
    command, Celerite::Profile.bundler_version, identity.identity_digest.not_nil!, lock)
end

# The record is built from the facts the fake tree really produces, so the
# seven runtime fields always agree with `RuntimeFacts.detect`; only the ABI
# field named by the caller is changed.
private def s5abi_record(project : String, facts : Celerite::RuntimeFacts::Facts, *,
                         ruby_api : String? = nil,
                         extension_api : String? = nil,
                         rbconfig : String? = nil,
                         digest : String? = nil) : Celerite::FastPathStore::RuntimeRecord
  identity = Celerite::CacheIdentity::RubyIdentity.detect(facts.ruby_exe)
  abi = Celerite::FastPathStore::Abi.new(
    ruby_api || facts.ruby_api_version.value.not_nil!,
    extension_api || facts.extension_api_version.value.not_nil!,
    rbconfig || facts.abi.value.not_nil!)
  Celerite::FastPathStore::RuntimeRecord.new(
    Celerite::FastPathStore::FORMAT, "2026-12-10T00:00:00Z",
    Celerite::FastPathStore.project_digest(project), Celerite::EvalCacheStore.namespace,
    facts.ruby_version.value.not_nil!, facts.patchlevel.value.not_nil!,
    "ruby", facts.ruby_version.value.not_nil!,
    facts.platform.value.not_nil!, facts.rubygems_version.value.not_nil!,
    facts.bundler_version.value.not_nil!, abi, identity,
    digest || s5abi_digest(project), "1" * 32)
end

# A persisted evaluation fingerprint that records exactly the runtime (and
# ABI) of `record`, so `document.verify(base, runtime_for(record))` passes.
# Inverse of EvalFingerprint's record unescaping: a raw backslash (Windows
# paths) or a tab would be folded by the parser and break `config.digest`.
private def s5abi_escape(value : String) : String
  value.gsub('\\', "\\\\").gsub('\t', "\\t").gsub('\n', "\\n").gsub('\r', "\\r")
end

private def s5abi_fingerprint(project : String,
                              record : Celerite::FastPathStore::RuntimeRecord) : Celerite::EvalFingerprint::Document
  app_config = File.join(project, ".bundle")
  plugin_root = File.join(app_config, "plugin")
  records = [
    {"fp.format", Celerite::EvalFingerprint::FORMAT},
    {"ruby.version", record.ruby_version},
    {"ruby.patchlevel", record.patchlevel},
    {"ruby.engine", record.engine},
    {"ruby.engine_version", record.engine_version},
    {"rubygems.version", record.rubygems_version},
    {"bundler.version", record.bundler_version},
    {"platform", record.platform},
    {"abi.ruby_api_version", record.abi.ruby_api_version},
    {"abi.extension_api_version", record.abi.extension_api_version},
    {"abi.rbconfig_ruby_version", record.abi.rbconfig_ruby_version},
    {"abi.source", "real"},
    {"config.app_config", app_config},
    {"config.plugin_root", plugin_root},
    {"config.digest", Celerite::EvalFingerprint::EvaluationConfig.digest_of(app_config, plugin_root)},
    {"evalchain.count", "0"},
    {"gemspec.count", "0"},
  ]
  text = ([Celerite::EvalFingerprint::MAGIC] + records.map { |(key, value)| "#{key}\t#{s5abi_escape(value)}" }).join('\n')
  gemfile = File.read(File.join(project, "Gemfile"))
  sha = Digest::SHA256.hexdigest(Celerite::EvalFingerprint.normalize_line_endings(gemfile))
  verify = JSON.parse(%({"files":[{"role":"gemfile","path":"Gemfile","sha256":#{sha.to_json}}],"sources":[]}))
  Celerite::EvalFingerprint::Document.parse(text, Digest::SHA256.hexdigest(text), verify).not_nil!
end

private def s5abi_seed(project : String, record : Celerite::FastPathStore::RuntimeRecord,
                       lock : Celerite::CacheIdentity::LockIdentity) : Nil
  document = s5abi_fingerprint(project, record)
  payload = %({"format":"celerite-eval-cache/2","digest":#{record.eval_digest.to_json},"evaluation":{},"certificates":{},"fingerprint":{"text":#{document.text.to_json},"digest":#{document.digest.to_json},"verify":#{document.verify.to_json},"state":"deterministic"}})
  Celerite::EvalCacheStore.write(record.eval_digest, payload).should be_true
  Celerite::EvalCacheStore.put_certificate(record.eval_digest, record.certificate_nonce,
    s5abi_certificate(record.ruby_identity, lock)).should be_true
end

private def s5abi_decision(project : String, facts : Celerite::RuntimeFacts::Facts,
                           record : Celerite::FastPathStore::RuntimeRecord,
                           lock : Celerite::CacheIdentity::LockIdentity) : Celerite::FastPathStore::Verdict
  completed = Celerite::LockFastPath.complete_facts(facts, record)
  completed.should_not be_nil
  Celerite::FastPathStore.decision(project, record.eval_digest, completed.not_nil!, record,
    Celerite::EvalFingerprint::State::Deterministic,
    expected_command: "lock", current_lock: lock)
end

describe "S5abi store-level ABI facts comparison" do
  it "returns the store-level ABI reason when the entry-level runtime check passes" do
    s5abi_with do |project|
      exe = s5abi_ruby(project)
      facts = Celerite::RuntimeFacts.detect(exe).not_nil!
      lock = s5abi_lock
      path = Celerite::FastPathStore.default_path(project).not_nil!

      # Control: with the ABI the tree really reports the same inputs are a hit,
      # so a later mismatch cannot be blamed on an incomplete fixture.
      base = s5abi_record(project, facts)
      s5abi_seed(project, base, lock)
      Celerite::FastPathStore.store(base).should be_true
      loaded = Celerite::FastPathStore.load(path).not_nil!
      s5abi_decision(project, facts, loaded, lock).allowed?.should be_true

      [
        {ruby_api: "4.0.1", extension_api: nil, rbconfig: nil,
         reason: "facts-mismatch:ruby_api_version"},
        {ruby_api: nil, extension_api: "4.0.0-static", rbconfig: nil,
         reason: "facts-mismatch:extension_api_version"},
        {ruby_api: nil, extension_api: nil, rbconfig: "4.0.1",
         reason: "facts-mismatch:rbconfig_ruby_version"},
      ].each do |variant|
        record = s5abi_record(project, facts,
          ruby_api: variant[:ruby_api], extension_api: variant[:extension_api],
          rbconfig: variant[:rbconfig], digest: Digest::SHA256.hexdigest("s5abi:#{variant[:reason]}"))

        # The entry-level check (find_entry's document.verify against
        # runtime_for(record)) passes: the fingerprint was written from the
        # same record.
        s5abi_fingerprint(project, record)
          .verify(project, Celerite::LockFastPath.runtime_for(record)).should be_nil

        # The store-level input is the record JSON on disk, loaded through the
        # public store API, not a hand-built struct.
        s5abi_seed(project, record, lock)
        Celerite::FastPathStore.store(record).should be_true
        loaded = Celerite::FastPathStore.load(path).not_nil!
        verdict = s5abi_decision(project, facts, loaded, lock)
        verdict.allowed?.should be_false
        verdict.reason.should eq(variant[:reason])
        verdict.reason.should_not eq("entry")
      end
    end
  end

  # The bench shape: only the record is edited, the persisted fingerprint keeps
  # the old ABI. `find_entry` therefore rejects at entry level and the
  # store-level branch is unreachable -- the reason task-731 measured.
  it "keeps the entry-level reason when only the record ABI is tampered" do
    s5abi_with do |project|
      exe = s5abi_ruby(project)
      facts = Celerite::RuntimeFacts.detect(exe).not_nil!
      original = s5abi_record(project, facts, digest: "e" * 64)
      document = s5abi_fingerprint(project, original)
      tampered = s5abi_record(project, facts, ruby_api: "0.0.0", digest: "e" * 64)
      document.verify(project, Celerite::LockFastPath.runtime_for(tampered))
        .should eq("runtime:abi.ruby_api_version")
    end
  end
end
