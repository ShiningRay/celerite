require "./checksum"

module Celerite
  # Immutable description of a single-gem install derived from metadata.gz plus
  # the artifact checksum supplied by the install path. Never mutates after
  # construction.
  #
  # Immutability strategy: arrays are copied on the way in (constructor) and
  # copied on the way out (every getter call). A caller therefore never holds
  # a reference to the stored array: `plan.executables << "x"` appends to a
  # discarded copy, and a struct copy (`copy = plan`) only shares arrays that
  # remain unreachable from outside. The getters keep returning `Array(...)`,
  # so `StaticGemspec` and existing call sites compile unchanged; the copy
  # cost is bounded because a plan holds only a handful of small arrays.
  # `Tuple`/`StaticArray` returns were rejected because they would change the
  # published getter types and break callers that assign the arrays.
  #
  # `metadata_yaml` is the raw gemspec YAML read from `metadata.gz` for
  # `Status::Static` plans. String is immutable, so no defensive copy is
  # needed; nil means the plan was not produced from a static YAML payload
  # (or the caller chose not to carry it). It exists to let the bridge reuse
  # the already-parsed metadata instead of re-reading the `.gem`.
  #
  # `checksum` is the SHA-256 of the `.gem` artifact, normalized to bare
  # 64-character lowercase hex. It is the one plan field that does not come from
  # metadata.gz: the install path hands over the checksum the download layer
  # verified (or the compact-index value it was given). `nil` means no checksum
  # reached the plan; an unparsable value is dropped instead of failing the
  # install, because verification is the downloader's job, not the plan's.
  #
  # `original_platform` is RubyGems' legacy platform field (`platform` is
  # "ruby" when it is present). It is a scalar string or nil; it exists so a
  # legacy gemspec's platform is visible without re-reading metadata.
  #
  # `payload_entries` is the file-operation summary of `data.tar.gz`
  # (`docs/roadmap.md:177`, task-438): one `PayloadEntry` per tar header the
  # unpacker will act on, in archive order. The unpacker compares the entries
  # it actually wrote against this list and refuses the gem when they differ.
  # Like the other arrays it is copied on construction and every read.
  #
  # This is a data boundary: the plan carries nothing else that is not present
  # in the gemspec (download URLs, signatures, and install actions are not
  # derived here).
  struct InstallPlan
    SCHEMA_VERSION = 4

    # A gemspec dependency. `requirements` is copied on construction and on
    # every read, so callers cannot mutate the stored requirement strings.
    # Value equality is inherited from `Struct` and compares the stored
    # arrays by content.
    struct Dependency
      getter name : String
      getter type : String

      def initialize(@name : String, @type : String, requirements : Array(String))
        @requirements = requirements.dup
      end

      def requirements : Array(String)
        @requirements.dup
      end
    end

    # One file operation the unpacker will perform for `data.tar.gz`.
    # `path` is the relative path inside the payload tar as the header declares
    # it (directories carry the name without the trailing slash, matching
    # `Tar::Entry`). `size` is the declared byte count for a regular file and 0
    # for a directory. `mode` is the raw tar mode before the process umask; it
    # is carried for diagnostics, while the extraction check compares
    # path/size/directory because Windows has no POSIX modes and the umask
    # changes what lands on disk without changing what the archive declared.
    struct PayloadEntry
      getter path : String
      getter size : Int64
      getter mode : Int32
      getter directory : Bool

      def initialize(@path : String, @size : Int64, @mode : Int32, @directory : Bool)
      end
    end

    @executables : Array(String)
    @extensions : Array(String)
    @require_paths : Array(String)
    @dependencies : Array(Dependency)
    @licenses : Array(String)
    @payload_entries : Array(PayloadEntry)

    getter schema_version : Int32
    getter name : String
    getter version : String
    getter platform : String
    getter full_name : String
    getter bindir : String
    getter required_ruby_version : String?
    getter required_rubygems_version : String?
    getter has_native_extensions : Bool
    getter metadata_yaml : String?
    getter checksum : String?
    getter original_platform : String?

    def executables : Array(String)
      @executables.dup
    end

    def extensions : Array(String)
      @extensions.dup
    end

    def require_paths : Array(String)
      @require_paths.dup
    end

    def dependencies : Array(Dependency)
      @dependencies.dup
    end

    def licenses : Array(String)
      @licenses.dup
    end

    def payload_entries : Array(PayloadEntry)
      @payload_entries.dup
    end

    def initialize(
      @name : String,
      @version : String,
      @platform : String = "ruby",
      @bindir : String = "bin",
      executables : Array(String) = [] of String,
      extensions : Array(String) = [] of String,
      require_paths : Array(String) = ["lib"],
      dependencies : Array(Dependency) = [] of Dependency,
      @required_ruby_version : String? = nil,
      @required_rubygems_version : String? = nil,
      licenses : Array(String) = [] of String,
      payload_entries : Array(PayloadEntry) = [] of PayloadEntry,
      @metadata_yaml : String? = nil,
      @checksum : String? = nil,
      @original_platform : String? = nil,
    )
      @schema_version = SCHEMA_VERSION
      @executables = executables.dup
      @extensions = extensions.dup
      @require_paths = require_paths.dup
      @licenses = licenses.dup
      @dependencies = dependencies.map do |dependency|
        Dependency.new(dependency.name, dependency.type, dependency.requirements)
      end
      @payload_entries = payload_entries.dup
      @checksum = checksum.try { |raw| Celerite::Checksum.normalize_hex(raw) }
      @full_name = if @platform == "ruby"
                     "#{@name}-#{@version}"
                   else
                     "#{@name}-#{@version}-#{@platform}"
                   end
      @has_native_extensions = !@extensions.empty?
    end
  end
end
