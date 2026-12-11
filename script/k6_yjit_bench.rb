#!/usr/bin/env ruby
# frozen_string_literal: true

# K6 (docs/roadmap.md:201-206) arm C: Bundler-side work with and without YJIT.
#
# Pure Ruby timing, N=5 medians. Two Bundler paths are measured separately
# because they are the two RPCs M4/M6 identified as the compatibility cost:
#
#   installed_specs      Gem::Specification.to_a + field projection, exactly the
#                        loop `assets/bridge/server.rb` `op_installed_specs`
#                        runs (server.rb:1250-1284, `dir` absent).
#   plugin_gemfile_eval  Bundler::Plugin::DSL#eval_gemfile over the repo's
#                        spec/fixtures/bridge/batch_plugins/Gemfile, exactly
#                        `op_plugin_gemfile_eval` (server.rb:2194-2199).
#
# Each arm runs in a fresh child Ruby process with RUBY_YJIT_ENABLE set to "0"
# or "1". The child (a) warms up twice, (b) reports per-repetition wall/CPU,
# and the parent takes the median of the five measured repetitions. RSS and
# whole-child CPU come from `/usr/bin/time -v` when it exists (Linux CI); the
# numbers are reported as null elsewhere instead of being guessed.
#
# This script measures an offline workload: no network, no gem install, no
# lockfile write. It is evidence for the YJIT arm only, not a merge gate.

require "json"
require "time"
require "tmpdir"
require "fileutils"

REPO_ROOT = File.expand_path("..", __dir__)
FIXTURE_GEMFILE = File.join(REPO_ROOT, "spec", "fixtures", "bridge", "batch_plugins", "Gemfile")
BUNDLER_VERSION = ENV.fetch("CELERITE_PROFILE_BUNDLER_VERSION", "4.0.24")
REPS = Integer(ENV.fetch("K6_REPS", "5"))
WARMUP = 2
WORKLOADS = %w[installed_specs plugin_gemfile_eval].freeze

CHILD_SOURCE = <<~'RUBY'
  require "json"
require "time"

  workload = ENV.fetch("K6_WORKLOAD")
  reps = Integer(ENV.fetch("K6_REPS"))
  warmup = Integer(ENV.fetch("K6_WARMUP"))
  gemfile = ENV.fetch("K6_GEMFILE")
  bundler_version = ENV.fetch("K6_BUNDLER")

  case workload
  when "installed_specs"
    run = lambda do
      entries = Gem::Specification.to_a
      entries.map do |spec|
        {
          "name" => spec.name,
          "version" => spec.version.to_s,
          "platform" => spec.platform.to_s,
          "dependencies" => spec.runtime_dependencies.map { |d|
            { "name" => d.name, "requirements" => d.requirement.as_list }
          },
          "required_ruby_version" => spec.required_ruby_version.to_s,
          "required_rubygems_version" => spec.required_rubygems_version.to_s,
          "full_gem_path" => spec.full_gem_path,
          "from_dir" => false,
        }
      end
      entries.size
    end
  when "plugin_gemfile_eval"
    gem "bundler", bundler_version
    require "bundler"
    require "bundler/plugin"
    run = lambda do
      dsl = Bundler::Plugin::DSL.new
      dsl.eval_gemfile(gemfile)
      dependencies = dsl.instance_variable_get(:@dependencies) || []
      dependencies.map(&:name)
    end
  else
    abort "unknown workload #{workload.inspect}"
  end

  yjit = if defined?(RubyVM::YJIT) && RubyVM::YJIT.respond_to?(:enabled?)
           RubyVM::YJIT.enabled? ? "enabled" : "disabled"
         else
           "unavailable"
         end

  result = nil
  warmup.times { result = run.call }

  wall = []
  cpu = []
  reps.times do
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c0 = Process.times
    result = run.call
    c1 = Process.times
    t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    wall << (t1 - t0) * 1_000_000.0
    cpu << ((c1.utime - c0.utime) + (c1.stime - c0.stime)) * 1_000_000.0
  end

  payload = JSON.generate(
    "workload" => workload,
    "yjit" => yjit,
    "reps_us" => wall,
    "cpu_us" => cpu,
    "observed" => result.respond_to?(:size) ? result.size : 1,
  )
  if (target = ARGV[0])
    File.write(target, payload)
  else
    puts payload
  end
RUBY

def median(values)
  sorted = values.sort
  return nil if sorted.empty?
  mid = sorted.size / 2
  sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

def ratio_of(on_value, off_value)
  return nil if on_value.nil? || off_value.nil? || off_value.zero?
  (on_value / off_value).round(4)
end

def parse_time_v(path)
  data = {}
  File.readlines(path).each do |line|
    case line
    when /Elapsed \(wall clock\) time.*\):\s+(\S+)/
      data["wall_s"] = Regexp.last_match(1)
    when /User time \(seconds\):\s+([\d.]+)/
      data["user_s"] = Regexp.last_match(1).to_f
    when /System time \(seconds\):\s+([\d.]+)/
      data["system_s"] = Regexp.last_match(1).to_f
    when /Maximum resident set size \(kbytes\):\s+(\d+)/
      data["rss_kb"] = Regexp.last_match(1).to_i
    end
  end
  data
end

def run_arm(workload, yjit, tmpdir)
  out = File.join(tmpdir, "child-#{workload}-#{yjit}.json")
  err = File.join(tmpdir, "child-#{workload}-#{yjit}.err")
  time_out = File.join(tmpdir, "child-#{workload}-#{yjit}.time")
  child = File.join(tmpdir, "workload.rb")
  env = { "K6_WORKLOAD" => workload, "K6_REPS" => REPS.to_s, "K6_WARMUP" => WARMUP.to_s,
          "K6_GEMFILE" => FIXTURE_GEMFILE, "K6_BUNDLER" => BUNDLER_VERSION,
          "RUBY_YJIT_ENABLE" => yjit }
  argv =
    if File.exist?("/usr/bin/time")
      ["/usr/bin/time", "-v", "-o", time_out, RbConfig.ruby, child, out]
    else
      [RbConfig.ruby, child, out]
    end
  ok = system(env, *argv, out: File::NULL, err: err)
  body = ok && File.exist?(out) ? File.read(out) : nil
  child_result = body && !body.strip.empty? ? JSON.parse(body.lines.last) : nil
  time = File.exist?(time_out) ? parse_time_v(time_out) : {}
  {
    "yjit" => yjit,
    "exit_ok" => ok,
    "stderr_tail" => File.exist?(err) ? File.readlines(err).last(6).join : "",
    "child" => child_result,
    "process" => time,
  }
end

tmpdir = Dir.mktmpdir("celerite-k6-yjit-")
begin
  child = File.join(tmpdir, "workload.rb")
  File.write(child, CHILD_SOURCE)

  require_yjit = ENV["K6_SKIP_YJIT"] != "1"
  unless File.exist?(FIXTURE_GEMFILE)
    abort "missing fixture Gemfile: #{FIXTURE_GEMFILE}"
  end

  report = {
    "generated_at" => Time.now.utc.iso8601,
    "ruby" => RUBY_DESCRIPTION,
    "crystal" => nil,
    "platform" => RUBY_PLATFORM,
    "repo_rev" => (`git -C #{REPO_ROOT} rev-parse HEAD`.strip rescue "unknown"),
    "reps" => REPS,
    "warmup" => WARMUP,
    "bundler_version" => BUNDLER_VERSION,
    "workloads" => {},
    "notes" => [
      "installed_specs: Gem::Specification.to_a + field projection (server.rb:1250-1284, dir nil).",
      "plugin_gemfile_eval: Bundler::Plugin::DSL#eval_gemfile over spec/fixtures/bridge/batch_plugins/Gemfile (server.rb:2194-2199).",
      "Offline workload: no network, no install, no lockfile writes.",
      "RSS/process CPU only on hosts with /usr/bin/time -v (Linux CI); null elsewhere.",
    ],
  }

  WORKLOADS.each do |workload|
    arms = {}
    %w[0 1].each do |yjit|
      arm = run_arm(workload, yjit, tmpdir)
      arms[yjit] = arm
      child = arm["child"]
      unless arm["exit_ok"] && child && child["reps_us"]&.size == REPS
        warn "arm failed: #{workload} yjit=#{yjit}: #{arm['stderr_tail']}"
        exit 1
      end
      if yjit == "1" && child["yjit"] != "enabled" && require_yjit
        abort "#{workload}: YJIT was requested but is not enabled in the child"
      end
    end
    off = arms["0"]["child"]
    on = arms["1"]["child"]
    report["workloads"][workload] = {
      "off" => {
        "wall_us_median" => median(off["reps_us"]),
        "cpu_us_median" => median(off["cpu_us"]),
        "wall_us_samples" => off["reps_us"],
        "cpu_us_samples" => off["cpu_us"],
        "yjit" => off["yjit"],
        "observed" => off["observed"],
      },
      "on" => {
        "wall_us_median" => median(on["reps_us"]),
        "cpu_us_median" => median(on["cpu_us"]),
        "wall_us_samples" => on["reps_us"],
        "cpu_us_samples" => on["cpu_us"],
        "yjit" => on["yjit"],
        "observed" => on["observed"],
      },
      "ratio_on_off" => {
        "wall" => ratio_of(median(on["reps_us"]), median(off["reps_us"])),
        "cpu" => ratio_of(median(on["cpu_us"]), median(off["cpu_us"])),
      },
    }
  end

  puts JSON.pretty_generate(report)
ensure
  FileUtils.rm_rf(tmpdir)
end
