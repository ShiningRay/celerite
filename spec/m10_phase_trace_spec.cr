require "./spec_helper"

private PHASE_LINE = /\Acelerite-phase: (\S+) (-?[0-9]+\.[0-9]{3})\z/
private PHASE_NOTE = /\Acelerite-phase-note: .*derived, not measured.*\z/

private def with_phase_trace_env(value : String?, &)
  previous = ENV["CELERITE_PHASE_TRACE"]?
  if value.nil?
    ENV.delete("CELERITE_PHASE_TRACE")
  else
    ENV["CELERITE_PHASE_TRACE"] = value
  end
  yield
ensure
  if previous.nil?
    ENV.delete("CELERITE_PHASE_TRACE")
  else
    ENV["CELERITE_PHASE_TRACE"] = previous
  end
end

# The CLI writes Gemfile.lock through a fsync+rename in the project directory.
# Sandboxed runs reject that write under the system temp directory, so keep the
# throwaway project inside the repository workspace and remove it afterwards.
private def with_phase_project(files : Hash(String, String), & : String ->) : Nil
  dir = File.join(CeleriteSpec::REPO_ROOT, ".tmp-spec",
    "m10-phase-#{Process.pid}-#{Random.rand(1_000_000_000)}")
  Dir.mkdir_p(dir)
  files.each { |name, content| File.write(File.join(dir, name), content) }
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def run_lock_with_phase(bin : String, project : String, value : String?) : {Int32, String, String}
  env = ENV.to_h
  if value.nil?
    env.delete("CELERITE_PHASE_TRACE")
  else
    env["CELERITE_PHASE_TRACE"] = value
  end
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(bin, ["lock"], chdir: project, env: env, output: output, error: errors)
  {status.exit_code, output.to_s, errors.to_s}
end

describe "CELERITE_PHASE_TRACE" do
  it "is off for unset, empty and \"0\" values and on otherwise" do
    with_phase_trace_env(nil) { Celerite::PhaseTrace.enabled?.should be_false }
    with_phase_trace_env("") { Celerite::PhaseTrace.enabled?.should be_false }
    with_phase_trace_env("0") { Celerite::PhaseTrace.enabled?.should be_false }
    with_phase_trace_env("1") { Celerite::PhaseTrace.enabled?.should be_true }
  end

  it "renders phase lines with milliseconds to three decimals" do
    Celerite::PhaseTrace.format("io-write", 12.3456).should eq("celerite-phase: io-write 12.346")
    Celerite::PhaseTrace.format("bridge-handshake", 0.0).should eq("celerite-phase: bridge-handshake 0.000")
  end

  it "is ignored by the evaluation-cache environment signature" do
    Celerite::Bridge::EvaluationCache::IGNORED_ENVIRONMENT.should contain("CELERITE_PHASE_TRACE")
    with_phase_trace_env("1") do
      traced = Celerite::Bridge::EvaluationCache.environment_signature
      with_phase_trace_env(nil) do
        Celerite::Bridge::EvaluationCache.environment_signature.should eq(traced)
      end
    end
  end

  # task-734: the list used to be a %w[...] literal with inline comments, and
  # %w has no comment syntax -- "#", "the", "switch" and every other prose word
  # became an element. Only switch names belong here.
  it "contains switch names only, never words from its comments" do
    ignored = Celerite::Bridge::EvaluationCache::IGNORED_ENVIRONMENT
    ignored.each do |name|
      name.should match(/\ACELERITE_[A-Z0-9_]+\z/)
    end
    %w[
      CELERITE_FAST_PATH CELERITE_FAST_PATH_DEBUG CELERITE_EVAL_DEBUG
      CELERITE_EVAL_CACHE CELERITE_BRIDGE_STATS CELERITE_BRIDGE_TRACE
      CELERITE_PHASE_TRACE CELERITE_PLAN_CACHE CELERITE_PLAN_CACHE_DEBUG
      CELERITE_BRIDGE_SERVER
    ].each { |name| ignored.should contain(name) }
    ignored.should_not contain("#")
    ignored.should_not contain("the")
  end

  it "keeps stderr silent by default and prints parseable phases when enabled" do
    path = CeleriteSpec.binary_path
    pending!("#{path} is not built") unless File.file?(path)

    with_phase_project({"Gemfile" => "source \"https://rubygems.org\"\n"}) do |project|
      # Warm up the project so the three measured runs see the same lockfile
      # state and their stdout is comparable.
      run_lock_with_phase(path, project, nil)

      off_code, off_out, off_err = run_lock_with_phase(path, project, nil)
      zero_code, zero_out, zero_err = run_lock_with_phase(path, project, "0")
      on_code, on_out, on_err = run_lock_with_phase(path, project, "1")

      off_code.should eq(0), "off stderr: #{off_err}\noff stdout: #{off_out}"
      zero_code.should eq(0), "zero stderr: #{zero_err}"
      on_code.should eq(0), "on stderr: #{on_err}"
      off_err.should be_empty
      zero_err.should be_empty
      on_out.should eq(off_out)
      zero_out.should eq(off_out)

      lines = on_err.lines
      phase_lines = lines.select(&.starts_with?("celerite-phase: "))
      phase_lines.should_not be_empty
      phase_lines.each { |line| line.should match(PHASE_LINE) }
      lines.each do |line|
        (line.match(PHASE_LINE) || line.match(PHASE_NOTE)).should_not be_nil
      end

      names = phase_lines.map { |line| line.split(' ')[1] }
      names.should contain("unaccounted")
      names.should contain("io-write")
      unaccounted = phase_lines.find { |line| line.starts_with?("celerite-phase: unaccounted ") }
      unaccounted.should_not be_nil
      value = unaccounted.not_nil!.match(PHASE_LINE).not_nil![2].to_f
      value.should be >= 0.0
    end
  end
end
