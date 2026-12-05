require "./spec_helper"

# task-478: a gem with a native extension must load from the
# CELERITE_RUNTIME=manifest path, and its per-gem `$LOAD_PATH` sequence must
# equal the one RubyGems' `full_require_paths`/`bundle exec` produce
# (`[require_paths..., extension_dir]`).
#
# The fixture gem is generated and installed inside the example, so no binary
# gem is checked in. The example is pending unless the host can build a Ruby
# native extension (Windows + gcc on PATH, as in RubyInstaller's mingw/ucrt
# toolchain); Linux CI without a Ruby toolchain reports it as pending.

private def t478_run(command : String, args : Array(String), dir : String, env : Hash(String, String))
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, chdir: dir, env: env, output: stdout, error: stderr)
  {status.exit_code, stdout.to_s, stderr.to_s}
end

{% if flag?(:windows) %}
  private def t478_skip_reason(root : String) : String?
    return "requires gcc on PATH to build the native fixture" if Process.find_executable("gcc").nil?
    return "requires ruby on PATH to build the fixture gem" if Process.find_executable("ruby").nil?
    unless File.exists?(File.join(root, "bin", "celerite.exe")) || File.exists?(File.join(root, "bin", "celerite"))
      return "requires the celerite binary (run `shards build` first)"
    end
    nil
  end
{% else %}
  private def t478_skip_reason(root : String) : String?
    "requires a Windows Ruby toolchain (mingw/ucrt gcc)"
  end
{% end %}

describe "celerite runtime manifest native extension load (task-478)" do
  it "loads the compiled extension and keeps RubyGems' require-path order" do
    root = File.expand_path("..", __DIR__)
    if reason = t478_skip_reason(root)
      pending reason
    end

    app = File.join(root, "tmp-t478-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
    begin
      gem_src = File.join(app, "fixture", "native-two")
      cache = File.join(app, "vendor", "cache")
      tmp = File.join(app, "tmp")
      {gem_src, cache, tmp}.each { |dir| Dir.mkdir_p(dir) }
      {File.join(gem_src, "lib"), File.join(gem_src, "extra"), File.join(gem_src, "ext", "native_two")}.each do |dir|
        Dir.mkdir_p(dir)
      end

      File.write(File.join(app, "Gemfile"), <<-'RUBY')
source "http://127.0.0.1:9/"

gem "native-two"
RUBY

      File.write(File.join(gem_src, "native_two.gemspec"), <<-'RUBY')
Gem::Specification.new do |spec|
  spec.name = "native-two"
  spec.version = "1.0.0"
  spec.summary = "task-478 native extension fixture"
  spec.authors = ["celerite"]
  spec.files = [
    "lib/native-two.rb",
    "extra/native_two_extra.rb",
    "ext/native_two/extconf.rb",
    "ext/native_two/native_two.c",
  ]
  spec.require_paths = ["lib", "extra"]
  spec.extensions = ["ext/native_two/extconf.rb"]
end
RUBY

      File.write(File.join(gem_src, "lib", "native-two.rb"), <<-'RUBY')
module NativeTwo
end
RUBY

      File.write(File.join(gem_src, "extra", "native_two_extra.rb"), <<-'RUBY')
module NativeTwoExtra
end
RUBY

      File.write(File.join(gem_src, "ext", "native_two", "extconf.rb"), <<-'RUBY')
require "mkmf"

create_makefile("native_two/native_two")
RUBY

      File.write(File.join(gem_src, "ext", "native_two", "native_two.c"), <<-'C')
#include <ruby.h>

void Init_native_two(void) {
  rb_define_module("NativeTwo");
}
C

      gem_file = File.join(cache, "native-two-1.0.0.gem")
      code, out, err = t478_run("ruby", ["-S", "gem", "build", "native_two.gemspec", "--output", gem_file], gem_src, {} of String => String)
      unless code == 0
        fail "gem build failed (exit #{code})\nstdout:\n#{out}\nstderr:\n#{err}"
      end
      File.exists?(gem_file).should be_true

      celerite = File.join(root, "bin", "celerite.exe")
      celerite = File.join(root, "bin", "celerite") unless File.exists?(celerite)
      env = {
        "BUNDLE_PATH"        => "vendor/bundle",
        "BUNDLE_JOBS"        => "2",
        "CELERITE_CACHE_DIR" => File.join(app, ".celerite-cache"),
        "TMP"                => tmp,
        "TEMP"               => tmp,
        "TMPDIR"             => tmp,
      }
      code, out, err = t478_run(celerite, ["install", "--local"], app, env)
      unless code == 0
        fail "celerite install --local failed (exit #{code})\nstdout:\n#{out}\nstderr:\n#{err}"
      end

      glob_root = app.gsub('\\', '/')
      manifests = Dir.glob("#{glob_root}/vendor/bundle/ruby/*/.celerite-runtime-manifest.json")
      manifests.size.should eq 1

      probe = File.join(app, "probe.rb")
      File.write(probe, <<-'RUBY')
require "native-two"
require "native_two/native_two"

spec = Gem.loaded_specs["native-two"]
raise "native-two spec was not activated" if spec.nil?

puts "runtime=#{ENV["CELERITE_RUNTIME"]}"
puts "native=#{NativeTwo.name}"
puts "loaded=#{spec.full_name}"
puts "native_path=#{$LOADED_FEATURES.grep(/native_two/).join("|")}"
paths = spec.full_require_paths
puts "paths=#{paths.join("|")}"
puts "order=#{$LOAD_PATH.select { |path| paths.include?(path) }.join("|")}"
RUBY

      manifest_env = env.merge({"CELERITE_RUNTIME" => "manifest"})
      code, out, err = t478_run(celerite, ["exec", "ruby", probe], app, manifest_env)
      unless code == 0
        fail "celerite exec failed (exit #{code})\nstdout:\n#{out}\nstderr:\n#{err}"
      end
      lines = out.lines
      lines.should contain("runtime=manifest")
      lines.should contain("native=NativeTwo")
      lines.should contain("loaded=native-two-1.0.0")
      paths_line = lines.find { |line| line.starts_with?("paths=") }
      fail "probe did not print paths=" if paths_line.nil?
      paths = paths_line.lchop("paths=")
      paths.split("|").size.should eq 3
      paths.should contain("/lib|")
      paths.should contain("/extra|")
      order_line = lines.find { |line| line.starts_with?("order=") }
      order_line.should eq "order=#{paths}"

      # Reference: Bundler on the same installed tree. Bundler adds its own
      # entries ahead of the gem, so only the gem's relative sequence is
      # compared; runtime/env prologue may differ.
      code, ref_out, ref_err = t478_run("ruby", ["-S", "bundle", "exec", "ruby", probe], app, env)
      unless code == 0
        fail "bundle exec reference failed (exit #{code})\nstdout:\n#{ref_out}\nstderr:\n#{ref_err}"
      end
      ref_lines = ref_out.lines
      ref_lines.find { |line| line.starts_with?("paths=") }.should eq paths_line
      ref_lines.find { |line| line.starts_with?("order=") }.should eq order_line

      # Caveat: the celerite installer also drops the compiled artifact under
      # the gem's lib (RubyGems installs only under extension_dir). Hide the lib
      # copy so the next require must resolve through the manifest's
      # extension_dir on `$LOAD_PATH`.
      lib_so = Dir.glob("#{glob_root}/vendor/bundle/ruby/*/gems/native-two-1.0.0/lib/native_two/native_two.so").first?
      File.rename(lib_so, "#{lib_so}.bak") if lib_so
      begin
        code, out, err = t478_run(celerite, ["exec", "ruby", probe], app, manifest_env)
        unless code == 0
          fail "require from extension_dir failed (exit #{code})\nstdout:\n#{out}\nstderr:\n#{err}"
        end
        native_path = out.lines.find { |line| line.starts_with?("native_path=") }
        fail "probe did not print native_path=" if native_path.nil?
        native_path.should contain("/extensions/")

        # Fail-closed: with every compiled copy gone, requiring the native
        # feature raises LoadError instead of falling back to the pure-Ruby
        # entrypoint that remains on the load path.
        compiled = Dir.glob("#{glob_root}/vendor/bundle/ruby/*/extensions/*/*/native-two-1.0.0/native_two/native_two.so").first?
        fail "compiled extension not found under extensions/" if compiled.nil?
        File.rename(compiled, "#{compiled}.bak")
        begin
          code, out, err = t478_run(celerite, ["exec", "ruby", probe], app, manifest_env)
          if code == 0
            fail "expected LoadError after removing the compiled artifacts, got exit 0\nstdout:\n#{out}\nstderr:\n#{err}"
          end
          (out + err).should contain("LoadError")
        ensure
          File.rename("#{compiled}.bak", compiled)
        end
      ensure
        File.rename("#{lib_so}.bak", lib_so) if lib_so
      end
    ensure
      t478_run("cmd", ["/c", "rmdir", "/s", "/q", app], root, {} of String => String)
    end
  end
end
