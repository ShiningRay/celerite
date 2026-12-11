require "../celerite"
require "./errors"
require "./gem/platform"
require "./lockfile/parser"
require "./definition"
require "./cli/commands"
require "./cli/gemfile_warnings"

module Celerite
  module Commands
    # Installed-spec discovery is cached in process-global class variables.
    # A command that runs without a bridge (or with a different environment)
    # can cache an empty system-gem directory list; a later command in the
    # same process must not inherit it. CLI.run resets these alongside the
    # other per-invocation caches.
    def self.reset_environment_caches : Nil
      @@system_gem_search_dirs = nil
      @@system_gem_search_signature = nil
      @@installed_index = nil
      @@installed_index_signature = nil
    end
  end
end

module Celerite
  module CLI
    # Friendly-errors semantics (pinned contract: `Bundler.with_friendly_errors`):
    # BundlerError subclasses exit with their status_code; Thor::Error with 15;
    # wrap-worthy messages are word-wrapped at the terminal width (80 for
    # non-TTY, THOR_COLUMNS override).
    module ExitCode
      SUCCESS = 0
    end

    DEFAULT_TERMINAL_WIDTH = 80

    # A bare `bundle` runs the default command (`cli.rb:133-148`), so there is
    # no Celerite-specific usage screen left to print.

    def self.run(args : Array(String), stdout : IO, stderr : IO) : Int32
      Bridge::BridgeStats.begin_run
      Bridge::EvaluationCache.begin_run
      Commands.reset_environment_caches
      # Command families opt out of the `BUNDLE_GEMFILE` existence check
      # (`Commands::RAW_GEMFILE_READ_COMMANDS`); every run starts from the
      # reference default so one command cannot leak the setting into the next.
      Definition.validate_gemfile_env = true
      previous_sink = Definition.default_warning_sink
      Definition.default_warning_sink = stderr
      begin
        Commands.dispatch(args, stdout, stderr)
      ensure
        Definition.default_warning_sink = previous_sink
        Bridge::GemfileWarnings.finish
      end
    rescue ex : Error
      friendly_error(ex, stderr)
      ex.status_code
    rescue ex : Exception
      # Unhandled internals: report without pretending compatibility.
      stderr.puts "celerite internal error: #{ex.message}"
      1
    ensure
      Bridge::Client.shutdown
      Bridge::EvaluationCache.finish
      Bridge::BridgeStats.finish(stderr)
      # Only prints while `CELERITE_BRIDGE_RESIDENT` is on: hits/spawns/
      # handshakes/fallbacks are what the K4.3b measurement reads.
      Bridge::ResidentWorker.report(stderr)
    end

    private def self.friendly_error(ex : Error, stderr : IO) : Nil
      message = ex.message || ex.class.name
      # A rule that already printed its own report raises with an empty message.
      return if message.empty?
      if ex.wrap?
        stderr.puts Commands.word_wrap(message, terminal_width)
      else
        stderr.puts message
      end
    end

    def self.terminal_width : Int32
      if columns = ENV["THOR_COLUMNS"]?
        value = columns.to_i
        return value >= 10 ? value : DEFAULT_TERMINAL_WIDTH
      end
      DEFAULT_TERMINAL_WIDTH
    end
  end
end
