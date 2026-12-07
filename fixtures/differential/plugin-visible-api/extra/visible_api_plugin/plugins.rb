require "visible_api_plugin"

# Probe of the objects a `Bundler::Plugin` hook can see from inside a real
# Bundler context: the `Bundler` module surface (`bundler/plugin/api.rb:67-78`
# forwards unknown reads to `Bundler` and then `SharedHelpers`) plus the direct
# `Bundler::Plugin::API` readers (`bundler/plugin/api.rb:26`, `:33-65`).
#
# `Bundler::Plugin::API#cache_dir` and `#tmp` are *instance* readers in the
# reference (`api.rb:55-65`); `Bundler::Plugin::API.cache_dir` (class level)
# raises `NoMethodError: undefined method 'cache_dir' for class
# Bundler::Plugin::API`. The probe therefore goes through one API instance, so
# the same call shape works on the reference and on celerite without adding a
# class-level forwarding that the reference does not have.
#
# Values are recorded as `key=value`, sorted, and free of absolute paths (path
# shows up only as a basename): the two differential sides stage the app in
# different roots, so only basenames and class names are comparable.
module VisibleApiPlugin
  module Marker
    module_function

    def probes
      api = Bundler::Plugin::API.new
      {
        "bundler_version" => Bundler::VERSION,
        "definition_class" => Bundler.definition.class.name,
        "root_basename" => File.basename(Bundler.root.to_s),
        "settings_class" => Bundler.settings.class.name,
        # Bundler.settings[:path] is absolute when BUNDLE_PATH comes from the
        # environment and may be a relative default like "bundle"; the basename
        # keeps the value readable while the marker stays free of absolute
        # paths, which differ per staged root.
        "settings_path_basename" => File.basename(Bundler.settings[:path].to_s),
        "source_const" => defined?(Bundler::Source),
        "plugin_api_source_const" => defined?(Bundler::Plugin::API::Source),
        "api_cache_dir_basename" => File.basename(api.cache_dir.to_s),
        # tmp() embeds a per-process timestamp+pid+random prefix, so the raw
        # basename is not comparable across the two sides; the spec collapses
        # only that prefix and keeps the "probe" suffix that proves the argument
        # was passed through. No absolute path is recorded.
        "api_tmp_basename" => File.basename(api.tmp("probe").to_s),
        "ui_class" => Bundler.ui.class.name,
        "respond_definition" => Bundler.respond_to?(:definition)
      }
    end

    # One `key=value` line per probe, sorted, LF only. `File.write` truncates,
    # so a hook that fires twice leaves one copy of the same probe set.
    def write(path)
      lines = probes.map { |key, value| "#{key}=#{value}" }.sort
      File.write(path, lines.join("\n") + "\n")
    end
  end
end

Bundler::Plugin.add_hook("after-install-all") do |_dependencies|
  marker = ENV["VISIBLE_API_MARKER"].to_s
  VisibleApiPlugin::Marker.write(marker) unless marker.empty?
end
