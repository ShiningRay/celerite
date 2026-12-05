require "rbconfig"
require "nested_probe"

# `exec` never returns, so buffered output would be lost when the process is
# replaced; keep the outer markers on the same stream as the inner ones.
$stdout.sync = true

puts "outer=loaded"
puts "outer_probe=#{NestedProbe::VERSION}"

# Nested exec: replace this process with the inner script. The inner process
# inherits the whole environment (RUBYOPT/RUBYLIB/BUNDLE_GEMFILE/PATH) that
# `bundle exec` produced, which is exactly the boundary this fixture pins.
exec(RbConfig.ruby, File.expand_path("inner.rb", __dir__))
