require "bundler/inline"

gemfile do
  source "https://rubygems.org"
  gem "inline_probe_missing", path: File.expand_path("no-such-gem", __dir__)
end

puts "inline=loaded"