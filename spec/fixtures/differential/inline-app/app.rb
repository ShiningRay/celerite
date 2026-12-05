require "bundler/inline"

gemfile do
  source "https://rubygems.org"
  gem "inline_probe", path: File.expand_path("inline_probe", __dir__)
end

puts "inline=loaded"
puts "inline_probe=#{InlineProbe::VERSION}"
puts "bundler=#{Bundler::VERSION}"