require "./spec_helper"
require "file_utils"

# L180 first slice: `bundler/inline` differential case.
#
# Both sides run the same staged copy of `spec/fixtures/differential/inline-app`:
#   reference: `ruby <bundler-4.0.24>/exe/bundle exec ruby app.rb`
#   celerite:  `celerite exec ruby app.rb`
# The inline block declares a path-source gem, so no network and no gem index
# are needed; `bundler/inline` resolves the path gem directly.
private INLINE_FIXTURE           = File.expand_path("fixtures/differential/inline-app", __DIR__)
private INLINE_REFERENCE_VERSION = "4.0.24"

private INLINE_ISOLATED_KEYS = %w[
  HOME USERPROFILE GEM_HOME GEM_PATH TMP TEMP TMPDIR
  BUNDLE_PATH BUNDLE_USER_HOME BUNDLE_USER_CONFIG BUNDLE_APP_CONFIG
  BUNDLE_CONFIG BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLE_FROZEN
  BUNDLE_DEPLOYMENT BUNDLE_WITH BUNDLE_WITHOUT BUNDLE_ONLY
  RUBYOPT RUBYLIB BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLE_BIN
  CELERITE_BRIDGE_SERVER CELERITE_REFERENCE_BUNDLER_LIB
  CELERITE_REFERENCE_BUNDLER_VERSION CELERITE_PROFILE_BUNDLER_VERSION
  CELERITE_RUNTIME CELERITE_RUNTIME_ROOT CELERITE_RUNTIME_MANIFEST
  CELERITE_RUNTIME_REQUIRE CELERITE_RUNTIME_SCOPE CELERITE_RUNTIME_DEBUG
  CELERITE_RUNTIME_ADAPTER
]

record InlineRun, code : Int32, stdout : String, stderr : String, root : String

private def inline_binary : String?
  candidate = ENV["CELERITE_RUNTIME_TEST_BINARY"]?
  if candidate && File.file?(candidate)
    return candidate
  end
  fallback = File.expand_path("../bin/celerite.exe", __DIR__)
  File.file?(fallback) ? fallback : nil
end

private def inline_reference_lib : String
  candidate = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
  if candidate && File.directory?(candidate)
    return candidate
  end
  fallback = File.expand_path("../.upstream-specs/v4.0.24/bundler/lib", __DIR__)
  unless File.directory?(fallback)
    raise "reference Bundler #{INLINE_REFERENCE_VERSION} is missing at #{fallback}; run script/upstream-specs to fetch it"
  end
  fallback
end

private def inline_stage(label : String) : String
  root = File.expand_path("../.tmp-m9-inline-#{Process.pid}-#{label}-#{Random.rand(1_000_000)}", __DIR__)
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  Dir.children(INLINE_FIXTURE).each do |entry|
    FileUtils.cp_r(File.join(INLINE_FIXTURE, entry), File.join(root, entry))
  end
  %w[home gem_home bundle tmp].each { |dir| Dir.mkdir_p(File.join(root, dir)) }
  root
end

private def inline_with_environment(app : String, reference_lib : String, &)
  saved = {} of String => String?
  INLINE_ISOLATED_KEYS.each do |key|
    saved[key] = ENV[key]?
    ENV.delete(key)
  end

  home = File.join(app, "home")
  gem_home = File.join(app, "gem_home")
  tmp = File.join(app, "tmp")
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  ENV["GEM_HOME"] = gem_home
  ENV["GEM_PATH"] = gem_home
  ENV["BUNDLE_PATH"] = File.join(app, "bundle")
  ENV["BUNDLE_USER_HOME"] = home
  ENV["TMP"] = tmp
  ENV["TEMP"] = tmp
  ENV["TMPDIR"] = tmp
  ENV["CELERITE_REFERENCE_BUNDLER_LIB"] = reference_lib
  ENV["CELERITE_REFERENCE_BUNDLER_VERSION"] = INLINE_REFERENCE_VERSION

  begin
    yield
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

private def inline_run(command : String, args : Array(String), app : String) : InlineRun
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, chdir: app, output: stdout, error: stderr)
  InlineRun.new(status.exit_code, stdout.to_s, stderr.to_s, app)
end

private def inline_side_run(side : String, script : String, reference : Bool) : InlineRun
  binary = inline_binary
  unless binary
    raise "bin/celerite.exe is missing; run `shards build` before this spec"
  end
  reference_lib = inline_reference_lib
  app = inline_stage(side)
  begin
    inline_with_environment(app, reference_lib) do
      if reference
        inline_run("ruby", [File.expand_path("../exe/bundle", reference_lib), "exec", "ruby", script], app)
      else
        inline_run(binary, ["exec", "ruby", script], app)
      end
    end
  ensure
    FileUtils.rm_rf(app)
  end
end

# Minimal normalization: the harness convention removes absolute sandbox roots,
# CRLF noise and progress dots before comparing the two sides byte for byte.
private def inline_normalize(text : String, root : String) : String
  gem_home = File.join(root, "gem_home")
  normalized = text.gsub("\r\n", "\n")
  normalized = normalized.gsub(root.gsub('\\', "/"), "<APP>")
  normalized = normalized.gsub(root, "<APP>")
  normalized = normalized.gsub(gem_home.gsub('\\', "/"), "<GEM_HOME>")
  normalized = normalized.gsub(gem_home, "<GEM_HOME>")
  normalized = normalized.gsub(/\d+\.\d+ ?s/, "<TIME>")
  normalized.lines.reject { |line| line.strip.matches?(/\A\.{2,}\z/) }.join("\n")
end

describe "bundler/inline differential" do
  it "runs the inline branch with the same exit code and normalized stdout" do
    reference = inline_side_run("ref", "app.rb", reference: true)
    celerite = inline_side_run("cel", "app.rb", reference: false)

    celerite.code.should eq(reference.code),
      "exit codes differ: reference=#{reference.code} celerite=#{celerite.code}\n" \
      "reference stderr:\n#{reference.stderr}\ncelerite stderr:\n#{celerite.stderr}"

    reference.stdout.should contain("inline=loaded")
    celerite.stdout.should contain("inline=loaded")
    reference.stdout.should contain("inline_probe=0.1.0")
    celerite.stdout.should contain("inline_probe=0.1.0")
    reference.stdout.should contain("bundler=#{INLINE_REFERENCE_VERSION}")
    celerite.stdout.should contain("bundler=#{INLINE_REFERENCE_VERSION}")

    reference_normalized = inline_normalize(reference.stdout, reference.root)
    celerite_normalized = inline_normalize(celerite.stdout, celerite.root)
    celerite_normalized.should eq(reference_normalized),
      "normalized stdout differs\nreference:\n#{reference_normalized}\ncelerite:\n#{celerite_normalized}"

    reference.stderr.should eq(""),
      "reference unexpectedly wrote to stderr:\n#{reference.stderr}"
    celerite.stderr.should eq(""),
      "celerite unexpectedly wrote to stderr:\n#{celerite.stderr}"
  end

  it "returns the same failure status and normalized stderr for a missing inline gem" do
    reference = inline_side_run("ref-missing", "missing.rb", reference: true)
    celerite = inline_side_run("cel-missing", "missing.rb", reference: false)

    reference.code.should_not eq(0)
    celerite.code.should eq(reference.code),
      "failure exit codes differ: reference=#{reference.code} celerite=#{celerite.code}"

    reference_normalized = inline_normalize(reference.stderr, reference.root)
    celerite_normalized = inline_normalize(celerite.stderr, celerite.root)
    celerite_normalized.should eq(reference_normalized),
      "normalized failure stderr differs\nreference:\n#{reference_normalized}\ncelerite:\n#{celerite_normalized}"
  end
end
