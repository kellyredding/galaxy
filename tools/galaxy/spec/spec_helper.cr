require "file_utils"

ENV["GALAXY_SKIP_CLI"] = "1"

# Use a temporary directory for Galaxy config during tests.
# This prevents specs from reading or writing the real
# ~/.claude/galaxy/config.json.
SPEC_GALAXY_DIR = Path.new(Dir.tempdir) /
                  "galaxy-test-#{Random.rand(100000)}"
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s

Dir.mkdir_p(SPEC_GALAXY_DIR)

# A HOME holding nothing, so no claude-persona is found under it. Never
# created, and per run, so specs run side by side never share one.
SPEC_EMPTY_HOME = SPEC_GALAXY_DIR / "empty-home"

# Fixtures are copied into the temp directory and used from there, so nothing
# a run does can rewrite the committed ones.
# Set before requiring galaxy so CLAUDE_PERSONA_DIR picks it up.
SPEC_FIXTURES = SPEC_GALAXY_DIR / "fixtures"
FileUtils.cp_r((Path[__DIR__] / "fixtures").to_s, SPEC_FIXTURES.to_s)
ENV["CLAUDE_PERSONA_DIR"] = SPEC_FIXTURES.to_s

# A command run inside the spec process reads these from it, so none may name the
# real Galaxy's sockets, tools or app data. Unset, sockets and tools fall in GALAXY_DIR.
%w[GALAXY_SOCKET_PATH GALAXY_WATCH_SOCKET_PATH GALAXY_LEDGER_BIN GALAXY_ARTIFACTS_BIN
  GALAXY_TIMELINE_BIN GALAXY_AGENTS_BIN GALAXY_SESSION_TOKEN GALAXY_MARKER_TOKEN
  GALAXY_SOCKET_LIMIT_SECONDS].each { |name| ENV.delete(name) }
SPEC_APP_SUPPORT = SPEC_GALAXY_DIR / "app-support"
ENV["GALAXY_APP_SUPPORT_DIR"] = SPEC_APP_SUPPORT.to_s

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
require "../src/galaxy"

# `galaxy session` and `galaxy marker` end a refusal or a finished watch in
# `exit`, which in the specs raises its status instead.
class SpecExit < Exception
  getter status : Int32

  def initialize(@status : Int32)
    super("exit #{status}")
  end
end

module Galaxy::SessionCLI
  def self.exit(status : Int32 = 0) : NoReturn
    raise SpecExit.new(status)
  end
end

module Galaxy::SidebarCLI
  def self.exit(status : Int32 = 0) : NoReturn
    raise SpecExit.new(status)
  end
end

# For a command that asks a fake Galaxy in the spec process: held for the usual
# few seconds on a busy machine, it would give up on the fake and send again.
SPEC_SOCKET_LIMIT = {"GALAXY_SOCKET_LIMIT_SECONDS" => "60"}

# Runs the block inside the spec process as a program of its own would be run: a
# HOME holding nothing, no PATH, and the env given. Returns what it wrote. Only
# for a command that returns, or raises: one that exits ends the specs.
def run_here(env = {} of String => String, &) : {String, String}
  env = {"HOME" => SPEC_EMPTY_HOME.to_s, "PATH" => ""}.merge(SPEC_SOCKET_LIMIT).merge(env)
  before = env.keys.map { |name| {name, ENV[name]?} }
  output = File.tempfile("galaxy-spec-output")
  error = File.tempfile("galaxy-spec-error")
  STDOUT.flush
  STDERR.flush
  own_stdout = IO::FileDescriptor.new(LibC.dup(STDOUT.fd))
  own_stderr = IO::FileDescriptor.new(LibC.dup(STDERR.fd))
  Galaxy::SocketClient.reset_unacknowledging
  begin
    env.each { |name, value| ENV[name] = value }
    STDOUT.reopen(output)
    STDERR.reopen(error)
    SpecHere.running = {own_stderr, error.path}
    yield
    STDOUT.flush
    STDERR.flush
    {File.read(output.path), File.read(error.path)}
  ensure
    SpecHere.running = nil
    STDOUT.reopen(own_stdout)
    STDERR.reopen(own_stderr)
    {own_stdout, own_stderr, output, error}.each(&.close)
    {output, error}.each { |file| File.delete?(file.path) }
    before.each { |name, value| ENV[name] = value }
  end
end

# `galaxy` with these words, inside the spec process.
def galaxy_here(args : Array(String), env = {} of String => String) : {String, String}
  run_here(env) { Galaxy::CLI.run(args.dup) }
end

# galaxy_here, with the status the program would exit with. For `session` and
# `marker` alone: any other command's `exit` still ends the specs.
def galaxy_status_here(args : Array(String), env = {} of String => String) : {Int32, String, String}
  status = 0
  stdout, stderr = run_here(env) do
    Galaxy::CLI.run(args.dup)
  rescue exited : SpecExit
    status = exited.status
  end
  {status, stdout, stderr}
end

def galaxy_binary(path : String = File.expand_path("../build/galaxy", __DIR__)) : String
  raise "The galaxy program isn't built (no #{path}). Run `make dev` first." unless File.exists?(path)
  path
end

STAND_INS = Path.new(File.realpath(SPEC_GALAXY_DIR)) / "stand-ins"

# Every stand-in is a link to this one checked-in script, which runs the file
# beside the link. macOS checks a newly written program at its first start, for
# over a second on a busy Mac; a new link to one it has run isn't checked.
SPEC_STAND_IN = File.join(__DIR__, "fixtures", "stand-in")

# Writing to `path` itself would follow the link into the checked-in script.
def write_stand_in(path : Path, body : String)
  Dir.mkdir_p(path.parent)
  File.write("#{path}.body", "#{START_CHECK}\n#{body}\n")
  File.delete?(path)
  File.symlink(SPEC_STAND_IN, path.to_s)
end

# The stand-in of this name, made once for each spec process. What differs comes
# from its env or args.
def stand_in(name : String, body : String) : String
  path = STAND_INS / name
  write_stand_in(path, body) unless File.symlink?(path)
  path.to_s
end

# A HOME whose claude-persona is a stand-in, found ahead of any installed one.
# It says the args and env it was handed, and exits STAND_IN_EXIT.
def persona_home : String
  stand_in("persona-home/.local/bin/claude-persona", <<-SH)
    printf 'arg %s\\n' "$@"
    export -p
    echo "from claude-persona" >&2
    exit "${STAND_IN_EXIT:-0}"
    SH
  (STAND_INS / "persona-home").to_s
end

def with_scratch_home(&)
  with_helper_dir do |home|
    was = ENV["HOME"]?
    ENV["HOME"] = home.to_s
    begin
      yield home
    ensure
      ENV["HOME"] = was
    end
  end
end

# A folder of its own, links resolved, for a program's stand-in
# releasekit-update (write_script), never the installed one.
def with_helper_dir(&)
  dir = Path.new(Dir.tempdir) / "galaxy-helper-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  begin
    yield Path.new(File.realpath(dir))
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end

# Answers --start-check alone, as the real helper does, before BODY runs.
START_CHECK = %(if [ "$#" = 1 ] && [ "$1" = --start-check ]; then\n) +
              %(  echo "releasekit-update starts"\n  exit 0\nfi)

# Callers pass /bin/dash, because on a busy machine /bin/sh can take seconds to
# start; the default stays for the updater's specs.
def write_script(path : Path, body : String, shell : String = "/bin/sh")
  File.write(path, "#!#{shell}\n#{START_CHECK}\n#{body}\n")
  File.chmod(path, 0o755)
end

# Clean up entire test directory after all specs
Spec.after_suite do
  if Dir.exists?(SPEC_GALAXY_DIR)
    FileUtils.rm_rf(SPEC_GALAXY_DIR.to_s)
  end
end
