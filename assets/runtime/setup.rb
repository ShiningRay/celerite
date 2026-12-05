# frozen_string_literal: true

# Minimal celerite runtime adapter (docs/roadmap.md:179, slice S1).
#
# This file is the only runtime piece celerite injects through `RUBYOPT` when
# `CELERITE_RUNTIME=manifest` is set. It deliberately does **not** load
# `bundler/setup`: it activates the gems recorded in the versioned
# `.celerite-runtime-manifest.json` by prepending their `require_paths` (and an
# optional compiled `extension_dir`) to `$LOAD_PATH`, registering each spec in
# `Gem.loaded_specs`, and optionally requiring a caller-provided feature list.
#
# It covers only the `Bundler.setup` subset the roadmap names: activating
# already-installed gems, setting the load path, and `Kernel.require`. It does
# not implement `Bundler.definition`, groups, platforms, binstubs, `bundle exec`
# environment handling, or dependency resolution; those stay with the existing
# Bundler path.
#
# Contract:
# - `CELERITE_RUNTIME_ROOT`      absolute install root the manifest paths are
#                                relative to.
# - `CELERITE_RUNTIME_MANIFEST`  absolute path of the runtime manifest.
# - `CELERITE_RUNTIME_REQUIRE`   optional comma-separated feature list, each
#                                loaded with `Kernel.require`.
# - `CELERITE_RUNTIME_SCOPE`     optional comma-separated `full_name` list: the
#                                gems the current lockfile covers. When set
#                                (even empty), only those entries are activated
#                                and a scope name missing from the manifest is
#                                a hard failure. Unset keeps the historical
#                                "activate every manifest entry" behaviour for
#                                callers outside `celerite exec`.
# - `CELERITE_RUNTIME_LOCK_DIGEST` hex SHA-256 of the lockfile `celerite exec`
#                                is running under. When the manifest records a
#                                `lockfile_digest`, this value must exist and
#                                match it exactly, otherwise activation fails
#                                before any gem is touched (task-440). A null
#                                manifest digest disables the check, preserving
#                                the historical no-lockfile usage.
# - `CELERITE_RUNTIME_DEBUG=1`   optional; prints every activated path to
#                                stderr, silent by default.
#
# Every rejected input exits 1 with a single `celerite-runtime:` diagnostic on
# stderr. A manifest referring to a missing gem dir, gemspec, or library path
# fails the whole activation. The one exception is `extension_dir` (task-439):
# a recorded compiled-artifact dir that no longer exists is skipped with one
# warning so the remaining gems still activate.

require "json"
require "set"

module CeleriteRuntime
  FORMAT          = "celerite-runtime-manifest/1"
  SCHEMA_VERSION  = 1
  SCOPE_ENV       = "CELERITE_RUNTIME_SCOPE"
  LOCK_DIGEST_ENV = "CELERITE_RUNTIME_LOCK_DIGEST"

  module_function

  def fail!(message)
    warn "celerite-runtime: #{message}"
    exit 1
  end

  def env_value(name)
    value = ENV[name]
    fail!("#{name} is required") if value.nil? || value.empty?
    value
  end

  def normalize(path)
    File.expand_path(path).tr("\\", "/").sub(%r{/+\z}, "")
  end

  def inside_root(root, value, field)
    fail!("#{field} must be a string") unless value.is_a?(String)
    fail!("#{field} must not be empty") if value.empty?

    expanded = File.expand_path(value, root)
    normalized_root = normalize(root)
    normalized_path = normalize(expanded)
    unless normalized_path == normalized_root ||
           normalized_path.start_with?("#{normalized_root}/")
      fail!("#{field} escapes the install root: #{value}")
    end
    expanded
  end

  def debug(message)
    warn "celerite-runtime: #{message}" if ENV["CELERITE_RUNTIME_DEBUG"] == "1"
  end

  def load_manifest(path, root)
    unless File.file?(path)
      fail!("manifest not found: #{path}")
    end
    data = begin
      JSON.parse(File.read(path))
    rescue SystemCallError => error
      fail!("cannot read manifest #{path}: #{error.message}")
    rescue JSON::ParserError => error
      fail!("invalid JSON in manifest #{path}: #{error.message}")
    end

    fail!("manifest must be a JSON object: #{path}") unless data.is_a?(Hash)
    unless data["format"] == FORMAT
      fail!("format mismatch: #{data["format"].inspect} != #{FORMAT.inspect}")
    end
    unless data["schema_version"] == SCHEMA_VERSION
      fail!("schema_version mismatch: #{data["schema_version"].inspect} != #{SCHEMA_VERSION}")
    end
    unless data["install_root"].is_a?(String) && normalize(data["install_root"]) == normalize(root)
      fail!("install_root mismatch: #{data["install_root"].inspect} != #{root}")
    end

    check_lockfile_digest!(data)

    gems = data["gems"]
    fail!("gems must be an array") unless gems.is_a?(Array)
    gems
  end

  # task-440: the manifest records the SHA-256 of the lockfile that produced the
  # install, and `celerite exec` supplies the SHA-256 of the lockfile it is
  # about to run under. A recorded digest that disagrees (or an unset env
  # value) means the tree was installed from different dependency versions, so
  # fail before activating any gem. A null digest keeps the historical
  # behaviour: manifests installed without a lockfile are not checked.
  def check_lockfile_digest!(data)
    expected = data["lockfile_digest"]
    return if expected.nil?

    fail!("lockfile_digest must be a string or null") unless expected.is_a?(String)

    actual = ENV[LOCK_DIGEST_ENV]
    actual = nil if actual.nil? || actual.empty?
    return if actual == expected

    fail!("runtime manifest was built from a different Gemfile.lock " \
          "(manifest #{expected}, current #{actual || 'nil'})")
  end

  # `nil` means "no scope supplied" (historical full activation); a `Set`,
  # including the empty one, means "activate exactly these `full_name`s".
  def activation_scope
    value = ENV[SCOPE_ENV]
    return nil if value.nil?

    Set.new(value.split(",").reject(&:empty?))
  end

  # Fails closed when the caller's lock names a gem the manifest does not list:
  # activating the rest would silently hide a missing install.
  def check_scope!(scope, gems)
    installed = gems.filter_map { |gem| gem["full_name"] if gem.is_a?(Hash) }
    missing = (scope - installed).to_a.sort
    fail!("lock gem not installed: #{missing.first}") unless missing.empty?
  end

  # task-437: the installed stub gemspec does not encode the platform, so
  # `Gem::Specification#full_name` would keep reporting the ruby variant even
  # when the manifest entry names a native one. Copy the manifest platform onto
  # the spec *before* it is registered, and only when the result reproduces the
  # manifest `full_name`; anything else keeps the loaded spec untouched so a bad
  # platform cannot abort the whole activation.
  def apply_manifest_platform(spec, gem)
    platform = gem["platform"]
    return unless platform.is_a?(String)
    return if platform.empty? || platform == "ruby"

    original = spec.platform
    begin
      spec.platform = Gem::Platform.new(platform)
      expected = gem["full_name"]
      if expected.is_a?(String) && !expected.empty? && spec.full_name != expected
        raise ArgumentError, "full_name mismatch: #{spec.full_name.inspect} != #{expected.inspect}"
      end
    rescue StandardError => error
      spec.platform = original
      warn "celerite-runtime: cannot apply manifest platform #{platform.inspect} " \
           "to #{spec.name}-#{spec.version}: #{error.message}"
    end
  end

  def activate(root, gems, scope)
    gems.each_with_index do |gem, index|
      context = "gems[#{index}]"
      fail!("#{context} must be an object") unless gem.is_a?(Hash)
      next if scope && !scope.include?(gem["full_name"])

      name = gem["name"]
      fail!("#{context}.name must be a string") unless name.is_a?(String)

      gem_dir = inside_root(root, gem["gem_dir"], "#{context}.gem_dir")
      fail!("#{context}.gem_dir missing: #{gem_dir}") unless File.directory?(gem_dir)

      spec_path = inside_root(root, gem["spec_path"], "#{context}.spec_path")
      fail!("#{context}.spec_path missing: #{spec_path}") unless File.file?(spec_path)

      spec = Gem::Specification.load(spec_path)
      fail!("#{context}.spec_path is not a loadable gemspec: #{spec_path}") if spec.nil?
      unless spec.name == name
        fail!("#{context}.name mismatch: #{spec.name.inspect} != #{name.inspect}")
      end

      # task-439/task-478: a native gem's compiled artifacts live in
      # `extension_dir`, which RubyGems' `full_require_paths` appends after the
      # gem's `require_paths`. Stage it first, then unshift the require paths in
      # reverse declaration order: repeated `unshift` reverses its argument
      # order, so the reversed iteration leaves the final sequence equal to
      # RubyGems' (`[require_paths..., extension_dir]`).
      # A recorded dir that no longer exists is skipped with one diagnostic
      # instead of aborting the whole activation; a null/empty/non-String
      # value keeps the historical no-op.
      extension_dir = gem["extension_dir"]
      if extension_dir.is_a?(String) && !extension_dir.empty?
        dir = inside_root(root, extension_dir, "#{context}.extension_dir")
        if File.directory?(dir)
          $LOAD_PATH.unshift(dir) unless $LOAD_PATH.include?(dir)
          debug("extension path: #{dir}")
        else
          warn "celerite-runtime: extension_dir missing for #{name}: #{dir} (skipped)"
        end
      end

      spec.require_paths.reverse_each do |relative|
        dir = File.expand_path(relative, gem_dir)
        fail!("require_path missing for #{name}: #{dir}") unless File.directory?(dir)
        $LOAD_PATH.unshift(dir) unless $LOAD_PATH.include?(dir)
        debug("load path: #{dir}")
      end

      apply_manifest_platform(spec, gem)
      Gem.loaded_specs[spec.name] ||= spec
      debug("activated: #{spec.name}-#{spec.version}")
    end
  end

  def require_features
    list = ENV["CELERITE_RUNTIME_REQUIRE"]
    return if list.nil? || list.empty?

    list.split(",").map(&:strip).reject(&:empty?).each do |feature|
      begin
        Kernel.require(feature)
      rescue LoadError => error
        fail!("cannot require #{feature}: #{error.message}")
      end
    end
  end
end

root = CeleriteRuntime.env_value("CELERITE_RUNTIME_ROOT")
manifest = CeleriteRuntime.env_value("CELERITE_RUNTIME_MANIFEST")

CeleriteRuntime.fail!("rubygems is not available") unless defined?(Gem::Specification)

gems = CeleriteRuntime.load_manifest(manifest, root)
scope = CeleriteRuntime.activation_scope
CeleriteRuntime.check_scope!(scope, gems) if scope
CeleriteRuntime.activate(root, gems, scope)
CeleriteRuntime.require_features
