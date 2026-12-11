#!/usr/bin/env ruby
# frozen_string_literal: true

# K4.3 resident Ruby worker (docs/roadmap-evidence/M10-k43-worker.md).
#
# The worker is the existing bridge server (`assets/bridge/server.rb`) kept
# alive across celerite invocations and reached over an AF_UNIX socket instead
# of a per-invocation stdin/stdout pipe. It reuses the server's op
# implementations verbatim: the file is loaded up to its entrypoint marker
# (`bridge_activate_bundler`, which starts the stdin loop), so every `op_*`
# definition and `bridge_dispatch` stay exactly as shipped. Nothing is
# re-implemented here; if the marker is missing the worker refuses to start
# rather than silently serving a different op set.
#
# Protocol: the server's own JSON-lines envelope (`{"id","proto","op","payload"}`
# in, `{"proto","id","ok","result"|"error"}` out). One request is served at a
# time (the server loop is serial); the worker is a single process on Windows
# because the host has no fork.
#
# Lifecycle: the worker exits on its own after `--idle-ms` without a request,
# so a client crash cannot leave an orphan. Both the socket and the discovery
# file are removed on exit.

require "json"
require "socket"
require "fileutils"

options = {
  socket: nil,
  fingerprint: nil,
  idle_ms: 5_000,
  server: nil,
}

ARGV.each do |argument|
  next unless argument.start_with?("--")

  key, value = argument[2..].split("=", 2)
  case key
  when "socket" then options[:socket] = value
  when "fingerprint" then options[:fingerprint] = value
  when "idle-ms" then options[:idle_ms] = value.to_i
  when "server" then options[:server] = value
  end
end

socket_path = options[:socket]
abort("k43 worker: missing --socket") if socket_path.nil? || socket_path.empty?
abort("k43 worker: missing --fingerprint") if options[:fingerprint].nil?

server_path = options[:server] || File.expand_path("../assets/bridge/server.rb", __dir__)
abort("k43 worker: server not found at #{server_path}") unless File.file?(server_path)

source = File.read(server_path, encoding: Encoding::UTF_8)
marker = source.match(/^bridge_activate_bundler$/)
abort("k43 worker: no entrypoint marker in #{server_path}") if marker.nil?

eval(source[0...marker.begin(0)], TOPLEVEL_BINDING, server_path, 1)
bridge_activate_bundler

FileUtils.mkdir_p(File.dirname(socket_path))
File.delete(socket_path) if File.exist?(socket_path)
server = UNIXServer.new(socket_path)
discovery_path = "#{socket_path}.json"
File.write(discovery_path, JSON.generate(
  "pid" => Process.pid,
  "socket" => socket_path,
  "fingerprint" => options[:fingerprint],
  "ruby" => RUBY_VERSION,
  "server" => server_path,
  "started_at" => Time.now.utc.to_s,
))

cleanup = lambda do
  [socket_path, discovery_path].each do |path|
    File.delete(path) if path && File.exist?(path)
  rescue StandardError
    nil
  end
end
at_exit(&cleanup)

def k43_serve(connection, fingerprint)
  previous_stdout = $stdout
  $stdout = connection
  $stdout.sync = true
  begin
    while (line = connection.gets("\n", 65_536))
      begin
        request = JSON.parse(line)
      rescue StandardError => error
        bridge_error(nil, "InvalidRequest", "unparsable request: #{error.message}", proto: BRIDGE_PROTO)
        next
      end

      id = request["id"]
      proto = request["proto"].is_a?(Integer) ? request["proto"] : BRIDGE_PROTO
      requested = request["fingerprint"]
      if requested.is_a?(String) && requested != fingerprint
        bridge_error(id, "EnvMismatch",
                     "worker fingerprint #{fingerprint} does not match request #{requested}",
                     proto: proto)
        next
      end

      begin
        bridge_dispatch(id, request["op"], request["payload"] || {}, proto)
      rescue StandardError => error
        bridge_error(id, error.class.name.to_s, error.message.to_s, proto: proto)
      end
    end
  ensure
    $stdout = previous_stdout
  end
end

idle_seconds = options[:idle_ms].positive? ? options[:idle_ms] / 1000.0 : nil
loop do
  ready = idle_seconds ? IO.select([server], nil, nil, idle_seconds) : IO.select([server])
  break if ready.nil?

  connection = begin
    server.accept
  rescue StandardError
    break
  end
  begin
    k43_serve(connection, options[:fingerprint])
  rescue StandardError
    nil
  ensure
    begin
      connection.close
    rescue StandardError
      nil
    end
  end
end
