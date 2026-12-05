require "nested_probe"

puts "inner=loaded"
puts "inner_probe=#{NestedProbe::VERSION}"
puts "inner_bundler=#{defined?(Bundler::VERSION) ? Bundler::VERSION : "none"}"

loaded = Gem.loaded_specs["nested_probe"]
puts "inner_activated=#{loaded ? "#{loaded.name}:#{loaded.version}" : "none"}"

# Raw environment evidence is written out of band when the harness asks for it,
# so the comparison stream stays byte-stable across the two sides.
if (path = ENV["NESTED_EXEC_ENV_OUT"])
  File.write(path, [
    "RUBYOPT=#{ENV["RUBYOPT"]}",
    "RUBYLIB=#{ENV["RUBYLIB"]}",
    "BUNDLE_GEMFILE=#{ENV["BUNDLE_GEMFILE"]}",
    "BUNDLE_BIN_PATH=#{ENV["BUNDLE_BIN_PATH"]}",
  ].join("\n") + "\n")
end
