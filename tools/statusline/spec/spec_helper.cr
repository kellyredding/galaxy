require "file_utils"

lib LibC
  fun dup(fd : Int) : Int
end

module SpecHere
  # While a command runs here: the specs' own stderr, and the file it writes to.
  class_property running : {IO::FileDescriptor, String}?
end

# An `exit` in a command run here would end the specs, as a pass if its status
# were 0. Registered ahead of the specs' own hook, so that `exit` runs it.
at_exit do |status|
  if here = SpecHere.running
    STDERR.flush
    here[0].puts "A command run inside the spec process exited #{status}: #{File.read(here[1])}"
    here[0].flush
    LibC._exit(70)
  end
end

require "spec"

# Set up test fixtures directory via environment variable
# This must be set BEFORE requiring galaxy_statusline so CONFIG_DIR picks it up
SPEC_FIXTURES = Path[__DIR__] / "fixtures"

# Use a temporary directory for all Galaxy data during tests
# This isolates sessions, config, and all other data from live Claude sessions
SPEC_GALAXY_DIR = Path.new(Dir.tempdir) / "galaxy-statusline-test-#{Random.rand(100000)}"
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s

# Config dir is derived from GALAXY_DIR, but we can also set it explicitly
SPEC_CONFIG_DIR = SPEC_GALAXY_DIR / "statusline"
ENV["GALAXY_STATUSLINE_CONFIG_DIR"] = SPEC_CONFIG_DIR.to_s

# Isolate Claude Code's settings file for hook_manager specs so
# we never touch the real ~/.claude/settings.json during tests.
SPEC_CLAUDE_DIR = SPEC_GALAXY_DIR / "claude"
ENV["CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_DIR.to_s
Dir.mkdir_p(SPEC_CLAUDE_DIR.to_s)

# Pin terminal width during specs so layout assertions are
# deterministic regardless of where `crystal spec` runs (terminal,
# CI, IDE). The renderer's detection chain would otherwise probe
# /dev/tty and the parent session leader, both of which vary by
# host. Individual specs can override by reassigning this env var
# before calling run_binary; they're responsible for restoring it.
ENV["GALAXY_STATUSLINE_FORCE_WIDTH"] = "80"

# Claude Code sets this, and it would keep a render from reaching `ps`.
ENV.delete("COLUMNS")

# Skip CLI auto-run when loading module for specs
ENV["GALAXY_STATUSLINE_SKIP_CLI"] = "1"

require "../src/galaxy_statusline"

# Helper to read fixture files
def fixture_path(relative_path : String) : Path
  SPEC_FIXTURES / relative_path
end

def read_fixture(relative_path : String) : String
  File.read(fixture_path(relative_path))
end

# Every stand-in is a link to this one script, which runs the file beside the
# link. macOS checks a newly written program at its first start, for over a
# second on a busy Mac; a new link to one it has run isn't checked.
SPEC_STAND_IN = SPEC_FIXTURES / "stand-in"

# Writing to `path` itself would follow the link into the checked-in script.
def write_stand_in(path : Path, script : String)
  File.write("#{path}.body", script)
  File.delete?(path)
  File.symlink(SPEC_STAND_IN.to_s, path.to_s)
end

# What `config set` does, for a spec that only needs the file written.
def set_config(key : String, value : String)
  config = GalaxyStatusline::Config.load
  config.set(key, value)
  config.save
end

# Helper for running the binary in integration tests
# __DIR__ is the spec/ directory, so we go up one level to find build/
BINARY_PATH = Path[__DIR__].parent / "build" / "galaxy-statusline"

def run_binary(
  args : Array(String) = [] of String,
  stdin : String? = nil,
  env : Process::Env = nil,
  detached : Bool = false,
) : NamedTuple(output: String, error: String, status: Int32, pid: Int64)
  unless File.exists?(BINARY_PATH)
    raise "Binary not found at #{BINARY_PATH}. Run 'make dev' first."
  end

  # Set env vars for isolated testing - they'll be inherited by subprocess
  ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
  ENV["GALAXY_STATUSLINE_CONFIG_DIR"] = SPEC_CONFIG_DIR.to_s
  ENV["CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_DIR.to_s
  # Unset skip cli so the binary runs normally
  ENV.delete("GALAXY_STATUSLINE_SKIP_CLI")

  input_io : Process::Stdio = Process::Redirect::Close
  if stdin
    input_io = IO::Memory.new(stdin)
  end

  command = BINARY_PATH.to_s
  if detached
    # A new session has no controlling terminal, as a hook may not.
    leave = "POSIX::setsid() > 0 or die qq(setsid: $!); " \
            "exec @ARGV or die qq(exec: $!)"
    args = ["-MPOSIX", "-e", leave, command] + args
    command = "/usr/bin/perl"
  end

  process = Process.new(
    command,
    args: args,
    env: env,
    input: input_io,
    output: Process::Redirect::Pipe,
    error: Process::Redirect::Pipe
  )

  # Read output streams
  output_content = process.output.gets_to_end
  error_content = process.error.gets_to_end

  status = process.wait

  {
    output: output_content,
    error:  error_content,
    status: status.exit_code,
    pid:    process.pid,
  }
end

# Runs a command inside the spec process and returns what it wrote. Only for one
# that returns, so the status says no more: one that exits fails the run. Every
# path it reads was pinned above, before the module was loaded.
def run_here(
  args : Array(String),
) : NamedTuple(output: String, error: String, status: Int32)
  output = File.tempfile("galaxy-statusline-spec-output")
  error = File.tempfile("galaxy-statusline-spec-error")
  STDOUT.flush
  STDERR.flush
  own_stdout = IO::FileDescriptor.new(LibC.dup(STDOUT.fd))
  own_stderr = IO::FileDescriptor.new(LibC.dup(STDERR.fd))
  begin
    STDOUT.reopen(output)
    STDERR.reopen(error)
    SpecHere.running = {own_stderr, error.path}
    GalaxyStatusline::CLI.run(args.dup)
    STDOUT.flush
    STDERR.flush
    {output: File.read(output.path), error: File.read(error.path), status: 0}
  ensure
    SpecHere.running = nil
    STDOUT.reopen(own_stdout)
    STDERR.reopen(own_stderr)
    {own_stdout, own_stderr, output, error}.each(&.close)
    {output, error}.each { |file| File.delete?(file.path) }
  end
end

# Clean up test Galaxy directory after all specs (includes sessions, config, etc.)
Spec.after_suite do
  FileUtils.rm_rf(SPEC_GALAXY_DIR.to_s) if Dir.exists?(SPEC_GALAXY_DIR)
end
