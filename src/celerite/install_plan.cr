module Celerite
  # Immutable description of a single-gem install derived purely from
  # metadata.gz. Never mutates after construction.
  #
  # This is a data boundary only: `Installer` does not consume it yet. The
  # plan deliberately carries nothing that is not present in the gemspec
  # (download URLs, checksums, signatures, and install actions are not
  # derived here).
  struct InstallPlan
    SCHEMA_VERSION = 1

    record Dependency, name : String, type : String, requirements : Array(String)

    getter schema_version : Int32
    getter name : String
    getter version : String
    getter platform : String
    getter full_name : String
    getter bindir : String
    getter executables : Array(String)
    getter extensions : Array(String)
    getter require_paths : Array(String)
    getter dependencies : Array(Dependency)
    getter required_ruby_version : String?
    getter required_rubygems_version : String?
    getter licenses : Array(String)
    getter has_native_extensions : Bool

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
    )
      @schema_version = SCHEMA_VERSION
      @executables = executables.dup
      @extensions = extensions.dup
      @require_paths = require_paths.dup
      @licenses = licenses.dup
      @dependencies = dependencies.map do |dependency|
        Dependency.new(dependency.name, dependency.type, dependency.requirements.dup)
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
