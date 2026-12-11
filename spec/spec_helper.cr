require "spec"
require "file_utils"
require "../src/celerite"
require "../src/celerite/cli"

# Without a configured `path` the install target is the RubyGems directory
# (`Gem.dir`), so the suite must never inherit the developer machine's gem
# home: point GEM_HOME at a suite-local directory unless a spec chose one.
# Keep the host paths so helper scripts can still see tooling gems such as
# rubygems-generate_index.
SPEC_HOST_GEM_HOME = ENV["GEM_HOME"]?
# With no GEM_PATH the interpreter still has a default gem path; ask Ruby so
# helper scripts can load tooling gems installed by CI setup (for example
# rubygems-generate_index on Ruby 4).
SPEC_HOST_GEM_PATH = if configured = ENV["GEM_PATH"]?
                       configured unless configured.empty?
                     else
                       output = IO::Memory.new
                       begin
                         Process.run("ruby", ["-e", "print Gem.path.join(File::PATH_SEPARATOR)"],
                           output: output, error: Process::Redirect::Close)
                       rescue
                       end
                       captured = output.to_s
                       captured.empty? ? nil : captured
                     end
SPEC_GEM_HOME_ROOT = File.expand_path(File.join(Dir.tempdir, "celerite-spec-gem-home-#{Process.pid}"))
gem_home = ENV["GEM_HOME"]?
if gem_home.nil? || gem_home.empty?
  Dir.mkdir_p(SPEC_GEM_HOME_ROOT)
  ENV["GEM_HOME"] = SPEC_GEM_HOME_ROOT
end

# task-622: both no-change stores are on by default in the product. The suite's
# ambient environment keeps them off so command specs that are not about the
# fast path never write into the developer's `~/.celerite/cache` or read an
# entry another spec left behind. Specs that pin the default (and the `=0`
# escape hatch) delete these variables and isolate HOME/CACHE_DIR themselves.
ENV["CELERITE_FAST_PATH"] = "0"
ENV["CELERITE_EVAL_CACHE"] = "0"

# The global Bundler config lives under HOME. Leaving the real home visible
# let one example's `bundle gem` answers persist into every later example
# (`Config#all` then reported gem.changelog/... in an unrelated round-trip
# spec). Point HOME at a suite-local directory; examples that need a specific
# home set it themselves and the around_each hook restores this baseline.
SPEC_HOME_ROOT = File.expand_path(File.join(Dir.tempdir, "celerite-spec-home-#{Process.pid}"))
Dir.mkdir_p(SPEC_HOME_ROOT)
ENV["HOME"] = SPEC_HOME_ROOT
ENV["USERPROFILE"] = SPEC_HOME_ROOT

# CLI resolution deliberately honours BUNDLE_GEMFILE/BUNDLE_LOCKFILE. The suite
# must start from a clean baseline so ambient values cannot redirect a spec's
# read-only project to a writable one; examples that need them set explicitly.
private SPEC_ENV_WINDOWS = {{ flag?(:windows) }}

private def spec_environment_name(name : String) : String
  SPEC_ENV_WINDOWS ? name.downcase : name
end

private def spec_environment_key?(name : String) : Bool
  # Fold case on every platform for *matching*: POSIX stores these variables
  # in upper case (`BUNDLE_*`, `GEM_*`, `CELERITE_*`, `HOME`, `PATH`) while the
  # prefixes below are lower case. Folding only on Windows left every such
  # variable unrestored after an example on Linux/macOS, so one example's
  # environment leaked into all later examples.
  key = name.downcase
  key == "home" || key == "userprofile" || key == "path" ||
    key == "tmpdir" || key == "tmp" || key == "temp" ||
    key.starts_with?("bundle_") || key.starts_with?("gem_") ||
    key.starts_with?("celerite_")
end

private def delete_spec_environment_variants(name : String) : Nil
  normalized = spec_environment_name(name)
  ENV.keys.each do |key|
    ENV.delete(key) if spec_environment_name(key) == normalized
  end
end

{"BUNDLE_GEMFILE", "BUNDLE_LOCKFILE"}.each do |name|
  delete_spec_environment_variants(name)
end

Spec.around_each do |example|
  # The fallback GEM_HOME is only there to keep the suite away from the
  # developer's gem home. Sharing one directory across examples let a spec that
  # installed json_pure make later `check` examples report "satisfied"; give
  # every example its own subdirectory unless the example set its own.
  if current = ENV["GEM_HOME"]?
    if current == SPEC_GEM_HOME_ROOT || current.starts_with?("#{SPEC_GEM_HOME_ROOT}/")
      fresh = File.join(SPEC_GEM_HOME_ROOT, "ex-#{Random.rand(1_000_000_000)}")
      Dir.mkdir_p(fresh)
      ENV["GEM_HOME"] = fresh
      ENV["GEM_PATH"] = fresh
    end
  end
  # Same for the global Bundler config: an example that writes HOME/.bundle
  # must not change what the next example reads.
  if current = ENV["HOME"]?
    if current == SPEC_HOME_ROOT || current.starts_with?("#{SPEC_HOME_ROOT}/")
      fresh_home = File.join(SPEC_HOME_ROOT, "ex-#{Random.rand(1_000_000_000)}")
      Dir.mkdir_p(fresh_home)
      ENV["HOME"] = fresh_home
      ENV["USERPROFILE"] = fresh_home
    end
  end

  saved = ENV.to_h
  begin
    example.run
  ensure
    names = (saved.keys + ENV.keys).select { |name| spec_environment_key?(name) }.uniq
    names.each do |name|
      normalized = spec_environment_name(name)
      previous = saved.select { |key, _| spec_environment_name(key) == normalized }.first?
      # Windows keeps the original spelling of an environment key when a spec
      # writes a different case. Remove every variant before restoring the one
      # canonical key so `Path` and `PATH` cannot coexist across examples.
      delete_spec_environment_variants(name)
      if previous
        ENV[previous[0]] = previous[1]
      end
    end
  end
end

# Oracle fixture helpers (generated by script/gen-version-oracle from the
# pinned RubyGems reference; see vendor/reference/MANIFEST.md).
def version_oracle : Array(String)
  lines = File.read_lines(File.join(__DIR__, "fixtures", "version_oracle.txt"))
  lines.take_while { |l| !(l.empty? || l.starts_with?("#")) }
end

def each_requirement_oracle(& : (Bool, String, String) ->) : Nil
  File.each_line(File.join(__DIR__, "fixtures", "version_oracle.txt")) do |line|
    next unless line.starts_with?("true\t") || line.starts_with?("false\t")
    satisfied, req, version = line.split("\t")
    yield satisfied == "true", req, version
  end
end

def each_render_oracle(& : (Array(String), String) ->) : Nil
  File.each_line(File.join(__DIR__, "fixtures", "version_oracle.txt")) do |line|
    next unless line.starts_with?("render\t")
    _, reqs, expected = line.split("\t")
    yield reqs.split("|"), expected
  end
end

# Creates an isolated project directory with the given files and yields the
# path with Dir.current pointed at it.
def with_project(files : Hash(String, String), & : String ->) : Nil
  dir = File.tempname("celerite-spec", "proj")
  Dir.mkdir_p(dir)
  files.each do |name, content|
    path = File.join(dir, name)
    parent = File.dirname(path)
    Dir.mkdir_p(parent) unless parent == dir
    File.write(path, content)
  end
  original = Dir.current
  begin
    Dir.cd(dir)
    yield dir
  ensure
    Dir.cd(original)
    FileUtils.rm_rf(dir)
  end
end

def run_cli(args : Array(String)) : {Int32, String, String}
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  code = Celerite::CLI.run(args, stdout, stderr)
  {code, stdout.to_s, stderr.to_s}
end

# The `bundle gem` questionnaire (reference cli/gem.rb:299-426) only prompts
# when `gem.<key>` has no setting. Specs that assert the scaffold itself run
# as a user who already answered, by pointing HOME at an isolated global
# config with the six answers set to false; the interactive path is covered by
# spec/m7_gem_questionnaire_spec.cr.
def with_gem_scaffold_defaults(&) : Nil
  home = File.tempname("celerite-gem-settings", "home")
  Dir.mkdir_p(File.join(home, ".bundle"))
  File.write(File.join(home, ".bundle", "config"),
    "---\n" + %w(TEST CI MIT COC CHANGELOG LINTER).map { |key|
      %(BUNDLE_GEM__#{key}: "false")
    }.join("\n") + "\n")

  names = %w(HOME USERPROFILE BUNDLE_USER_CONFIG BUNDLE_USER_HOME BUNDLE_CONFIG)
  saved = {} of String => String
  names.each { |name| saved[name] = ENV[name] if ENV[name]? }
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  names[2..].each { |name| ENV.delete(name) }
  begin
    yield
  ensure
    names.each { |name| ENV.delete(name) }
    saved.each { |name, value| ENV[name] = value }
    FileUtils.rm_rf(home)
  end
end

# `with_project` under `with_gem_scaffold_defaults`, for specs that exercise
# the non-interactive scaffold path.
def with_gem_project(files : Hash(String, String), & : String ->) : Nil
  with_gem_scaffold_defaults do
    with_project(files) { |dir| yield dir }
  end
end

# `shards build` writes `bin/celerite` on POSIX and `bin/celerite.exe` on
# Windows, so a spec that drives the real CLI must not hardcode the Windows
# name: on POSIX that file never exists and every such example dies with
# "No such file" before it can exercise the command. Resolve whichever
# artifact the host build produced; when neither exists, answer with the name
# this platform's build would produce so a "build it first" diagnostic names
# the file that is actually missing.
module CeleriteSpec
  REPO_ROOT = File.expand_path("..", __DIR__)

  # Windows first: a developer checkout can hold a stale extension-less copy
  # next to the one `shards build` just wrote.
  def self.binary_path : String
    windows = File.join(REPO_ROOT, "bin", "celerite.exe")
    return windows if File.file?(windows)

    posix = File.join(REPO_ROOT, "bin", "celerite")
    return posix if File.file?(posix)

    {% if flag?(:windows) %}
      windows
    {% else %}
      posix
    {% end %}
  end
end

def ruby_available? : Bool
  result = Process.run("ruby -v", shell: true)
  result.success?
rescue
  false
end

# Builds a file:// URL for an absolute local path on any platform:
# POSIX "/a/b" -> "file:///a/b", Windows "C:/a" -> "file:///C:/a".
def file_source_url(path : String) : String
  normalized = path.gsub(/\\/, "/")
  normalized.starts_with?("/") ? "file://#{normalized}" : "file:///#{normalized}"
end

# Lib directory of an installed reference Bundler release. The specs that pin
# `CELERITE_REFERENCE_BUNDLER_LIB` themselves used to hardcode
# `C:/Ruby40-x64/...` or the machine-local `.upstream-specs` checkout; CI has
# neither, so the bridge fell back to the ambient Bundler and failed
# `bridge_ensure_bundler_version!`. Resolve through RubyGems instead.
def reference_bundler_lib_path(version : String) : String?
  if configured = ENV["CELERITE_REFERENCE_BUNDLER_LIB"]?
    unless configured.empty?
      return configured if File.basename(File.dirname(configured)) == "bundler-#{version}"
    end
  end

  output = IO::Memory.new
  status = Process.run(
    "ruby",
    ["-e", "print File.join(Gem::Specification.find_by_name('bundler', ARGV[0]).full_gem_path, 'lib')", version],
    output: output,
    error: Process::Redirect::Close,
  )
  dir = output.to_s
  status.success? && !dir.empty? && File.directory?(dir) ? dir : nil
end

# The lockfile platform entry that counts as "the current host". POSIX hosts
# use their concrete local platform; Windows needs its native triple. Fixtures
# that named x64-mingw-ucrt unconditionally were written on Windows and force a
# platform re-resolve on every POSIX run.
def host_lock_platform : String
  {% if flag?(:win32) %}
    "x64-mingw-ucrt"
  {% else %}
    Celerite::Gem::Platform.local.to_s
  {% end %}
end

# A platform entry that can never be the current host, for fixtures that tamper
# with the lock's platform list.
def foreign_lock_platform : String
  {% if flag?(:win32) %}
    "x86_64-linux"
  {% else %}
    "x64-mingw-ucrt"
  {% end %}
end

# Staged fixtures keep git's 100644 bit, which is enough on Windows (`.bat`
# companions) but makes `bundle exec` report "command not found" on POSIX.
def make_bin_executable(dir : String) : Nil
  {% unless flag?(:win32) %}
    bin = File.join(dir, "bin")
    return unless File.directory?(bin)
    Dir.each_child(bin) do |entry|
      path = File.join(bin, entry)
      File.chmod(path, 0o755) if File.file?(path)
    end
  {% end %}
end

def with_client(& : Celerite::Bridge::Client ->) : Nil
  server = File.expand_path("../assets/bridge/server.rb", __DIR__)
  client = Celerite::Bridge::Client.new(server_path: server)
  begin
    yield client
  ensure
    client.close
  end
end
