module Celerite
  # Immutable description of a single-gem install derived purely from
  # metadata.gz. Never mutates after construction.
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
  # This is a data boundary: the plan carries nothing that is not present in
  # the gemspec (download URLs, checksums, signatures, and install actions
  # are not derived here).
  struct InstallPlan
    SCHEMA_VERSION = 2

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

    @executables : Array(String)
    @extensions : Array(String)
    @require_paths : Array(String)
    @dependencies : Array(Dependency)
    @licenses : Array(String)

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
      @metadata_yaml : String? = nil,
    )
      @schema_version = SCHEMA_VERSION
      @executables = executables.dup
      @extensions = extensions.dup
      @require_paths = require_paths.dup
      @licenses = licenses.dup
      @dependencies = dependencies.map do |dependency|
        Dependency.new(dependency.name, dependency.type, dependency.requirements)
      end
      @full_name = if @platform == "ruby"
                     "#{@name}-#{@version}"
                   else
                     "#{@name}-#{@version}-#{@platform}"
                   end
      @has_native_extensions = !@extensions.empty?
    end
  end
end
