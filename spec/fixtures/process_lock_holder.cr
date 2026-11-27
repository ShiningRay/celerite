if ARGV.size == 2
  # Legacy process_race_spec fixture: hold a caller-selected file for a bounded
  # time. Kept unchanged so that existing cross-process probe remains valid.
  path = ARGV[0]
  ready = ARGV[1]

  file = File.open(path, "a+")
  file.flock_exclusive
  File.write(ready, "ready")
  sleep 3.seconds
  file.flock_unlock
  file.close
elsif ARGV.size == 3
  # task-292 deterministic contender. It acknowledges that the stable inode is
  # open before blocking, acknowledges acquisition, and releases only after the
  # parent creates an explicit release signal.
  mode = ARGV[0]
  path = ARGV[1]
  prefix = ARGV[2]
  raise ArgumentError.new("unknown holder mode #{mode}") unless mode == "contend"

  File.open(path, "a+") do |file|
    File.write("#{prefix}.opened", "opened")
    file.flock_exclusive
    File.write("#{prefix}.acquired", "acquired")
    until File.exists?("#{prefix}.release")
      sleep 10.milliseconds
    end
  end
  File.write("#{prefix}.released", "released")
else
  raise ArgumentError.new("expected <path> <ready> or contend <path> <prefix>")
end
