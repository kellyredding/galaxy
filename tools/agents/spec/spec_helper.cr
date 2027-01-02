require "spec"
require "file_utils"

# Use a temporary directory for config during tests.
# open_spec.cr runs the specs' own program again to open a database beside
# another, which uses the first's scratch folder and makes none of its own.
SPEC_OPENER_PATH       = ENV["GALAXY_AGENTS_SPEC_OPENER"]?
SPEC_CLAUDE_CONFIG_DIR = SPEC_OPENER_PATH ? Path.new(ENV["GALAXY_CLAUDE_CONFIG_DIR"]) : Path.new(Dir.tempdir) / "galaxy-agents-test-#{Random.rand(100000)}" / ".claude"
SPEC_GALAXY_DIR        = SPEC_CLAUDE_CONFIG_DIR / "galaxy"
SPEC_CONFIG_DIR        = SPEC_GALAXY_DIR / "agents"
SPEC_DATA_DIR          = SPEC_GALAXY_DIR / "data"
SPEC_DATABASE_PATH     = SPEC_DATA_DIR / "agents.db"

# Set all environment variables BEFORE requiring module
ENV["GALAXY_CLAUDE_CONFIG_DIR"] =
  SPEC_CLAUDE_CONFIG_DIR.to_s
ENV["GALAXY_AGENTS_CONFIG_DIR"] =
  SPEC_CONFIG_DIR.to_s
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
ENV["GALAXY_AGENTS_DATABASE_PATH"] =
  SPEC_DATABASE_PATH.to_s

# Reconcile reads owner pids out of the ledger database. Same
# variable the ledger tool honours, so both point at one file.
SPEC_LEDGER_DATABASE_PATH = SPEC_DATA_DIR / "ledger.db"
ENV["GALAXY_LEDGER_DATABASE_PATH"] =
  SPEC_LEDGER_DATABASE_PATH.to_s

# Nothing is installed at these two paths, so publishing starts no program and
# reaches no real tool. A spec that needs one puts a stand-in there.
SPEC_TIMELINE_BIN = SPEC_GALAXY_DIR / "bin" /
                    "galaxy-timeline"
ENV["GALAXY_TIMELINE_BIN"] = SPEC_TIMELINE_BIN.to_s

SPEC_ARTIFACTS_BIN = SPEC_GALAXY_DIR / "bin" /
                     "galaxy-artifacts"
ENV["GALAXY_ARTIFACTS_BIN"] = SPEC_ARTIFACTS_BIN.to_s

# Ensure test directories exist
Dir.mkdir_p(SPEC_CLAUDE_CONFIG_DIR)
Dir.mkdir_p(SPEC_GALAXY_DIR)
Dir.mkdir_p(SPEC_CONFIG_DIR)
Dir.mkdir_p(SPEC_DATA_DIR)
Dir.mkdir_p(SPEC_GALAXY_DIR / "bin")

# Every stand-in is a link to this one script, which runs the file beside the
# link. macOS checks a newly written program at its first start, for over a
# second on a busy Mac; a new link to one it has run isn't checked.
SPEC_STAND_IN = Path[__DIR__] / "fixtures" / "stand-in"

# Writing to `path` itself would follow the link into the checked-in script,
# which runs under dash: on a busy Mac /bin/sh can take seconds to start.
def write_stand_in(path : Path, script : String) : String
  File.write("#{path}.body", script)
  File.delete?(path)
  File.symlink(SPEC_STAND_IN.to_s, path.to_s)
  path.to_s
end

# Tool-level config (no backup settings).
SPEC_DEFAULT_CONFIG = {
  "_schema_version" => "0.0.0",
  "enabled"         => true,
}.to_json
File.write(
  SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG,
)

# Shared Galaxy config with backups disabled for tests.
SPEC_SHARED_CONFIG = {
  "_schema_version" => "0.0.1",
  "backups"         => {
    "enabled"        => false,
    "retention_days" => 3,
    "path"           => "",
  },
}.to_json
File.write(
  SPEC_GALAXY_DIR / "config.json", SPEC_SHARED_CONFIG,
)

# Skip CLI auto-run when loading module for specs
ENV["GALAXY_AGENTS_SKIP_CLI"] = "1"

require "../src/galaxy_agents"

# Helper for running the binary in integration tests
BINARY_PATH = Path[__DIR__].parent /
              "build" / "galaxy-agents"

lib LibC
  fun dup(fd : Int) : Int
end

# What a command is given, as a program or in this process.
def binary_env : Hash(String, String)
  {
    "GALAXY_CLAUDE_CONFIG_DIR"    => SPEC_CLAUDE_CONFIG_DIR.to_s,
    "GALAXY_AGENTS_CONFIG_DIR"    => SPEC_CONFIG_DIR.to_s,
    "GALAXY_DIR"                  => SPEC_GALAXY_DIR.to_s,
    "GALAXY_AGENTS_DATABASE_PATH" => SPEC_DATABASE_PATH.to_s,
    "GALAXY_LEDGER_DATABASE_PATH" => SPEC_LEDGER_DATABASE_PATH.to_s,
    "GALAXY_TIMELINE_BIN"         => SPEC_TIMELINE_BIN.to_s,
    "GALAXY_ARTIFACTS_BIN"        => SPEC_ARTIFACTS_BIN.to_s,
    "HOME"                        => ENV["HOME"],
    "PATH"                        => ENV["PATH"],
    # Cleared so specs run inside a driven session behave as a person's own;
    # a spec that needs it passes it via extra_env.
    "GALAXY_DRIVEN" => "",
  }
end

def run_binary(
  args : Array(String) = [] of String,
  stdin : String? = nil,
  extra_env : Hash(String, String) = (
    {} of String => String
  ),
) : NamedTuple(
  output: String, error: String, status: Int32,
)
  unless File.exists?(BINARY_PATH)
    raise(
      "Binary not found at #{BINARY_PATH}. " \
      "Run 'make dev' first.",
    )
  end

  ENV.delete("GALAXY_AGENTS_SKIP_CLI")

  input_io : Process::Stdio = Process::Redirect::Close
  if stdin
    input_io = IO::Memory.new(stdin)
  end

  merged_env = binary_env.merge(extra_env)

  process = Process.new(
    BINARY_PATH.to_s,
    args: args,
    input: input_io,
    output: Process::Redirect::Pipe,
    error: Process::Redirect::Pipe,
    env: merged_env,
  )

  output_content = process.output.gets_to_end
  error_content = process.error.gets_to_end

  status = process.wait

  {
    output: output_content,
    error:  error_content,
    status: status.exit_code,
  }
end

# Runs a command in this process, where another example proves the program. Only
# for one that returns, as an `exit` in it ends the specs, so the status says no
# more. Paths are fixed when the specs load, so extra_env can't move one.
def run_here(
  args : Array(String),
  stdin : String = "",
  extra_env : Hash(String, String) = (
    {} of String => String
  ),
) : NamedTuple(output: String, error: String, status: Int32)
  env = binary_env.merge(extra_env)
  before = env.keys.map { |name| {name, ENV[name]?} }
  input = File.tempfile("galaxy-agents-spec-input", &.print(stdin))
  output = File.tempfile("galaxy-agents-spec-output")
  error = File.tempfile("galaxy-agents-spec-error")
  STDOUT.flush
  STDERR.flush
  own_stdin = IO::FileDescriptor.new(LibC.dup(STDIN.fd))
  own_stdout = IO::FileDescriptor.new(LibC.dup(STDOUT.fd))
  own_stderr = IO::FileDescriptor.new(LibC.dup(STDERR.fd))
  begin
    env.each { |name, value| ENV[name] = value }
    File.open(input.path) { |file| STDIN.reopen(file) }
    STDOUT.reopen(output)
    STDERR.reopen(error)
    GalaxyAgents::CLI.run(args.dup)
    STDOUT.flush
    STDERR.flush
    {output: File.read(output.path), error: File.read(error.path), status: 0}
  ensure
    STDIN.reopen(own_stdin)
    STDOUT.reopen(own_stdout)
    STDERR.reopen(own_stderr)
    {own_stdin, own_stdout, own_stderr, output, error}.each(&.close)
    {input, output, error}.each { |file| File.delete?(file.path) }
    before.each { |name, value| ENV[name] = value }
  end
end

# Runs the program and returns once everything it started has ended too, which
# a command doesn't wait for: each inherits the write end of this pipe.
def run_binary_to_the_last_child(
  args : Array(String),
  stdin : String? = nil,
  extra_env : Hash(String, String) = (
    {} of String => String
  ),
)
  reader, writer = IO.pipe
  reader.read_timeout = 1.minute
  writer.close_on_exec = false
  begin
    result = run_binary(args, stdin: stdin, extra_env: extra_env)
    writer.close
    reader.gets_to_end
    result
  ensure
    writer.close
    reader.close
  end
end

# Clear all data before each test.
Spec.before_each do
  db_path = SPEC_DATABASE_PATH.to_s
  next unless File.exists?(db_path)

  begin
    db = DB.open("sqlite3://#{db_path}")
    db.exec("PRAGMA busy_timeout=5000")
    db.exec("DELETE FROM agents")
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close
  rescue
    # DB may not exist yet
  end

  File.write(
    SPEC_CONFIG_DIR / "config.json",
    SPEC_DEFAULT_CONFIG,
  )
  File.write(
    SPEC_GALAXY_DIR / "config.json",
    SPEC_SHARED_CONFIG,
  )
end

# Build a ledger database carrying just the two tables
# reconcile reads. `pids` is a list of
# {ledger_session_id, claude_pid, registered_at}.
def build_ledger_db(
  sessions : Array(Tuple(Int64, Int64?)),
  pids : Array(Tuple(Int64, Int64, String)) = (
    [] of Tuple(Int64, Int64, String)
  ),
)
  path = SPEC_LEDGER_DATABASE_PATH.to_s
  File.delete(path) if File.exists?(path)

  DB.open("sqlite3://#{path}") do |db|
    db.exec(<<-SQL)
      CREATE TABLE ledger_sessions (
        id INTEGER PRIMARY KEY,
        current_claude_pid INTEGER
      )
    SQL
    # claude_pid is UNIQUE in the real ledger — one pid belongs
    # to exactly one session, ever. Mirrored here so a fixture
    # cannot express a history the production schema forbids.
    db.exec(<<-SQL)
      CREATE TABLE ledger_session_pids (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ledger_session_id INTEGER NOT NULL,
        claude_pid INTEGER NOT NULL UNIQUE,
        registered_at TEXT NOT NULL
      )
    SQL

    sessions.each do |(id, pid)|
      db.exec(
        "INSERT INTO ledger_sessions " \
        "(id, current_claude_pid) VALUES (?, ?)",
        id, pid,
      )
    end

    pids.each do |(session_id, pid, registered_at)|
      db.exec(
        "INSERT INTO ledger_session_pids " \
        "(ledger_session_id, claude_pid, registered_at) " \
        "VALUES (?, ?, ?)",
        session_id, pid, registered_at,
      )
    end
  end
end

# A live process with a known command name.
#
# Runs the real /bin/sleep rather than a copy renamed "claude".
# A copied system binary loses its code signature and is killed
# the instant it execs, which made an earlier version of this
# helper yield a pid that was already dead — and the liveness
# check answered "alive" anyway, through its unreadable-name
# fallback. The specs passed while testing nothing.
#
# Callers pair this with GALAXY_AGENTS_CLAUDE_COMMAND, so the
# name being matched is real on both sides.
SPEC_LIVE_PROCESS_COMMAND = "sleep"

# One live sleep and one dead pid serve a whole spec process. macOS hands pids
# out in turn, so the dead one isn't reused until they wrap.
module SharedProcesses
  class_getter dead_pid : Int64 { spawn_dead_pid }

  @@live : Process? = nil
  @@live_since = Time.monotonic

  # Replaced after 5 minutes, so no example meets one near its end.
  def self.live : Process
    process = @@live
    return process if process && Time.monotonic - @@live_since < 5.minutes

    stop_live
    @@live_since = Time.monotonic
    @@live = Process.new(
      "/bin/sleep",
      args: ["600"],
      output: Process::Redirect::Close,
      error: Process::Redirect::Close,
    )
  end

  def self.stop_live : Nil
    if process = @@live
      begin
        process.signal(Signal::KILL)
        process.wait
      rescue
        # Already gone.
      end
      @@live = nil
    end
  end
end

Spec.after_suite { SharedProcesses.stop_live }

def with_live_process(&)
  yield SharedProcesses.live.pid.to_i64
end

# A pid that is certainly not in use.
#
# Spawns a process, waits for it, and returns the pid it had —
# guaranteed dead, and guaranteed to have existed, unlike a
# large number picked out of the air.
def spawn_dead_pid : Int64
  process = Process.new(
    "/bin/dash",
    args: ["-c", "exit 0"],
    output: Process::Redirect::Close,
    error: Process::Redirect::Close,
  )
  pid = process.pid.to_i64
  process.wait
  pid
end

def dead_pid : Int64
  SharedProcesses.dead_pid
end

def saved_row(agent_id : String, ledger_session_id : Int64 = 1_i64) : GalaxyAgents::Database::Agent
  GalaxyAgents::Database.get_agent(ledger_session_id, agent_id).not_nil!
end

# What `start`, `stop`, a stop with work outstanding and `abandon` write, written
# by this process. agent_spec.cr holds each to the program's.
def seed_start(
  agent_id : String,
  ledger_session_id : Int64 = 1_i64,
  agent_type : String = "Explore",
  description : String? = nil,
  parent_transcript_path : String? = nil,
) : Nil
  transcript_path = parent_transcript_path.try do |path|
    GalaxyAgents::AgentOutcome.transcript_beside(path, agent_id)
  end
  GalaxyAgents::Database.start_agent(
    ledger_session_id, agent_id, agent_type, description, transcript_path,
  ).should_not be_nil
end

def seed_stop(
  agent_id : String,
  ledger_session_id : Int64 = 1_i64,
  last_message : String = "done",
  transcript_path : String? = nil,
) : Nil
  GalaxyAgents::Database.stop_agent(
    ledger_session_id, agent_id, "stopped",
    prompt: transcript_path.try { |path| GalaxyAgents::TranscriptReader.extract_prompt(path) },
    last_message: last_message,
    transcript_path: transcript_path,
    duration_ms: ms_since_start(agent_id, ledger_session_id),
  ).should be_true
end

def seed_wait(
  agent_id : String,
  ledger_session_id : Int64,
  last_message : String,
  transcript_path : String,
) : Nil
  GalaxyAgents::Database.wait_agent(
    ledger_session_id, agent_id,
    prompt: GalaxyAgents::TranscriptReader.extract_prompt(transcript_path),
    last_message: last_message,
    transcript_path: transcript_path,
    duration_ms: ms_since_start(agent_id, ledger_session_id),
  ).should be_true
end

def seed_abandon(agent_id : String, ledger_session_id : Int64 = 1_i64) : Nil
  GalaxyAgents::Database.abandon_agent(ledger_session_id, agent_id).should_not be_nil
end

private def ms_since_start(agent_id : String, ledger_session_id : Int64) : Int64
  started = Time.parse_utc(saved_row(agent_id, ledger_session_id).started_at, "%Y-%m-%d %H:%M:%S")
  (Time.utc - started).total_milliseconds.to_i64
end

# Transcripts live two levels down from the projects root:
# projects/<project>/<session>/subagents/agent-<id>.jsonl
def write_transcript(agent_id : String, lines : Array(String))
  dir = SPEC_CLAUDE_CONFIG_DIR / "projects" /
        "-Users-someone-projects" /
        "11111111-2222-3333-4444-555555555555" / "subagents"
  Dir.mkdir_p(dir)
  File.write(
    dir / "agent-#{agent_id}.jsonl",
    lines.join("\n") + "\n",
  )
end

# The session transcript that owns the agent transcripts above.
#
# Written to the path `AgentOutcome` derives rather than one passed in, so an
# example proves the derivation as well as the scan: `…/<session>/subagents/`
# holds the agents, and `…/<session>.jsonl` is their parent.
def write_parent_transcript(lines : Array(String))
  session = SPEC_CLAUDE_CONFIG_DIR / "projects" /
            "-Users-someone-projects" /
            "11111111-2222-3333-4444-555555555555"
  Dir.mkdir_p(File.dirname(session.to_s))
  File.write("#{session}.jsonl", lines.join("\n") + "\n")
end

# The tool result a background launch leaves: Bash run in the background,
# an Agent run asynchronously, or a task id.
def launch_record(id : String, kind : Symbol = :bash) : String
  result = case kind
           when :agent then {"isAsync" => JSON::Any.new(true), "agentId" => JSON::Any.new(id)}
           when :task  then {"taskId" => JSON::Any.new(id)}
           else             {"backgroundTaskId" => JSON::Any.new(id)}
           end
  {
    "type"          => JSON::Any.new("user"),
    "toolUseResult" => JSON::Any.new(result),
  }.to_json
end

# A launch as Claude Code records it: the tool call, with the description it
# was made with, then its result naming the work and when it started.
def described_launch(
  id : String,
  description : String,
  tool : String = "Bash",
  timestamp : String = "2026-12-09T22:45:38.610Z",
) : Array(String)
  call_id = "toolu_#{id}"
  result = if tool == "Monitor"
             {"persistent" => JSON::Any.new(false), "taskId" => JSON::Any.new(id)}
           else
             {"backgroundTaskId" => JSON::Any.new(id), "stdout" => JSON::Any.new("")}
           end
  call = {
    "type"    => "assistant",
    "message" => {
      "content" => [{
        "type"  => "tool_use",
        "id"    => call_id,
        "name"  => tool,
        "input" => {"command" => "sleep 1", "description" => description},
      }],
    },
  }.to_json
  launched = {
    "type"      => JSON::Any.new("user"),
    "timestamp" => JSON::Any.new(timestamp),
    "message"   => JSON::Any.new({
      "content" => JSON::Any.new([JSON::Any.new({
        "type"        => JSON::Any.new("tool_result"),
        "tool_use_id" => JSON::Any.new(call_id),
      })]),
    }),
    "toolUseResult" => JSON::Any.new(result),
  }.to_json
  [call, launched]
end

# The record Claude Code writes when background work reports back.
def notification_record(id : String, status : String = "completed") : String
  {
    "type"    => "user",
    "message" => {
      "content" => "[SYSTEM NOTIFICATION - NOT USER INPUT]\n\n" \
                   "<task-notification>\n<task-id>#{id}</task-id>\n" \
                   "<status>#{status}</status>\n</task-notification>",
    },
  }.to_json
end

# The line a cancellation leaves in the parent transcript: the TaskStop's
# result, which names the agent it stopped, as text and as an object.
def cancel_record(
  agent_id : String,
  timestamp : String = "2026-08-14T21:05:00.000Z",
) : String
  payload = {
    "message"   => "Successfully stopped task: #{agent_id} (a probe)",
    "task_id"   => agent_id,
    "task_type" => "local_agent",
    "command"   => "a probe",
  }

  {
    "type"      => "user",
    "timestamp" => timestamp,
    "message"   => {
      "content" => [
        {"type" => "tool_result", "content" => payload.to_json},
      ],
    },
    "toolUseResult" => payload,
  }.to_json
end

# Sets when an agent's row last started or waited, which the fixtures' stops,
# in August 2026, are ordered against.
def seen_at(agent_id : String, time : String = "2026-08-14 21:00:00")
  GalaxyAgents::Database.open do |db|
    db.exec("UPDATE agents SET started_at = ?, updated_at = ? WHERE agent_id = ?",
      time, time, agent_id)
  end
end

def error_record(
  text : String = "API Error: Connection lost mid-response.",
  timestamp : String = "2026-08-13T19:45:10.130Z",
) : String
  {
    "type"              => "assistant",
    "isApiErrorMessage" => true,
    "error"             => "server_error",
    "timestamp"         => timestamp,
    "message"           => {
      "role"    => "assistant",
      "content" => [{"type" => "text", "text" => text}],
    },
  }.to_json
end

def clean_record(timestamp : String = "2026-08-13T20:07:02.838Z") : String
  {
    "type"      => "assistant",
    "timestamp" => timestamp,
    "message"   => {
      "role"        => "assistant",
      "stop_reason" => "end_turn",
      "content"     => [{"type" => "text", "text" => "Done."}],
    },
  }.to_json
end

def remove_database
  {"", "-wal", "-shm"}.each do |suffix|
    File.delete?("#{SPEC_DATABASE_PATH}#{suffix}")
  end
end

# Removed again afterwards, or every later example would inherit it.
def with_unreadable_database(&)
  remove_database
  File.write(SPEC_DATABASE_PATH, "not a database\n" * 100)
  yield
ensure
  remove_database
end

# Flush WAL to main DB so subprocess connections
# see recently committed data.
def flush_wal
  GalaxyAgents::Database.open do |db|
    db.exec("PRAGMA wal_checkpoint(PASSIVE)")
  end
end

# Clean up entire test directory after all specs
Spec.after_suite do
  if Dir.exists?(SPEC_CLAUDE_CONFIG_DIR)
    FileUtils.rm_rf(SPEC_CLAUDE_CONFIG_DIR.to_s)
  end
end
