# frozen_string_literal: true

# K4.0: installed_specs 内部分解（docs/roadmap-evidence/M10-plan.md §4 K4.0 行）。
#
# 对齐 assets/bridge/server.rb:1225 op_installed_specs 口径：
#   - entries = Gem::Specification.to_a.map { |spec| [spec, nil] }  (server.rb:1234)
#   - extra_dir：Dir[File.join(extra_dir, "*.gemspec")].sort.each { Gem::Specification.load(path) }
#     (server.rb:1236-1238，含 rescue StandardError, ScriptError)
#   - RPC 回传为 Marshal 流（server.rb:1570/:1616 Marshal/stub 口径）
#
# N=5 取中位。复现：仓库根执行 ruby script/k40_installed_specs_decomposition.rb

N = 5
M3_BASELINE_MS = 476.8 # docs/roadmap-evidence/M10-measurements.md:212（4.0.24 compat，11 RPC Σ888.7 ms）

def median(xs)
  sorted = xs.sort
  sorted[sorted.size / 2]
end

def time_block
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  yield
  (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
end

def sample(n = N)
  Array.new(n) { time_block { yield } }
end

def report(label, xs)
  med = median(xs)
  printf("%-52s median=%9.2f ms  samples=%s\n", label, med, xs.map { |v| v.round(2) }.join(","))
  med
end

# ---- 环境与 fixture ----
require "bundler"
require "fileutils"
require "tmpdir"

specs = Gem::Specification.to_a
payload = specs.map { |spec| [spec, nil] }
bytes = Marshal.dump(payload)

# 合成 extra_dir fixture（5 个 gemspec），对齐 server.rb:1236-1238 的 Ruby-format 求值口径
extra_dir = File.join(Dir.tmpdir, "celerite-k40-extra")
FileUtils.mkdir_p(extra_dir)
5.times do |i|
  path = File.join(extra_dir, "k40gem#{i}-1.0.0.gemspec")
  next if File.exist?(path)

  spec = Gem::Specification.new do |s|
    s.name = "k40gem#{i}"
    s.version = "1.0.0"
    s.summary = "K4.0 extra_dir fixture"
    s.authors = ["celerite"]
    s.files = []
    s.add_dependency("k40gem#{(i + 1) % 5}", ">= 0")
  end
  File.write(path, spec.to_ruby)
end

# ---- 分段计量 ----
startup = sample { system(Gem.ruby, "-e", "nil", out: File::NULL, err: File::NULL) }
cold = sample { system(Gem.ruby, "-e", "Gem::Specification.to_a", out: File::NULL, err: File::NULL) }
cold_diff = cold.zip(startup).map { |c, s| c - s }

warm = sample { Gem::Specification.to_a }
map_build = sample { Gem::Specification.to_a.map { |spec| [spec, nil] } }
dump = sample { Marshal.dump(payload) }
load = sample { Marshal.load(bytes) }
extra = sample do
  Dir[File.join(extra_dir, "*.gemspec")].sort.each { |path| Gem::Specification.load(path) }
end

med_cold = median(cold_diff)
med_map = median(map_build)
med_dump = median(dump)
med_load = median(load)
med_extra = median(extra)
total = med_cold + med_map + med_dump + med_load + med_extra

puts "== K4.0 installed_specs decomposition (N=#{N}, median) =="
puts "ruby=#{RUBY_DESCRIPTION}"
puts "bundler=#{Bundler::VERSION}"
puts "installed spec count=#{specs.size}"
puts "default_specifications_dir=#{Gem.default_specifications_dir}"
puts "extra_dir fixture=#{extra_dir} files=#{Dir[File.join(extra_dir, "*.gemspec")].size}"
puts "marshal payload bytes=#{bytes.bytesize}"
puts "-- segments (ms) --"
report("ruby startup baseline", startup)
report("S1 cold Gem::Specification.to_a (startup subtracted)", cold_diff)
report("S1b warm Gem::Specification.to_a (memoized)", warm)
report("S2 array build map{[spec,nil]} x#{specs.size}", map_build)
report("S3 Marshal.dump payload", dump)
report("S4 Marshal.load round-trip", load)
report("S5 extra_dir Dir+Gem::Specification.load x5", extra)
puts "-- totals --"
puts "S6 total = S1+S2+S3+S4+S5 = #{total.round(2)} ms (derived from medians)"
puts "M3 baseline installed_specs = #{M3_BASELINE_MS} ms (M10-measurements.md:212)"
puts "S1 share of S6 = #{(med_cold / total * 100).round(1)}%"
puts "S3+S4 share of S6 = #{((med_dump + med_load) / total * 100).round(1)}%"
