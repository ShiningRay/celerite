require "json"
require "yaml"

require "./gem/platform"
require "./gem/requirement"
require "./gem/version"
require "./gem_package"
require "./install_plan"
require "./payload_manifest"

module Celerite
  # Strict, fail-closed reader for the YAML subset RubyGems writes into a
  # gem's `metadata.gz`.
  #
  # This is intentionally not a general YAML deserializer. It walks the event
  # stream itself so aliases, anchors, tags, unknown keys, and collection
  # bombs are rejected before RubyGems' Marshal-style object graph can be
  # materialized. Anything the parser cannot prove is a plain, static gemspec
  # becomes `Status::Fallback` with one of the documented codes.
  class StaticGemspec
    enum Status
      Static
      Fallback
    end

    record Fallback, code : String, detail : String

    ROOT_TAG        = "!ruby/object:Gem::Specification"
    VERSION_TAG     = "!ruby/object:Gem::Version"
    REQUIREMENT_TAG = "!ruby/object:Gem::Requirement"
    DEPENDENCY_TAG  = "!ruby/object:Gem::Dependency"
    PLATFORM_TAG    = "!ruby/object:Gem::Platform"

    MAX_DEPTH   =       8
    MAX_ENTRIES =    4096
    MAX_NODES   = 100_000

    # Keys accepted at the gemspec root. The first group is consumed by
    # InstallPlan. The second group is the rest of RubyGems'
    # Gem::Specification fields that real metadata.gz files may contain; those
    # are shape-checked but never copied into the plan. `requirements`,
    # `autorequire`, `post_install_message`, and `signing_key` are included
    # because the checked-in fixtures contain them (all empty) even though
    # they are not part of the install plan.
    ROOT_KEYS = %w[
      name version platform original_platform bindir executables extensions
      require_paths dependencies required_ruby_version
      required_rubygems_version licenses license summary description homepage
      authors email date metadata specification_version rubygems_version files
      test_files extra_rdoc_files rdoc_options cert_chain requirements
      autorequire post_install_message signing_key
    ]

    STRING_SEQUENCE_KEYS = %w[
      authors files test_files extra_rdoc_files rdoc_options cert_chain
      requirements
    ]

    SCALAR_KEYS = %w[
      summary description homepage email date specification_version
      rubygems_version autorequire post_install_message
    ]

    DEPENDENCY_KEYS = %w[
      name type requirement version_requirements prerelease autorequire
    ]

    getter status : Status
    getter plan : InstallPlan?
    getter fallback : Fallback?

    private def initialize(@status : Status, @plan : InstallPlan?, @fallback : Fallback?)
    end

    private def self.fallback(code : String, detail : String) : StaticGemspec
      new(Status::Fallback, nil, Fallback.new(code, detail))
    end

    # Parses metadata YAML; refuses anything it cannot prove static.
    # On `Status::Static` the returned plan carries the source YAML in
    # `metadata_yaml` so downstream callers can hand it to the bridge without
    # re-reading the .gem. `checksum` is forwarded to the plan unchanged (the
    # plan normalizes it); any fallback returns a nil plan and no YAML.
    def self.parse(yaml : String, checksum : String? = nil,
                   payload_entries : Array(InstallPlan::PayloadEntry) = [] of InstallPlan::PayloadEntry) : StaticGemspec
      pull = YAML::PullParser.new(yaml)
      begin
        plan = Parser.new(pull).build(yaml, checksum, payload_entries)
        new(Status::Static, plan, nil)
      ensure
        pull.close
      end
    rescue ex : ParseFailure
      fallback(ex.code, ex.detail)
    rescue ex : YAML::ParseException
      fallback("bad_type", "invalid YAML: #{ex.message}")
    rescue ex
      fallback("bad_type", "unexpected #{ex.class}: #{ex.message}")
    end

    # A bridge-parsed gemspec that can seed a plan without re-reading the
    # `.gem`'s `metadata.gz`. Every field is Ruby's already-normalized value;
    # `seeded` re-validates the YAML and refuses a seed that disagrees.
    record Seed,
      metadata_yaml : String,
      name : String,
      version : String,
      platform : String,
      bindir : String,
      executables : Array(String),
      extensions : Array(String),
      require_paths : Array(String),
      original_platform : String?,
      dependencies : Array(InstallPlan::Dependency),
      required_ruby_version : String?,
      required_rubygems_version : String?,
      licenses : Array(String)

    # Convenience: read .gem then parse; propagates GemPackage fallback codes.
    # `checksum` (the verified artifact SHA-256, when the caller has one) is
    # carried into the plan; no extra .gem read happens here.
    #
    # The optional parse log (`CELERITE_PLAN_PARSE_LOG`) is appended by this
    # wrapper on every call, including fallbacks, so the caller can prove which
    # reader produced a plan.
    def self.from_gem(gem_path : String, checksum : String? = nil) : StaticGemspec
      result = read_from_gem(gem_path, checksum)
      trace_parse("crystal", gem_path, result.plan)
      result
    end

    # Builds a plan from the bridge's parsed gemspec without opening the .gem
    # for metadata again. The payload manifest still comes from tar headers
    # (header-only scan, no extraction). Fail-closed: a seed that cannot
    # reproduce the metadata reader's plan returns a fallback with a nil plan,
    # and the caller falls back to `from_gem`.
    def self.seeded(gem_file : String, seed : Seed, checksum : String? = nil) : StaticGemspec
      result = build_seeded(gem_file, seed, checksum)
      trace_parse("bridge", gem_file, result.plan)
      result
    end

    # Task-shaped entry point: the bridge hands over the YAML it already
    # serialized plus the fields that are not reliably round-tripped by
    # `spec.to_yaml` (original_platform defaults, and the full dependency list
    # including development entries). Identity fields come from the YAML the
    # bridge produced; the explicit fields are verified against the parsed
    # reference so a mismatched seed falls back instead of drifting.
    def self.seeded(gem_file : String, metadata_yaml : String, require_paths : Array(String),
                    original_platform : String?, all_dependencies : Array(InstallPlan::Dependency),
                    checksum : String? = nil) : StaticGemspec
      reference = parse(metadata_yaml, checksum: checksum)
      unless reference.status.static?
        # `parse` already explains why; surface it as a seed fallback so the
        # caller's normal from_gem path can still run.
        trace_parse("bridge", gem_file, nil)
        return reference
      end
      ref = reference.plan.not_nil!
      seed = Seed.new(
        metadata_yaml: metadata_yaml,
        name: ref.name,
        version: ref.version,
        platform: ref.platform,
        bindir: ref.bindir,
        executables: ref.executables,
        extensions: ref.extensions,
        require_paths: require_paths,
        original_platform: original_platform,
        dependencies: all_dependencies,
        required_ruby_version: ref.required_ruby_version,
        required_rubygems_version: ref.required_rubygems_version,
        licenses: ref.licenses,
      )
      seeded(gem_file, seed, checksum)
    end

    private def self.build_seeded(gem_file : String, seed : Seed, checksum : String?) : StaticGemspec
      return fallback("seed_missing_metadata", "bridge seed carries no metadata YAML") if seed.metadata_yaml.empty?

      manifest = PayloadManifest.read(gem_file)
      if failure = manifest.fallback
        return fallback(failure.code, failure.detail)
      end

      reference = parse(seed.metadata_yaml, checksum: checksum, payload_entries: manifest.entries)
      return reference unless reference.status.static?
      expected = reference.plan.not_nil!

      # `spec.to_yaml` omits `original_platform` unless Ruby set it
      # explicitly. A default ("ruby") seed and the parser's nil therefore
      # both mean "no original platform"; anything else must be visible in
      # the YAML, or the seeded plan cannot claim field equality.
      if expected.original_platform.nil?
        raw = seed.original_platform
        if raw && !raw.empty? && raw != "ruby"
          return fallback("seed_mismatch", "seed original_platform #{raw.inspect} is absent from metadata YAML")
        end
      end

      plan = seed_plan(seed, expected, checksum, manifest.entries)
      if mismatch = plan_mismatch(plan, expected)
        return fallback("seed_mismatch", mismatch)
      end

      new(Status::Static, plan, nil)
    rescue ex : File::NotFoundError
      fallback("io_error", "cannot open #{gem_file}: #{ex.message}")
    rescue ex : IO::Error
      fallback("io_error", "cannot read #{gem_file}: #{ex.message}")
    rescue ex : ParseFailure
      fallback(ex.code, ex.detail)
    rescue ex
      fallback("io_error", "cannot read #{gem_file}: #{ex.class}: #{ex.message}")
    end

    private def self.seed_plan(seed : Seed, reference : InstallPlan, checksum : String?,
                               payload_entries : Array(InstallPlan::PayloadEntry)) : InstallPlan
      InstallPlan.new(
        name: seed.name,
        version: seed.version,
        platform: seed.platform,
        bindir: seed.bindir,
        executables: seed.executables,
        extensions: seed.extensions,
        require_paths: seed.require_paths,
        dependencies: seed.dependencies,
        required_ruby_version: seed.required_ruby_version,
        required_rubygems_version: seed.required_rubygems_version,
        licenses: seed.licenses,
        payload_entries: payload_entries,
        metadata_yaml: seed.metadata_yaml,
        checksum: checksum,
        original_platform: reference.original_platform,
        provenance: "bridge",
      )
    end

    # Compares every field the install consumes except the two provenance
    # markers (`metadata_yaml` is the bridge's YAML text by construction, and
    # `metadata_yaml` bytes are explicitly not part of the contract).
    private def self.plan_mismatch(plan : InstallPlan, reference : InstallPlan) : String?
      return "name" unless plan.name == reference.name
      return "version" unless plan.version == reference.version
      return "platform" unless plan.platform == reference.platform
      return "bindir" unless plan.bindir == reference.bindir
      return "executables" unless plan.executables == reference.executables
      return "extensions" unless plan.extensions == reference.extensions
      return "require_paths" unless plan.require_paths == reference.require_paths
      return "dependencies" unless plan.dependencies == reference.dependencies
      return "required_ruby_version" unless plan.required_ruby_version == reference.required_ruby_version
      return "required_rubygems_version" unless plan.required_rubygems_version == reference.required_rubygems_version
      return "licenses" unless plan.licenses == reference.licenses
      return "payload_entries" unless plan.payload_entries == reference.payload_entries
      return "original_platform" unless plan.original_platform == reference.original_platform
      return "checksum" unless plan.checksum == reference.checksum
      nil
    end

    private def self.trace_parse(source : String, gem_file : String, plan : InstallPlan?) : Nil
      path = ENV["CELERITE_PLAN_PARSE_LOG"]?
      return unless path
      File.open(path, "a") do |io|
        io.puts({source: source, gem_file: gem_file, full_name: plan.try(&.full_name)}.to_json)
      end
    rescue
      # Diagnostics must never change install behaviour.
    end

    private def self.read_from_gem(gem_path : String, checksum : String?) : StaticGemspec
      # One descriptor serves both scans: `metadata.gz` is captured while the
      # container is walked for the first (and only) time, then the stream is
      # rewound for the payload manifest headers. Opening the same .gem twice
      # is what task-454 removes; the payload extraction pass stays separate.
      File.open(gem_path, "rb") do |io|
        package = GemPackage.read_metadata(io, gem_path)
        if package.status.fallback?
          failure = package.fallback
          return fallback(failure.code, failure.detail) if failure
          return fallback("io_error", "metadata read failed without fallback detail")
        end

        yaml = package.metadata_yaml
        return fallback("missing_metadata", "metadata.gz produced no YAML text") unless yaml

        # The payload manifest is read from tar headers only; a payload the
        # scanner cannot prove static falls back to the bridge like an
        # unprovable gemspec, keeping `plan` nil and external behaviour
        # unchanged (task-438).
        io.rewind
        manifest = PayloadManifest.read(io, gem_path)
        if failure = manifest.fallback
          return fallback(failure.code, failure.detail)
        end

        parse(yaml, checksum: checksum, payload_entries: manifest.entries)
      end
    rescue ex : File::NotFoundError
      fallback("io_error", "cannot open #{gem_path}: #{ex.message}")
    rescue ex : IO::Error
      fallback("io_error", "cannot read #{gem_path}: #{ex.message}")
    rescue ex : ParseFailure
      fallback(ex.code, ex.detail)
    rescue ex
      fallback("io_error", "cannot read #{gem_path}: #{ex.class}: #{ex.message}")
    end

    private class ParseFailure < Exception
      getter code : String
      getter detail : String

      def initialize(@code : String, @detail : String)
        super(detail)
      end
    end

    private struct Node
      enum Kind
        Scalar
        Sequence
        Mapping
      end

      getter kind : Kind
      getter tag : String?
      getter line : Int32
      getter value : String
      getter items : Array(Node)
      getter entries : Array({Node, Node})

      private def initialize(
        @kind : Kind,
        @tag : String?,
        @line : Int32,
        @value : String = "",
        @items : Array(Node) = [] of Node,
        @entries : Array({Node, Node}) = [] of {Node, Node},
      )
      end

      def self.scalar(tag : String?, line : Int32, value : String) : Node
        new(Kind::Scalar, tag, line, value)
      end

      def self.sequence(tag : String?, line : Int32) : Node
        new(Kind::Sequence, tag, line)
      end

      def self.mapping(tag : String?, line : Int32) : Node
        new(Kind::Mapping, tag, line)
      end
    end

    private class Parser
      def initialize(@pull : YAML::PullParser)
        @nodes = 0
      end

      def build(metadata_yaml : String? = nil, checksum : String? = nil,
                payload_entries : Array(InstallPlan::PayloadEntry) = [] of InstallPlan::PayloadEntry) : InstallPlan
        @pull.read_next
        unless @pull.kind.document_start?
          fail("bad_type", "expected a YAML document at line #{@pull.start_line}")
        end

        @pull.read_next
        root = parse_node(0)

        unless @pull.kind.document_end?
          fail("bad_type", "expected a single YAML document at line #{@pull.start_line}")
        end
        @pull.read_next
        unless @pull.kind.stream_end?
          fail("bad_type", "multiple YAML documents are not supported")
        end

        build_plan(root, metadata_yaml, checksum, payload_entries)
      end

      private def parse_node(depth : Int32) : Node
        if @pull.kind.alias?
          fail("alias_rejected", "YAML alias at line #{@pull.start_line}")
        end
        if anchor = @pull.anchor
          fail("alias_rejected", "YAML anchor #{anchor.inspect} at line #{@pull.start_line}")
        end

        @nodes += 1
        if @nodes > MAX_NODES
          fail("too_large", "YAML document exceeds #{MAX_NODES} nodes")
        end

        if @pull.kind.scalar?
          node = Node.scalar(@pull.tag, @pull.start_line, @pull.value)
          @pull.read_next
          return node
        end

        next_depth = depth + 1
        if next_depth > MAX_DEPTH
          fail("too_deep", "YAML nesting exceeds #{MAX_DEPTH} collections at line #{@pull.start_line}")
        end

        if @pull.kind.sequence_start?
          node = Node.sequence(@pull.tag, @pull.start_line)
          @pull.read_next
          count = 0
          until @pull.kind.sequence_end?
            count += 1
            if count > MAX_ENTRIES
              fail("too_large", "YAML sequence exceeds #{MAX_ENTRIES} entries at line #{@pull.start_line}")
            end
            node.items << parse_node(next_depth)
          end
          @pull.read_next
          return node
        end

        if @pull.kind.mapping_start?
          node = Node.mapping(@pull.tag, @pull.start_line)
          @pull.read_next
          count = 0
          until @pull.kind.mapping_end?
            count += 1
            if count > MAX_ENTRIES
              fail("too_large", "YAML mapping exceeds #{MAX_ENTRIES} entries at line #{@pull.start_line}")
            end
            key = parse_node(next_depth)
            value = parse_node(next_depth)
            node.entries << {key, value}
          end
          @pull.read_next
          return node
        end

        fail("bad_type", "unexpected YAML event #{@pull.kind} at line #{@pull.start_line}")
      end

      private def build_plan(root : Node, metadata_yaml : String? = nil, checksum : String? = nil,
                             payload_entries : Array(InstallPlan::PayloadEntry) = [] of InstallPlan::PayloadEntry) : InstallPlan
        unless root.kind.mapping?
          fail("not_mapping", "gemspec root is not a YAML mapping")
        end
        unless root.tag == ROOT_TAG
          fail("unsupported_tag", "gemspec root tag is #{root.tag.inspect}")
        end

        fields = fields_of(root, "gemspec")
        fields.each_key do |key|
          unless ROOT_KEYS.includes?(key)
            fail("unknown_key", "unsupported gemspec key #{key.inspect}")
          end
        end

        validate_ignored_fields(fields)

        name = required_scalar(fields, "name", "gemspec")
        version = parse_version_field(fields, "version")
        platform = parse_platform(fields)
        original_platform = parse_original_platform(fields)
        bindir = optional_scalar(fields, "bindir")
        bindir = "bin" if bindir.nil? || bindir.empty?
        executables = optional_string_sequence(fields, "executables", [] of String)
        extensions = optional_string_sequence(fields, "extensions", [] of String)
        require_paths = optional_string_sequence(fields, "require_paths", ["lib"])
        dependencies = if node = fields["dependencies"]?
                         parse_dependencies(node)
                       else
                         [] of InstallPlan::Dependency
                       end
        required_ruby_version = parse_optional_requirement(fields, "required_ruby_version")
        required_rubygems_version = parse_optional_requirement(fields, "required_rubygems_version")
        licenses = parse_licenses(fields)

        InstallPlan.new(
          name: name,
          version: version,
          platform: platform,
          bindir: bindir,
          executables: executables,
          extensions: extensions,
          require_paths: require_paths,
          dependencies: dependencies,
          required_ruby_version: required_ruby_version,
          required_rubygems_version: required_rubygems_version,
          licenses: licenses,
          payload_entries: payload_entries,
          metadata_yaml: metadata_yaml,
          checksum: checksum,
          original_platform: original_platform,
        )
      end

      private def fields_of(node : Node, context : String) : Hash(String, Node)
        fields = Hash(String, Node).new
        node.entries.each do |key_node, value_node|
          key = plain_key(key_node, context)
          if fields.has_key?(key)
            fail("bad_type", "#{context}: duplicate key #{key.inspect}")
          end
          fields[key] = value_node
        end
        fields
      end

      private def plain_key(node : Node, context : String) : String
        if tag = node.tag
          fail("unsupported_tag", "#{context}: tagged mapping key #{tag.inspect}")
        end
        unless node.kind.scalar?
          fail("bad_type", "#{context}: mapping key is not a scalar")
        end
        node.value
      end

      private def untagged_scalar(node : Node, field : String) : String
        if tag = node.tag
          fail("unsupported_tag", "#{field}: unsupported tag #{tag.inspect}")
        end
        unless node.kind.scalar?
          fail("bad_type", "#{field}: expected a scalar")
        end
        node.value
      end

      private def optional_scalar(fields : Hash(String, Node), key : String) : String?
        if node = fields[key]?
          untagged_scalar(node, key)
        end
      end

      # RubyGems' legacy `original_platform` is a scalar platform string
      # (`x86_64-linux`, ...) written next to `platform: ruby`. It is not part
      # of the modern object shape, so only the scalar form is accepted.
      #
      # YAML::PullParser does not expose implicit scalar types: `42` and `"42"`
      # both arrive as an untagged scalar with value "42". Reject the numeric
      # shapes YAML itself would resolve to Integer/Float instead of silently
      # turning a number into a platform name. A quoted numeric string is not a
      # real platform either, so it is rejected by the same check.
      private def parse_original_platform(fields : Hash(String, Node)) : String?
        node = fields["original_platform"]?
        return nil unless node
        if node.kind.mapping? || node.kind.sequence?
          fail("unsupported_tag", "original_platform: only a scalar platform string is supported")
        end
        value = untagged_scalar(node, "original_platform")
        return nil if value.empty?
        if value.matches?(/\A[-+]?\d[\d_]*(?:\.\d+)?(?:[eE][-+]?\d+)?\z/)
          fail("bad_type", "original_platform: expected a platform string, got a number")
        end
        value
      end

      private def required_scalar(fields : Hash(String, Node), key : String, context : String) : String
        value = optional_scalar(fields, key)
        if value.nil? || value.empty?
          fail("missing_field", "#{context} is missing #{key}")
        end
        value
      end

      private def optional_string_sequence(
        fields : Hash(String, Node),
        key : String,
        default : Array(String),
      ) : Array(String)
        if node = fields[key]?
          string_sequence(node, key)
        else
          default
        end
      end

      private def string_sequence(node : Node, field : String) : Array(String)
        if tag = node.tag
          fail("unsupported_tag", "#{field}: unsupported tag #{tag.inspect}")
        end
        unless node.kind.sequence?
          fail("bad_type", "#{field}: expected a sequence of strings")
        end
        node.items.map { |item| untagged_scalar(item, field) }
      end

      private def string_or_sequence(node : Node, field : String) : Array(String)
        if node.kind.scalar?
          value = untagged_scalar(node, field)
          return [] of String if value.empty?
          return [value]
        end
        string_sequence(node, field)
      end

      private def validate_ignored_fields(fields : Hash(String, Node)) : Nil
        STRING_SEQUENCE_KEYS.each do |key|
          if node = fields[key]?
            string_sequence(node, key)
          end
        end

        SCALAR_KEYS.each do |key|
          if node = fields[key]?
            untagged_scalar(node, key)
          end
        end

        if node = fields["metadata"]?
          validate_metadata(node)
        end

        if node = fields["signing_key"]?
          validate_signing_key(node)
        end
      end

      private def validate_metadata(node : Node) : Nil
        if tag = node.tag
          fail("unsupported_tag", "metadata: unsupported tag #{tag.inspect}")
        end
        unless node.kind.mapping?
          fail("bad_type", "metadata: expected a mapping of strings")
        end

        seen = Hash(String, Bool).new
        node.entries.each do |key_node, value_node|
          key = untagged_scalar(key_node, "metadata key")
          if seen.has_key?(key)
            fail("bad_type", "metadata: duplicate key #{key.inspect}")
          end
          seen[key] = true
          untagged_scalar(value_node, "metadata[#{key.inspect}]")
        end
      end

      # `signing_key` is accepted only as the empty value RubyGems writes when
      # no signing key is present. The value is never parsed or copied.
      private def validate_signing_key(node : Node) : Nil
        if tag = node.tag
          fail("unsupported_tag", "signing_key: unsupported tag #{tag.inspect}")
        end
        unless node.kind.scalar?
          fail("unsupported_tag", "signing_key: only an empty value is supported")
        end
        unless node.value.empty?
          fail("unsupported_tag", "signing_key: non-empty values are not supported")
        end
      end

      private def parse_version_field(fields : Hash(String, Node), key : String) : String
        node = fields[key]?
        fail("missing_field", "gemspec is missing #{key}") unless node
        parse_version_node(node, key)
      end

      private def parse_version_node(node : Node, field : String) : String
        if node.kind.scalar?
          if tag = node.tag
            fail("unsupported_tag", "#{field}: unsupported tag #{tag.inspect}")
          end
          return parse_version_string(node.value, field)
        end

        if node.kind.mapping?
          return parse_version_object(node, field)
        end

        fail("bad_type", "#{field}: expected a version scalar or Gem::Version object")
      end

      private def parse_version_object(node : Node, field : String) : String
        unless node.kind.mapping? && node.tag == VERSION_TAG
          fail("unsupported_tag", "#{field}: expected #{VERSION_TAG}")
        end

        fields = fields_of(node, field)
        unless fields.size == 1 && (version = fields["version"]?)
          fail("unsupported_tag", "#{field}: Gem::Version must contain only 'version'")
        end

        parse_version_string(untagged_scalar(version, "#{field}.version"), field)
      end

      private def parse_version_string(raw : String, field : String) : String
        if raw.empty?
          fail("bad_type", "#{field}: empty version")
        end
        Gem::Version.new(raw).raw
      rescue ex : VersionError
        fail("bad_type", "#{field}: malformed version #{raw.inspect}: #{ex.message}")
      end

      private def parse_platform(fields : Hash(String, Node)) : String
        node = fields["platform"]?
        return "ruby" unless node

        if node.kind.scalar?
          value = untagged_scalar(node, "platform")
          return "ruby" if value.empty?
          return value
        end

        if node.kind.mapping?
          unless node.tag == PLATFORM_TAG
            fail("unsupported_tag", "platform: unsupported mapping tag #{node.tag.inspect}")
          end

          platform_fields = fields_of(node, "platform")
          platform_fields.each_key do |key|
            unless {"cpu", "os", "version"}.includes?(key)
              fail("unsupported_tag", "platform: unsupported field #{key.inspect}")
            end
          end

          cpu = platform_field(platform_fields, "cpu")
          os = platform_field(platform_fields, "os")
          version = platform_field(platform_fields, "version")
          return Gem::Platform.new(cpu, os, version).to_s
        end

        fail("bad_type", "platform: expected a scalar or Gem::Platform object")
      end

      private def platform_field(fields : Hash(String, Node), key : String) : String?
        node = fields[key]?
        return nil unless node
        value = untagged_scalar(node, "platform.#{key}")
        value.empty? ? nil : value
      end

      private def parse_dependencies(node : Node) : Array(InstallPlan::Dependency)
        if tag = node.tag
          fail("unsupported_tag", "dependencies: unsupported tag #{tag.inspect}")
        end
        unless node.kind.sequence?
          fail("bad_type", "dependencies: expected a sequence")
        end
        node.items.map { |item| parse_dependency(item) }
      end

      private def parse_dependency(node : Node) : InstallPlan::Dependency
        unless node.kind.mapping? && node.tag == DEPENDENCY_TAG
          fail("unsupported_tag", "dependencies: entry is not #{DEPENDENCY_TAG}")
        end

        fields = fields_of(node, "dependency")
        fields.each_key do |key|
          unless DEPENDENCY_KEYS.includes?(key)
            fail("unsupported_tag", "dependency: unsupported field #{key.inspect}")
          end
        end

        name = required_scalar(fields, "name", "dependency")
        type_raw = required_scalar(fields, "type", "dependency")
        type = case type_raw
               when "runtime", ":runtime"
                 "runtime"
               when "development", ":development"
                 "development"
               else
                 fail("unsupported_tag", "dependency: unsupported type #{type_raw.inspect}")
               end

        if node = fields["prerelease"]?
          untagged_scalar(node, "dependency.prerelease")
        end
        if node = fields["autorequire"]?
          untagged_scalar(node, "dependency.autorequire")
        end

        version_requirements = fields["version_requirements"]?
        requirement = fields["requirement"]?
        if version_requirements.nil? && requirement.nil?
          fail("unsupported_tag", "dependency: missing version_requirements")
        end

        vr = version_requirements ? parse_requirement(version_requirements, "dependency.version_requirements") : nil
        req = requirement ? parse_requirement(requirement, "dependency.requirement") : nil
        if vr && req && vr != req
          fail("unsupported_tag", "dependency: requirement and version_requirements disagree")
        end

        requirements = vr || req || [">= 0"]
        InstallPlan::Dependency.new(name, type, requirements)
      end

      private def parse_optional_requirement(fields : Hash(String, Node), key : String) : String?
        if node = fields[key]?
          parse_requirement(node, key).join(", ")
        end
      end

      private def parse_requirement(node : Node, field : String) : Array(String)
        unless node.kind.mapping? && node.tag == REQUIREMENT_TAG
          fail("unsupported_tag", "#{field}: expected #{REQUIREMENT_TAG}")
        end

        fields = fields_of(node, field)
        unless fields.size == 1 && (entries = fields["requirements"]?)
          fail("unsupported_tag", "#{field}: Gem::Requirement must contain only 'requirements'")
        end

        if tag = entries.tag
          fail("unsupported_tag", "#{field}.requirements: unsupported tag #{tag.inspect}")
        end
        unless entries.kind.sequence?
          fail("bad_type", "#{field}.requirements: expected a sequence")
        end

        result = entries.items.map do |entry|
          if tag = entry.tag
            fail("unsupported_tag", "#{field}.requirements: unsupported tag #{tag.inspect}")
          end
          unless entry.kind.sequence? && entry.items.size == 2
            fail("unsupported_tag", "#{field}.requirements: expected [op, Gem::Version]")
          end

          op = untagged_scalar(entry.items[0], "#{field}.requirements operator")
          unless Gem::Requirement::OPS.includes?(op)
            fail("bad_type", "#{field}.requirements: unsupported operator #{op.inspect}")
          end
          version = parse_version_object(entry.items[1], field)
          "#{op} #{version}"
        end

        result.empty? ? [">= 0"] : result
      end

      private def parse_licenses(fields : Hash(String, Node)) : Array(String)
        if node = fields["license"]?
          string_or_sequence(node, "license")
        end

        if node = fields["licenses"]?
          string_or_sequence(node, "licenses")
        elsif node = fields["license"]?
          string_or_sequence(node, "license")
        else
          [] of String
        end
      end

      private def fail(code : String, detail : String) : NoReturn
        raise ParseFailure.new(code, detail)
      end
    end
  end
end
