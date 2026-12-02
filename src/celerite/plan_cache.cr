require "json"
require "digest/sha256"
require "random/secure"
require "time"
require "./checksum"
require "./config"
require "./fast_path_store"
require "./lockfile/model"
require "./resolution"
require "uri"

# Opt-in persistent cache for parsed/install plans. P1 supplies canonical keys
# and read-only validation; P2 adds a fail-closed writer and namespace-local
# pruning. P3 is wired into install: locked-plan read
# (src/celerite/cli/commands_install.cr:553-574) and post-install publish
# (src/celerite/cli/commands_install.cr:1171-1191), both behind P3 trust gates.
module Celerite::PlanCache
  FORMAT       = "celerite-plan-cache/1"
  LAYOUT       = "plan/v1"
  SWITCH       = "CELERITE_PLAN_CACHE"
  DEBUG_SWITCH = "CELERITE_PLAN_CACHE_DEBUG"
  ROOT_ENV     = "CELERITE_CACHE_DIR"
  MAX_ENTRIES  = 256
  MAX_BYTES    = 16_i64 * 1024 * 1024

  DIGEST                = /\A[0-9a-f]{64}\z/
  NAMESPACE             = /\A[0-9a-f]{16}\z/
  REVISION              = /\A[0-9a-fA-F]{40}\z/
  ENTRY_FILE            = /\A[0-9a-f]{64}\.json\z/
  CREDENTIAL_URI        = %r{://[^/"\\\s]+@}
  SENSITIVE_KEY         = /\A(?:api[_-]?key|authorization|credential|credentials|password|passwd|secret|token)\z/i
  ENV_CREDENTIAL_KEY    = /(?:^|[_-])(?:api[_-]?key|authorization|credentials?|password|passwd|secret|token)(?:$|[_-])/i
  PAYLOAD_KEYS          = %w[installed_snapshot plan specs]
  COMPONENT_KEYS        = %w[abi build checksums credential_namespace platform sources]
  LOCKED_COMPONENT_KEYS = %w[abi build bundler_cache bundler_version checksums credential_namespace evaluation_digest lockfile_sha256 platform sources]
  LOCKED_SCHEMA         = "celerite-locked-plan/1"
  LOCKED_KEYS           = %w[bundler_cache plan provenance schema]

  @@debug_io : IO = STDERR

  def self.debug_io : IO
    @@debug_io
  end

  def self.debug_io=(io : IO) : IO
    @@debug_io = io
  end

  enum Status
    Hit
    Miss
    Unknown
    Corrupt
  end

  enum WriteStatus
    Written
    Disabled
    InvalidKey
    InvalidComponents
    InvalidNamespace
    InvalidPayload
    InvalidDigest
    NonPortablePayload
    CredentialPayload
    TooLarge
    RootUnavailable
    IoError
  end

  struct ReadResult
    getter status : Status
    getter reason : String
    getter payload : JSON::Any?

    def initialize(@status : Status, @reason : String, @payload : JSON::Any? = nil)
    end

    def hit? : Bool
      @status.hit?
    end

    def miss? : Bool
      @status.miss?
    end

    def unknown? : Bool
      @status.unknown?
    end

    def corrupt? : Bool
      @status.corrupt?
    end
  end

  struct WriteResult
    getter status : WriteStatus
    getter reason : String

    def initialize(@status : WriteStatus, @reason : String)
    end

    def written? : Bool
      @status.written?
    end
  end

  def self.enabled? : Bool
    ENV[SWITCH]? == "1"
  end

  def self.debug? : Bool
    ENV[DEBUG_SWITCH]? == "1"
  end

  def self.debug_miss(reason : String) : Nil
    if debug?
      debug_io.puts debug_line(Status::Miss, reason)
      debug_io.flush
    end
  end

  def self.root : String?
    override = ENV[ROOT_ENV]?
    return File.expand_path(override) if override && !override.empty?
    home = Config.user_home
    home ? File.join(home, ".celerite", "cache") : nil
  end

  # Same credential-bearing BUNDLE_* selection as EvalCacheStore. Only the
  # resulting 16-hex namespace is exposed in keys or on disk.
  def self.credential?(key : String, value : String) : Bool
    key.starts_with?("BUNDLE_") && (key.includes?("__") || value.matches?(%r{://[^/"\\\s]+@}))
  end

  def self.namespace : String
    pairs = ENV.to_h.to_a.select { |key, value| credential?(key, value) }
    material = pairs.sort_by(&.first).map { |key, value| "#{key}=#{value}" }.join("\u0001")
    Digest::SHA256.hexdigest(material)[0, 16]
  end

  def self.namespace_dir : String?
    base = root
    base ? File.join(base, LAYOUT, namespace) : nil
  end

  def self.entry_path(key : String) : String?
    return nil unless key.matches?(DIGEST)
    dir = namespace_dir
    dir ? File.join(dir, "#{key}.json") : nil
  end

  # Stable JSON: object keys sorted lexically, array order retained, no
  # whitespace, UTF-8 strings emitted by JSON's canonical escaping rules.
  def self.canonical_json(value : JSON::Any) : String
    case raw = value.raw
    when Hash(String, JSON::Any)
      "{" + raw.keys.sort.map do |name|
        "#{name.to_json}:#{canonical_json(raw[name])}"
      end.join(",") + "}"
    when Array(JSON::Any)
      "[" + raw.map { |item| canonical_json(item) }.join(",") + "]"
    when String
      raw.to_json
    when Bool, Nil, Int64, Int32, Int16, Int8, UInt64, UInt32, UInt16, UInt8, Float64
      raw.to_json
    else
      raise ArgumentError.new("unsupported JSON value")
    end
  end

  def self.valid_key?(key : String) : Bool
    key.matches?(DIGEST)
  end

  # Pure canonicalization for a complete six-component object. It never
  # substitutes a wildcard or a best-effort value for an unknown component.
  def self.key_for(components : JSON::Any) : String?
    return nil unless valid_components?(components)
    Digest::SHA256.hexdigest(canonical_json(components))
  end

  def self.build_key(sources : JSON::Any, checksums : JSON::Any, platform : JSON::Any,
                     abi : JSON::Any, build : JSON::Any,
                     credential_namespace : String? = nil) : String?
    ns = credential_namespace || namespace
    return nil unless ns.matches?(NAMESPACE)
    object = JSON::Any.new({
      "sources"              => sources,
      "credential_namespace" => JSON::Any.new(ns),
      "checksums"            => checksums,
      "platform"             => platform,
      "abi"                  => abi,
      "build"                => build,
    })
    key_for(object)
  end

  def self.components_for(primary_remote : String?, lockfile : Lockfile::Data,
                          project_root : String, local_platform : String?,
                          abi : FastPathStore::Abi, config : Config) : JSON::Any?
    return nil if !lockfile.valid? || primary_remote.nil? || primary_remote.empty?
    return nil if local_platform.nil? || local_platform.empty?
    return nil unless abi.complete?

    sources = [] of JSON::Any
    primary = normalize_source("GEM", primary_remote, project_root: project_root)
    return nil unless primary
    sources << primary

    lockfile.sources.each do |section|
      section_remote = section.remote
      next if section.type == "GEM" && (!section_remote || section_remote.empty?)
      remote = section_remote || option_string(section, "remote")
      next if remote.nil? && section.type == "GEM"
      identity = normalize_source(
        section.type,
        remote || "",
        revision: option_string(section, "revision") || option_string(section, "ref"),
        submodules: option_bool(section, "submodules"),
        glob: option_string(section, "glob"),
        plugin_type: option_string(section, "type"),
        project_root: project_root
      )
      return nil unless identity
      sources << identity
    end
    sources.sort_by! { |source| canonical_json(source) }
    sources.uniq!

    locked_platforms = lockfile.platforms
    return nil if locked_platforms.empty?

    checksums = [] of JSON::Any
    lockfile.specs.each do |spec|
      platform = spec.platform || "ruby"
      entry = lockfile.checksums.find do |candidate|
        candidate.name == spec.name && candidate.version == spec.version &&
          (candidate.platform || "ruby") == platform
      end
      return nil unless entry
      normalized = entry.checksums.compact_map do |raw|
        Checksum.normalize_hex(raw)
      end
      return nil if normalized.empty? || normalized.size != entry.checksums.size
      checksums << JSON::Any.new({
        "name"      => JSON::Any.new(spec.name),
        "version"   => JSON::Any.new(spec.version),
        "platform"  => JSON::Any.new(platform),
        "checksums" => JSON::Any.new(normalized.sort.uniq.map { |v| JSON::Any.new(v) }),
      })
    end
    checksums.sort_by! { |entry| canonical_json(entry) }

    force = config["force_ruby_platform"]
    return nil unless force.nil? || force.is_a?(Bool)

    build = {} of String => JSON::Any
    lockfile.specs.each do |spec|
      args = build_args(config, spec.name)
      return nil unless args
      build[spec.name] = JSON::Any.new(args.map { |v| JSON::Any.new(v) })
    end

    platform = JSON::Any.new({
      "local"               => JSON::Any.new(local_platform),
      "locked"              => JSON::Any.new(locked_platforms.sort.uniq.map { |v| JSON::Any.new(v) }),
      "force_ruby_platform" => JSON::Any.new(force == true),
    })
    abi_value = JSON::Any.new({
      "ruby_api_version"      => JSON::Any.new(abi.ruby_api_version),
      "extension_api_version" => JSON::Any.new(abi.extension_api_version),
      "rbconfig_ruby_version" => JSON::Any.new(abi.rbconfig_ruby_version),
    })
    key = build_key(JSON::Any.new(sources), JSON::Any.new(checksums), platform,
      abi_value, JSON::Any.new(build))
    return nil unless key
    JSON.parse(canonical_json(JSON::Any.new({
      "sources"              => JSON::Any.new(sources),
      "credential_namespace" => JSON::Any.new(namespace),
      "checksums"            => JSON::Any.new(checksums),
      "platform"             => platform,
      "abi"                  => abi_value,
      "build"                => JSON::Any.new(build),
    })))
  end

  # Normalize one source identity. URI credentials are discarded before any
  # key material is returned; malformed or incomplete identities are unknown.
  def self.normalize_source(type : String, remote : String, revision : String? = nil,
                            submodules : Bool? = nil, glob : String? = nil,
                            plugin_type : String? = nil,
                            project_root : String = Dir.current) : JSON::Any?
    case type
    when "GEM"
      value = normalize_uri(remote)
      return nil unless value
      JSON::Any.new({"type" => JSON::Any.new("gem"), "remote" => JSON::Any.new(value)})
    when "PATH"
      return nil if remote.empty?
      path = File.expand_path(remote, project_root).gsub('\\', '/')
      path += "/" unless path.ends_with?("/")
      JSON::Any.new({"type" => JSON::Any.new("path"), "remote" => JSON::Any.new(path)})
    when "GIT"
      return nil unless revision && revision.matches?(REVISION)
      value = normalize_uri(remote)
      return nil unless value
      JSON::Any.new({
        "type"       => JSON::Any.new("git"),
        "remote"     => JSON::Any.new(value),
        "revision"   => JSON::Any.new(revision.downcase),
        "submodules" => JSON::Any.new(submodules == true),
        "glob"       => JSON::Any.new(glob || "*"),
      })
    else
      return nil if plugin_type.nil? || plugin_type.empty?
      JSON::Any.new({"type" => JSON::Any.new(type), "plugin_type" => JSON::Any.new(plugin_type)})
    end
  end

  def self.normalize_uri(raw : String) : String?
    return nil if raw.empty?
    uri = URI.parse(raw)
    scheme = uri.scheme
    return nil unless scheme && !scheme.empty?
    host = uri.host
    return nil unless host && !host.empty?
    return nil unless uri.query.nil? && uri.fragment.nil?
    uri.scheme = scheme.downcase
    uri.host = host.downcase
    uri.user = nil
    uri.password = nil
    path = (uri.path || "").rstrip("/")
    uri.path = path
    uri.to_s
  rescue URI::Error
    nil
  end

  def self.read(key : String?) : ReadResult
    return result(Status::Unknown, "invalid_key") unless key && valid_key?(key)
    return result(Status::Miss, "disabled") unless enabled?
    path = entry_path(key)
    return result(Status::Unknown, "root_unavailable") unless path

    begin
      info = File.info(path)
      return corrupt(path, "too_large") if info.size > MAX_BYTES
      text = File.read(path)
      entry_value = JSON.parse(text)
      entry = entry_value.as_h
      return corrupt(path, "format") unless entry["format"]?.try(&.as_s?) == FORMAT

      components = entry["key"]?
      return corrupt(path, "key_missing") unless components
      recomputed = key_for(components)
      return corrupt(path, "key_invalid") unless recomputed
      return corrupt(path, "key_mismatch") unless recomputed == key
      embedded_ns = components.as_h["credential_namespace"]?.try(&.as_s?)
      return corrupt(path, "key_namespace_mismatch") unless embedded_ns == namespace

      digest = entry["digest"]?.try(&.as_s?)
      return corrupt(path, "digest_invalid") unless digest && digest.matches?(DIGEST)
      payload = entry["payload"]?
      return corrupt(path, "payload_missing") unless payload
      return corrupt(path, "digest_mismatch") unless Digest::SHA256.hexdigest(canonical_json(payload)) == digest
      if reason = payload_validation_reason(components, payload)
        return corrupt(path, reason)
      end
      return corrupt(path, "credential_value") if contains_environment_credential?(entry_value)

      result(Status::Hit, "ok", payload)
    rescue ex : File::NotFoundError
      result(Status::Miss, "not_found")
    rescue ex : JSON::ParseException
      corrupt(path, "invalid_json")
    rescue ex : TypeCastError
      corrupt(path, "invalid_shape")
    rescue ex : ArgumentError
      corrupt(path, "invalid_json")
    rescue ex : IO::Error
      result(Status::Miss, "io_error")
    end
  end

  def self.delete(key : String?) : Bool
    return false unless key && valid_key?(key)
    return false unless enabled?
    path = entry_path(key)
    return false unless path
    discard(path)
    true
  end

  # Persist one complete, self-validating entry. A supplied digest is checked
  # against the canonical payload; omitting it lets the writer compute digest.
  # The payload is deliberately root-independent: P2 refuses absolute/home/drive
  # paths and any parent-directory segment under either separator instead of
  # pretending that a project-specific plan can be relocated.
  def self.write(key : String, components : JSON::Any, payload : JSON::Any,
                 digest : String? = nil) : WriteResult
    return write_result(WriteStatus::InvalidKey, "invalid_key") unless valid_key?(key)
    return write_result(WriteStatus::Disabled, "disabled") unless enabled?
    path = entry_path(key)
    return write_result(WriteStatus::RootUnavailable, "root_unavailable") unless path

    recomputed = key_for(components)
    return write_result(WriteStatus::InvalidComponents, "key_invalid") unless recomputed
    return write_result(WriteStatus::InvalidKey, "key_mismatch") unless recomputed == key
    embedded_ns = components.as_h["credential_namespace"].as_s?
    return write_result(WriteStatus::InvalidNamespace, "key_namespace_mismatch") unless embedded_ns == namespace
    if reason = payload_validation_reason(components, payload)
      status = case reason
               when "credential_key"         then WriteStatus::CredentialPayload
               when "payload_root_dependent" then WriteStatus::NonPortablePayload
               else                               WriteStatus::InvalidPayload
               end
      return write_result(status, reason)
    end

    begin
      canonical_payload = canonical_json(payload)
      computed_digest = Digest::SHA256.hexdigest(canonical_payload)
      if digest
        return write_result(WriteStatus::InvalidDigest, "digest_invalid") unless digest.matches?(DIGEST)
        return write_result(WriteStatus::InvalidDigest, "digest_mismatch") unless digest == computed_digest
      end
      entry = JSON::Any.new({
        "format"     => JSON::Any.new(FORMAT),
        "written_at" => JSON::Any.new(Time.utc.to_rfc3339),
        "digest"     => JSON::Any.new(computed_digest),
        "key"        => components,
        "payload"    => payload,
      })
      text = canonical_json(entry)
      return write_result(WriteStatus::TooLarge, "too_large") if text.bytesize > MAX_BYTES
      return write_result(WriteStatus::CredentialPayload, "credential_value") if contains_environment_credential?(entry)
      return write_result(WriteStatus::IoError, "io_error") unless atomic_write(path, text)
    rescue ex : ArgumentError
      return write_result(WriteStatus::InvalidPayload, "payload_invalid")
    rescue ex : IO::Error
      return write_result(WriteStatus::IoError, "io_error")
    end

    prune
    write_result(WriteStatus::Written, "ok")
  end

  def self.store(key : String, components : JSON::Any, payload : JSON::Any,
                 digest : String? = nil) : WriteResult
    write(key, components, payload, digest)
  end

  # Evict oldest entries until both budgets hold. The directory is resolved
  # once from the current credential namespace; no root-wide traversal occurs.
  def self.prune(max_entries : Int32 = MAX_ENTRIES, max_bytes : Int64 = MAX_BYTES) : Bool
    return false unless enabled?
    return false if max_entries < 0 || max_bytes < 0
    dir = namespace_dir
    return false unless dir
    return true unless Dir.exists?(dir)

    files = [] of NamedTuple(path: String, size: Int64, mtime: Time)
    Dir.each_child(dir) do |child|
      next unless child.matches?(ENTRY_FILE)
      path = File.join(dir, child)
      next unless File.file?(path)
      begin
        info = File.info(path)
        files << {path: path, size: info.size, mtime: info.modification_time}
      rescue ex : File::NotFoundError
        # Another process may have removed it after enumeration.
      end
    end
    files.sort_by! { |file| {file[:mtime], file[:path]} }
    total = files.sum { |file| file[:size] }
    while !files.empty? && (files.size > max_entries || total > max_bytes)
      oldest = files.shift.not_nil!
      begin
        File.delete(oldest[:path])
      rescue ex : File::NotFoundError
        # Already absent: the budget still improves by its enumerated size.
      rescue
        return false
      end
      total -= oldest[:size]
    end
    true
  rescue
    # Garbage collection is best-effort and must never fail a command.
    false
  end

  def self.debug_line(status : Status, reason : String) : String
    "[plan-cache] status=#{status.to_s.downcase} reason=#{reason}"
  end

  private def self.write_result(status : WriteStatus, reason : String) : WriteResult
    if debug?
      debug_io.puts "[plan-cache] operation=write status=#{status.to_s.downcase} reason=#{reason}"
      debug_io.flush
    end
    WriteResult.new(status, reason)
  end

  private def self.atomic_write(path : String, text : String) : Bool
    temp = File.join(File.dirname(path), ".plan-#{Process.pid}-#{Random::Secure.hex(4)}.tmp")
    begin
      Dir.mkdir_p(File.dirname(path))
      File.open(temp, "w") do |file|
        file.print(text)
        file.flush
        begin
          file.fsync
        rescue
          # Some filesystems do not support fsync; the rename still publishes a
          # complete temp file and the next read verifies format/key/digest.
        end
      end
      # Both Windows MoveFileExW(MOVEFILE_REPLACE_EXISTING) and POSIX rename(2)
      # replace an existing file atomically; never unlink the target first.
      File.rename(temp, path)
      true
    rescue
      begin
        File.delete(temp) if File.exists?(temp)
      rescue
      end
      false
    end
  end

  # Read and write share the same trust boundary. A digest only proves that a
  # payload is internally consistent; it does not make root-dependent paths or
  # credentials safe to hydrate on another machine.
  private def self.payload_validation_reason(components : JSON::Any, payload : JSON::Any) : String?
    return "credential_key" unless credential_free_json?(components)
    return "payload_invalid" unless valid_payload?(payload)
    return "credential_key" unless credential_free_json?(payload)
    return "payload_root_dependent" unless portable_json?(payload)
    nil
  end

  private def self.valid_payload?(value : JSON::Any) : Bool
    object = value.as_h?
    return true if object && object.keys.sort == PAYLOAD_KEYS &&
                   object["specs"].as_a?.is_a?(Array(JSON::Any)) &&
                   object["plan"].as_h?.is_a?(Hash(String, JSON::Any)) &&
                   object["installed_snapshot"].as_a?.is_a?(Array(JSON::Any))
    valid_locked_payload?(value)
  end

  private def self.portable_json?(value : JSON::Any) : Bool
    case raw = value.raw
    when Hash(String, JSON::Any)
      raw.all? { |_, item| portable_json?(item) }
    when Array(JSON::Any)
      raw.all? { |item| portable_json?(item) }
    when String
      portable_string?(raw)
    else
      true
    end
  end

  private def self.portable_string?(value : String) : Bool
    return false if value.includes?('\u0000')
    return false if value.starts_with?("/") || value.starts_with?("\\")
    return false if value.starts_with?("~/") || value.starts_with?("~\\")
    return false if value.starts_with?("./") || value.starts_with?("../")
    return false if value.starts_with?(".\\") || value.starts_with?("..\\")
    # Normalize separators before inspecting every segment. This also rejects
    # foo/../bar and foo\..\bar, not only strings that begin with a parent segment.
    return false if value.gsub('\\', '/').split('/').includes?("..")
    return false if value.matches?(/\A[A-Za-z]:/)
    return false if value.matches?(/\Afile:\/\//i)
    true
  end

  private def self.credential_free_json?(value : JSON::Any) : Bool
    case raw = value.raw
    when Hash(String, JSON::Any)
      raw.all? do |key, item|
        !key.matches?(SENSITIVE_KEY) && credential_free_json?(item)
      end
    when Array(JSON::Any)
      raw.all? { |item| credential_free_json?(item) }
    when String
      !raw.matches?(CREDENTIAL_URI)
    else
      true
    end
  end

  private def self.environment_credential?(key : String, value : String) : Bool
    key.matches?(ENV_CREDENTIAL_KEY) || value.matches?(CREDENTIAL_URI)
  end

  # Only string values are inspected. JSON keys and scalar booleans/numbers are
  # not credential material, and ordinary BUNDLE_GEM__* settings must not make
  # an otherwise portable entry look like a token leak.
  private def self.contains_environment_credential?(value : JSON::Any) : Bool
    case raw = value.raw
    when Hash(String, JSON::Any)
      raw.each_value.any? { |item| contains_environment_credential?(item) }
    when Array(JSON::Any)
      raw.any? { |item| contains_environment_credential?(item) }
    when String
      ENV.any? do |key, env_value|
        environment_credential?(key, env_value) && !env_value.empty? && raw.includes?(env_value)
      end
    else
      false
    end
  end

  struct LockedPlan
    getter specs : Array(Resolution::ResolvedSpec)
    getter extras : Array(Resolution::ResolvedSpec)

    def initialize(@specs : Array(Resolution::ResolvedSpec),
                   @extras : Array(Resolution::ResolvedSpec))
    end
  end

  # P3 is deliberately narrower than the general P1/P2 source components:
  # only ordinary remote GEM sources have a root-independent locked plan.
  # Unknown source labels and every non-remote typed source are a miss, even if
  # another gate would happen to accept them.
  def self.gem_sources_only?(lock_sources : Array(String), evaluation_sources : Array(String)) : Bool
    lock_sources.all? { |type| type == "GEM" || type == "Rubygems" } &&
      evaluation_sources.all? { |type| type == "GEM" || type == "Rubygems" || type == "Metadata" }
  end

  # P3 adds provenance to the existing six key components. The payload remains
  # root-independent: Bundler cache provenance records only version and digest,
  # never the absolute cache path.
  def self.locked_components(resolution : Resolution, hit : LockFastPath::Hit,
                             candidate : NamedTuple(path: String?, sha256: String?, optimized: Bool)) : JSON::Any?
    definition = resolution_definition(resolution)
    lockfile = definition.lockfile!
    lock_source_types = lockfile.sources.map(&.type)
    evaluation_source_types = hit.evaluation.sources.map(&.type)
    return debug_miss("sources:#{lock_source_types.inspect}/#{evaluation_source_types.inspect}") unless gem_sources_only?(lock_source_types, evaluation_source_types)
    cache_sha256 = candidate[:sha256]
    return debug_miss("bundler-cache-digest") unless cache_sha256.nil? || cache_sha256.matches?(DIGEST)
    return debug_miss("lockfile-changed") unless Digest::SHA256.hexdigest(File.read(definition.lockfile_path)) == hit.lockfile_sha256
    return debug_miss("lock-bundler-version") unless lockfile.bundler_version == hit.bundler_version
    return debug_miss("profile-bundler-version") unless hit.bundler_version == Celerite::Profile.bundler_version
    return debug_miss("checksums") unless definition.checksums_need_refresh?(false).nil?
    base = components_for(resolution.primary_remote, lockfile,
      File.dirname(File.expand_path(definition.gemfile_path)), Gem::Platform.local.to_s,
      hit.record.abi, definition.config)
    return debug_miss("components") unless base
    object = base.as_h.dup
    object["evaluation_digest"] = JSON::Any.new(hit.digest)
    object["lockfile_sha256"] = JSON::Any.new(hit.lockfile_sha256)
    object["bundler_version"] = JSON::Any.new(hit.bundler_version)
    object["bundler_cache"] = if candidate[:optimized] && cache_sha256
                                JSON::Any.new({"version" => JSON::Any.new(hit.bundler_version),
                                               "sha256"  => JSON::Any.new(cache_sha256.not_nil!)})
                              else
                                JSON::Any.new(nil)
                              end
    JSON.parse(canonical_json(JSON::Any.new(object)))
  rescue
    debug_miss("invalid-provenance")
  end

  # Definition is intentionally not exposed by Resolution. This small bridge is
  # replaced by the explicit constructor argument at the command call site.
  private def self.resolution_definition(resolution : Resolution) : Definition
    resolution.definition
  end

  def self.read_locked(resolution : Resolution, hit : LockFastPath::Hit,
                       components : JSON::Any) : LockedPlan?
    key = key_for(components)
    result = read(key)
    return nil unless result.hit?
    payload = result.payload.not_nil!
    return nil unless valid_locked_payload?(payload)
    return nil unless payload["provenance"] == components
    current, extras = resolution.locked_plan_rows
    return nil unless payload["plan"] == plan_json(current, extras)
    specs = payload["plan"]["specs"].as_a.map { |row| spec_from_json(row) }
    extra_specs = payload["plan"]["extra_platform_specs"].as_a.map { |row| spec_from_json(row) }
    LockedPlan.new(specs, extra_specs)
  rescue
    nil
  end

  def self.write_locked(resolution : Resolution, hit : LockFastPath::Hit,
                        components : JSON::Any) : WriteResult
    current, extras = resolution.locked_plan_rows
    payload = JSON::Any.new({
      "schema"        => JSON::Any.new(LOCKED_SCHEMA),
      "provenance"    => components,
      "plan"          => plan_json(current, extras),
      "bundler_cache" => components.as_h["bundler_cache"],
    })
    key = key_for(components).not_nil!
    write(key, components, payload)
  rescue
    write_result(WriteStatus::InvalidPayload, "locked_plan_invalid")
  end

  private def self.plan_json(specs : Array(Resolution::ResolvedSpec),
                             extras : Array(Resolution::ResolvedSpec)) : JSON::Any
    JSON::Any.new({
      "specs"                => JSON::Any.new(specs.map { |spec| spec_json(spec) }),
      "extra_platform_specs" => JSON::Any.new(extras.map { |spec| spec_json(spec) }),
    })
  end

  private def self.spec_json(spec : Resolution::ResolvedSpec) : JSON::Any
    JSON::Any.new({
      "name"         => JSON::Any.new(spec.name),
      "version"      => JSON::Any.new(spec.version.to_s),
      "platform"     => nullable(spec.platform),
      "dependencies" => JSON::Any.new(spec.dependencies.map do |dep|
        JSON::Any.new({"name"         => JSON::Any.new(dep.name),
                       "requirements" => nullable(dep.requirements.try(&.map { |value| JSON::Any.new(value) }))})
      end),
      "checksum"                  => nullable(spec.checksum),
      "source_index"              => JSON::Any.new(spec.source_index),
      "source_type"               => JSON::Any.new(spec.source_type),
      "source_info"               => nullable(spec.source_info.try(&.to_json)),
      "source_remote"             => nullable(spec.source_remote),
      "source_declared"           => nullable(spec.source_declared),
      "required_ruby_version"     => nullable(spec.required_ruby_version.try(&.to_s)),
      "required_rubygems_version" => nullable(spec.required_rubygems_version.try(&.to_s)),
      "default_gem"               => JSON::Any.new(spec.default_gem),
    })
  end

  private def self.spec_from_json(value : JSON::Any) : Resolution::ResolvedSpec
    row = value.as_h
    info = row["source_info"]
    source_info = info.raw.nil? ? nil : Resolution::SourceInfo.from_json(info.to_json)
    deps = row["dependencies"].as_a.map do |dep|
      item = dep.as_h
      requirements = item["requirements"].raw.nil? ? nil : item["requirements"].as_a.map(&.as_s)
      Lockfile::SpecDependency.new(item["name"].as_s, requirements)
    end
    ruby = requirement_from(nullable_string(row["required_ruby_version"]))
    rubygems = requirement_from(nullable_string(row["required_rubygems_version"]))
    Resolution::ResolvedSpec.new(row["name"].as_s, Gem::Version.new(row["version"].as_s),
      nullable_string(row["platform"]), deps, nullable_string(row["checksum"]),
      row["source_index"].as_i, row["source_type"].as_s, source_info,
      nullable_string(row["source_remote"]), ruby, rubygems, row["default_gem"].as_bool).tap do |spec|
      spec.source_declared = nullable_string(row["source_declared"])
    end
  end

  private def self.requirement_from(text : String?) : Gem::Requirement
    return Gem::Requirement.new if text.nil? || text.empty?
    # RubyGems renders multi-clause constraints as ">= 3.0, < 5.0"; the
    # requirement constructor takes one clause per element.
    requirements = text.split(",").map(&.strip).reject(&.empty?)
    return Gem::Requirement.new if requirements.empty?
    Gem::Requirement.new(requirements)
  end

  private def self.nullable(value : String?) : JSON::Any
    JSON::Any.new(value)
  end

  private def self.nullable(value : JSON::Any?) : JSON::Any
    value || JSON::Any.new(nil)
  end

  private def self.nullable(value : Array(JSON::Any)?) : JSON::Any
    JSON::Any.new(value)
  end

  private def self.nullable_string(value : JSON::Any) : String?
    value.raw.nil? ? nil : value.as_s
  end

  private def self.valid_locked_payload?(value : JSON::Any) : Bool
    object = value.as_h?
    return false unless object && object.keys.sort == LOCKED_KEYS
    return false unless object["schema"].as_s? == LOCKED_SCHEMA
    return false unless object["provenance"].as_h?.is_a?(Hash(String, JSON::Any))
    plan = object["plan"].as_h?
    return false unless plan && plan.keys.sort == %w[extra_platform_specs specs]
    return false unless plan["specs"].as_a?.is_a?(Array(JSON::Any)) &&
                        plan["extra_platform_specs"].as_a?.is_a?(Array(JSON::Any))
    cache = object["bundler_cache"]
    return true if cache.raw.nil?
    item = cache.as_h?
    return false unless item
    item.keys.sort == %w[sha256 version] &&
      item["version"].as_s?.is_a?(String) && item["sha256"].as_s?.try(&.matches?(DIGEST)) == true
  end

  private def self.result(status : Status, reason : String, payload : JSON::Any? = nil) : ReadResult
    value = ReadResult.new(status, reason, payload)
    if debug?
      debug_io.puts debug_line(status, reason)
      debug_io.flush
    end
    value
  end

  private def self.corrupt(path : String, reason : String) : ReadResult
    discard(path)
    result(Status::Corrupt, reason)
  end

  private def self.discard(path : String) : Nil
    File.delete(path)
    parent = File.dirname(path)
    Dir.delete(parent) if Dir.exists?(parent) && Dir.children(parent).empty?
  rescue ex : IO::Error
    # Cache cleanup is best-effort; validation still returns a non-hit.
  end

  private def self.nonempty_s?(value : JSON::Any?) : Bool
    return false unless value
    text = value.as_s?
    !text.nil? && !text.empty?
  end

  private def self.valid_components?(value : JSON::Any) : Bool
    object = value.as_h?
    return false unless object
    keys = object.keys.sort
    return false unless keys == COMPONENT_KEYS || keys == LOCKED_COMPONENT_KEYS
    return false unless object["sources"].as_a?.try(&.size.>(0))
    return false unless object["credential_namespace"].as_s?.try(&.matches?(NAMESPACE))

    checksums = object["checksums"].as_a?
    return false unless checksums && !checksums.empty?
    checksums.each do |entry|
      row = entry.as_h?
      return false unless row && row.keys.sort == %w[checksums name platform version]
      return false unless nonempty_s?(row["name"])
      return false unless nonempty_s?(row["version"])
      return false unless nonempty_s?(row["platform"])
      values = row["checksums"].as_a?
      return false unless values && !values.empty?
      return false unless values.all? { |item| item.as_s?.try(&.matches?(DIGEST)) }
    end

    platform = object["platform"].as_h?
    return false unless platform && platform.keys.sort == %w[force_ruby_platform local locked]
    return false unless nonempty_s?(platform["local"])
    locked = platform["locked"].as_a?
    return false unless locked && !locked.empty? && locked.all? { |item| nonempty_s?(item) }
    return false unless platform["force_ruby_platform"].raw.is_a?(Bool)

    abi = object["abi"].as_h?
    return false unless abi && abi.keys.sort == %w[extension_api_version rbconfig_ruby_version ruby_api_version]
    return false unless abi.values.all? { |item| nonempty_s?(item) }

    build = object["build"].as_h?
    return false unless build
    return false unless build.values.all? do |item|
                          args = item.as_a?
                          args && args.all? { |arg| arg.as_s? }
                        end

    sources = object["sources"].as_a?
    return false unless sources && sources.all? do |source|
                          identity = source.as_h?
                          identity && nonempty_s?(identity["type"]?) &&
                          (identity["remote"]?.try(&.as_s?) || identity["plugin_type"]?.try(&.as_s?))
                        end
    if keys == LOCKED_COMPONENT_KEYS
      return false unless nonempty_s?(object["bundler_version"])
      return false unless object["evaluation_digest"].as_s?.try(&.matches?(DIGEST))
      return false unless object["lockfile_sha256"].as_s?.try(&.matches?(DIGEST))
      cache = object["bundler_cache"]
      unless cache.raw.nil?
        item = cache.as_h?
        return false unless item && item.keys.sort == %w[sha256 version]
        return false unless nonempty_s?(item["version"])
        return false unless item["sha256"].as_s?.try(&.matches?(DIGEST))
      end
    end
    true
  end

  private def self.build_args(config : Config, name : String) : Array(String)?
    value = config["build.#{name}"]
    case value
    when Nil
      [] of String
    when String
      value.split.reject(&.empty?)
    when Array(String)
      value.flat_map(&.split).reject(&.empty?)
    else
      nil
    end
  end

  private def self.option_string(section : Lockfile::SourceSection, key : String) : String?
    case value = section.option(key)
    when String
      value.empty? ? nil : value
    end
  end

  private def self.option_bool(section : Lockfile::SourceSection, key : String) : Bool?
    case value = section.option(key)
    when Bool
      value
    end
  end
end
