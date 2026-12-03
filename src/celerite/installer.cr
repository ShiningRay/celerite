require "./tar"
require "./downloader"
require "./bridge/client"
require "./gem/platform"
require "./install_plan"
require "./static_gemspec"
require "./errors"
require "./install_error"
require "file_utils"
require "c/sys/stat"

module Celerite
  # Installs resolved gems into the bundle path with the reference tree
  # layout: `<path>/ruby/<abi>/{cache,gems,specifications,bin,extensions}`
  # (pinned observation from the reference oracle). Writes happen into
  # per-gem temp directories and are renamed into place atomically.
  class Installer
    getter install_root : String
    getter ruby_abi : String
    getter downloader : Downloader
    property config : Config?
    property target_rbconfig : String?
    # Dependency path (top-level dependency 鈫?failing gem) used by the
    # reference's `In Gemfile:` tree appended to install failures.
    property dependency_tree : Proc(String, Array(NamedTuple(name: String, version: String?)))? = nil
    property gemfile_name : String = "Gemfile"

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

    # `install_root` is the gem root: `<base>/ruby/<abi>`, or `Gem.dir` itself
    # for `path.system` (see InstallPaths.gem_root).
    def initialize(@install_root : String, @ruby_abi : String, @bridge : Bridge::Client,
                   @downloader : Downloader, progress : IO)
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
    # (pinned observation from the reference oracle).
    def self.extension_dir_for(install_root : String, ruby_abi : String, full_name : String) : String
      File.join(install_root, "extensions", Gem::Platform.local.to_s, ruby_abi, full_name)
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
        verified_checksum = checksum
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

      remove_installed(name, version, platform, package_file)
      install_file(package_file, name, version, platform, full_name, verified_checksum)
    end

    # Removes the installed artifacts for a gem before a pristine reinstall.
    def remove_installed(name : String, version : String, platform : String?, gem_file : String?) : Nil
      full_name = (platform.nil? || platform == "ruby") ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
      FileUtils.rm_rf(File.join(@install_root, "gems", full_name))
      FileUtils.rm_rf(File.join(@install_root, "extensions", Gem::Platform.local.to_s, @ruby_abi, full_name))
      spec_path = File.join(@install_root, "specifications", "#{full_name}.gemspec")
      File.delete(spec_path) if File.file?(spec_path)
      if gem_file && File.file?(gem_file)
        info = read_spec(gem_file)
        bindir = File.join(@install_root, "bin")
        info.executables.each do |executable|
          path = File.join(bindir, executable)
          File.delete(path) if File.file?(path)
          bat = File.join(bindir, "#{executable}.bat")
          File.delete(bat) if File.file?(bat)
        end
      end
    end

    private def install_file(gem_file : String, name : String, version : String,
                             platform : String?, full_name : String,
                             checksum : String? = nil) : Bool
      static_plan = StaticGemspec.from_gem(gem_file, checksum: checksum)
      @last_install_plan = static_plan.plan
      metadata_yaml = static_plan.plan.try(&.metadata_yaml) if static_plan.status.static?

      # extraction root (temp, renamed per part at the end)
      work = File.join(@install_root, ".celerite-install-#{Process.pid}-#{rand(1 << 30)}")
      gem_dir = File.join(work, "gems", full_name)
      cache_dir = File.join(work, "cache")
      spec_dir = File.join(work, "specifications")
      bin_dir = File.join(work, "bin")
      Dir.mkdir_p(gem_dir)
      Dir.mkdir_p(cache_dir)
      Dir.mkdir_p(spec_dir)

      executable_names = [] of String
      published_bin_stubs = [] of String
      published_plugins = false

      begin
        target_cache = File.join(@install_root, "cache")
        target_gems = File.join(@install_root, "gems")
        target_specs = File.join(@install_root, "specifications")
        target_bin = File.join(@install_root, "bin")
        final_gem_dir = File.join(target_gems, full_name)

        # cache copy + payload extraction
        FileUtils.cp(gem_file, File.join(cache_dir, "#{full_name}.gem"))
        extract_payload(gem_file, gem_dir)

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
          result = @bridge.generate_bin_stubs(gem_file, bin_dir, final_gem_dir)
          if result["error"]?
            raise Error.new("bin stub generation failed for #{full_name}: #{result["error"].as_s}")
          end
        end

        # Publish in reference order (rubygems/installer.rb:289-293):
        # build extensions -> generate_plugins -> write_spec -> write_cache_file.
        # Bin stubs are moved in before the specification and the cache, matching
        # RubyGems' generate_bin position (installer.rb:286) and guaranteeing no
        # executable is visible without its specification.
        FileUtils.mkdir_p(target_cache)
        FileUtils.mkdir_p(target_gems)
        FileUtils.mkdir_p(target_specs)

        # Windows renames fail over existing directories; clear stale targets
        # from interrupted installs first.
        FileUtils.rm_rf(final_gem_dir)
        File.rename(gem_dir, final_gem_dir)

        # native extensions (Ruby toolchain via the bridge, architecture 搂2.1)
        unless written.extensions.empty?
          extension_dir = Installer.extension_dir_for(@install_root, @ruby_abi, full_name)
          # Idempotent: a completed build (gem.build_complete marker) is
          # reusable; a stale/incomplete dir is cleared first so the bridge
          # build starts from an empty destination instead of raising
          # `File exists @ dir_s_mkdir` on retry.
          if Installer.extension_build_needed?(extension_dir)
            FileUtils.rm_rf(extension_dir)
            build_args = config_build_args(name)
            build_result = @bridge.build_extension(
              File.join(target_gems, full_name), extension_dir, name, gem_file, target_rbconfig, build_args, build_jobs, build_jobs_mode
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
        plugin_result = @bridge.generate_plugins(
          gem_file, @install_root, final_gem_dir
        )
        if error = plugin_result["error"]?
          raise Error.new("plugin generation failed for #{full_name}: #{error.as_s}")
        end
        published_plugins = true

        # Bin stubs depend on the installed gem dir being in place and are
        # published before the specification so no executable is visible without
        # its spec. The reference generates bin stubs even earlier
        # (generate_bin before build_extensions); generating into the temp dir
        # above preserves that failure-is-clean property while publish stays late.
        if Dir.exists?(bin_dir) && !Dir.empty?(bin_dir)
          FileUtils.mkdir_p(target_bin)
          Dir.children(bin_dir).each do |child|
            target = File.join(target_bin, child)
            File.delete(target) if File.file?(target)
            File.rename(File.join(bin_dir, child), target)
            published_bin_stubs << child
          end
        end

        target_spec = File.join(target_specs, "#{full_name}.gemspec")
        File.delete(target_spec) if File.file?(target_spec)
        File.rename(spec_destination, target_spec)

        # Cache is the reference's final publish step (write_cache_file) and the
        # last artifact a reader should observe. Publishing it last keeps a
        # mid-failure install from looking cache-complete.
        target_gem_file = File.join(target_cache, "#{full_name}.gem")
        File.delete(target_gem_file) if File.file?(target_gem_file)
        File.rename(File.join(cache_dir, "#{full_name}.gem"), target_gem_file)

        true
      rescue ex : InstallError
        # Native-extension failures keep the partially installed gem for
        # inspection (reference: "Gem files will remain installed in 鈥?for
        # inspection."); only the installed specification stays absent so
        # `installed?` remains false. Everything else published before the
        # failure (cache/bin/plugins/extensions) is residue and must be removed.
        clean_partial(name, full_name, executables: executable_names, keep_gem_dir: true)
        raise ex
      rescue ex
        # Failure cleanup: remove every published artifact. `published_bin_stubs`
        # and `published_plugins` distinguish "moved into @install_root" from
        # "still in the temp work dir", which the ensure block already removes.
        if !published_bin_stubs.empty? || published_plugins
          FileUtils.rm_rf(File.join(@install_root, "gems", full_name))
          FileUtils.rm_rf(File.join(@install_root, "extensions", Gem::Platform.local.to_s, @ruby_abi, full_name))
          spec_path = File.join(@install_root, "specifications", "#{full_name}.gemspec")
          File.delete(spec_path) if File.file?(spec_path)
          cache_path = File.join(@install_root, "cache", "#{full_name}.gem")
          File.delete(cache_path) if File.file?(cache_path)
          bindir = File.join(@install_root, "bin")
          published_bin_stubs.each do |stub|
            remove_installed_bin_stub(bindir, stub, name)
          end
          if published_plugins
            plugins_dir = File.join(@install_root, "plugins")
            {"", ".rb", ".so"}.each do |suffix|
              plugin = File.join(plugins_dir, "#{name}_plugin#{suffix}")
              File.delete(plugin) if File.file?(plugin)
            end
          end
        else
          clean_partial(name, full_name, executables: executable_names)
        end
        raise ex
      ensure
        FileUtils.rm_rf(work)
      end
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
      windows_extension_dir = Installer.extension_dir_for(@install_root, @ruby_abi, full_name)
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

    # Complete failure cleanup: remove any artifact that a partial install may
    # have published so the next install sees a clean slate. `installed?` stays
    # semantics-only (spec+gems) — callers decide what "clean enough" means for
    # their failure mode — but the on-disk residue is fully removed. Bin stubs
    # are deleted only for this gem's executables and only when the on-disk stub
    # still looks like the RubyGems wrapper for this gem, so a same-named
    # executable owned by another gem is not clobbered. Plugin files follow
    # RubyGems' `#{name}_plugin{,.rb,.so}` naming
    # (`installer_uninstaller_utils.rb`).
    private def clean_partial(name : String, full_name : String,
                              executables : Array(String) = [] of String,
                              keep_gem_dir : Bool = false) : Nil
      FileUtils.rm_rf(File.join(@install_root, "gems", full_name)) unless keep_gem_dir
      FileUtils.rm_rf(File.join(@install_root, "extensions", Gem::Platform.local.to_s, @ruby_abi, full_name))
      spec_path = File.join(@install_root, "specifications", "#{full_name}.gemspec")
      File.delete(spec_path) if File.file?(spec_path)
      cache_path = File.join(@install_root, "cache", "#{full_name}.gem")
      File.delete(cache_path) if File.file?(cache_path)
      unless executables.empty?
        bindir = File.join(@install_root, "bin")
        executables.each do |executable|
          remove_installed_bin_stub(bindir, executable, name)
        end
      end
      plugins_dir = File.join(@install_root, "plugins")
      {"", ".rb", ".so"}.each do |suffix|
        plugin = File.join(plugins_dir, "#{name}_plugin#{suffix}")
        File.delete(plugin) if File.file?(plugin)
      end
    end

    # Delete one installed bin stub only when it belongs to `name`. RubyGems app
    # scripts carry an "installed as part of a gem" header and a
    # Gem.activate_and_load_bin_path call naming the gem; Windows `.bat` stubs
    # are paired with the script and carry no gem marker, so they are only
    # removed when the script is removed (or was already absent and the script
    # path is being cleaned as a pair).
    private def remove_installed_bin_stub(bindir : String, executable : String, name : String) : Nil
      stub = File.join(bindir, executable)
      removed_script = false
      if File.file?(stub)
        begin
          content = File.read(stub)
          if bin_stub_owned_by?(content, name)
            File.delete(stub)
            removed_script = true
          end
        rescue
          # Never remove an unreadable same-named file on a best-effort cleanup.
        end
      else
        removed_script = true
      end
      return unless removed_script
      bat = "#{stub}.bat"
      File.delete(bat) if File.file?(bat)
    end

    private def bin_stub_owned_by?(content : String, name : String) : Bool
      content.includes?("Gem.activate_and_load_bin_path('#{name}',") ||
        content.includes?("Gem.activate_and_load_bin_path(\"#{name}\",") ||
        content.includes?("The application '#{name}' is installed as part of a gem") ||
        content.includes?("The application \"#{name}\" is installed as part of a gem")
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

    private def read_spec(gem_file : String) : Bridge::GemSpecInfo
      Bridge::GemSpecInfo.from_json(@bridge.read_gem_spec(gem_file).to_json)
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

    # Extracts `data.tar.gz` from the .gem into destination.
    private def extract_payload(gem_file : String, destination : String) : Nil
      File.open(gem_file, "rb") do |io|
        Tar.each_entry_streaming(io) do |entry, data|
          next unless entry.name == "data.tar.gz"
          payload = data.not_nil!
          Tar.each_gzip_entry_streaming(payload) do |file_entry, file_data|
            destination_entry = Installer.payload_destination(destination, file_entry.name)
            if file_entry.directory
              Dir.mkdir_p(destination_entry)
            else
              parent = File.dirname(destination_entry)
              Dir.mkdir_p(parent)
              {% if flag?(:windows) %}
                # Windows chmod only maps the read-only bit
                # (crystal/system/win32/file.cr:224-249); keep the previous
                # creation semantics and do not pretend to set POSIX modes.
                File.open(destination_entry, "wb") do |target_io|
                  IO.copy(file_data.not_nil!, target_io)
                end
              {% else %}
                perm = payload_permissions(file_entry.mode)
                # `perm:` only takes effect when the file is created. A target
                # left behind by an earlier install keeps its old mode, so
                # chmod after the copy (RubyGems does the same after writing).
                File.open(destination_entry, "wb", perm: perm) do |target_io|
                  IO.copy(file_data.not_nil!, target_io)
                end
                File.chmod(destination_entry, perm)
              {% end %}
            end
          end
          return
        end
      end
      raise Error.new("gem package has no data.tar.gz: #{gem_file}")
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
