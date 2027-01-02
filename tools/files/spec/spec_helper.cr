require "file_utils"
require "socket"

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

# A sandboxed ~/.claude, so installing the skill never touches the real one. The
# path must contain ".claude/galaxy" for SkillsManager to recognise its own
# symlinks.
SPEC_ROOT              = Path.new(Dir.tempdir) / "galaxy-files-test-#{Random.rand(100000)}"
SPEC_CLAUDE_CONFIG_DIR = SPEC_ROOT / ".claude"
SPEC_GALAXY_DIR        = SPEC_CLAUDE_CONFIG_DIR / "galaxy"
SPEC_LEDGER_BIN        = SPEC_GALAXY_DIR / "bin" / "galaxy-ledger"
SPEC_PID               = "4242"
SPEC_LEDGER_SESSION_ID = 42_i64
# The one socket a command run here can reach: the code reads it once.
SPEC_SOCKET = (SPEC_ROOT / "here.sock").to_s

ENV["GALAXY_CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_CONFIG_DIR.to_s
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
ENV["GALAXY_LEDGER_BIN"] = SPEC_LEDGER_BIN.to_s
ENV["GALAXY_SOCKET_PATH"] = SPEC_SOCKET
ENV["GALAXY_FILES_SKIP_CLI"] = "1"
ENV.delete("GALAXY_SOCKET_LIMIT_SECONDS")

Dir.mkdir_p(SPEC_LEDGER_BIN.parent)

# Every stand-in is a link to this one script, which runs the file beside the
# link. macOS checks a newly written program at its first start, for over a
# second on a busy Mac; a new link to one it has run isn't checked.
SPEC_STAND_IN = Path[__DIR__] / "fixtures" / "stand-in"

# Writing to `path` itself would follow the link into the checked-in script,
# which runs under dash: on a busy Mac /bin/sh can take seconds to start.
def write_stand_in(path : Path, script : String)
  File.write("#{path}.body", script)
  File.delete?(path)
  File.symlink(SPEC_STAND_IN.to_s, path.to_s)
end

# Stands in for galaxy-ledger: one known agent process, and the ledger's own
# refusal for any other.
write_stand_in(SPEC_LEDGER_BIN, <<-SH)
  case "$1" in
    resolve-session)
      if [ "$3" = "#{SPEC_PID}" ]; then echo #{SPEC_LEDGER_SESSION_ID}; exit 0; fi
      echo "Error: no ledger session for PID $3" >&2
      exit 1 ;;
    session-identifiers)
      echo '{"session_identifiers":["claude-one","claude-two"]}' ;;
    *)
      exit 1 ;;
  esac
  SH

require "../src/galaxy_files"

BINARY_PATH = Path[__DIR__].parent / "build" / "galaxy-files"

# Run the built binary against the sandbox, with no socket unless a test names
# one.
def run_binary(
  args : Array(String),
  env : Hash(String, String) = {} of String => String,
  chdir : String? = nil,
) : NamedTuple(output: String, error: String, status: Int32)
  raise "Binary not found at #{BINARY_PATH}. Run 'make dev' first." unless File.exists?(BINARY_PATH)

  child_env = Hash(String, String?).new
  child_env["GALAXY_CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_CONFIG_DIR.to_s
  child_env["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
  child_env["GALAXY_LEDGER_BIN"] = SPEC_LEDGER_BIN.to_s
  child_env["GALAXY_SOCKET_PATH"] = (SPEC_ROOT / "absent.sock").to_s
  child_env["GALAXY_FILES_SKIP_CLI"] = nil
  env.each { |key, value| child_env[key] = value }

  process = Process.new(
    BINARY_PATH.to_s,
    args: args,
    output: Process::Redirect::Pipe,
    error: Process::Redirect::Pipe,
    env: child_env,
    chdir: chdir,
  )
  output = process.output.gets_to_end
  error = process.error.gets_to_end
  status = process.wait
  {output: output, error: error, status: status.exit_code}
end

# Runs a command inside the spec process and returns what it wrote. Only for one
# that returns, so the status says no more: one that exits fails the run.
def run_here(
  args : Array(String),
  env : Hash(String, String) = {} of String => String,
  chdir : String? = nil,
) : NamedTuple(output: String, error: String, status: Int32)
  before = env.keys.map { |name| {name, ENV[name]?} }
  cwd = Dir.current
  output = File.tempfile("galaxy-files-spec-output")
  error = File.tempfile("galaxy-files-spec-error")
  STDOUT.flush
  STDERR.flush
  own_stdout = IO::FileDescriptor.new(LibC.dup(STDOUT.fd))
  own_stderr = IO::FileDescriptor.new(LibC.dup(STDERR.fd))
  begin
    env.each { |name, value| ENV[name] = value }
    Dir.cd(chdir) if chdir
    STDOUT.reopen(output)
    STDERR.reopen(error)
    SpecHere.running = {own_stderr, error.path}
    GalaxyFiles::CLI.run(args.dup)
    STDOUT.flush
    STDERR.flush
    {output: File.read(output.path), error: File.read(error.path), status: 0}
  ensure
    SpecHere.running = nil
    STDOUT.reopen(own_stdout)
    STDERR.reopen(own_stderr)
    {own_stdout, own_stderr, output, error}.each(&.close)
    {output, error}.each { |file| File.delete?(file.path) }
    Dir.cd(cwd)
    before.each { |name, value| ENV[name] = value }
  end
end

# A one-shot replying socket: accept one connection, hand its request line to
# the channel, write `reply` back, close.
def with_reply_server(
  reply : String,
  path : String = File.join(Dir.tempdir, "gf-#{Random.rand(1_000_000)}.sock"),
  &
)
  File.delete(path) if File.exists?(path)
  server = UNIXServer.new(path)
  channel = Channel(String).new(1)
  spawn do
    conn = server.accept
    channel.send(conn.gets || "")
    conn.puts(reply)
    conn.close
  rescue ex
    channel.send("ERROR: #{ex.message}")
  end
  # The answer comes from this process, which a busy machine can hold for longer
  # than a command waits. A program started in the block is given this too.
  before = ENV["GALAXY_SOCKET_LIMIT_SECONDS"]?
  ENV["GALAXY_SOCKET_LIMIT_SECONDS"] = "60"
  begin
    yield path, channel
  ensure
    ENV["GALAXY_SOCKET_LIMIT_SECONDS"] = before
    server.close
    File.delete(path) if File.exists?(path)
  end
end

Spec.after_suite do
  FileUtils.rm_rf(SPEC_ROOT.to_s) if Dir.exists?(SPEC_ROOT)
end
