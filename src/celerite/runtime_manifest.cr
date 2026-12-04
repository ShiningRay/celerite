require "json"

module Celerite
  # Versioned description of the gems published below one install root.
  #
  # This is the S1 half of `docs/roadmap.md:179`: celerite writes the manifest
  # and can validate it, so a later runtime path (the S2 Ruby adapter) can read
  # one file instead of re-reading every installed gemspec. The manifest is
  # deliberately independent of `InstallPlan::SCHEMA_VERSION`: an install plan
  # describes one metadata parse, while this schema describes a whole install
  # root. `FORMAT`/`SCHEMA_VERSION` therefore version this file alone and may
  # move independently of `InstallPlan`.
  #
  # Paths (`gem_dir`, `spec_path`, `extension_dir`) are stored relative to
  # `install_root` with forward slashes so the manifest stays valid when the
  # install root moves. Readers must resolve them below `install_root`; both
  # `to_json` and the installer produce only relative paths, and `validate`
  # rejects absolute or escaping values instead of trusting the file.
  #
  # Field semantics:
  # - `format` / `schema_version`: identity of this schema.
  # - `generator`: human-readable producer, e.g. `"celerite 0.1.0"`.
  # - `ruby_abi` / `platform`: the runtime the gem tree was installed for.
  # - `install_root`: absolute install root the paths are relative to.
  # - `lockfile_digest`: digest of the lockfile that produced the install, or
  #   nil when the install path did not carry one (see installer.cr; the S1
  #   slice writes nil because the publish path has no lockfile digest).
  # - `generated_at`: UTC ISO-8601 timestamp of the write.
  # - `gems`: published gems. Each entry mirrors the installed `gems/`,
  #   `specifications/` and `extensions/` artifacts plus the metadata a runtime
  #   needs to activate it without re-reading `metadata.gz`.
  #
  # task-417 makes `gems` cumulative: one entry per published `full_name`,
  # sorted by `full_name` (`publish` merges the existing file), and adds the
  # optional `gems[*].metadata_source` marker. A `"fallback"` entry has no
  # static gemspec plan behind it, so S2 adapters must activate such a gem
  # through Ruby rather than trusting those fields.
  struct RuntimeManifest
    FORMAT         = "celerite-runtime-manifest/1"
    SCHEMA_VERSION = 1
    FILENAME       = ".celerite-runtime-manifest.json"
    LOCK_FILENAME  = ".celerite-runtime-manifest.lock"

    # `generated_at` has second resolution; the format is fixed here so every
    # writer and the tests agree on what "a UTC timestamp" means.
    GENERATED_AT_FORMAT = "%Y-%m-%dT%H:%M:%SZ"

    # Writers of one install root serialize on `LOCK_FILENAME`; a writer never
    # holds it for longer than one read/validate/merge/write pass, so the
    # timeout only fires when another process is wedged (or a crashed writer's
    # OS lock has not been released yet).
    LOCK_TIMEOUT = 10.seconds
    LOCK_RETRY   = 10.milliseconds

    TOP_LEVEL_KEYS = %w[
      format schema_version generator ruby_abi platform install_root
      lockfile_digest generated_at gems
    ]
    GEM_KEYS = %w[
      name version platform full_name checksum original_platform metadata_source
      require_paths extensions executables bindir gem_dir spec_path
      extension_dir build_complete dependencies
    ]
    DEPENDENCY_KEYS = %w[name type requirements]

    # Raised for malformed manifests (bad JSON, wrong types, unknown keys).
    # `load`/`validate_file` convert it into a reason string; callers that
    # already hold JSON may rescue it directly.
    class ParseError < Exception
    end

    # Raised when the install-root manifest lock cannot be acquired within the
    # caller's timeout. The manifest is left untouched in that case, so the
    # publish that would have written it fails instead of losing an update.
    class LockTimeout < Exception
    end

    # One gem of the published tree. `build_complete` is only meaningful when
    # `extensions` is non-empty: it records whether
    # `<extension_dir>/gem.build_complete` existed when the manifest was
    # written.
    struct RuntimeGem
      # A gemspec dependency, mirroring `InstallPlan::Dependency`.
      struct Dependency
        getter name : String
        getter type : String

        def initialize(@name : String, @type : String, requirements : Array(String))
          @requirements = requirements.dup
        end

        def requirements : Array(String)
          @requirements.dup
        end

        def to_json(json : JSON::Builder) : Nil
          json.object do
            json.field "name", @name
            json.field "type", @type
            json.field "requirements", @requirements
          end
        end
      end

      @require_paths : Array(String)
      @extensions : Array(String)
      @executables : Array(String)
      @dependencies : Array(Dependency)

      getter name : String
      getter version : String
      getter platform : String
      getter full_name : String
      getter checksum : String?
      getter original_platform : String?
      # How the entry's metadata was obtained: `"plan"` for a full
      # `StaticGemspec` parse, `"fallback"` for the minimal entry written when
      # the dynamic-gemspec parse fell back (task-417; `require_paths` may be
      # empty and `extensions` is always `[]` there), and nil for manifests
      # written before task-417.
      getter metadata_source : String?
      getter bindir : String
      getter gem_dir : String
      getter spec_path : String
      getter extension_dir : String?
      getter build_complete : Bool

      def require_paths : Array(String)
        @require_paths.dup
      end

      def extensions : Array(String)
        @extensions.dup
      end

      def executables : Array(String)
        @executables.dup
      end

      def dependencies : Array(Dependency)
        @dependencies.dup
      end

      def initialize(
        @name : String,
        @version : String,
        @platform : String,
        @full_name : String,
        @bindir : String,
        @gem_dir : String,
        @spec_path : String,
        @build_complete : Bool,
        require_paths : Array(String) = [] of String,
        extensions : Array(String) = [] of String,
        executables : Array(String) = [] of String,
        dependencies : Array(Dependency) = [] of Dependency,
        @checksum : String? = nil,
        @original_platform : String? = nil,
        @extension_dir : String? = nil,
        @metadata_source : String? = nil,
      )
        @require_paths = require_paths.dup
        @extensions = extensions.dup
        @executables = executables.dup
        @dependencies = dependencies.map do |dependency|
          Dependency.new(dependency.name, dependency.type, dependency.requirements)
        end
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "name", @name
          json.field "version", @version
          json.field "platform", @platform
          json.field "full_name", @full_name
          json.field "checksum", @checksum
          json.field "original_platform", @original_platform
          json.field "metadata_source", @metadata_source
          json.field "require_paths", @require_paths
          json.field "extensions", @extensions
          json.field "executables", @executables
          json.field "bindir", @bindir
          json.field "gem_dir", @gem_dir
          json.field "spec_path", @spec_path
          json.field "extension_dir", @extension_dir
          json.field "build_complete", @build_complete
          json.field "dependencies" do
            json.array do
              @dependencies.each(&.to_json(json))
            end
          end
        end
      end
    end

    @gems : Array(RuntimeGem)

    getter format : String
    getter schema_version : Int32
    getter generator : String
    getter ruby_abi : String
    getter platform : String
    getter install_root : String
    getter lockfile_digest : String?
    getter generated_at : String

    def gems : Array(RuntimeGem)
      @gems.dup
    end

    def initialize(
      @generator : String,
      @ruby_abi : String,
      @platform : String,
      @install_root : String,
      @generated_at : String,
      gems : Array(RuntimeGem) = [] of RuntimeGem,
      @format : String = FORMAT,
      @schema_version : Int32 = SCHEMA_VERSION,
      @lockfile_digest : String? = nil,
    )
      @gems = gems.dup
    end

    # Canonical manifest location under an install root.
    def self.path_for(install_root : String) : String
      File.join(install_root, FILENAME)
    end

    # Upserts `incoming` into `previous` by `full_name`: a gem that is already
    # listed is replaced (that is what a forced reinstall of the same version
    # is), every other gem is appended. The array is sorted by `full_name` so
    # the same set of gems always serializes to the same bytes, which keeps
    # manifests diffable and lets tests compare them exactly.
    def self.upsert_gems(previous : Array(RuntimeGem),
                         incoming : Array(RuntimeGem)) : Array(RuntimeGem)
      by_full_name = {} of String => RuntimeGem
      previous.each { |gem| by_full_name[gem.full_name] = gem }
      incoming.each { |gem| by_full_name[gem.full_name] = gem }
      by_full_name.values.sort_by!(&.full_name)
    end

    # `generated_at` value for a write. Single source for the format above.
    def self.generated_at_now : String
      Time.utc.to_s(GENERATED_AT_FORMAT)
    end

    # Merges one published gem into the manifest at `install_root` and writes
    # the result atomically while holding the install-root lock.
    #
    # - Existing manifest validates (same `install_root`, `ruby_abi`,
    #   `platform`, `format`, and every referenced artifact is present): its
    #   gems are read and the incoming gem is upserted into them.
    # - Existing manifest is unreadable, malformed, points at an escaped or
    #   missing artifact, or describes another runtime: it is discarded and the
    #   manifest is rebuilt from the incoming gem alone (a bad file is never
    #   merged into). The returned reason is meant for an observable log line.
    # - No manifest: starts from the empty set.
    #
    # Returns nil when the existing file was merged, or the reason it was
    # discarded and rebuilt. Raises `LockTimeout` if another writer holds the
    # lock for longer than `timeout`.
    def self.publish(install_root : String, ruby_abi : String, platform : String,
                     generator : String, incoming : RuntimeGem,
                     lockfile_digest : String? = nil,
                     timeout : Time::Span = LOCK_TIMEOUT) : String?
      root = File.expand_path(install_root)
      path = path_for(root)
      rebuilt : String? = nil

      with_file_lock(root, timeout: timeout) do
        previous = [] of RuntimeGem
        if File.file?(path)
          existing, load_reason = load(path)
          if existing
            valid, reason = validate(existing, root, ruby_abi, platform, lockfile_digest)
            if valid
              previous = existing.gems
            else
              rebuilt = reason
            end
          else
            rebuilt = load_reason || "cannot read runtime manifest"
          end
        end

        RuntimeManifest.new(
          generator: generator,
          ruby_abi: ruby_abi,
          platform: platform,
          install_root: root,
          generated_at: generated_at_now,
          gems: upsert_gems(previous, [incoming]),
          lockfile_digest: lockfile_digest,
        ).write_atomic(path)
      end

      rebuilt
    end

    # Runs the block while holding the manifest lock for `install_root`.
    #
    # Lock granularity and path: one persistent sidecar file per install root,
    # `<install_root>/.celerite-runtime-manifest.lock`. It is deliberately not
    # derived from `FILENAME` (writers never lock the manifest itself, because
    # `write_atomic` renames a new inode over it) and it is never deleted, so
    # every writer in every process locks the same file. The critical section
    # is exactly one read -> validate -> merge -> atomic write pass.
    #
    # Primary mechanism: `flock_exclusive` on the lock file, retried with a
    # bounded deadline because Crystal's non-blocking form raises `IO::Error`
    # on contention (this works on POSIX and Windows, where the stdlib backs it
    # with `flock`/`LockFileEx`). Platforms without `flock` (Crystal raises
    # `NotImplementedError`, e.g. WASI) degrade to an O_EXCL-style lock
    # directory, `<lock>.d`, created atomically with `Dir.mkdir` and retried
    # until the same deadline. That degradation cannot reclaim a lock directory
    # left behind by a killed writer; those platforms are single-process file
    # systems, and the timeout surfaces the stale entry instead of proceeding
    # unlocked.
    def self.with_file_lock(install_root : String, timeout : Time::Span = LOCK_TIMEOUT, &) : Nil
      root = File.expand_path(install_root)
      Dir.mkdir_p(root)
      lock_path = File.join(root, LOCK_FILENAME)

      # Opened in append mode: a second writer must be able to open the same
      # lock file while the first holds the lock, and truncating a file another
      # handle has locked is rejected by Windows (`ERROR_LOCK_VIOLATION`).
      File.open(lock_path, "a") do |file|
        if flock_supported?(file)
          acquire_flock(file, lock_path, timeout)
          begin
            yield
          ensure
            file.flock_unlock
          end
        else
          acquire_directory_lock(lock_path, timeout) do
            yield
          end
        end
      end
    end

    private def self.lock_timeout(lock_path : String, timeout : Time::Span) : LockTimeout
      LockTimeout.new("timed out after #{timeout.total_milliseconds.round}ms waiting for #{lock_path}")
    end

    # Probes the primitive once per call. A probe that hits an existing lock is
    # still a success: `IO::Error` is how contention is reported.
    private def self.flock_supported?(file : File) : Bool
      file.flock_exclusive(blocking: false)
      file.flock_unlock
      true
    rescue NotImplementedError
      false
    rescue IO::Error
      true
    end

    private def self.acquire_flock(file : File, lock_path : String, timeout : Time::Span) : Nil
      deadline = Time.instant + timeout
      loop do
        begin
          file.flock_exclusive(blocking: false)
          return
        rescue IO::Error
          raise lock_timeout(lock_path, timeout) if Time.instant >= deadline
          sleep LOCK_RETRY
        end
      end
    end

    private def self.acquire_directory_lock(lock_path : String, timeout : Time::Span, &) : Nil
      directory = lock_path + ".d"
      deadline = Time.instant + timeout
      loop do
        begin
          Dir.mkdir(directory)
          break
        rescue File::AlreadyExistsError
          raise lock_timeout(lock_path, timeout) if Time.instant >= deadline
          sleep LOCK_RETRY
        end
      end
      begin
        yield
      ensure
        begin
          Dir.delete(directory)
        rescue File::Error
          nil
        end
      end
    end

    # Writes `<path>.tmp.<pid>` and renames it over `path`. The rename is the
    # only visible step, so a failed write never leaves a half-written manifest
    # (and the temp file is removed on the error path).
    def write_atomic(path : String) : Nil
      temp = "#{path}.tmp.#{Process.pid}"
      begin
        File.write(temp, to_json)
        File.rename(temp, path)
      rescue ex
        File.delete(temp) if File.file?(temp)
        raise ex
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "format", @format
        json.field "schema_version", @schema_version
        json.field "generator", @generator
        json.field "ruby_abi", @ruby_abi
        json.field "platform", @platform
        json.field "install_root", @install_root
        json.field "lockfile_digest", @lockfile_digest
        json.field "generated_at", @generated_at
        json.field "gems" do
          json.array do
            @gems.each(&.to_json(json))
          end
        end
      end
    end

    # Strict parser. Unknown top-level, gem, or dependency keys are rejected
    # instead of silently dropped, so a manifest written by a newer schema is
    # never misread by an older reader. Optional fields may be absent or null.
    def self.from_json(source : String) : RuntimeManifest
      parsed = begin
        JSON.parse(source)
      rescue ex : JSON::ParseException
        raise ParseError.new("invalid runtime manifest JSON: #{ex.message}")
      end
      hash = parsed.as_h? || raise ParseError.new("runtime manifest root must be an object")
      reject_unknown_keys(hash, TOP_LEVEL_KEYS, "manifest")

      gems_any = fetch_key(hash, "gems", "manifest")
      gems_array = gems_any.as_a? || raise ParseError.new("manifest: gems must be an array")
      gems = gems_array.map_with_index do |gem_any, index|
        parse_gem(gem_any, "gems[#{index}]")
      end

      new(
        generator: string_at(hash, "generator", "manifest"),
        ruby_abi: string_at(hash, "ruby_abi", "manifest"),
        platform: string_at(hash, "platform", "manifest"),
        install_root: string_at(hash, "install_root", "manifest"),
        generated_at: string_at(hash, "generated_at", "manifest"),
        gems: gems,
        format: string_at(hash, "format", "manifest"),
        schema_version: int_at(hash, "schema_version", "manifest"),
        lockfile_digest: nullable_string_at(hash, "lockfile_digest", "manifest"),
      )
    end

    # Reads and parses `path` without raising: `{manifest, nil}` on success,
    # `{nil, reason}` for unreadable or malformed files.
    def self.load(path : String) : {RuntimeManifest?, String?}
      manifest = from_json(File.read(path))
      {manifest, nil}
    rescue ex : ParseError
      {nil, ex.message}
    rescue ex : IO::Error
      {nil, "cannot read runtime manifest: #{ex.message}"}
    end

    # Reads, parses, and validates one file in a single call.
    def self.validate_file(path : String, install_root : String, ruby_abi : String,
                           platform : String, lockfile_digest : String?,
                           checksums : Hash(String, String)? = nil) : {Bool, String}
      manifest, reason = load(path)
      if manifest.nil?
        return {false, reason || "cannot read runtime manifest"}
      end
      validate(manifest, install_root, ruby_abi, platform, lockfile_digest, checksums)
    end

    # Checks that `current` describes the expected runtime and that every
    # referenced artifact is actually present. Returns `{true, ""}` on success
    # and `{false, reason}` on the first failure; it never raises for bad
    # manifests. `checksums` optionally supplies the checksum the caller
    # expects for each `full_name` (the install download layer already verified
    # the package, so the manifest is not trusted as the checksum source).
    def self.validate(current : RuntimeManifest, install_root : String,
                      ruby_abi : String, platform : String, lockfile_digest : String?,
                      checksums : Hash(String, String)? = nil) : {Bool, String}
      unless current.format == FORMAT
        return {false, "format mismatch: #{current.format}"}
      end
      unless current.schema_version == SCHEMA_VERSION
        return {false, "schema version mismatch: #{current.schema_version}"}
      end
      unless same_path?(current.install_root, install_root)
        return {false, "install_root mismatch: #{current.install_root} != #{install_root}"}
      end
      unless current.ruby_abi == ruby_abi
        return {false, "ruby ABI mismatch: #{current.ruby_abi} != #{ruby_abi}"}
      end
      unless current.platform == platform
        return {false, "platform mismatch: #{current.platform} != #{platform}"}
      end
      unless current.lockfile_digest == lockfile_digest
        return {false, "lockfile digest mismatch"}
      end

      root = File.expand_path(install_root)
      current.gems.each do |gem|
        if checksums && (expected = checksums[gem.full_name]?)
          unless gem.checksum == expected
            return {false, "checksum mismatch: #{gem.full_name}"}
          end
        end

        if reason = validate_gem(gem, root)
          return {false, reason}
        end
      end

      {true, ""}
    end

    private def self.validate_gem(gem : RuntimeGem, root : String) : String?
      gem_dir = resolve_inside(root, gem.gem_dir)
      return "path escape: gem_dir (#{gem.gem_dir})" if gem_dir.nil?
      return "gem_dir missing: #{gem.gem_dir}" unless Dir.exists?(gem_dir)

      spec_path = resolve_inside(root, gem.spec_path)
      return "path escape: spec_path (#{gem.spec_path})" if spec_path.nil?
      return "spec_path missing: #{gem.spec_path}" unless File.file?(spec_path)

      unless gem.extensions.empty?
        extension_dir_value = gem.extension_dir
        return "extension_dir missing: #{gem.full_name}" if extension_dir_value.nil?
        extension_dir = resolve_inside(root, extension_dir_value)
        return "path escape: extension_dir (#{extension_dir_value})" if extension_dir.nil?
        return "extension_dir missing: #{extension_dir_value}" unless Dir.exists?(extension_dir)
        unless gem.build_complete && File.file?(File.join(extension_dir, "gem.build_complete"))
          return "build_complete missing: #{gem.full_name}"
        end
      end

      nil
    end

    # Resolves a manifest path below `root`. Absolute paths, empty paths, `..`
    # escapes, and symlinks whose target leaves `root` are rejected (nil), so a
    # tampered manifest cannot point the runtime at an unrelated directory.
    private def self.resolve_inside(root : String, value : String) : String?
      return nil if value.empty?
      return nil if Path[value].absolute?

      expanded = File.expand_path(value, root)
      return nil unless within?(root, expanded)

      if File.exists?(expanded)
        begin
          real_root = File.realpath(root)
          real_path = File.realpath(expanded)
          return nil unless within?(real_root, real_path)
        rescue File::Error
          return nil
        end
      end

      expanded
    end

    # Component-wise containment (the same gate as `Installer.payload_destination`):
    # a plain string prefix would accept a sibling like `<root>-evil/x`, and on
    # Windows `Path#relative_to?` alone would accept a case variant that expands
    # to a sibling directory. `Path::SEPARATORS` covers both native separators.
    private def self.within?(root : String, candidate : String) : Bool
      relative = Path[candidate].relative_to?(Path[root])
      return false if relative.nil? || relative.parts.first? == ".."

      Path::SEPARATORS.any? do |separator|
        prefix = root.ends_with?(separator) ? root : root + separator
        candidate.starts_with?(prefix)
      end
    end

    private def self.same_path?(left : String, right : String) : Bool
      left_abs = File.expand_path(left)
      right_abs = File.expand_path(right)
      {% if flag?(:windows) %}
        left_abs.compare(right_abs, case_insensitive: true).zero?
      {% else %}
        left_abs == right_abs
      {% end %}
    end

    private def self.parse_gem(any : JSON::Any, context : String) : RuntimeGem
      hash = any.as_h? || raise ParseError.new("#{context} must be an object")
      reject_unknown_keys(hash, GEM_KEYS, context)

      dependencies_any = fetch_key(hash, "dependencies", context)
      dependencies_array = dependencies_any.as_a? || raise ParseError.new("#{context}: dependencies must be an array")
      dependencies = dependencies_array.map_with_index do |dependency_any, index|
        parse_dependency(dependency_any, "#{context}.dependencies[#{index}]")
      end

      RuntimeGem.new(
        name: string_at(hash, "name", context),
        version: string_at(hash, "version", context),
        platform: string_at(hash, "platform", context),
        full_name: string_at(hash, "full_name", context),
        checksum: nullable_string_at(hash, "checksum", context),
        original_platform: nullable_string_at(hash, "original_platform", context),
        metadata_source: nullable_string_at(hash, "metadata_source", context),
        require_paths: string_array_at(hash, "require_paths", context),
        extensions: string_array_at(hash, "extensions", context),
        executables: string_array_at(hash, "executables", context),
        bindir: string_at(hash, "bindir", context),
        gem_dir: string_at(hash, "gem_dir", context),
        spec_path: string_at(hash, "spec_path", context),
        extension_dir: nullable_string_at(hash, "extension_dir", context),
        build_complete: bool_at(hash, "build_complete", context),
        dependencies: dependencies,
      )
    end

    private def self.parse_dependency(any : JSON::Any, context : String) : RuntimeGem::Dependency
      hash = any.as_h? || raise ParseError.new("#{context} must be an object")
      reject_unknown_keys(hash, DEPENDENCY_KEYS, context)
      RuntimeGem::Dependency.new(
        name: string_at(hash, "name", context),
        type: string_at(hash, "type", context),
        requirements: string_array_at(hash, "requirements", context),
      )
    end

    private def self.reject_unknown_keys(hash : Hash(String, JSON::Any),
                                         allowed : Array(String), context : String) : Nil
      hash.each_key do |key|
        unless allowed.includes?(key)
          raise ParseError.new("#{context}: unknown key #{key.inspect}")
        end
      end
    end

    private def self.fetch_key(hash : Hash(String, JSON::Any), key : String,
                               context : String) : JSON::Any
      hash[key]? || raise ParseError.new("#{context}: missing key #{key.inspect}")
    end

    private def self.string_at(hash : Hash(String, JSON::Any), key : String,
                               context : String) : String
      value = fetch_key(hash, key, context)
      value.as_s? || raise ParseError.new("#{context}: #{key} must be a string")
    end

    private def self.nullable_string_at(hash : Hash(String, JSON::Any), key : String,
                                        context : String) : String?
      value = hash[key]?
      return nil if value.nil? || value.raw.nil?
      value.as_s? || raise ParseError.new("#{context}: #{key} must be a string or null")
    end

    private def self.int_at(hash : Hash(String, JSON::Any), key : String,
                            context : String) : Int32
      value = fetch_key(hash, key, context)
      number = value.as_i64? || raise ParseError.new("#{context}: #{key} must be an integer")
      unless Int32::MIN <= number <= Int32::MAX
        raise ParseError.new("#{context}: #{key} is out of range")
      end
      number.to_i32
    end

    private def self.bool_at(hash : Hash(String, JSON::Any), key : String,
                             context : String) : Bool
      value = fetch_key(hash, key, context)
      boolean = value.as_bool?
      if boolean.nil?
        raise ParseError.new("#{context}: #{key} must be a boolean")
      end
      boolean
    end

    private def self.string_array_at(hash : Hash(String, JSON::Any), key : String,
                                     context : String) : Array(String)
      value = fetch_key(hash, key, context)
      array = value.as_a? || raise ParseError.new("#{context}: #{key} must be an array")
      array.map_with_index do |item, index|
        item.as_s? || raise ParseError.new("#{context}: #{key}[#{index}] must be a string")
      end
    end
  end
end
