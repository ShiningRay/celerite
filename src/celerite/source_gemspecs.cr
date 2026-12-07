require "digest/sha256"
require "json"
require "./eval_fingerprint"

module Celerite
  # Path-source gemspec candidates recorded by the bridge (roadmap L93, slice A
  # of B2: collection and verification only).
  #
  # `verify["sources"]` describes every `gem "x", path:` source the evaluation
  # saw: the bridge's expansion of the source root with its effective glob, and
  # the sha256 of each candidate. It is deliberately *not* part of the
  # `celerite-eval-v1` text. The Gemfile evaluation never reads a path source, so
  # a candidate cannot change the evaluation itself, only whether a cached one
  # may be reused; keeping it out of the text keeps every project's fingerprint
  # byte-identical to the pre-slice one (a GEM-only project must not move).
  #
  # This side re-expands each recorded root before a cached evaluation is used,
  # and refuses glob shapes whose Ruby semantics it cannot reproduce:
  #
  # * `{,*,*/*}.gemspec` and `{,*}.gemspec` are supported. They are the shapes
  #   Bundler hands a path source (`DEFAULT_GLOB`, `bundler/source/path.rb:14`).
  #   The expansion is a conservative superset: it walks `Dir.children` at one
  #   and two levels (including dot-directories) and accepts any literal
  #   `.gemspec` candidate name the filter admits, so it may surface candidates
  #   the bridge would not enumerate; that can only produce extra misses, never
  #   a stale reuse. Platform case rules follow the filter (Windows folds,
  #   POSIX does not).
  # * any other glob (a user-supplied `:glob`, or a lock written by another
  #   Bundler version) is `source_gemspec:unsupported:<glob>`. That is an
  #   ordinary cache miss, never a `Broken` entry: the evaluation is re-run
  #   instead of being answered from a candidate set this side guessed.
  #
  # Every reason this module reports starts with `source_gemspec:`, which
  # `EvalFingerprint.broken_reason?` does not classify as corrupt. An unreadable
  # candidate therefore invalidates a reuse decision without failing a command.
  module SourceGemspecs
    # Same caps as the bridge (`SOURCE_GEMSPECS_MAX_ENTRIES` /
    # `SOURCE_GEMSPECS_MAX_TOTAL`): a source over the cap claims no candidate at
    # all, so it can only be a miss.
    MAX_ENTRIES       =  256
    MAX_TOTAL_ENTRIES = 1024

    record Entry, path : String, sha256 : String

    record Record, root : String, glob : String, state : String, entries : Array(Entry)

    # `verify["sources"]`, or `nil` when the section is absent or malformed.
    # A fingerprint written before this slice, or by something that does not
    # record sources, is a miss (`record:source_gemspecs`), never a hit.
    def self.parse(verify : JSON::Any) : Array(Record)?
      list = verify["sources"]?.try(&.as_a?)
      return nil if list.nil?

      records = [] of Record
      list.each do |source|
        root = source["root"]?.try(&.as_s?)
        glob = source["glob"]?.try(&.as_s?)
        state = source["state"]?.try(&.as_s?)
        next if root.nil? || glob.nil? || state.nil?

        entries = [] of Entry
        if raw_entries = source["entries"]?.try(&.as_a?)
          raw_entries.each do |entry|
            path = entry["path"]?.try(&.as_s?)
            sha256 = entry["sha256"]?.try(&.as_s?)
            next if path.nil? || sha256.nil?

            entries << Entry.new(path: path, sha256: sha256)
          end
        end
        records << Record.new(root: root, glob: glob, state: state, entries: entries)
      end
      records
    end

    # Canonical digest of the recorded sources: it changes when a candidate
    # appears, disappears or changes content, and when a source is added,
    # removed or re-pointed at another glob. It lives outside the evaluation
    # text on purpose; callers compare it instead of re-running the resolution.
    def self.digest(records : Array(Record)) : String
      text = records.map do |record|
        lines = ["source\t#{record.state}\t#{record.glob}\t#{record.root}"]
        record.entries.each { |entry| lines << "#{entry.path}\t#{entry.sha256}" }
        lines.join('\n')
      end.join("\n\n")
      Digest::SHA256.hexdigest(text)
    end

    def self.digest(verify : JSON::Any) : String?
      records = parse(verify)
      digest(records) if records
    end

    # Expands `root` with `glob` as a conservative superset of the bridge's
    # candidate walk and hashes every candidate it surfaces (extra candidates can
    # only force a miss, never a stale reuse). `nil` means this side does not
    # reproduce that glob shape.
    def self.record(root : String, glob : String) : Record?
      names = expand(root, glob)
      return nil if names.nil?

      normalized = normalize(root)
      # The bridge claims no candidate at all once a source is over the cap; a
      # truncated record cannot match anything, so it can only be a miss.
      truncated = names.size > MAX_ENTRIES
      entries = [] of Entry
      unless truncated
        names.each do |name|
          path = normalize(File.join(normalized, name))
          entries << Entry.new(path: path, sha256: file_sha256(path))
        end
      end
      Record.new(
        root: normalized,
        glob: glob,
        state: truncated ? "truncated" : "ok",
        entries: entries,
      )
    end

    # Candidate names (relative to `root`, '/'-separated) selected by a
    # supported glob, sorted so the digest is stable. `nil` = unsupported.
    def self.expand(root : String, glob : String) : Array(String)?
      names = case glob
              when "{,*}.gemspec"
                names_in(root)
              when "{,*,*/*}.gemspec"
                result = names_in(root)
                Dir.children(root).sort.each do |child|
                  directory = File.join(root, child)
                  next unless File.directory?(directory)

                  names_in(directory).each { |name| result << "#{child}/#{name}" }
                end
                result
              else
                return nil
              end
      names.sort
    end

    # Normalizes an absolute or bridge-recorded path the way the bridge does:
    # `File.expand_path` with forward slashes. Case is deliberately *not*
    # folded: the recorded spelling is the filesystem's own.
    def self.normalize(path : String) : String
      File.expand_path(path).tr("\\", "/")
    end

    # `-` for a file the process cannot read, exactly like the bridge's
    # `sha256` column; the verifier turns that into a miss.
    def self.file_sha256(path : String) : String
      Digest::SHA256.hexdigest(File.read(path))
    rescue
      "-"
    end

    private def self.names_in(directory : String) : Array(String)
      Dir.children(directory)
        .select { |name| EvalFingerprint.gemspec_candidate_name?(name) }
        .select { |name| File.file?(File.join(directory, name)) }
        .sort
    end
  end
end
