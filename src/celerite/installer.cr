require "./tar"
require "./downloader"
require "./checksum"
require "./bridge/client"
require "./gem/platform"
require "./install_plan"
require "./runtime_manifest"
require "./static_gemspec"
require "./errors"
require "./install_error"
require "file_utils"
require "c/sys/stat"

module Celerite
  # task-483 (L181): a `vendor/cache` package whose SHA-256 disagrees with the
  # lockfile CHECKSUMS entry. The reference raises its
  # `Bundler::ChecksumMismatchError` (`errors.rb:56-92`, status 37) before
  # unpacking, so a tampered same-version repackage is never installed.
  class LockfileChecksumMismatchError < Error
    def initialize(@lock_name : String, @existing : String, @actual : String,
                   @gem_path : String, @lockfile_location : String)
      super(nil)
    end

    def status_code : Int32
      37
    end

    def wrap? : Bool
      true
    end

    # Verbatim `Bundler::ChecksumMismatchError#message` heredoc
    # (`errors.rb:74-88`), including its indentation: the friendly-error printer
    # word-wraps like `ui/shell.rb:167-171`, so long indented lines (gem paths)
    # lose their leading spaces exactly as in the reference. No trailing newline
    # (`cli.cr` already ends the printed line).
    def message : String
      <<-MESSAGE
      Bundler found mismatched checksums. This is a potential security risk.
        #{@lock_name} sha256=#{@existing}
          from the lockfile CHECKSUMS at #{@lockfile_location}
        #{@lock_name} sha256=#{@actual}
          from the gem at #{@gem_path}

      To resolve this issue you can either:
        1. remove the gem at #{@gem_path}
        2. run `bundle install`
      or if you are sure that the new checksum from the gem at #{@gem_path} is correct:
        1. remove the matching checksum in #{@lockfile_location}
        2. run `bundle install`

      To ignore checksum security warnings, disable checksum validation with
        `bundle config set --local disable_checksum_validation true`
      MESSAGE
    end
  end

  # Installs resolved gems into the bundle path with the reference tree
  # layout: `<path>/ruby/<abi>/{cache,gems,specifications,bin,extensions}`
  # (pinned observation from the reference oracle). Writes happen into
  # per-gem temp directories and are renamed into place atomically.
  class Installer
    # Upper bounds for one `.gem` payload (`data.tar.gz`). RubyGems 4.0.16 has
    # no per-file or total limit for payload extraction: `limit_read`
    # (`rubygems/package.rb:750-754`) only bounds metadata (10 MiB, `:541-548`),
    # checksums (10 MiB, `:580`) and signatures (1 MiB, `:689`), while
    # `extract_tar_gz` copies `entry.size` through `IO.copy_stream` (`:745-747`)
    # with no cap. These two bounds are therefore celerite's own hardening,
    # stricter than the reference on purpose: `docs/roadmap.md:178` asks for a
    # per-entry size check. `i64` keeps the shifts out of Int32 arithmetic.
    MAX_PAYLOAD_ENTRY_BYTES = 1_i64 << 30 # 1 GiB
    MAX_PAYLOAD_TOTAL_BYTES = 4_i64 << 30 # 4 GiB

    # Environment overrides, in decimal bytes. Unparseable, empty or negative
    # values fall back to the compiled defaults instead of failing the install,
    # so a typo cannot brick every install; tests lower the limits through them
    # instead of materializing GiB-sized payloads.
    PAYLOAD_ENTRY_LIMIT_ENV = "CELERITE_MAX_PAYLOAD_ENTRY_BYTES"
    PAYLOAD_TOTAL_LIMIT_ENV = "CELERITE_MAX_PAYLOAD_TOTAL_BYTES"

    getter install_root : String
    getter ruby_abi : String
    getter downloader : Downloader
    property config : Config?
    property target_rbconfig : String?
    @extension_platform : String? = nil
    # Dependency path (top-level dependency 鈫?failing gem) used by the
    # reference's `In Gemfile:` tree appended to install failures.
    property dependency_tree : Proc(String, Array(NamedTuple(name: String, version: String?)))? = nil
    property gemfile_name : String = "Gemfile"
    # task-483: the lockfile whose CHECKSUMS are checked against caller-supplied
    # packages; set by the CLI so a mismatch can name `Gemfile.lock:<line>:<col>`
    # like the reference. nil keeps the old behavior for checksum-less callers.
    property lockfile_path : String?

    # Plan produced by the most recent `install`/`reinstall` call; nil when that
    # call produced none (already installed, `--no-install`, download failure, or
    # parser fallback). Kept for verification/tests: the plan is otherwise
    # internal to the install transaction, and an installer is used
    # sequentially by one caller.
    getter last_install_plan : InstallPlan?

    # `--no-install` (set through `bundle cache`): download/cache the package but
    # leave `<gem_root>/gems` untouched, mirroring `source/rubygems.rb:211` and
    # `source/git.rb:202` in the reference.
    property no_install : Bool = false

    # task-485: direct Gemfile dependencies from the evaluation that drove this
    # install. `write_runtime_manifest` copies `groups`/`autorequire` from the
    # matching entry so `Bundler.require` on the manifest path can honour the
    # Gemfile's `group:`, `require: false` and `require: "feature"` options.
    # Gems not listed here (transitive dependencies) and fallback-metadata
    # entries get no groups and stay out of `Bundler.require`.
    property gemfile_dependencies : Array(Bridge::EvaluatedDependency) = [] of Bridge::EvaluatedDependency

    # `install_root` is the gem root: `<base>/ruby/<abi>`, or `Gem.dir` itself
    # for `path.system` (see InstallPaths.gem_root).
    # `manifest_log` carries the observable runtime-manifest signals
    # (`manifest_pruned: <full_name>: <reason>` for each entry dropped on its
    # own and `manifest_rebuilt: <reason>` for a whole-file rebuild); it defaults
    # to `STDERR` so the stdout protocol of `--jobs` remains clean, and specs can
    # substitute an `IO::Memory` to read the lines (task-417, task-419).
    def initialize(@install_root : String, @ruby_abi : String, @bridge : Bridge::Client,
                   @downloader : Downloader, progress : IO, @manifest_log : IO = STDERR)
      @progress = progress
      @last_install_plan = nil
      Installer.ensure_layout(@install_root)
    end

    # `Gem::Installer#install` always creates the RubyGems bookkeeping
    # directories: `build_info` (`installer.rb:902-918 write_build_info_file`),
    # `doc`, `plugins` (`installer.rb:475-484 generate_plugins` →
    # `Gem.plugindir`) and `extensions`. All four stay empty for a pure-Ruby gem,
    # but the reference creates them on every install (measured).
    def self.ensure_layout(install_root : String) : Nil
      %w[build_info doc plugins extensions].each do |name|
        Dir.mkdir_p(File.join(install_root, name))
      end
    end

    # Extension directory layout: <install_root>/extensions/<platform>/<abi>/<full_name>
    # (pinned observation from the reference oracle). `platform` must be the
    # *target Ruby's* `Gem::Platform.local` spelling: on macOS the Crystal-side
    # `uname -r` platform (e.g. arm64-darwin-25) can differ from the RubyGems
    # platform baked into the interpreter (e.g. arm64-darwin-24), and Bundler
    # then looks in a directory celerite never wrote.
    def self.extension_dir_for(install_root : String, ruby_abi : String, full_name : String,
                               platform : String = Gem::Platform.local.to_s) : String
      File.join(install_root, "extensions", platform, ruby_abi, full_name)
    end

    # task-640: the bridge reports the exact `Gem::Platform.local` string of
    # the target Ruby (`op_ruby_environment`), which is also what Bundler uses
    # when it checks `gem.build_complete`.
    private def extension_platform : String
      cached = @extension_platform
      return cached if cached

      @extension_platform = begin
        reported = @bridge.ruby_environment.platform
        reported.empty? ? Gem::Platform.local.to_s : reported
      rescue
        Gem::Platform.local.to_s
      end
      @extension_platform.not_nil!
    end

    # Idempotent extension builds: a `gem.build_complete` marker means the
    # previous build finished and the dir is reusable; anything else (fresh or
    # stale/interrupted) needs a build.
    def self.extension_build_needed?(extension_dir : String) : Bool
      !File.exists?(File.join(extension_dir, "gem.build_complete"))
    end

    private def config_build_args(name : String) : Array(String)?
      cfg = @config
      return nil unless cfg
      value = cfg["build.#{name}"]
      return nil if value.nil? || value == ""
      value.to_s.split(" ").reject(&.empty?)
    end

    # `BUNDLE_JOBS`/`jobs` reaches `Gem::Ext::Builder` in the reference
    # (`rubygems_gem_installer.rb:108-115`); nil means "use Etc.nprocessors".
    private def build_jobs : Int32?
      cfg = @config
      return nil unless cfg
      value = cfg["jobs"]
      return nil if value.nil? || value.to_s.empty?
      value.to_s.to_i?
    end

    # 2.7.2 has no `build_jobs` override (`bundler-2.7.2/lib/bundler/
    # rubygems_gem_installer.rb:104-127` calls RubyGems' implementation), so its
    # build uses the RubyGems default; 4.x honours `BUNDLE_JOBS`.
    private def build_jobs_mode : String
      Celerite::Profile.bundler_version.starts_with?("2.") ? "rubygems" : "bundler"
    end

    def installed?(name : String, version : String, platform : String?) : Bool
      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
      spec_path = File.join(@install_root, "specifications", "#{full_name}.gemspec")
      gem_dir = File.join(@install_root, "gems", full_name)
      File.file?(spec_path) && Dir.exists?(gem_dir)
    end

    # Reference `Bundler::Installer#ensure_specs_are_compatible!`
    # (4.0.24 `lib/bundler/installer.rb:234-245`; 2.7.2 `:227-238`): every
    # materialized spec must satisfy the running Ruby and RubyGems, otherwise
    # an `InstallError` (status 5) names the gem, the requirement and the
    # current version.
    def self.ensure_specs_are_compatible!(specs : Array(Resolution::ResolvedSpec),
                                          ruby_version : String, rubygems_version : String) : Nil
      ruby = Gem::Version.new(ruby_version)
      rubygems = Gem::Version.new(rubygems_version)
      specs.each do |spec|
        if requirement = spec.required_ruby_version
          unless requirement.satisfied_by?(ruby)
            raise InstallError.new("#{spec.full_name} requires ruby version #{requirement}, which is incompatible with the current version, #{ruby}")
          end
        end
        if requirement = spec.required_rubygems_version
          unless requirement.satisfied_by?(rubygems)
            raise InstallError.new("#{spec.full_name} requires rubygems version #{requirement}, which is incompatible with the current version, #{rubygems}")
          end
        end
      end
    end

    def ensure_specs_are_compatible!(specs : Array(Resolution::ResolvedSpec)) : Nil
      env = @bridge.ruby_environment
      Installer.ensure_specs_are_compatible!(specs, env.ruby_version, env.rubygems_version)
    end

    # task-483 (L181): the reference hashes the package it is about to install
    # and registers that digest against the lockfile CHECKSUMS before unpacking
    # it (`source/rubygems.rb:213-214`, `rubygems_gem_installer.rb:159-161`,
    # `checksum.rb:238-255`). The fetch path already compares the downloaded
    # artifact, but a caller-provided `gem_file` (vendor/cache) used to be
    # trusted as-is, so replacing the cached package with a same-version
    # repackage installed the tampered content. A nil checksum keeps the old
    # behavior: locks without CHECKSUMS must not start failing.
    private def verified_package_checksum(package_file : String, checksum : String?,
                                          name : String, version : String, platform : String?) : String?
      return nil unless checksum
      return checksum if checksum_validation_disabled?
      expected = Checksum.normalize_hex(checksum) || checksum
      actual = Checksum.file_sha256_hex(package_file)
      return actual if actual == expected
      lock_name = (platform.nil? || platform == "ruby") ? "#{name} (#{version})" : "#{name} (#{version}-#{platform})"
      raise LockfileChecksumMismatchError.new(
        lock_name, expected, actual, package_file.gsub('\\', "/"),
        lockfile_checksum_location(name, version, platform, expected))
    end

    # `Checksum.from_gem_package` returns nil when validation is disabled
    # (`checksum.rb:13-16`), which turns `register` into a no-op; the CLI
    # setting (`bundle config set --local disable_checksum_validation true`)
    # reaches `Config` from `BUNDLE_DISABLE_CHECKSUM_VALIDATION`.
    private def checksum_validation_disabled? : Bool
      cfg = @config
      return false unless cfg
      cfg["disable_checksum_validation"] == true
    end

    # `Gemfile.lock:<line>:<column>` of the CHECKSUMS entry that disagreed;
    # the reference prints this as `Checksum::Source#to_s` (`checksum.rb:138-149`).
    # Falls back to the lockfile path alone when the entry or file is missing.
    private def lockfile_checksum_location(name : String, version : String, platform : String?, digest : String) : String
      path = @lockfile_path
      display = display_lockfile_path
      return display unless path && File.file?(path)
      suffix = (platform.nil? || platform == "ruby") ? "" : "-#{platform}"
      prefix = "  #{name} (#{version}#{suffix})"
      File.read(path).each_line.with_index(1) do |line, number|
        next unless line.starts_with?(prefix)
        offset = line.index("sha256=#{digest}")
        return "#{display}:#{number}:#{offset + 1}" if offset
      end
      display
    end

    private def display_lockfile_path : String
      path = @lockfile_path || "#{@gemfile_name}.lock"
      normalized = path.gsub('\\', "/")
      current = Dir.current.gsub('\\', "/")
      prefix = current.ends_with?("/") ? current : "#{current}/"
      return normalized[prefix.size..] if normalized.starts_with?(prefix)
      normalized
    end

    # Installs one gem; skips when already installed (idempotent parity).
    # Returns true when work was done.
    def install(name : String, version : String, platform : String?, checksum : String?, force : Bool = false, gem_file : String? = nil) : Bool
      @last_install_plan = nil
      return false if installed?(name, version, platform) && !force

      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"

      # Callers that already materialized the package (downloaded or from
      # `vendor/cache`) pass it directly; the reference installs app-cache gems
      # without a second fetch. In that case the caller's checksum is the one
      # that was verified when the package was materialized; the plan
      # normalizes it. A direct fetch returns the checksum the downloader just
      # verified, so the plan records the actual artifact digest rather than
      # the compact-index spelling.
      package_file : String
      verified_checksum : String?
      if gem_file
        package_file = gem_file
        verified_checksum = verified_package_checksum(package_file, checksum, name, version, platform)
      else
        begin
          package_file, verified_checksum = @downloader.fetch_with_checksum(name, version, platform, checksum)
        rescue ex : Downloader::ForbiddenDownloadError
          # RubyGems' downloader reports a `Bundler::HTTPError` that the install
          # failure path then wraps like any other install error
          # (installer/parallel_installer.rb:198).
          raise InstallError.new(Installer.download_failure_message(name, version, ex))
        end
      end
      if @no_install
        # The reference still caches the package under `<bundle_path>/cache`
        # (the downloader writes it there) but never unpacks it.
        cache_package(package_file, full_name)
        return true
      end
      install_file(package_file, name, version, platform, full_name, verified_checksum)
    end

    # Staging entry for the bounded worker pool (task-409): resolves the
    # package when the caller has not materialized it yet, handles
    # `--no-install` and already-installed gems exactly like `install`, and
    # returns the staged gem for the ordered publish. nil means "nothing to
    # publish" (already installed, or only cached for `--no-install`).
    # task-453: the digest recorded in the lockfile CHECKSUMS for an installed
    # package. `plan_checksum` is the value the worker verified in this run
    # (`Downloader#fetch_with_checksum` recomputed or streamed the digest and
    # raised on mismatch), so the install path must not read the package again
    # just to hash it. A nil plan checksum (vendor cache, full-index source, or
    # no fetch in this run) falls back to digesting the file, matching the
    # pre-task-453 behavior.
    #
    # `CELERITE_INSTALL_CHECKSUM_LOG` (a path) appends one `reuse`/`read` line
    # per package; the perf spec and `docs/compat-evidence` read it to prove the
    # whole-file read stays eliminated.
    #
    # task-459: the nil fallback streams the package through SHA-256 in 64 KiB
    # chunks (`Checksum.file_sha256_hex`) instead of
    # `Digest::SHA256.hexdigest(File.read(gem_file))`; the hex is identical and
    # the `.gem` is never materialized as one `String`. This is one of the
    # remaining Crystal-side whole-package reads on the vendor-cache path (the
    # others are unpack/manifest scans), not a claim that L177 is complete.
    def self.installed_checksum(plan_checksum : String?, gem_file : String?) : String?
      if plan_checksum
        trace_checksum("reuse", gem_file)
        return plan_checksum
      end
      return nil unless gem_file && File.file?(gem_file)
      trace_checksum("read", gem_file)
      Checksum.file_sha256_hex(gem_file)
    end

    private def self.trace_checksum(kind : String, gem_file : String?) : Nil
      path = ENV["CELERITE_INSTALL_CHECKSUM_LOG"]?
      return if path.nil? || path.empty?
      File.open(path, "a") { |io| io.puts "#{kind}\t#{gem_file}" }
    end

    # Maps the bridge's optional spec fields to the seed the static metadata
    # reader accepts. Any missing field means an older bridge (or a spec that
    # cannot be reproduced) and yields nil, which keeps `from_gem` as the
    # fallback path instead of guessing.
    def self.seed_from(info : Bridge::GemSpecInfo) : StaticGemspec::Seed?
      yaml = info.metadata_yaml
      require_paths = info.require_paths
      all_dependencies = info.all_dependencies
      return nil unless yaml && require_paths && all_dependencies

      dependencies = all_dependencies.map do |dep|
        requirements = dep.requirement.split(",").map(&.strip).reject(&.empty?)
        requirements = [">= 0"] if requirements.empty?
        type = case dep.type
               when "runtime"     then "runtime"
               when "development" then "development"
               else                    return nil
               end
        InstallPlan::Dependency.new(dep.name, type, requirements)
      end

      StaticGemspec::Seed.new(
        metadata_yaml: yaml,
        name: info.name,
        version: info.version,
        platform: info.platform,
        bindir: info.bindir,
        executables: info.executables,
        extensions: info.extensions,
        require_paths: require_paths,
        original_platform: info.original_platform,
        dependencies: dependencies,
        required_ruby_version: info.required_ruby_version,
        required_rubygems_version: info.required_rubygems_version,
        licenses: info.licenses || [] of String,
      )
    rescue
      nil
    end

    # Builds the static plan from a bridge seed when it can reproduce the
    # metadata reader's result, otherwise from the `.gem` itself. Both readers
    # append to `CELERITE_PLAN_PARSE_LOG` when it is set, so a fallback is
    # observable as a `bridge` line followed by a `crystal` line.
    def self.static_plan_for(gem_file : String, checksum : String?,
                             seed : StaticGemspec::Seed?) : StaticGemspec
      if seed
        seeded = StaticGemspec.seeded(gem_file, seed, checksum: checksum)
        return seeded if seeded.status.static?
      end
      StaticGemspec.from_gem(gem_file, checksum: checksum)
    end

    def stage_gem(name : String, version : String, platform : String?, checksum : String?,
                  force : Bool = false, gem_file : String? = nil,
                  plan_seed : Bridge::GemSpecInfo? = nil) : StagedInstall?
      @last_install_plan = nil
      return nil if installed?(name, version, platform) && !force

      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
      package_file : String
      verified_checksum : String?
      if gem_file
        package_file = gem_file
        verified_checksum = verified_package_checksum(package_file, checksum, name, version, platform)
      else
        begin
          package_file, verified_checksum = @downloader.fetch_with_checksum(name, version, platform, checksum)
        rescue ex : Downloader::ForbiddenDownloadError
          raise InstallError.new(Installer.download_failure_message(name, version, ex))
        end
      end
      if @no_install
        cache_package(package_file, full_name)
        return nil
      end
      stage_install(package_file, name, version, platform, full_name, verified_checksum,
        static_seed: plan_seed.try { |info| Installer.seed_from(info) })
    end

    # `<install_root>/cache/<full_name>.gem` when the package is already cached
    # (the reference's `cached_gem` lookup). Force reinstall paths use it
    # instead of downloading the package again.
    def cached_package_path(full_name : String) : String?
      path = File.join(@install_root, "cache", "#{full_name}.gem")
      File.file?(path) ? path : nil
    end

    # Copies a package into `<install_root>/cache` without installing it.
    private def cache_package(gem_file : String, full_name : String) : Nil
      return unless File.file?(gem_file)
      cache_dir = File.join(@install_root, "cache")
      Dir.mkdir_p(cache_dir)
      destination = File.join(cache_dir, "#{full_name}.gem")
      FileUtils.cp(gem_file, destination) unless File.file?(destination)
    end

    # Reinstalls an installed gem from its cached package (pristine). The
    # package is re-downloaded when the install cache no longer holds it.
    def reinstall(name : String, version : String, platform : String?, checksum : String?) : Nil
      @last_install_plan = nil
      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
      cached = File.join(@install_root, "cache", "#{full_name}.gem")
      package_file : String
      verified_checksum : String?
      if File.file?(cached)
        package_file = cached
        verified_checksum = checksum
      else
        package_file, verified_checksum = @downloader.fetch_with_checksum(name, version, platform, checksum)
      end

      remove_installed(name, version, platform)
      install_file(package_file, name, version, platform, full_name, verified_checksum)
    end

    # Removes the installed artifacts for a gem before a pristine reinstall.
    # `gem_file` is accepted for call-site compatibility and deliberately
    # ignored: deciding which `bin/` launchers belong to this gem used to require
    # reading the package's executable list through the Ruby bridge, which made
    # uninstall depend on the `.gem` it is about to replace. Ownership is proven
    # by the marker RubyGems bakes into the stub instead (tasks 410/412/434).
    def remove_installed(name : String, version : String, platform : String?, gem_file : String? = nil) : Nil
      _ = gem_file
      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
      FileUtils.rm_rf(File.join(@install_root, "gems", full_name))
      FileUtils.rm_rf(File.join(@install_root, extension_artifact_path(full_name)))
      spec_path = File.join(@install_root, "specifications", "#{full_name}.gemspec")
      File.delete(spec_path) if File.file?(spec_path)
      remove_owned_launchers(name, version)
    end

    # Deletes the launchers in `<install_root>/bin` that this gem owns. Every
    # RubyGems launcher names its owner in the activation call, so the `bin/`
    # directory can be scanned without knowing the gem's executable list.
    #
    # Two gems may declare the same executable, and a `bin/` entry may be a
    # hand-written script. `pristine` may only remove the launcher this gem
    # installed. The `.bat` carries no marker of its own (measured: `@ECHO OFF`
    # plus `@ruby.exe "%~dpn0" %*`), so it follows the un-suffixed stub's
    # verdict: it is removed only when this gem's own stub was found and
    # deleted. A missing stub proves nothing about the `.bat`, which may belong
    # to another gem, so `Missing` and `Foreign` leave it alone (task-412: the
    # missing-stub case used to delete it). `.bat` entries are skipped as scan
    # candidates for the same reason; they are handled as companions.
    private def remove_owned_launchers(name : String, version : String) : Nil
      bindir = File.join(@install_root, "bin")
      return unless Dir.exists?(bindir)
      Dir.children(bindir).each do |entry|
        # Windows filenames are case-insensitive; skip the companion launcher by
        # extension so it is never judged as a stub.
        next if entry.downcase.ends_with?(".bat")
        path = File.join(bindir, entry)
        # Directories (and other non-file entries) cannot be launchers.
        next unless File.file?(path)
        next unless bin_stub_ownership(path, name, version).owned?
        File.delete(path)
        bat = "#{path}.bat"
        File.delete(bat) if File.file?(bat)
      end
    end

    # Ownership verdict for the un-suffixed launcher in `bin/` (tasks 410/412).
    # RubyGems records the owning gem in every launcher it generates, inside the
    # activation call:
    #
    #   Gem.activate_and_load_bin_path('<name>', '<exe>', version)
    #   load Gem.activate_bin_path('<name>', '<exe>', version)   # older fallback
    #
    # Both forms were measured on a real install (RubyGems 4.0.16; the full stub
    # text is quoted in `docs/compat-evidence/2026-12-03.md` under `## task-410`).
    private enum BinStubOwnership
      # The launcher names this gem in its activation call: ours to delete.
      Owned
      # The launcher exists but names another gem, or has no RubyGems marker at
      # all (a hand-written script). Neither is ours to delete.
      Foreign
      # There is no un-suffixed launcher to read, so ownership cannot be proven.
      # Nothing in `bin/` is deleted, including the marker-less `.bat`.
      Missing
    end

    # The stub does not embed the installed version (`version = ">= 0.a"` is
    # reassigned from a `_x.y.z_` command-line prefix at run time), so *version*
    # is accepted for symmetry with the delete site and is deliberately not part
    # of the marker.
    private def bin_stub_ownership(path : String, name : String, version : String) : BinStubOwnership
      _ = version
      return BinStubOwnership::Missing unless File.file?(path)
      content = File.read(path)
      if content.includes?("activate_and_load_bin_path('#{name}'") ||
         content.includes?("activate_bin_path('#{name}'")
        BinStubOwnership::Owned
      else
        BinStubOwnership::Foreign
      end
    end

    # One gem unpacked into its private work directory, ready for the publish
    # half of the install transaction (task-409). `stage_install` produces it;
    # the bounded worker pool in `commands_install` runs those staging halves
    # concurrently and then calls `publish` in submission order.
    class StagedInstall
      getter name : String
      getter version : String
      getter platform : String?
      getter full_name : String
      getter package_file : String
      getter checksum : String?
      getter work : String
      getter gem_dir : String
      getter cache_dir : String
      getter spec_dir : String
      getter bin_dir : String
      getter spec_destination : String
      getter extensions : Array(String)
      # Metadata and executable names captured while staging; `publish_install`
      # uses them to describe the published artifact in the runtime manifest.
      getter plan : InstallPlan?
      getter executables : Array(String)

      def initialize(@installer : Installer, @name : String, @version : String,
                     @platform : String?, @full_name : String, @package_file : String,
                     @checksum : String?, @work : String, @gem_dir : String,
                     @cache_dir : String, @spec_dir : String, @bin_dir : String,
                     @spec_destination : String, @extensions : Array(String),
                     @plan : InstallPlan?, executables : Array(String))
        @executables = executables.dup
      end

      # Runs the ordered publish sequence (`Installer#publish_install`).
      def publish : Bool
        @installer.publish_install(self)
      end

      # Drops the staging directory of a gem that will never be published
      # (the worker pool aborts on the first failure).
      def discard : Nil
        FileUtils.rm_rf(@work)
      end
    end

    private def install_file(gem_file : String, name : String, version : String,
                             platform : String?, full_name : String,
                             checksum : String? = nil) : Bool
      publish_install(stage_install(gem_file, name, version, platform, full_name, checksum))
    end

    # Staging half of the install transaction: everything that can happen
    # before the ordered publish (cache copy, payload extraction, installed
    # specification, bin stubs). All writes stay inside the private work
    # directory, so several of these can run concurrently; a failure drops the
    # work directory and keeps the version-scoped cleanup contract.
    # `plan_override` is a fault-injection seam for the task-438 payload
    # consistency check: a spec hands over a plan captured before the gem's
    # payload was mutated, so the unpacker has something to disagree with.
    # Production callers leave it nil and the plan is built from the gem.
    # Rejects a plan built under an older schema instead of silently
    # reinterpreting its fields under the current one.
    def self.current_plan!(plan : InstallPlan) : InstallPlan
      if plan.stale_schema?
        raise Error.new("stale install plan schema #{plan.schema_version}; expected #{InstallPlan::SCHEMA_VERSION}")
      end
      plan
    end

    def stage_install(gem_file : String, name : String, version : String,
                      platform : String?, full_name : String,
                      checksum : String? = nil,
                      plan_override : InstallPlan? = nil,
                      static_seed : StaticGemspec::Seed? = nil) : StagedInstall
      plan_override = Installer.current_plan!(plan_override) if plan_override
      static_plan = Installer.static_plan_for(gem_file, checksum, static_seed)
      plan = plan_override || static_plan.plan
      @last_install_plan = plan
      metadata_yaml = static_plan.plan.try(&.metadata_yaml) if static_plan.status.static?

      # extraction root (temp, renamed per part at the end)
      work = File.join(@install_root, ".celerite-install-#{Process.pid}-#{rand(1 << 30)}")
      gem_dir = File.join(work, "gems", full_name)
      cache_dir = File.join(work, "cache")
      spec_dir = File.join(work, "specifications")
      bin_dir = File.join(work, "bin")

      executable_names = [] of String
      published_before = false

      begin
        # Create the staging tree inside the failure guard. `work` is a
        # dot-named directory directly under `@install_root`, so a failure
        # between the three `mkdir_p` calls (disk full/quota, EIO, an ACL that
        # lets `work/` exist but rejects a sibling) used to escape the rescue
        # below and leave `.celerite-install-*` behind — e.g. `cache/` created
        # and then `specifications/` failing. Every exception path from here on
        # reaches `FileUtils.rm_rf(work)`.
        Dir.mkdir_p(gem_dir)
        Dir.mkdir_p(cache_dir)
        Dir.mkdir_p(spec_dir)

        # A reinstall of an already published `full_name` overwrites (and
        # `clean_partial` deletes) `<root>/specifications/<full_name>.gemspec`
        # and `<root>/cache/<full_name>.gem`. Capture the pre-attempt bytes in
        # this attempt's private work directory first, so a later failure can
        # put them back instead of leaving `gems/` and `bin/` without a
        # specification/package (task-415). A fresh `full_name` snapshots
        # nothing and the restore is a no-op.
        published_before = snapshot_published_artifacts(work, full_name)

        final_gem_dir = File.join(@install_root, "gems", full_name)

        # cache copy + payload extraction
        FileUtils.cp(gem_file, File.join(cache_dir, "#{full_name}.gem"))
        extract_payload(gem_file, gem_dir, plan)

        # installed specification (Marshal, written by the Ruby bridge). When
        # the static parse produced a plan, hand its metadata YAML to the bridge
        # so it can skip re-reading the .gem; Fallback leaves metadata_yaml nil
        # and the bridge reads the package as before.
        spec_destination = File.join(spec_dir, "#{full_name}.gemspec")
        written = Bridge::WrittenSpec.from_json(
          @bridge.write_installed_spec(gem_file, spec_destination, gem_dir, metadata_yaml: metadata_yaml).to_json
        )
        executable_names = written.executables

        # executables: RubyGems-compatible wrappers generated by the bridge so
        # the bin tree matches the reference (app script + Windows .bat stub).
        # The wrapper resolves the gem through the installed specification at
        # run time, so it can be generated against the final gem path before the
        # publish step; a stub-writing failure therefore leaves no residue.
        unless executable_names.empty?
          Dir.mkdir_p(bin_dir)
          result = @bridge.generate_bin_stubs(gem_file, bin_dir, final_gem_dir, metadata_yaml: metadata_yaml)
          if result["error"]?
            raise Error.new("bin stub generation failed for #{full_name}: #{result["error"].as_s}")
          end
        end

        StagedInstall.new(self, name, version, platform, full_name, gem_file, checksum,
          work, gem_dir, cache_dir, spec_dir, bin_dir, spec_destination, written.extensions,
          plan, written.executables)
      rescue ex
        # Nothing was published yet: drop the staging directory and keep the
        # version-scoped cleanup contract. `keep_gem_dir` also keeps the gem
        # directory of an already published `full_name` (the staging half never
        # writes into `<root>/gems`), so restoring its spec/cache does not
        # describe a gem directory that cleanup just deleted. Afterwards the
        # pre-attempt spec/cache bytes are put back; a fresh `full_name` has no
        # snapshot and nothing is restored.
        clean_partial(name, full_name, plugin_snapshot: nil,
          keep_gem_dir: ex.is_a?(InstallError) || published_before)
        restore_published_artifacts(work, full_name)
        FileUtils.rm_rf(work)
        raise ex
      end
    end

    # Publish half of the install transaction: the ordered
    # gem-dir -> extensions -> plugins -> specification -> cache -> bin moves.
    # It always runs on one Fiber in submission order, so `jobs > 1` changes
    # only how the staging halves overlap, never the installed tree or the
    # order in which its parts become visible.
    def publish_install(staged : StagedInstall) : Bool
      name = staged.name
      version = staged.version
      full_name = staged.full_name
      gem_file = staged.package_file
      work = staged.work
      gem_dir = staged.gem_dir
      cache_dir = staged.cache_dir
      spec_dir = staged.spec_dir
      bin_dir = staged.bin_dir
      spec_destination = staged.spec_destination
      plugin_snapshot : Hash(String, String?)? = nil

      begin
        target_cache = File.join(@install_root, "cache")
        target_gems = File.join(@install_root, "gems")
        target_specs = File.join(@install_root, "specifications")
        target_bin = File.join(@install_root, "bin")
        final_gem_dir = File.join(target_gems, full_name)

        # Publish the version-scoped artifacts in reference order
        # (rubygems/installer.rb:289-293): build extensions -> generate_plugins ->
        # write_spec -> write_cache_file. Bin stubs are moved into place only
        # after all of the above, so a failure at any earlier point leaves the
        # installed `bin/` tree byte-for-byte untouched (an upgrade attempt that
        # fails must not touch the previously installed version's stubs).
        FileUtils.mkdir_p(target_cache)
        FileUtils.mkdir_p(target_gems)
        FileUtils.mkdir_p(target_specs)

        # Windows renames fail over existing directories; clear stale targets
        # from interrupted installs first.
        FileUtils.rm_rf(final_gem_dir)
        File.rename(gem_dir, final_gem_dir)

        # native extensions (Ruby toolchain via the bridge, architecture 搂2.1)
        unless staged.extensions.empty?
          extension_dir = Installer.extension_dir_for(@install_root, @ruby_abi, full_name, extension_platform)
          # Idempotent: a completed build (gem.build_complete marker) is
          # reusable; a stale/incomplete dir is cleared first so the bridge
          # build starts from an empty destination instead of raising
          # `File exists @ dir_s_mkdir` on retry.
          if Installer.extension_build_needed?(extension_dir)
            FileUtils.rm_rf(extension_dir)
            build_args = config_build_args(name)
            build_result = @bridge.build_extension(
              File.join(target_gems, full_name),
              extension_dir,
              name,
              gem_file,
              target_rbconfig,
              build_args,
              build_jobs,
              build_jobs_mode,
              metadata_yaml: staged.plan.try(&.metadata_yaml),
            )
            if build_result["error"]?
              raise InstallError.new(extension_failure_message(name, version, full_name, build_result))
            end
          end
        end

        # `plugins/<gem>_plugin.rb` is part of RubyGems' install step
        # (`installer.rb:475-488`); generate after the gem dir is published so
        # the generated `require_relative` points at the final `gems/` directory.
        # RubyGems writes plugins directly into `plugins/`, so they become visible
        # here; ordering them before spec/cache matches the reference publish tail.
        # Snapshot this gem's plugin files first: on failure only attempt-created
        # files are removed and overwritten ones are restored (see
        # `cleanup_plugins`), so an older version's plugin survives a failed
        # upgrade byte-for-byte.
        plugin_snapshot = snapshot_plugins(name)
        # Reuse the plan metadata the staging half already parsed (same YAML
        # handed to `write_installed_spec`/`generate_bin_stubs`), so the bridge
        # does not verify the `.gem` a second time; Fallback plans carry nil and
        # keep the package read.
        plugin_result = @bridge.generate_plugins(
          gem_file, @install_root, final_gem_dir, metadata_yaml: staged.plan.try(&.metadata_yaml)
        )
        if error = plugin_result["error"]?
          raise Error.new("plugin generation failed for #{full_name}: #{error.as_s}")
        end

        target_spec = File.join(target_specs, "#{full_name}.gemspec")
        File.delete(target_spec) if File.file?(target_spec)
        File.rename(spec_destination, target_spec)

        target_gem_file = File.join(target_cache, "#{full_name}.gem")
        File.delete(target_gem_file) if File.file?(target_gem_file)
        File.rename(File.join(cache_dir, "#{full_name}.gem"), target_gem_file)

        # Bin stubs are published last. They are the only artifact that shares a
        # path with a different version of the same gem (`bin/<exe>`), so moving
        # them last means an earlier failure never touches an installed version's
        # stubs; no post-hoc deletion/restore is needed. `publish_bin_stubs`
        # restores the targets it moved aside if the final move fails midway.
        publish_bin_stubs(bin_dir, target_bin, File.join(work, "bin-backup"))

        # The runtime manifest is the final publish step: it describes the
        # tree that is now fully in place, and any earlier failure never
        # reaches this call (so a failed install leaves no manifest). Writing
        # it last also keeps the ordered move sequence above untouched.
        write_runtime_manifest(staged)

        true
      rescue ex : InstallError
        # Native-extension failures keep the partially installed gem for
        # inspection (reference: "Gem files will remain installed in 鈥?for
        # inspection."); only the installed specification stays absent so
        # `installed?` remains false. Plugins were not generated yet at this
        # point (`plugin_snapshot` is nil), and `bin/` is never touched before
        # the final publish step, so neither can contain residue.
        clean_partial(name, full_name, plugin_snapshot: plugin_snapshot, keep_gem_dir: true)
        # An already published `full_name` loses its spec/cache in
        # `clean_partial`; put the pre-attempt bytes back (task-415).
        restore_published_artifacts(work, full_name)
        raise ex
      rescue ex
        # Failure cleanup: remove only the artifacts this attempt created.
        # gems/extensions/spec/cache are version-scoped by `full_name`; plugins
        # are cleaned against the pre-generation snapshot (see
        # `cleanup_plugins`); `bin/` is not cleaned at all because
        # `publish_bin_stubs` is the sole writer and rolls its own partial move
        # back before raising.
        clean_partial(name, full_name, plugin_snapshot: plugin_snapshot)
        # Same restore as the `InstallError` branch: a generic publish failure
        # must not erase the published spec/cache of an earlier `full_name`
        # install. The snapshot is empty for a fresh install.
        restore_published_artifacts(work, full_name)
        raise ex
      ensure
        FileUtils.rm_rf(work)
      end
    end

    # Writes the S1 runtime manifest (`RuntimeManifest`) for the gem this
    # publish just completed.
    #
    # task-417 makes the manifest cumulative: every publish upserts its gem by
    # `full_name` into the manifest that is already on disk instead of replacing
    # the whole file with a one-gem array. A multi-gem install therefore lists
    # every published gem, not only the last one. The read/validate/merge/write
    # pass runs under the install-root lock (`RuntimeManifest.with_file_lock`),
    # so concurrent installers on the same root cannot lose an entry.
    #
    # task-419 splits the "old file is unusable" answer in two: an entry whose
    # artifacts disappeared (or whose paths escape the root, or whose checksum
    # disagrees) is pruned on its own and reported as
    # `manifest_pruned: <full_name>: <reason>`, while a structurally damaged
    # file (bad JSON, unknown key, format/schema/runtime/digest mismatch) is
    # still discarded and rebuilt as a whole and reported as `manifest_rebuilt`.
    #
    # A fallback metadata parse leaves `plan` nil. That no longer skips the
    # manifest: the gem gets a minimal entry with
    # `metadata_source: "fallback"` whose `require_paths`/`bindir`/
    # `executables` are best effort from the specification the bridge just
    # wrote (`[]`/`"bin"` when even that fails); such an entry is deliberately
    # incomplete and S2 adapters must activate the gem through Ruby.
    #
    # This method passes no `lockfile_digest`: the per-gem publish runs before
    # `celerite install` has written the lockfile, so the command stamps the
    # final SHA-256 onto the manifest once the lock bytes exist (task-440). The
    # nil it passes here keeps any value already recorded instead of forcing a
    # whole-file rebuild.
    private def write_runtime_manifest(staged : StagedInstall) : Nil
      full_name = staged.full_name
      root = File.expand_path(@install_root)
      final_gem_dir = File.join(root, "gems", full_name)
      final_spec = File.join(root, "specifications", "#{full_name}.gemspec")
      extension_dir = Installer.extension_dir_for(root, @ruby_abi, full_name, extension_platform)
      has_extensions = !staged.extensions.empty?

      gem =
        if plan = staged.plan
          groups, autorequire = runtime_require_metadata(plan.name)
          planned_runtime_gem(staged, plan, final_gem_dir, final_spec, extension_dir, has_extensions,
            groups, autorequire)
        else
          # task-485: a fallback entry has no trustworthy dependency metadata
          # (the dynamic-gemspec parse failed), so it must never be selected by
          # `Bundler.require`; both fields stay empty rather than guessing.
          fallback_runtime_gem(staged, final_gem_dir, final_spec, extension_dir, has_extensions)
        end

      result = RuntimeManifest.publish(
        root, @ruby_abi, Gem::Platform.local.to_s,
        "celerite #{Celerite::VERSION}", gem
      )
      # No logger in this codebase (see cli/commands.cr); these stderr lines are
      # the observable signal, and stderr keeps the stdout protocol (install
      # progress) clean. Pruned entries are logged one per line and are not a
      # rebuild: every surviving entry of the old file is merged as usual.
      result.pruned.each do |entry|
        @manifest_log.puts "manifest_pruned: #{entry.full_name}: #{entry.reason}"
      end
      if reason = result.rebuilt_reason
        @manifest_log.puts "manifest_rebuilt: #{reason}"
      end
    end

    # task-485: manifest-side dependency metadata. Only a direct Gemfile
    # dependency carries its declared groups and `:require` option; everything
    # else (transitive gems, or an install driven without an evaluation) is
    # explicitly excluded from `Bundler.require`.
    private def runtime_require_metadata(name : String) : {Array(String), Array(String)?}
      dependency = @gemfile_dependencies.find { |candidate| candidate.name == name }
      return {[] of String, nil} unless dependency
      {dependency.groups, dependency.autorequire}
    end

    private def planned_runtime_gem(staged : StagedInstall, plan : InstallPlan,
                                    final_gem_dir : String, final_spec : String,
                                    extension_dir : String,
                                    has_extensions : Bool,
                                    groups : Array(String),
                                    autorequire : Array(String)?) : RuntimeManifest::RuntimeGem
      dependencies = plan.dependencies.map do |dependency|
        RuntimeManifest::RuntimeGem::Dependency.new(
          dependency.name, dependency.type, dependency.requirements
        )
      end

      RuntimeManifest::RuntimeGem.new(
        name: plan.name,
        version: plan.version,
        platform: plan.platform,
        full_name: staged.full_name,
        bindir: plan.bindir,
        gem_dir: relative_publish_path(final_gem_dir),
        spec_path: relative_publish_path(final_spec),
        build_complete: !has_extensions || File.file?(File.join(extension_dir, "gem.build_complete")),
        require_paths: plan.require_paths,
        extensions: staged.extensions,
        executables: staged.executables,
        dependencies: dependencies,
        checksum: staged.checksum || plan.checksum,
        original_platform: plan.original_platform,
        extension_dir: has_extensions ? relative_publish_path(extension_dir) : nil,
        metadata_source: "plan",
        groups: groups,
        autorequire: autorequire,
      )
    end

    # Entry for a gem whose metadata only the fallback parser could read
    # (`StagedInstall#plan` is nil). `name`/`version`/`platform`/`full_name`
    # come from the staged install; `require_paths`, `bindir`, and
    # `executables` are read back from the installed specification through the
    # bridge and fall back to `[]`/`"bin"` when that read fails. `extensions`
    # and `dependencies` stay unknown (`[]`), and `metadata_source: "fallback"`
    # marks the row as incomplete for S2 adapters.
    private def fallback_runtime_gem(staged : StagedInstall, final_gem_dir : String,
                                     final_spec : String, extension_dir : String,
                                     has_extensions : Bool) : RuntimeManifest::RuntimeGem
      platform = staged.platform || "ruby"
      bindir = "bin"
      require_paths = [] of String
      executables = staged.executables

      if spec = published_spec(final_spec)
        bindir = spec["bindir"]?.try(&.as_s?) || bindir
        platform = spec["platform"]?.try(&.as_s?) || platform
        require_paths = json_string_array(spec["require_paths"]?)
        executables = json_string_array(spec["executables"]?)
      end

      RuntimeManifest::RuntimeGem.new(
        name: staged.name,
        version: staged.version,
        platform: platform,
        full_name: staged.full_name,
        bindir: bindir,
        gem_dir: relative_publish_path(final_gem_dir),
        spec_path: relative_publish_path(final_spec),
        build_complete: !has_extensions || File.file?(File.join(extension_dir, "gem.build_complete")),
        require_paths: require_paths,
        extensions: staged.extensions,
        executables: executables,
        checksum: staged.checksum,
        extension_dir: has_extensions ? relative_publish_path(extension_dir) : nil,
        metadata_source: "fallback",
        groups: [] of String,
        autorequire: nil,
      )
    end

    # Best-effort read of the specification the bridge wrote during staging
    # (now published at `path`). A bridge/IO failure must not fail an install
    # that already published its artifacts: the entry is still written, just
    # without the fields this read would have filled in.
    private def published_spec(path : String) : JSON::Any?
      @bridge.load_installed_spec(path)
    rescue ex : Celerite::Bridge::BridgeError | IO::Error
      nil
    end

    private def json_string_array(value : JSON::Any?) : Array(String)
      return [] of String if value.nil?
      array = value.as_a?
      return [] of String if array.nil?
      array.compact_map(&.as_s?)
    end

    # Path of an already-published artifact relative to the install root, in
    # the manifest's forward-slash form.
    private def relative_publish_path(path : String) : String
      root = File.expand_path(@install_root)
      relative = Path[File.expand_path(path)].relative_to?(Path[root])
      relative.not_nil!.to_s.tr("\\", "/")
    end

    # Reference `installer/gem_installer.rb:44-57` + `parallel_installer.rb:198`:
    # "<exception class>: <message>\n  <backtrace frames>\n\n<failure message>\n\n<In Gemfile: tree>".
    # Paths inside the RubyGems message are normalized to forward slashes; the
    # backtrace is the real RubyGems build stack (not synthesized Bundler
    # frames), which is why the frames differ from the reference.
    private def extension_failure_message(name : String, version : String, full_name : String,
                                          build_result : JSON::Any) : String
      klass = build_result["error_class"]?.try(&.as_s?) || "Gem::Ext::BuildError"
      windows_gem_dir = File.join(@install_root, "gems", full_name)
      windows_extension_dir = Installer.extension_dir_for(@install_root, @ruby_abi, full_name, extension_platform)
      detail = build_result["error"].as_s
        .gsub(windows_gem_dir, windows_gem_dir.gsub('\\', "/"))
        .gsub(windows_extension_dir, windows_extension_dir.gsub('\\', "/"))
      backtrace = (build_result["backtrace"]?.try(&.as_a?) || [] of JSON::Any).map do |entry|
        entry.as_s.gsub('\\', "/")
      end
      String.build do |io|
        io << klass << ": " << detail
        # Reference always appends "\n" after the exception message
        # (`gem_installer.rb:45`), which yields a blank line when RubyGems'
        # message already ends with a newline.
        io << "\n"
        io << "  " << backtrace.join("\n  ") << "\n\n" unless backtrace.empty?
        io << "An error occurred while installing " << name << " (" << version << "), and Bundler cannot continue."
        io << "\n\n" << require_tree_for(name)
      end
    end

    # `installer/gem_installer.rb:44-49` + `parallel_installer.rb:198`: a
    # download failure is reported like any other `BundlerError` 鈥?class name,
    # message, the install failure line and the `In Gemfile:` tree. RubyGems'
    # Ruby backtrace cannot be reproduced, so it is omitted.
    def self.download_failure_message(name : String, version : String,
                                      error : Downloader::ForbiddenDownloadError,
                                      tree : Array(NamedTuple(name: String, version: String?))? = nil,
                                      gemfile_name : String = "Gemfile") : String
      String.build do |io|
        io << error.error_class_name << ": " << error.message << "\n\n"
        io << "An error occurred while installing " << name << " (" << version << "), and Bundler cannot continue."
        io << "\n\n" << self.failure_tree(name, tree, "Gemfile")
      end
    end

    # `parallel_installer.rb:256-275`: "In <Gemfile>:" then one indented line
    # per dependency level; non-leaf entries say what they were resolved to.
    def self.failure_tree(name : String, tree : Array(NamedTuple(name: String, version: String?))?,
                          gemfile_name : String) : String
      entries = tree || [{name: name, version: nil}]
      String.build do |io|
        io << "In " << gemfile_name << ":"
        entries.each_with_index do |entry, index|
          io << "\n" << "  " * (index + 1) << entry[:name]
          if index < entries.size - 1
            io << " was resolved to " << (entry[:version] || "") << ", which depends on"
          end
        end
      end
    end

    # `parallel_installer.rb:256-275`: `In Gemfile:` tree for this spec.
    private def require_tree_for(name : String) : String
      entries = dependency_tree.try(&.call(name)) || [{name: name, version: nil}]
      Installer.failure_tree(name, entries, gemfile_name)
    end

    # Failure cleanup: remove the artifacts a failed attempt may have published
    # for `full_name`, so the next install sees a clean slate. gems/extensions/
    # spec/cache are keyed by `full_name`; for a fresh name that is
    # version-scoped, but a reinstall of an already published name has the old
    # artifacts at those paths, so the caller snapshots spec/cache and the
    # extension tree first and restores them afterwards
    # (`snapshot_published_artifacts` / `restore_published_artifacts`,
    # task-415/task-418). `bin/` is deliberately not
    # touched here: stubs are the only shared-path artifact, and
    # `publish_bin_stubs` moves them into place only after everything else
    # succeeded. Plugins are shared by gem name, so they are cleaned against
    # the pre-generation snapshot: files that already existed are restored
    # byte-for-byte and never removed; only files this attempt created are
    # deleted. `installed?` stays semantics-only (spec+gems) — callers decide
    # what "clean enough" means for their failure mode.
    private def clean_partial(name : String, full_name : String,
                              plugin_snapshot : Hash(String, String?)? = nil,
                              keep_gem_dir : Bool = false) : Nil
      FileUtils.rm_rf(File.join(@install_root, "gems", full_name)) unless keep_gem_dir
      FileUtils.rm_rf(File.join(@install_root, extension_artifact_path(full_name)))
      spec_path = File.join(@install_root, "specifications", "#{full_name}.gemspec")
      File.delete(spec_path) if File.file?(spec_path)
      cache_path = File.join(@install_root, "cache", "#{full_name}.gem")
      File.delete(cache_path) if File.file?(cache_path)
      cleanup_plugins(name, plugin_snapshot) if plugin_snapshot
    end

    # Published artifacts of `full_name` that this attempt is about to
    # overwrite or delete. `clean_partial` deletes the spec/cache files and the
    # `extensions/<platform>/<abi>/<full_name>` tree unconditionally, and the
    # publish tail deletes the old files before renaming the new ones in, so a
    # failed reinstall used to leave `gems/` and `bin/` behind without a
    # specification or cache entry, and lose a completed extension build
    # (`gem.build_complete` plus the build tree) for good. Copies go into
    # `<work>/preserve/` (removed with the rest of the work directory). Returns
    # true when at least one published spec/cache existed, so the caller can
    # keep the matching gem directory too. Copy failures are swallowed: an
    # unreadable old artifact must not turn an install that would otherwise
    # succeed into a failure; a missing snapshot simply restores nothing.
    private def snapshot_published_artifacts(work : String, full_name : String) : Bool
      published = false
      published_artifact_paths(full_name).each do |relative|
        source = File.join(@install_root, relative)
        next unless File.file?(source)
        published = true
        begin
          destination = File.join(work, "preserve", relative)
          Dir.mkdir_p(File.dirname(destination))
          FileUtils.cp(source, destination)
        rescue
          # Best effort: see the method comment. The artifact is left in place
          # and the corresponding restore is skipped.
        end
      end
      extension_relative = extension_artifact_path(full_name)
      extension_source = File.join(@install_root, extension_relative)
      if File.directory?(extension_source)
        begin
          destination = File.join(work, "preserve", extension_relative)
          Dir.mkdir_p(File.dirname(destination))
          FileUtils.cp_r(extension_source, destination)
        rescue
          # Same best-effort rule: an unreadable tree restores nothing, but the
          # install that follows still runs.
        end
      end
      published
    end

    # Puts the pre-attempt spec/cache bytes and the
    # `extensions/<platform>/<abi>/<full_name>` tree back after
    # `clean_partial`. Only artifacts captured by
    # `snapshot_published_artifacts` are restored; a fresh `full_name` has no
    # snapshot, so this is a no-op.
    #
    # Everything is gated on `gems/<full_name>` still being a directory. The
    # generic publish branch removes the gem dir (the failed attempt's gem was
    # renamed into place and is then cleaned), so restoring the spec/cache
    # afterwards used to leave `specifications/<full_name>.gemspec` behind with
    # no `gems/<full_name>`: `installed?` is false while tools that scan
    # `specifications/` still list the version (a "ghost install", task-418).
    # With no gem dir there is nothing to activate, so neither the
    # specification nor the cache is restored; generic publish failure does not
    # promise the old version stays activatable, it only promises no ghost
    # entry. The extension tree follows the same rule. If the directory state
    # cannot be read, nothing is restored (conservative).
    private def restore_published_artifacts(work : String, full_name : String) : Nil
      return unless File.directory?(File.join(@install_root, "gems", full_name))
      published_artifact_paths(full_name).each do |relative|
        snapshot = File.join(work, "preserve", relative)
        next unless File.file?(snapshot)
        Dir.mkdir_p(File.dirname(File.join(@install_root, relative)))
        FileUtils.cp(snapshot, File.join(@install_root, relative))
      end
      extension_relative = extension_artifact_path(full_name)
      snapshot_extension = File.join(work, "preserve", extension_relative)
      return unless File.directory?(snapshot_extension)
      begin
        destination = File.join(@install_root, extension_relative)
        FileUtils.rm_rf(destination)
        Dir.mkdir_p(File.dirname(destination))
        FileUtils.cp_r(snapshot_extension, destination)
      rescue
        # Best effort: never let cleanup mask the original install failure.
      end
    end

    # The two files `clean_partial` deletes for every failed `full_name`.
    private def published_artifact_paths(full_name : String) : Array(String)
      ["specifications/#{full_name}.gemspec", "cache/#{full_name}.gem"]
    end

    # Version-scoped extension tree `clean_partial` deletes. Snapshot and
    # restore use the same platform/abi roots as `extension_dir_for`, so a
    # restored tree lands exactly where `build_extension` and
    # `extension_build_needed?` expect it.
    private def extension_artifact_path(full_name : String) : String
      File.join("extensions", extension_platform, @ruby_abi, full_name)
    end

    # Plugin files RubyGems treats as belonging to gem `name`
    # (`installer_uninstaller_utils.rb:24-25` globs `#{spec.name}` plus
    # `Gem.plugin_suffix_pattern` = `_plugin{,.rb,.so}`).
    private def plugin_paths(name : String) : Array(String)
      plugins_dir = File.join(@install_root, "plugins")
      {"", ".rb", ".so"}.map { |suffix| File.join(plugins_dir, "#{name}_plugin#{suffix}") }.to_a
    end

    # Contents of this gem's plugin files before `generate_plugins` runs. The
    # bridge writes plugins directly into `<install_root>/plugins`, so a failure
    # can leave a partially written file even when the write never completed. A
    # file that exists but cannot be read is recorded as `nil`: nothing may
    # overwrite or delete it, because its pre-attempt content is unknown.
    private def snapshot_plugins(name : String) : Hash(String, String?)
      snapshot = {} of String => String?
      plugin_paths(name).each do |path|
        next unless File.file?(path)
        begin
          snapshot[path] = File.read(path)
        rescue
          snapshot[path] = nil
        end
      end
      snapshot
    end

    # Failure cleanup for plugins, keyed on the pre-generation snapshot. A file
    # present before this attempt is restored byte-for-byte and never removed —
    # it belongs to a previously installed version, which a failed upgrade must
    # preserve. A file absent from the snapshot was created by this attempt and
    # is deleted so no half-written plugin remains.
    private def cleanup_plugins(name : String, snapshot : Hash(String, String?)) : Nil
      plugin_paths(name).each do |path|
        begin
          if snapshot.has_key?(path)
            original = snapshot[path]
            # Unreadable before the attempt: leave it alone rather than risk
            # destroying a version we cannot restore.
            next if original.nil?
            next if File.file?(path) && File.read(path) == original
            File.write(path, original)
          elsif File.file?(path)
            File.delete(path)
          end
        rescue
          # Best-effort: never let cleanup mask the original install failure.
        end
      end
    end

    # Move the generated bin stubs from the temp `source_dir` into
    # `<install_root>/bin`, which is the last publish step of a successful
    # install. Called only after gems/extensions/plugins/spec/cache are in place,
    # so a failure anywhere earlier leaves `bin/` untouched. If the move itself
    # fails midway, the stubs moved aside into `backup_dir` are restored before
    # the error propagates.
    private def publish_bin_stubs(source_dir : String, target_dir : String, backup_dir : String) : Nil
      return unless Dir.exists?(source_dir) && !Dir.empty?(source_dir)
      FileUtils.mkdir_p(target_dir)
      FileUtils.mkdir_p(backup_dir)
      moved = [] of String
      begin
        Dir.children(source_dir).each do |child|
          target = File.join(target_dir, child)
          backup = File.join(backup_dir, child)
          File.rename(target, backup) if File.file?(target)
          # Record the child before moving the new stub in: if that second
          # rename fails, the rollback below must still restore the backup.
          moved << child
          File.rename(File.join(source_dir, child), target)
        end
      rescue ex
        moved.reverse_each do |child|
          target = File.join(target_dir, child)
          backup = File.join(backup_dir, child)
          File.delete(target) if File.file?(target)
          File.rename(backup, target) if File.file?(backup)
        end
        raise ex
      end
    end

    # PATH/GIT source gems are not downloaded; the reference leaves the
    # source checkout in place and materializes only its executable stubs
    # in the bundle bin directory (pinned by `exec-loader`).
    # `glob` is the glob the source was resolved with (`source/path.rb:19`,
    # `source/git.rb:15`): the checkout must be searched exactly like the
    # resolution phase did, otherwise a custom `glob:` never matches here.
    # A source whose glob finds no gemspec is not an error: the reference
    # only materializes binstubs for a spec it already has and never
    # re-reads the checkout (`source/path/installer.rb:32`).
    def install_source_gem(name : String, version : String, platform : String?, source_dir : String,
                           glob : String? = nil) : Bool
      return true if @no_install
      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
      # A nil `glob` keeps the bridge's `SOURCE_DEFAULT_GLOB`
      # (`assets/bridge/server.rb:564` = `{,*,*/*}.gemspec`), the same default
      # `source/path.rb:14` and `resolution.cr:2386 DEFAULT_GLOB` use.
      info = begin
        Bridge::GemSpecInfo.from_json(@bridge.load_gemspec_dir(source_dir, glob, name).to_json)
      rescue Bridge::BridgeError
        return false
      end
      return false if info.executables.empty?

      target_bin = File.join(@install_root, "bin")
      Dir.mkdir_p(target_bin)
      bindir = info.bindir.empty? ? "bin" : info.bindir
      info.executables.each do |executable|
        source = File.join(source_dir, bindir, executable)
        next unless File.file?(source)
        stub_path = File.join(target_bin, executable)
        File.write(stub_path, rubygems_executable_stub(name, executable))
        File.chmod(stub_path, 0o755) unless windows?
        File.write("#{stub_path}.bat", rubygems_windows_stub) if windows?
      end
      true
    end

    private def windows? : Bool
      {% if flag?(:windows) %}
        true
      {% else %}
        false
      {% end %}
    end

    # RubyGems applies `tar_mode & ~umask` to extracted payload files
    # (package.rb:457-465). Crystal 1.22 has no `File.umask` reader, so read the
    # process umask through libc and restore it immediately; the window is two
    # syscalls and installs are single-threaded.
    private def payload_permissions(tar_mode : Int32) : Int32
      {% if flag?(:windows) %}
        0
      {% else %}
        mask = LibC.umask(0)
        LibC.umask(mask)
        (tar_mode & 0o7777) & ~mask.to_i32
      {% end %}
    end

    # Resolves a payload entry name inside *destination*, rejecting paths that
    # escape the extraction root. Exposed as a class method so the guard is
    # testable without a bridge-backed install. The rejection message is
    # unchanged from the previous inline check; only the containment test is
    # stricter.
    def self.payload_destination(destination : String, entry_name : String) : String
      root = File.expand_path(destination)
      destination_entry = File.expand_path(entry_name, destination)
      # A plain string prefix is not enough: a sibling like `<root>-evil/x`
      # also starts with `<root>`. Compare path components instead; on Windows
      # `Path#relative_to?` folds case and accepts both separators, and `..`
      # as the first component means the entry resolves outside the root.
      relative = Path[destination_entry].relative_to?(Path[root])
      if relative.nil? || relative.parts.first? == ".."
        raise Error.new("path traversal in gem payload: #{entry_name}")
      end
      # `Path#relative_to?` compares components case-insensitively on Windows
      # (stdlib path.cr:1014), so a case variant such as `../DEMO-1.0/x.rb` is
      # accepted against a `demo-1.0` root even though it expands to a sibling
      # directory. Re-check the already-normalized absolute path with a
      # case-sensitive string comparison and keep the component check above as
      # a second gate. `File::SEPARATOR` is `'/'` on every platform (stdlib
      # file.cr:63-64) while `File.expand_path` emits `\` on Windows, so accept
      # any native separator from `Path::SEPARATORS` instead of guessing one.
      separator_prefixed = Path::SEPARATORS.any? do |separator|
        prefix = root.ends_with?(separator) ? root : root + separator
        destination_entry.starts_with?(prefix)
      end
      unless destination_entry == root || separator_prefixed
        raise Error.new("path traversal in gem payload: #{entry_name}")
      end
      destination_entry
    end

    # Reads a decimal byte limit from *variable*. A missing, empty, unparseable
    # or negative value falls back to *fallback* instead of raising, so a typo
    # cannot brick every install; tests lower the effective limits through the
    # environment rather than materializing GiB-sized payloads. Public so
    # `spec/m9_payload_size_limit_spec.cr` can assert the fallback table
    # directly.
    def self.payload_limit(variable : String, fallback : Int64) : Int64
      raw = ENV[variable]?
      return fallback if raw.nil? || raw.empty?
      value = raw.to_i64?
      return fallback if value.nil? || value < 0
      value
    end

    # Extracts `data.tar.gz` from the .gem into destination.
    #
    # task-406 hardening: RubyGems bounds metadata/checksums/signatures but not
    # payload entries (see MAX_PAYLOAD_ENTRY_BYTES), so celerite additionally
    # caps the largest single entry and the running total of regular-file bytes.
    # Both comparisons are strict `>`: an entry exactly at the limit is
    # accepted. The limits are read once per extraction so one payload cannot
    # be judged against two different configurations.
    private def extract_payload(gem_file : String, destination : String,
                                plan : InstallPlan?) : Nil
      entry_limit = Installer.payload_limit(PAYLOAD_ENTRY_LIMIT_ENV, MAX_PAYLOAD_ENTRY_BYTES)
      total_limit = Installer.payload_limit(PAYLOAD_TOTAL_LIMIT_ENV, MAX_PAYLOAD_TOTAL_BYTES)
      total_written = 0_i64
      extracted = [] of InstallPlan::PayloadEntry
      File.open(gem_file, "rb") do |io|
        Tar.each_entry_streaming(io) do |entry, data|
          next unless entry.name == "data.tar.gz"
          payload = data.not_nil!
          Tar.each_gzip_entry_streaming(payload) do |file_entry, file_data|
            destination_entry = Installer.payload_destination(destination, file_entry.name)
            if file_entry.directory
              extracted << InstallPlan::PayloadEntry.new(
                file_entry.name, 0_i64, file_entry.mode, true)
              Dir.mkdir_p(destination_entry)
              next
            end
            # Check the declared size before touching the filesystem, so a
            # hostile header cannot make celerite create parent directories for
            # a payload it is about to refuse.
            if file_entry.size > entry_limit
              raise InstallError.new(
                "gem payload entry '#{file_entry.name}' is #{file_entry.size} bytes, " \
                "which exceeds the #{entry_limit}-byte per-entry limit (#{PAYLOAD_ENTRY_LIMIT_ENV})")
            end
            parent = File.dirname(destination_entry)
            Dir.mkdir_p(parent)
            written = 0_u64
            {% if flag?(:windows) %}
              # Windows chmod only maps the read-only bit
              # (crystal/system/win32/file.cr:224-249); keep the previous
              # creation semantics and do not pretend to set POSIX modes.
              File.open(destination_entry, "wb") do |target_io|
                written = IO.copy(file_data.not_nil!, target_io)
              end
            {% else %}
              perm = payload_permissions(file_entry.mode)
              # `perm:` only takes effect when the file is created. A target
              # left behind by an earlier install keeps its old mode, so
              # chmod after the copy (RubyGems does the same after writing).
              File.open(destination_entry, "wb", perm: perm) do |target_io|
                written = IO.copy(file_data.not_nil!, target_io)
              end
              File.chmod(destination_entry, perm)
            {% end %}
            # Accumulate actual bytes rather than declared sizes, so a header
            # that understates an entry still counts what reached the disk.
            # Directories returned above, so only regular files are counted.
            total_written += written.to_i64
            extracted << InstallPlan::PayloadEntry.new(
              file_entry.name, written.to_i64, file_entry.mode, false)
            if total_written > total_limit
              raise InstallError.new(
                "gem payload exceeds the total size limit: #{total_written} bytes written, " \
                "limit #{total_limit} bytes (#{PAYLOAD_TOTAL_LIMIT_ENV})")
            end
          end
          # task-438: the plan announced this payload before a byte was
          # written; the entry set and the byte total the extraction actually
          # produced must match it. A mismatch means the archive changed under
          # the install (or the plan is stale) and the staged tree is dropped
          # by the caller's failure cleanup.
          verify_payload!(plan, extracted, total_written)
          return
        end
      end
      raise Error.new("gem package has no data.tar.gz: #{gem_file}")
    end

    # task-438: verify that the extraction performed exactly the file
    # operations the plan announced. Entries are compared as a multiset of
    # (path, size, directory) and the regular-file bytes must add up to the
    # same total. `mode` is deliberately not compared: Windows has no POSIX
    # modes and `payload_permissions` folds in the process umask, so the
    # archive-declared mode and the on-disk mode legitimately differ. A nil
    # plan (static parsing fell back) keeps the pre-task-438 behaviour: the
    # bridge reports the gem.
    private def verify_payload!(plan : InstallPlan?,
                                extracted : Array(InstallPlan::PayloadEntry),
                                total_written : Int64) : Nil
      return unless plan

      planned = plan.payload_entries
      if planned.size != extracted.size
        raise payload_mismatch(
          "plan lists #{planned.size} payload entries, extraction wrote #{extracted.size}")
      end

      planned_total = 0_i64
      planned.each { |entry| planned_total += entry.size unless entry.directory }

      # Sort both sides by the same shape key so the message is deterministic;
      # duplicate paths still compare pairwise instead of collapsing.
      planned_sorted = planned.sort_by { |entry| {entry.path, entry.size, entry.directory ? 1 : 0} }
      extracted_sorted = extracted.sort_by { |entry| {entry.path, entry.size, entry.directory ? 1 : 0} }
      planned_sorted.each_with_index do |expected, index|
        actual = extracted_sorted[index]
        next if expected.path == actual.path && expected.size == actual.size &&
                expected.directory == actual.directory

        raise payload_mismatch(
          "entry #{index} is '#{expected.path}' (#{payload_entry_shape(expected)}) in the plan " \
          "but '#{actual.path}' (#{payload_entry_shape(actual)}) on disk")
      end

      if planned_total != total_written
        raise payload_mismatch(
          "plan declares #{planned_total} payload bytes, extraction wrote #{total_written}")
      end
    end

    private def payload_entry_shape(entry : InstallPlan::PayloadEntry) : String
      entry.directory ? "directory" : "file, #{entry.size} bytes"
    end

    private def payload_mismatch(detail : String) : InstallError
      InstallError.new("gem payload does not match the install plan: #{detail}")
    end

    # RubyGems-style executable wrapper used for PATH/GIT source gem binstubs.
    private def rubygems_executable_stub(name : String, executable : String) : String
      <<-STUB
      #! ruby
      #
      # This file was generated by RubyGems.
      #
      # The application '#{name}' is installed as part of a gem, and
      # this file is here to facilitate running it.
      #

      require 'rubygems'

      Gem.use_gemdeps

      version = ">= 0.a"

      str = ARGV.first
      if str
        str = str.b[/\\A_(.*)_\\z/, 1]
        if str and Gem::Version.correct?(str)
          version = str
          ARGV.shift
        end
      end

      if Gem.respond_to?(:activate_and_load_bin_path)
        Gem.activate_and_load_bin_path('#{name}', '#{executable}', version)
      else
        load Gem.activate_bin_path('#{name}', '#{executable}', version)
      end
      STUB
    end

    # RubyGems Windows batch stub (CRLF) for source gem executables.
    private def rubygems_windows_stub : String
      "@ECHO OFF\r\n@ruby.exe \"%~dpn0\" %*\r\n"
    end
  end
end
