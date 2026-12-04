require "./spec_helper"
require "../src/celerite/downloader"
require "../src/celerite/install_worker"
require "file_utils"
require "digest/sha256"
require "http/server"
require "json"

# task-409: bounded Fiber worker for the download/verify/extract stage.
#
# The pool runs the staging half of an install (download + verify + unpack +
# specification + bin stubs) on at most `jobs` Fibers and hands the results
# back in submission order; the ordered publish stays on one fiber. These specs
# pin the pool contract, the single-flight fan-out the pool relies on, and the
# end-to-end parity between `jobs = 1` and `jobs = 4` (installed tree bytes,
# stdout, exit code) plus one mid-batch failure.

private def m9w_tar_header(name : String, size : Int64) : Bytes
  header = Bytes.new(512)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  "0000644".to_slice.each_with_index { |byte, index| header[100 + index] = byte }
  size.to_s(8).rjust(11, '0').to_slice.each_with_index { |byte, index| header[124 + index] = byte }
  header[156] = '0'.ord.to_u8
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = 0x30_u8
  header[264] = 0x30_u8
  header[148, 8].fill(0x20_u8)
  checksum = 0_u64
  header.each { |byte| checksum += byte }
  checksum.to_s(8).rjust(6, '0').to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = 0x20_u8
  header
end

private def m9w_gzip(data : Bytes) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz.write(data) }
  bytes = io.to_slice
  # `Compress::Gzip::Writer` stamps the current time into the MTIME field, which
  # would make two fixture writes differ byte-wise; the field is not covered by
  # the CRC, so zeroing it keeps the synthetic `.gem` files reproducible.
  bytes[4, 4].fill(0_u8) if bytes.size >= 8
  bytes
end

private def m9w_metadata(name : String, version : String, executable : Bool) : String
  <<-YAML
  --- !ruby/object:Gem::Specification
  name: #{name}
  version: !ruby/object:Gem::Version
    version: #{version}
  platform: ruby
  original_platform: ""
  authors:
  - test
  bindir: bin
  cert_chain: []
  date: 2026-01-01 00:00:00.000000000 Z
  dependencies: []
  description: test gem
  email:
  executables:#{executable ? "\n  - #{name}-tool" : " []"}
  extensions: []
  extra_rdoc_files: []
  files:
  - lib/#{name}.rb
  - lib/rubygems_plugin.rb
  homepage: ""
  licenses: []
  metadata: {}
  rdoc_options: []
  require_paths:
  - lib
  required_ruby_version: !ruby/object:Gem::Requirement
    requirements:
    - - ">="
      - !ruby/object:Gem::Version
        version: '0'
  required_rubygems_version: !ruby/object:Gem::Requirement
    requirements:
    - - ">="
      - !ruby/object:Gem::Version
        version: '0'
  requirements: []
  rubygems_version: 3.5.0
  specification_version: 4
  summary: test gem
  test_files: []
  YAML
end

# Synthetic gem: valid metadata plus a small payload, optionally one executable
# and `payload_pad` bytes of padding in `lib/<name>.rb` (used to exceed the
# payload limit for exactly one gem of a batch).
private def m9w_write_gem(path : String, name : String, version : String = "1.0.0",
                          executable : Bool = false, payload_pad : Int32 = 0) : Nil
  entries = {
    "lib/#{name}.rb"         => "module #{name.capitalize}\nend\n" + ("#" * payload_pad),
    "lib/rubygems_plugin.rb" => "# plugin\n",
  }
  # `write_installed_spec` records the declared executables and the bridge
  # generates their stubs from the payload, so the executable must exist.
  entries["bin/#{name}-tool"] = "#!/usr/bin/env ruby\n" if executable

  data_tar_io = IO::Memory.new
  entries.each do |entry_name, content|
    payload = content.to_slice
    data_tar_io.write(m9w_tar_header(entry_name, payload.bytesize.to_i64))
    data_tar_io.write(payload)
    padding = (512 - (payload.bytesize % 512)) % 512
    data_tar_io.write(Bytes.new(padding)) if padding > 0
  end
  data_tar_io.write(Bytes.new(1024))

  metadata = m9w_gzip(m9w_metadata(name, version, executable).to_slice)
  data = m9w_gzip(data_tar_io.to_slice)

  File.open(path, "wb") do |io|
    [{"metadata.gz", metadata}, {"data.tar.gz", data}].each do |entry_name, content|
      io.write(m9w_tar_header(entry_name, content.bytesize.to_i64))
      io.write(content)
      padding = (512 - (content.bytesize % 512)) % 512
      io.write(Bytes.new(padding)) if padding > 0
    end
    io.write(Bytes.new(1024))
  end
end

# Relative path -> SHA-256 of the bytes, for a byte-for-byte tree comparison.
# Two details matter for the parity assertions:
# - the glob pattern uses forward slashes: `Dir.glob` treats a backslash as an
#   escape on Windows and silently matches nothing;
# - it passes `File::MatchOptions::All`: the default globbing skips dot-named
#   entries, so the digest could not see a leftover `.celerite-install-*`
#   staging directory or a hidden file inside the installed tree (task-413).
# The runtime manifest is excluded: its `generated_at` is wall clock time, so
# two identical runs can never produce the same bytes. The parity example
# compares manifests separately, with that one field removed (task-417).
private def m9w_tree_digest(root : String) : Hash(String, String)
  m9w_tree_digest(root, File::MatchOptions::All)
end

# Pre-task-413 form of `m9w_tree_digest`: same traversal, but with the default
# glob options. Kept only as the negative control for the hidden-entry example
# below — it is not a production comparison.
private def m9w_tree_digest_legacy(root : String) : Hash(String, String)
  m9w_tree_digest(root, nil)
end

private def m9w_tree_digest(root : String, options : File::MatchOptions?) : Hash(String, String)
  digest = {} of String => String
  return digest unless Dir.exists?(root)
  normalized = root.gsub('\\', "/")
  # Crystal's `Dir.glob` on Windows only expands `**` when the pattern uses
  # forward slashes, so the pattern is interpolated rather than `File.join`ed.
  pattern = "#{normalized}/**/*"
  paths = options ? Dir.glob(pattern, match: options) : Dir.glob(pattern)
  paths.sort.each do |path|
    next unless File.file?(path)
    next if File.basename(path) == ".celerite-runtime-manifest.json"
    relative = path[(normalized.size + 1)..].gsub('\\', "/")
    digest[relative] = Digest::SHA256.hexdigest(File.read(path))
  end
  digest
end

# Runs `install --local` for a 3-gem vendor/cache fixture with the pool bound
# taken from `jobs` (nil leaves the bound unset, i.e. the default of 1). The
# bound travels as `BUNDLE_JOBS`, which is the `config["jobs"]` source; the CLI
# `--jobs` switch is not wired into the config yet. `--local` keeps the spec off
# the network while still running the download/verify/unpack staging half of
# every gem through the pool.
private def m9w_run_install(dir : String, jobs : String?, beta_pad : Int32 = 0) : {Int32, String, String, Hash(String, String)}
  project = File.join(dir, "project")
  bundle = File.join(dir, "bundle")
  home = File.join(dir, "home")
  FileUtils.mkdir_p(File.join(project, "vendor", "cache"))
  FileUtils.mkdir_p(File.join(home, "appcfg"))
  index = File.expand_path("fixtures/gem-index", __DIR__)
  File.write(File.join(project, "Gemfile"),
    %(source "#{file_source_url(index)}"\ngem "alpha"\ngem "beta"\ngem "gamma"\n))

  m9w_write_gem(File.join(project, "vendor", "cache", "alpha-1.0.0.gem"), "alpha", executable: true)
  m9w_write_gem(File.join(project, "vendor", "cache", "beta-1.0.0.gem"), "beta", payload_pad: beta_pad)
  m9w_write_gem(File.join(project, "vendor", "cache", "gamma-1.0.0.gem"), "gamma")

  saved = {
    "HOME"                   => ENV["HOME"]?,
    "USERPROFILE"            => ENV["USERPROFILE"]?,
    "BUNDLE_PATH"            => ENV["BUNDLE_PATH"]?,
    "BUNDLE_APP_CONFIG"      => ENV["BUNDLE_APP_CONFIG"]?,
    "GEM_HOME"               => ENV["GEM_HOME"]?,
    "GEM_PATH"               => ENV["GEM_PATH"]?,
    "CELERITE_BRIDGE_SERVER" => ENV["CELERITE_BRIDGE_SERVER"]?,
    "BUNDLE_JOBS"            => ENV["BUNDLE_JOBS"]?,
  }
  ENV["HOME"] = home
  ENV["USERPROFILE"] = home
  ENV["BUNDLE_PATH"] = bundle
  ENV["BUNDLE_APP_CONFIG"] = File.join(home, "appcfg")
  ENV["GEM_HOME"] = File.join(home, "gems")
  ENV["GEM_PATH"] = File.join(home, "gems")
  ENV["CELERITE_BRIDGE_SERVER"] = File.expand_path("../assets/bridge/server.rb", __DIR__)
  jobs ? (ENV["BUNDLE_JOBS"] = jobs) : ENV.delete("BUNDLE_JOBS")
  begin
    code, stdout_text, stderr_text = Dir.cd(project) { run_cli(["install", "--local"]) }
    # With `BUNDLE_PATH` set, celerite installs under `<bundle>/ruby/<abi>`
    # exactly like Bundler; the digest root is therefore the bundle directory.
    install_root = bundle
    digest = m9w_tree_digest(install_root)
    top = Dir.exists?(install_root) ? Dir.children(install_root).inspect : "missing-dir"
    m9w_diag("--- jobs=#{jobs.inspect} dir=#{dir} root=#{install_root} top=#{top} code=#{code}\n#{stdout_text}\n#{stderr_text}\ntree=#{digest.to_a.sort.map { |path, hash| "#{path}=#{hash}" }.join(";")}")
    {code, stdout_text, stderr_text, digest}
  ensure
    saved.each do |key, value|
      value ? (ENV[key] = value) : ENV.delete(key)
    end
  end
end

# Appends one diagnostic record; enabled with `M9W_DEBUG=1` so a failing parity
# run can be inspected without recompiling the spec.
private def m9w_diag(message : String) : Nil
  return unless ENV["M9W_DEBUG"]?
  File.open(File.join(Dir.tempdir, "m9w-run.log"), "a") do |io|
    io.puts message
  end
end

# Drops everything an install run wrote, so the next run starts from the same
# absolute paths (installed Marshal specifications embed them).
private def m9w_reset_state(dir : String) : Nil
  FileUtils.rm_rf(File.join(dir, "bundle"))
  FileUtils.rm_rf(File.join(dir, "home", "gems"))
  FileUtils.rm_f(File.join(dir, "project", "Gemfile.lock"))
  FileUtils.rm_rf(File.join(dir, "project", ".bundle"))
  FileUtils.rm_rf(File.join(dir, "home", "appcfg"))
end

# The manifest written by `celerite install` for the 3-gem fixture. Its name
# and location are fixed by `RuntimeManifest`; the ABI directory comes from the
# Ruby that ran the bridge, so it is discovered by glob.
private def m9w_manifest(dir : String) : String
  # Forward slashes: `Dir.glob` treats a backslash as an escape on Windows and
  # matches nothing, and the ABI directory comes from the Ruby that ran the
  # bridge, so it is discovered by glob instead of being hardcoded.
  pattern = "#{dir.gsub('\\', "/")}/bundle/ruby/*/.celerite-runtime-manifest.json"
  paths = Dir.glob(pattern)
  raise "expected exactly one runtime manifest, got #{paths.inspect}" unless paths.size == 1
  File.read(paths.first)
end

# Normalizes a manifest for the cross-run comparison: everything except
# `generated_at` must match, because that field is wall clock time.
private def m9w_manifest_without_generated_at(source : String) : String
  parsed = JSON.parse(source).as_h
  parsed.delete("generated_at")
  parsed.to_json
end

describe "task-409 bounded install worker" do
  describe Celerite::InstallWorker do
    it "runs sequentially and in submission order with a bound of 1" do
      order = [] of Int32
      worker = Celerite::InstallWorker.new(1)
      outcome = worker.run([0, 1, 2]) do |item|
        order << item
        item * 2
      end
      order.should eq([0, 1, 2])
      outcome.results.should eq([0, 2, 4])
      outcome.error.should be_nil
    end

    it "returns results in submission order when workers finish out of order" do
      worker = Celerite::InstallWorker.new(4)
      outcome = worker.run([30, 20, 10]) do |delay|
        # The first submitted job finishes last: a pool that collected
        # completion order would return [10, 20, 30].
        sleep(delay.milliseconds)
        delay
      end
      outcome.results.should eq([30, 20, 10])
      outcome.error.should be_nil
    end

    it "stops after the first failure and reports it with the results so far" do
      worker = Celerite::InstallWorker.new(4)
      outcome = worker.run([0, 1, 2, 3]) do |item|
        sleep 5.milliseconds
        raise "boom at #{item}" if item == 1
        item
      end
      outcome.results.should eq([0])
      error = outcome.error
      error.should_not be_nil
      error.not_nil!.message.should eq("boom at 1")
    end

    it "reports the in-flight result that completes after a sibling failed" do
      # task-411: item 1 fails early while item 2 is still staging. The pool
      # must hand item 2's result to the caller even though the publishable
      # prefix stops at item 0, otherwise item 2's staging directory leaks.
      worker = Celerite::InstallWorker.new(3)
      outcome = worker.run([0, 1, 2]) do |item|
        if item == 1
          sleep 5.milliseconds
          raise "boom at 1"
        end
        sleep 60.milliseconds if item == 2
        item
      end
      outcome.results.should eq([0])
      outcome.produced.should eq([0, 2])
      outcome.error.not_nil!.message.should eq("boom at 1")
    end
  end

  describe "single-flight fan-out" do
    it "hands one in-flight download to every waiting fiber" do
      dir = File.tempname("m9w-singleflight", "spec")
      Dir.mkdir_p(File.join(dir, "cache"))
      begin
        gem_bytes = "single-flight gem bytes".to_slice
        checksum = Digest::SHA256.hexdigest(gem_bytes)
        requests = 0
        server = HTTP::Server.new do |context|
          requests += 1
          # Stay in flight long enough for the second fiber to join as a waiter.
          sleep 100.milliseconds
          context.response.content_type = "application/octet-stream"
          context.response.write(gem_bytes)
        end
        address = server.bind_tcp("127.0.0.1", 0)
        spawn { server.listen }
        begin
          downloader = Celerite::Downloader.new("http://127.0.0.1:#{address.port}", File.join(dir, "cache"), 0)
          results = Channel(Tuple(String, String?)).new(2)
          2.times do
            spawn { results.send(downloader.fetch_with_checksum("probe", "1.0.0", nil, checksum)) }
          end
          received = [] of Tuple(String, String?)
          2.times do
            select
            when value = results.receive
              received << value
            when timeout(5.seconds)
              fail "single-flight waiter blocked: #{received.size} of 2 fibers received a result"
            end
          end
          # Both waiters observe the owner's result and the artifact was
          # downloaded exactly once.
          received[0].should eq(received[1])
          received[0][1].should eq(checksum)
          requests.should eq(1)
        ensure
          server.close
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "pool bound" do
    it "reads the bound from config[\"jobs\"] and defaults to nil (i.e. 1)" do
      dir = File.tempname("m9w-config", "spec")
      saved = ENV["BUNDLE_JOBS"]?
      begin
        ENV.delete("BUNDLE_JOBS")
        Celerite::Config.new(File.join(dir, "project"))["jobs"].should be_nil
        ENV["BUNDLE_JOBS"] = "4"
        Celerite::Config.new(File.join(dir, "project"))["jobs"].should eq(4)
      ensure
        saved ? (ENV["BUNDLE_JOBS"] = saved) : ENV.delete("BUNDLE_JOBS")
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "staging work dir" do
    it "leaves no .celerite-install-* when the work-dir mkdir fails part-way" do
      # Windows-only: ':' is invalid in a file name, so the last `mkdir_p`
      # component fails *after* `work/` and `work/gems/` were created. That is
      # the residual window task-413 closed: the three mkdir calls used to sit
      # before the `begin`, so the exception skipped the rescue and left the
      # dot-named staging directory behind.
      pending! "invalid Windows file name is not portable" unless {{ flag?(:windows) }}
      pending! "ruby not available" unless ruby_available?
      dir = File.tempname("m9w-mkdir", "spec")
      Dir.mkdir_p(dir)
      install_root = File.join(dir, "install")
      gem_file = File.join(dir, "alpha-1.0.0.gem")
      m9w_write_gem(gem_file, "alpha")
      begin
        error = nil
        client = Celerite::Bridge::Client.new(
          server_path: File.expand_path("../assets/bridge/server.rb", __DIR__))
        begin
          installer = Celerite::Installer.new(install_root, "4.0.0", client,
            Celerite::Downloader.new("https://example.test", File.join(dir, "downloads")), IO::Memory.new)
          begin
            installer.stage_install(gem_file, "alpha", "1.0.0", "ruby", "alpha:1.0.0")
          rescue ex
            error = ex
          end
        ensure
          client.close
        end
        error.should_not be_nil
        # The guard removed the whole tree, including `gems/` created before
        # the invalid component failed.
        pattern = "#{install_root.gsub('\\', "/")}/**/.celerite-install-*"
        Dir.glob(pattern, match: File::MatchOptions::All).should be_empty
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "CLI parity" do
    it "installs the same tree, stdout and exit code with jobs 1 and jobs 4" do
      pending! "ruby not available" unless ruby_available?
      dir = File.tempname("m9w-parity", "spec")
      Dir.mkdir_p(dir)
      begin
        serial_code, serial_out, serial_err, serial_tree = m9w_run_install(dir, nil)
        serial_manifest = m9w_manifest(dir)
        serial_code.should eq(0)
        serial_tree.keys.any? { |path| path.includes?("gems/alpha-1.0.0/") }.should be_true
        serial_tree.keys.any? { |path| path.ends_with?("/bin/alpha-tool") }.should be_true
        serial_tree.keys.any? { |path| path.includes?("/specifications/") }.should be_true
        serial_tree.keys.any? { |path| path.includes?("/cache/") }.should be_true
        serial_tree.keys.any? { |path| path.includes?("/plugins/") }.should be_true

        m9w_reset_state(dir)

        pool_code, pool_out, pool_err, pool_tree = m9w_run_install(dir, "4")
        pool_manifest = m9w_manifest(dir)
        pool_code.should eq(serial_code)
        pool_err.should eq(serial_err)
        pool_out.should eq(serial_out)
        pool_tree.should eq(serial_tree)

        # task-417: the manifest is the one published file whose bytes vary per
        # run (`generated_at`). Everything else must match, and the manifest
        # must list every gem the batch published - the accumulation proof.
        m9w_manifest_without_generated_at(pool_manifest).should eq(
          m9w_manifest_without_generated_at(serial_manifest)
        )
        serial_json = JSON.parse(serial_manifest).as_h
        generated_at = serial_json["generated_at"].as_s
        generated_at.should match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/)
        Time.parse_utc(generated_at, "%Y-%m-%dT%H:%M:%SZ").should be_a(Time)
        serial_json["gems"].as_a.map { |gem| gem.as_h["full_name"].as_s }.should eq(
          ["alpha-1.0.0", "beta-1.0.0", "gamma-1.0.0"]
        )
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "reports the same failure for jobs 1 and jobs 4 and leaves no half-product" do
      pending! "ruby not available" unless ruby_available?
      dir = File.tempname("m9w-failure", "spec")
      Dir.mkdir_p(dir)
      # Only beta's payload entry exceeds the limit, so the second gem of the
      # batch is the one that fails verification no matter which fiber picks it.
      previous_limit = ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"]?
      ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = "100"
      begin
        serial_code, serial_out, serial_err, serial_tree = m9w_run_install(dir, nil, beta_pad: 4096)
        m9w_reset_state(dir)
        pool_code, pool_out, pool_err, pool_tree = m9w_run_install(dir, "4", beta_pad: 4096)

        serial_code.should_not eq(0)
        pool_code.should eq(serial_code)
        pool_err.should eq(serial_err)
        pool_err.should contain "payload entry 'lib/beta.rb'"
        pool_out.should eq(serial_out)
        # Nothing was published for alpha or gamma: every staged work directory
        # (including the ones still in flight when beta failed) was discarded and
        # the batch stopped.
        serial_tree.should be_empty
        pool_tree.should be_empty
        residue_glob = "#{dir.gsub('\\', "/")}/**/.celerite-install-*"
        # `Dir.glob` skips dot directories by default (Crystal 1.22.1), which
        # made this assertion vacuous: the staging directories are dot-named.
        # `match: File::MatchOptions::All` actually sees them.
        Dir.glob(residue_glob, match: File::MatchOptions::All).should be_empty
      ensure
        previous_limit ? (ENV["CELERITE_MAX_PAYLOAD_ENTRY_BYTES"] = previous_limit) : ENV.delete("CELERITE_MAX_PAYLOAD_ENTRY_BYTES")
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "residue detection" do
    it "sees dot-named staging directories, so residue assertions are not vacuous" do
      dir = File.tempname("m9w-residue", "spec")
      staging = File.join(dir, "bundle", "ruby", "4.0.0", ".celerite-install-123-456")
      Dir.mkdir_p(staging)
      begin
        pattern = "#{dir.gsub('\\', "/")}/**/.celerite-install-*"
        # Crystal 1.22.1's default globbing hides dot directories, which is what
        # made the task-409 failure-injection assertion pass vacuously (task-411).
        Dir.glob(pattern).should be_empty
        found = Dir.glob(pattern, match: File::MatchOptions::All)
        found.size.should eq(1)
        File.basename(found.first).should eq(".celerite-install-123-456")
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "tree digest" do
    it "sees dotfiles and dot directories, so parity digests are not blind" do
      dir = File.tempname("m9w-digest", "spec")
      gem_dir = File.join(dir, "gems", "alpha-1.0.0")
      FileUtils.mkdir_p(File.join(gem_dir, "lib"))
      FileUtils.mkdir_p(File.join(gem_dir, ".celerite-install-123-456"))
      begin
        File.write(File.join(gem_dir, "lib", "alpha.rb"), "module Alpha\nend\n")
        File.write(File.join(gem_dir, ".hidden"), "hidden\n")
        File.write(File.join(gem_dir, ".celerite-install-123-456", "residue.rb"), "residue\n")

        # task-409's digest used the default glob options, so a parity run that
        # left the dot-named staging tree (or any hidden payload file) behind
        # still compared equal. The legacy helper pins that blind spot down.
        m9w_tree_digest_legacy(dir).keys.sort.should eq([
          "gems/alpha-1.0.0/lib/alpha.rb",
        ])

        # task-413: `m9w_tree_digest` reports the hidden entries too, so
        # "trees equal" and "tree empty" claims cover them.
        m9w_tree_digest(dir).keys.sort.should eq([
          "gems/alpha-1.0.0/.celerite-install-123-456/residue.rb",
          "gems/alpha-1.0.0/.hidden",
          "gems/alpha-1.0.0/lib/alpha.rb",
        ])
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
