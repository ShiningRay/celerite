# Exit-code matrix probe used by spec/m9_differential_exit_code_spec.cr.
#
# Both sides run this same file inside the fixture copy:
#   reference: ruby <bundler-4.0.24>/exe/bundle exec ruby run.rb <args>
#   celerite:  bin/celerite.exe exec ruby run.rb <args>
# The body only shapes process status and streams; the Gemfile activates a
# path-source gem so the run is offline.

require "exit_code_probe"

# `exit!` and signal termination skip Ruby's normal flush; force synchronous
# writes so every mode produces the same prefix on both sides.
$stdout.sync = true
$stderr.sync = true

puts "probe=#{ExitCodeProbe::VERSION}"
puts "bundler=#{defined?(Bundler::VERSION) ? Bundler::VERSION : "none"}"

mode = ARGV[0] || "--code"

case mode
when "--code"
  code = Integer(ARGV[1] || "0")
  puts "exit-code=#{code}"
  exit code
when "--raise"
  puts "raise=start"
  raise "exit-code probe raised"
when "--exit-bang"
  puts "exit-bang=start"
  exit!(3)
when "--signal"
  puts "signal=start"
  Process.kill("TERM", Process.pid)
  puts "signal=survived"
else
  abort "unknown mode: #{mode.inspect}"
end
