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
  # task-485: v2 adds the per-gem `groups`/`autorequire` fields used by the
  # minimal `Bundler.setup`/`Bundler.require` shim below.
  SCHEMA_VERSION  = 2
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

  # task-485: keep the loaded manifest reachable from the minimal Bundler shim.
  def remember_manifest(root, gems)
    @root = root
    @gems = gems
  end

  def manifest_gems
    @gems || []
  end

  # `Bundler.setup(*groups)` semantics: the no-argument call is idempotent and
  # caches its state, a group-qualified call does not. Activation itself already
  # happened once at the bottom of this file, so setup only validates/records
  # the call here; `Bundler.require` performs the group-filtered requires.
  def setup_groups(groups)
    debug("setup groups: #{groups.map(&:to_s).join(",")}") unless groups.empty?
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
    return if @activated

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
    @activated = true
  end

  # task-485: minimal `Bundler.require` semantics for the manifest path.
  #
  # - `nil` autorequire (no :require option) requires the gem name, retrying
  #   once with `-` replaced by `/` when the name contains a hyphen;
  # - `[]` (`require: false`) requires nothing;
  # - an array requires each listed feature.
  #
  # Failures raise `Bundler::GemRequireError` unless the feature is already in
  # `$LOADED_FEATURES`, matching the reference message.
  def require_gem(gem)
    name = gem["name"]
    autorequire = gem["autorequire"]
    files =
      if autorequire.nil?
        [name]
      elsif autorequire.is_a?(Array)
        autorequire
      else
        fail!("gems[].autorequire must be an array or null for #{name}")
      end

    files.each { |file| require_one(gem, file) }
  end

  def require_one(gem, file)
    return if feature_loaded?(file)

    required = file
    retried = false
    begin
      Kernel.require(required)
    rescue LoadError => error
      if !retried && gem["autorequire"].nil? && error.respond_to?(:path) &&
         error.path == required && required.include?("-")
        retried = true
        required = required.tr("-", "/")
        retry
      end
      raise_gem_require_error(error, file)
    rescue StandardError => error
      raise_gem_require_error(error, file)
    end
  end

  def feature_loaded?(file)
    $LOADED_FEATURES.any? do |loaded|
      normalized = loaded.tr("\\", "/")
      normalized == file ||
        normalized.end_with?("/#{file}.rb") ||
        normalized.end_with?("/#{file}.so")
    end
  end

  def raise_gem_require_error(error, file)
    raise Bundler::GemRequireError.new(
      error,
      "There was an error while trying to load the gem '#{file}'."
    )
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

# task-485: minimal Bundler surface on the manifest path. `celerite exec` swaps
# the reference `bundler/setup` for this file, so gems that call
# `Bundler.setup`/`Bundler.require` keep working without the full Bundler
# definition.
#
# task-523: `Bundler.definition` now returns a read-only projection of the
# activated manifest instead of raising. It deliberately has no resolver and no
# lockfile writer; every unsupported operation is a registered difference
# (D-def-2: `resolve`/`to_lock`; D-def-3: `no_resolve_needed?`; D-def-5:
# `Definition#sources`; D-def-6: `requested_groups` reads the three group
# environment variables directly; D-def-7: no running-Bundler spec row;
# D-def-8: `lockfile`/`gemfiles` are Strings, not Pathnames).
module Bundler
  # Reference `errors.rb:4-20`: keep the status codes and the
  # `rescue Bundler::BundlerError` hierarchy so callers that only rescue the
  # generic class keep working. The adapter never loads reference Bundler, but
  # these constants may already exist if user code required it first.
  #
  # task-527: the declaration order here is load-bearing. `GemRequireError`
  # used to be declared `< StandardError` above `BundlerError`, so loading the
  # real Bundler afterwards (host or script calling `require "bundler"` with
  # 4.0.24 on the load path) raised
  # `superclass mismatch for class GemRequireError` (TypeError) while
  # reopening `errors.rb:130`. Every subclass below must name the exact
  # reference superclass, otherwise the reopen fails instead of working.
  unless defined?(BundlerError)
    class BundlerError < StandardError
      def self.status_code(code)
        define_method(:status_code) { code }
      end
    end
  end

  unless defined?(GemfileError)
    class GemfileError < BundlerError
      status_code(4)
    end
  end

  unless defined?(GemfileNotFound)
    class GemfileNotFound < BundlerError
      status_code(10)
    end
  end

  unless defined?(InvalidOption)
    class InvalidOption < BundlerError
      status_code(15)
    end
  end

  # Reference `errors.rb:130-143`: `GemRequireError` subclasses `BundlerError`,
  # so callers that only rescue `Bundler::BundlerError` keep seeing it. The
  # constructor keeps the `(orig_exception, msg)` signature the adapter already
  # used; matching the reference superclass is what lets a later
  # `require "bundler"` reopen this class instead of raising
  # `superclass mismatch`. The pinned 4.0.24 also declares `status_code(24)`
  # (`errors.rb:142`), so the adapter declares it too: without it the adapter
  # and the reference disagree for the whole window before user code loads the
  # real Bundler.
  unless defined?(GemRequireError)
    class GemRequireError < BundlerError
      attr_reader :orig_exception

      def initialize(orig_exception, message)
        super(message)
        @orig_exception = orig_exception
      end

      status_code(24)
    end
  end

  # Reference `dependency.rb`: a real `Gem::Dependency` subclass so `is_a?`
  # checks in gems keep working. The manifest records one exact version, so the
  # requirement is `= <version>` (registered difference D-def-1: Bundler keeps
  # the Gemfile requirement object, including open constraints).
  class Dependency < Gem::Dependency
    attr_reader :groups, :autorequire

    def initialize(entry)
      @entry = entry
      name = entry["name"]
      version = entry["version"]
      raise ArgumentError, "manifest dependency is missing a name" unless name.is_a?(String)

      requirement = version.nil? || version.empty? ? ">= 0" : "= #{version}"
      super(name, requirement)

      declared = Array(entry["groups"]).map(&:to_sym)
      @groups = declared.empty? ? [:default] : declared
      @autorequire = entry["autorequire"]
    end

    # Reference `dependency.rb:64-150`: these predicates all return true on a
    # default manifest; the runtime activates the whole lock scope regardless.
    def source
      nil
    end

    def platforms
      []
    end

    def should_include?
      true
    end

    def current_env?
      true
    end

    def current_platform?
      true
    end
  end

  # Read-only projection of `Bundler::Definition` (reference
  # `definition.rb:15-25`). `specs` reuses the real `Gem::Specification`
  # objects `CeleriteRuntime.activate` put in `Gem.loaded_specs`; there is no
  # second resolution pass.
  class Definition
    attr_reader :dependencies, :locked_checksums, :locked_deps, :locked_gems,
                :platforms, :ruby_version, :lockfile, :gemfiles, :sources

    def initialize(entries, gemfile, lockfile)
      @dependencies = entries.each_with_object([]) do |entry, collected|
        next unless entry.is_a?(Hash) && entry["name"].is_a?(String)

        collected << Dependency.new(entry)
      end
      @gemfiles = [gemfile]
      @lockfile = lockfile
      @sources = []
      @platforms = [Gem::Platform.local]
      @locked_checksums = nil
      @locked_deps = {}
      @locked_gems = nil
      @ruby_version = nil
    end

    # Reference `definition.rb:249` materializes the requested dependencies.
    def specs
      @specs ||= materialize(current_dependencies)
    end

    def requested_specs
      specs_for(requested_groups)
    end

    def requested_dependencies
      dependencies_for(requested_groups)
    end

    def current_dependencies
      dependencies.select(&:should_include?)
    end

    # Reference `definition.rb:322-326`: an empty group list means every spec.
    def specs_for(groups)
      return specs if groups.empty?

      materialize(dependencies_for(groups))
    end

    def dependencies_for(groups)
      normalized = groups.map(&:to_sym)
      dependencies.select { |dependency| dependency.groups.intersect?(normalized) }
    end

    # Reference `definition.rb:1251-1255`. D-def-6: the adapter reads the
    # environment variables directly instead of the full settings stack
    # (`.bundle/config`, temporary settings) and has no optional groups.
    def requested_groups
      values = groups - settings_groups("BUNDLE_WITHOUT") + settings_groups("BUNDLE_WITH")
      only = settings_groups("BUNDLE_ONLY")
      values &= only unless only.empty?
      values
    end

    def groups
      (dependencies.flat_map(&:groups) + [:default]).uniq
    end

    # D-def-3: the manifest was produced from the current lockfile, so no
    # resolution can be needed. Reference asks the resolver.
    def no_resolve_needed?
      true
    end

    def validate_runtime!
      nil
    end

    def ensure_equivalent_gemfile_and_lockfile(*)
      nil
    end

    def lock(*)
      nil
    end

    # D-def-2: there is no resolver and no lockfile generator on this path.
    def resolve
      raise GemfileError,
            "celerite-runtime: Bundler::Definition#resolve is not available on the " \
            "runtime manifest path (registered difference D-def-2)"
    end

    def to_lock
      raise GemfileError,
            "celerite-runtime: Bundler::Definition#to_lock is not available on the " \
            "runtime manifest path (registered difference D-def-2)"
    end

    private

    def materialize(dependencies)
      dependencies.filter_map { |dependency| Gem.loaded_specs[dependency.name] }.uniq
    end

    def settings_groups(name)
      value = ENV[name]
      return [] if value.nil? || value.empty?

      value.tr(" ", ":").split(":").map(&:to_sym)
    end
  end

  class << self
    # Reference `bundler.rb:153-168`: only the no-argument call caches @setup;
    # a group-qualified call returns self without caching new state. Activation
    # already ran when this file was required, so setup must not repeat it.
    def setup(*groups)
      return self if defined?(@setup) && @setup

      CeleriteRuntime.setup_groups(groups)
      @setup = true if groups.empty?
      self
    end

    # Reference `runtime.rb:40-80`: no arguments means exactly `[:default]`
    # (never every group). Only direct dependencies recorded with
    # `metadata_source: "plan"` and activated by the current scope participate.
    def require(*groups)
      groups = groups.map(&:to_sym)
      groups = [:default] if groups.empty?

      selected = []
      CeleriteRuntime.manifest_gems.each do |gem|
        next unless gem.is_a?(Hash)
        next if gem["metadata_source"] == "fallback"

        name = gem["name"]
        next unless name.is_a?(String)
        next unless Gem.loaded_specs.key?(name)

        declared = Array(gem["groups"]).map(&:to_sym)
        next if (declared & groups).empty?

        CeleriteRuntime.require_gem(gem)
        selected << gem
      end
      selected
    end

    # Reference `bundler.rb:229-235`. The adapter only supports the definition
    # derived from the install-time manifest and the current lockfile:
    # `resolve`/`to_lock` raise (D-def-2) and an explicit unlock or a different
    # lockfile is rejected up front (D-def-4). The result is memoized, so two
    # calls return the same object (`equal?`).
    def definition(unlock = nil, lockfile = default_lockfile)
      gemfile = default_gemfile
      raise GemfileNotFound, "Could not locate Gemfile" unless File.file?(gemfile)

      if !unlock.nil? || File.expand_path(lockfile.to_s) != File.expand_path(default_lockfile)
        raise InvalidOption,
              "celerite-runtime: Bundler.definition supports only the current lockfile and " \
              "no unlock argument (registered difference D-def-4)"
      end

      @definition ||= Definition.new(CeleriteRuntime.manifest_gems, gemfile, lockfile)
    end

    def default_gemfile
      gemfile = ENV["BUNDLE_GEMFILE"]
      return File.expand_path("Gemfile", Dir.pwd) if gemfile.nil? || gemfile.empty?

      File.expand_path(gemfile)
    end

    def default_lockfile
      "#{default_gemfile}.lock"
    end
  end
end

root = CeleriteRuntime.env_value("CELERITE_RUNTIME_ROOT")
manifest = CeleriteRuntime.env_value("CELERITE_RUNTIME_MANIFEST")

CeleriteRuntime.fail!("rubygems is not available") unless defined?(Gem::Specification)

gems = CeleriteRuntime.load_manifest(manifest, root)
CeleriteRuntime.remember_manifest(root, gems)
scope = CeleriteRuntime.activation_scope
CeleriteRuntime.check_scope!(scope, gems) if scope
CeleriteRuntime.activate(root, gems, scope)
CeleriteRuntime.require_features
