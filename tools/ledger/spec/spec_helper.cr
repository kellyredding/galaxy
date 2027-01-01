require "spec"
require "file_utils"

# Set up test fixtures directory via environment variable
# This must be set BEFORE requiring galaxy_ledger so paths pick it up
SPEC_FIXTURES = Path[__DIR__] / "fixtures"

# Use a temporary directory for config during tests
# SPEC_CLAUDE_CONFIG_DIR simulates ~/.claude for testing hooks install/uninstall
SPEC_CLAUDE_CONFIG_DIR = Path.new(Dir.tempdir) / "galaxy-ledger-test-#{Random.rand(100000)}"
SPEC_GALAXY_DIR        = SPEC_CLAUDE_CONFIG_DIR / "galaxy"
SPEC_CONFIG_DIR        = SPEC_GALAXY_DIR / "ledger"
SPEC_DATA_DIR          = SPEC_GALAXY_DIR / "data"
SPEC_DATABASE_PATH     = SPEC_DATA_DIR / "ledger.db"

# Set all environment variables BEFORE requiring the module
ENV["GALAXY_CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_CONFIG_DIR.to_s
ENV["GALAXY_LEDGER_CONFIG_DIR"] = SPEC_CONFIG_DIR.to_s
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
ENV["GALAXY_LEDGER_DATABASE_PATH"] = SPEC_DATABASE_PATH.to_s

# Where a hook looks for the programs it starts, so that none reaches a real
# one. Nothing is there unless an example puts a stand-in there: on a busy Mac
# each start costs far more than finding nothing.
SPEC_TIMELINE_NOOP = SPEC_GALAXY_DIR / "bin" /
                     "galaxy-timeline"
ENV["GALAXY_TIMELINE_BIN"] = SPEC_TIMELINE_NOOP.to_s

SPEC_AGENTS_NOOP = SPEC_GALAXY_DIR / "bin" /
                   "galaxy-agents"
ENV["GALAXY_AGENTS_BIN"] = SPEC_AGENTS_NOOP.to_s

SPEC_ARTIFACTS_NOOP = SPEC_GALAXY_DIR / "bin" /
                      "galaxy-artifacts"
ENV["GALAXY_ARTIFACTS_BIN"] = SPEC_ARTIFACTS_NOOP.to_s

SPEC_GALAXY_NOOP = SPEC_GALAXY_DIR / "bin" / "galaxy"
ENV["GALAXY_BIN"] = SPEC_GALAXY_NOOP.to_s

# No Claude Code, so an install starts none and writes the form for any version.
# A spec that needs one writes a stand-in and names it here.
SPEC_NO_CLAUDE = SPEC_GALAXY_DIR / "bin" / "no-claude"
ENV["GALAXY_CLAUDE_BIN"] = SPEC_NO_CLAUDE.to_s

# Ensure test directories exist
Dir.mkdir_p(SPEC_CLAUDE_CONFIG_DIR)
Dir.mkdir_p(SPEC_GALAXY_DIR)
Dir.mkdir_p(SPEC_CONFIG_DIR)
Dir.mkdir_p(SPEC_DATA_DIR)
Dir.mkdir_p(SPEC_GALAXY_DIR / "bin")

# Generated from Config.default to include all required fields so
# subprocess Config.from_json never falls back to defaults.
# This is also used by Spec.before_each to reset config between tests,
# preventing config file leakage from tests that write custom configs.
SPEC_DEFAULT_CONFIG = GalaxyLedger::Config.default.to_pretty_json
File.write(SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG)

# Disable backups in shared Galaxy config to prevent unnecessary
# VACUUM INTO operations during tests. Tests that need backups
# enabled should write their own shared config.
SPEC_DEFAULT_SHARED_CONFIG = {
  "_schema_version" => "0.0.1",
  "backups"         => {
    "enabled"        => false,
    "retention_days" => 3,
    "path"           => "",
  },
}.to_json
File.write(SPEC_GALAXY_DIR / "config.json", SPEC_DEFAULT_SHARED_CONFIG)

# Skip CLI auto-run when loading module for specs
ENV["GALAXY_LEDGER_SKIP_CLI"] = "1"

require "../src/galaxy_ledger"

# Helper to read fixture files
def fixture_path(relative_path : String) : Path
  SPEC_FIXTURES / relative_path
end

def read_fixture(relative_path : String) : String
  File.read(fixture_path(relative_path))
end

# Helper for running the binary in integration tests
# __DIR__ is the spec/ directory, so we go up one level to find build/
BINARY_PATH = Path[__DIR__].parent / "build" / "galaxy-ledger"

def run_binary(
  args : Array(String) = [] of String,
  stdin : String? = nil,
  extra_env : Hash(String, String) = {} of String => String,
) : NamedTuple(output: String, error: String, status: Int32)
  unless File.exists?(BINARY_PATH)
    raise "Binary not found at #{BINARY_PATH}. Run 'make dev' first."
  end

  # Unset skip cli if it was set
  ENV.delete("GALAXY_LEDGER_SKIP_CLI")

  input_io : Process::Stdio = Process::Redirect::Close
  if stdin
    input_io = IO::Memory.new(stdin)
  end

  process = Process.new(
    BINARY_PATH.to_s,
    args: args,
    input: input_io,
    output: Process::Redirect::Pipe,
    error: Process::Redirect::Pipe,
    env: binary_env.merge(extra_env),
  )

  # Read output streams
  output_content = process.output.gets_to_end
  error_content = process.error.gets_to_end

  status = process.wait

  {
    output: output_content,
    error:  error_content,
    status: status.exit_code,
  }
end

# The environment the binary runs under in specs: every path pointed into
# the test sandbox, and anything inherited from a surrounding session
# cleared.
def binary_env : Hash(String, String)
  {
    "GALAXY_CLAUDE_CONFIG_DIR"    => SPEC_CLAUDE_CONFIG_DIR.to_s,
    "GALAXY_LEDGER_CONFIG_DIR"    => SPEC_CONFIG_DIR.to_s,
    "GALAXY_DIR"                  => SPEC_GALAXY_DIR.to_s,
    "GALAXY_LEDGER_DATABASE_PATH" => SPEC_DATABASE_PATH.to_s,
    "GALAXY_TIMELINE_BIN"         => SPEC_TIMELINE_NOOP.to_s,
    "GALAXY_AGENTS_BIN"           => SPEC_AGENTS_NOOP.to_s,
    "GALAXY_ARTIFACTS_BIN"        => SPEC_ARTIFACTS_NOOP.to_s,
    "GALAXY_BIN"                  => SPEC_GALAXY_NOOP.to_s,
    "GALAXY_CLAUDE_BIN"           => SPEC_NO_CLAUDE.to_s,
    "HOME"                        => ENV["HOME"],
    # No git: most hooks ask it for the branch, one more start each. /bin has
    # ps and what the stand-ins use. An example about the branch passes PATH.
    "PATH" => "/bin",
    # Clear CLAUDE_CLI_SESSION_ID so subprocesses don't inherit it from
    # the parent environment (e.g., when specs run inside a Claude Persona
    # session). Tests that need it set should pass it via extra_env.
    "CLAUDE_CLI_SESSION_ID" => "",
    # Clear GALAXY_DRIVEN for the same reason: specs run inside a driven
    # session must see the hooks as a person's own. Tests that need it set
    # should pass it via extra_env.
    "GALAXY_DRIVEN" => "",
    # Clear CLAUDECODE so subprocesses (e.g., ones that spawn Claude CLI)
    # don't hit the "nested session" detection and refuse to
    # start. Galaxy.app does the same when launching child processes.
    "CLAUDECODE" => "",
    # Clear editor env vars so they don't leak into tests.
    # Tests that need these set should pass them via extra_env.
    "VISUAL" => "",
    "EDITOR" => "",
  }
end

lib LibC
  fun dup(fd : Int) : Int
end

# A hook run_here runs sees these specs as its parent, as a built one they start
# does. It starts its own program to read usage and to publish, and here that is
# the specs, so its path names nothing.
class Process
  class_property? hook_here = false

  def self.ppid : Int64
    hook_here? ? pid : previous_def
  end

  def self.executable_path : String?
    hook_here? ? "/nonexistent/galaxy-ledger" : previous_def
  end

  # Given the pid of each program these specs are about to wait for, so a
  # stand-in can hold until the hook run_here runs is seen to wait on it.
  class_property on_wait : Proc(Int64, Nil)?

  def wait : Process::Status
    Process.on_wait.try &.call(pid)
    previous_def
  end
end

private def as_hook(&)
  Process.hook_here = true
  yield
ensure
  Process.hook_here = false
  # on-message-display ignores it.
  Signal::TERM.reset
end

# CLI.run skips a hook whose `claude` runs inside a session, which these specs
# may, so run_here calls these itself.
private def run_hook_here(command : String)
  case command
  when "on-clear"              then GalaxyLedger::Hooks::OnClear.new.run
  when "on-compact"            then GalaxyLedger::Hooks::OnCompact.new.run
  when "on-idle"               then GalaxyLedger::Hooks::OnIdle.new.run
  when "on-message-display"    then GalaxyLedger::Hooks::OnMessageDisplay.new.run
  when "on-permission-request" then GalaxyLedger::Hooks::OnPermissionRequest.new.run
  when "on-post-tool-use"      then GalaxyLedger::Hooks::OnPostToolUse.new.run
  when "on-resume"             then GalaxyLedger::Hooks::OnResume.new.run
  when "on-session-end"        then GalaxyLedger::Hooks::OnSessionEnd.new.run
  when "on-startup"            then GalaxyLedger::Hooks::OnStartup.new.run
  when "on-stop"               then GalaxyLedger::Hooks::OnStop.new.run
  when "on-stop-failure"       then GalaxyLedger::Hooks::OnStopFailure.new.run
  when "on-subagent-start"     then GalaxyLedger::Hooks::OnSubagentStart.new.run
  when "on-subagent-stop"      then GalaxyLedger::Hooks::OnSubagentStop.new.run
  when "on-user-prompt-submit" then GalaxyLedger::Hooks::OnUserPromptSubmit.new.run
  else                              raise "no direct call for #{command}"
  end
end

# Runs a command or hook in this process, where another example proves the
# program. Only for one that returns, as an `exit` in it ends the specs, so the
# status says no more. through_cli adds what CLI.run checks before a hook.
def run_here(
  args : Array(String),
  stdin : String = "",
  extra_env : Hash(String, String) = {} of String => String,
  through_cli : Bool = false,
) : NamedTuple(output: String, error: String, status: Int32)
  env = binary_env.merge(extra_env)
  before = env.keys.map { |name| {name, ENV[name]?} }
  input = File.tempfile("galaxy-ledger-spec-input", &.print(stdin))
  output = File.tempfile("galaxy-ledger-spec-output")
  error = File.tempfile("galaxy-ledger-spec-error")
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
    if args.first?.try(&.starts_with?("on-"))
      as_hook do
        args.size == 1 && !through_cli ? run_hook_here(args.first) : GalaxyLedger::CLI.run(args.dup)
      end
    else
      GalaxyLedger::CLI.run(args.dup)
    end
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

# Clear all session data before each test. Integration tests that call
# run_binary can leave behind sessions, PID mappings, and identifier
# mappings. Rather than relying on per-test cleanup (which is skipped on
# assertion failure), wipe everything between tests for full isolation.
#
# Uses a direct DB.open (bypassing Database.open's migration machinery)
# to avoid "database is locked" flakes caused by pool connections not
# fully releasing before the next Database.open call.
Spec.before_each do
  db_path = SPEC_DATABASE_PATH.to_s

  # A spec that deleted the database leaves the next one to create it, and a
  # new database stamps today as the transcripts floor; make it here, so the
  # delete below clears that floor too.
  GalaxyLedger::Database.create_schema unless File.exists?(db_path)

  begin
    db = DB.open("sqlite3://#{db_path}")
    db.exec("PRAGMA busy_timeout=5000")
    # With no floor, Spend keeps the old token figure on every day; a spec
    # about transcript tokens sets its own.
    db.exec("DELETE FROM schema_info WHERE key = 'transcripts_since'")
    db.exec("DELETE FROM ledger_session_pids")
    db.exec("DELETE FROM ledger_session_identifiers")
    db.exec("DELETE FROM ledger_session_files")
    db.exec("DELETE FROM ledger_session_daily_usages")
    db.exec("DELETE FROM ledger_sessions")
    # Flush WAL back to main DB to prevent unbounded WAL growth from
    # run_binary subprocess writes. Without this, the WAL grows across
    # integration tests until a subprocess checkpoint corrupts it.
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close
  rescue
    # DB may not exist yet or table may not exist for early specs
  end

  # Reset config file to defaults. Tests that write custom configs
  # (e.g., backup integration, config migration) can leak state to
  # later tests that depend on Config.load behavior.
  File.write(SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG)

  # Reset shared Galaxy config to defaults (backups disabled).
  File.write(SPEC_GALAXY_DIR / "config.json", SPEC_DEFAULT_SHARED_CONFIG)
end

# Flush WAL to main DB so subprocess connections see
# recently committed data. Use after Database writes
# that precede run_binary() subprocess calls.
# Uses TRUNCATE mode to guarantee a full checkpoint —
# PASSIVE can skip pages if concurrent readers/writers
# hold locks.
def flush_wal
  GalaxyLedger::Database.open do |db|
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
  end
end

# Flush WAL and verify a session is visible to a new
# process. The in-process connection can see WAL data
# that a subprocess cannot — so verification must use
# a subprocess (sqlite3) to prove the checkpoint landed.
# Retries up to 5 times with 100ms sleeps to handle
# concurrent fiber contention on the WAL.
def flush_wal_for(session_id : String, retries = 5)
  db_path = SPEC_DATABASE_PATH.to_s
  query = "SELECT ledger_session_id " \
          "FROM ledger_session_identifiers " \
          "WHERE session_identifier = '#{session_id}'"

  retries.times do |i|
    GalaxyLedger::Database.open do |db|
      db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    end

    # Verify via subprocess — proves a new process
    # connection sees the data.
    output = IO::Memory.new
    status = Process.run(
      "sqlite3",
      [db_path, query],
      output: output,
      error: Process::Redirect::Close,
    )
    result = output.to_s.strip
    return if status.success? && !result.empty?

    sleep 100.milliseconds if i < retries - 1
  end
end

# A session whose claude is this process, as a hook sees it, on `old_sid`, and
# the id a /clear gave it that no hook has made current.
def session_behind_a_clear : {Int64, String, String}
  n = Random.rand(1_000_000)
  old_sid, new_sid = "before-clear-#{n}", "after-clear-#{n}"
  ledger_id = GalaxyLedger::Database.create_session(old_sid, claude_pid: Process.pid.to_i64)
  flush_wal
  {ledger_id, old_sid, new_sid}
end

def current_identifier_of(ledger_session_id : Int64) : String?
  GalaxyLedger::Database.get_session_by_id(ledger_session_id).try(&.current_session_identifier)
end

# Leave an identifier's or pid's mapping naming a session that can't be read,
# so its lookup fails as one would on a database error.
def unreadable_identifier(session_identifier : String)
  DB.open("sqlite3://#{SPEC_DATABASE_PATH}") do |db|
    db.exec("UPDATE ledger_session_identifiers SET ledger_session_id = 'unreadable' WHERE session_identifier = ?", session_identifier)
  end
end

def unreadable_pid(claude_pid : Int64)
  DB.open("sqlite3://#{SPEC_DATABASE_PATH}") do |db|
    db.exec("UPDATE ledger_session_pids SET ledger_session_id = 'unreadable' WHERE claude_pid = ?", claude_pid)
  end
end

# A parent transcript, optionally ending in its hand-off to the fork, and the
# fork's transcript beside it, opening with a record copied from the parent.
def with_fork_transcripts(
  parent_sid : String,
  launch_id : String,
  fork_sid : String,
  handed_off : Bool,
  copied_records : Bool = true,
  &
)
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-spec-fork-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  File.open(dir / "#{parent_sid}.jsonl", "w") do |f|
    f.puts(%|{"type":"assistant","sessionId":"#{parent_sid}","session_id":"#{launch_id}"}|)
    if handed_off
      f.puts(%|{"type":"continued-in","sessionId":"#{parent_sid}","continuedInSessionId":"#{fork_sid}"}|)
    end
  end
  fork_path = dir / "#{fork_sid}.jsonl"
  File.open(fork_path, "w") do |f|
    if copied_records
      f.puts(%|{"type":"attachment","sessionId":"#{fork_sid}","session_id":"#{launch_id}"}|)
    end
    f.puts(%|{"type":"user","sessionId":"#{fork_sid}","session_id":"#{fork_sid}"}|)
  end

  begin
    yield fork_path.to_s
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end

# The transcript path claude --resume --fork-session gives its fork's
# SessionStart hook, which names a file not yet written.
def resumed_fork_transcript(fork_sid : String) : String
  (Path.new(Dir.tempdir) / "galaxy-ledger-spec-unwritten-#{Random.rand(100000)}" / "#{fork_sid}.jsonl").to_s
end

# A session's usage row for today on the 'oneshot' partition, the kind
# earlier ledgers wrote and the spend queries still read.
def seed_oneshot_usage(
  ledger_session_id : Int64,
  cost_usd : Float64,
  tokens : Int64,
)
  GalaxyLedger::Database.open do |db|
    db.exec(
      <<-SQL,
        INSERT INTO ledger_session_daily_usages (
          ledger_session_id, date, process_key,
          oneshot_cost_usd, oneshot_tokens
        ) VALUES (?, ?, 'oneshot', ?, ?)
      SQL
      ledger_session_id, GalaxyLedger::LedgerTime.today_str, cost_usd, tokens,
    )
  end
end

# A transcript JSONL holding the queue-operation records Claude Code
# writes for messages typed while a turn is running, yielded by path.
#
# Each entry is an operation and the content it names — `["remove",
# "hello"]` for a message folded into the running turn, `["dequeue",
# ""]` for the queue draining. Stamped a millisecond apart and a minute
# back, so all of them precede a cutoff left at its default.
def with_queue_transcript(
  entries : Array(Tuple(String, String)),
  &
)
  base = Time.utc - 1.minute
  timed = entries.map_with_index do |(operation, content), i|
    {operation, content, base + i.milliseconds}
  end
  with_queue_transcript(timed) { |path| yield path }
end

# The same, with each entry placed at an explicit instant — for specs
# that put a record on one side of a cutoff or the other.
def with_queue_transcript(
  entries : Array(Tuple(String, String, Time)),
  &
)
  file = File.tempfile("queue-transcript", ".jsonl") do |io|
    entries.each do |(operation, content, at)|
      io.puts({
        "type"      => "queue-operation",
        "operation" => operation,
        "timestamp" => at.to_utc.to_s("%Y-%m-%dT%H:%M:%S.%LZ"),
        "sessionId" => "spec-session",
        "content"   => content,
      }.to_json)
    end
  end

  begin
    yield file.path
  ensure
    file.delete rescue nil
  end
end

# The records Claude Code writes around a queued message and a turn's end, for
# specs to assemble a transcript from. `at` and `queued_at` are offsets in
# seconds from one instant a minute back.
TRANSCRIPT_BASE = Time.utc - 1.minute

def transcript_stamp(at : Number) : String
  (TRANSCRIPT_BASE + at.seconds).to_s("%Y-%m-%dT%H:%M:%S.%LZ")
end

def transcript_ms(at : Number) : Int64
  Time.parse_rfc3339(transcript_stamp(at)).to_unix_ms
end

# A queue-operation record. With no `content` it has none, as some have not.
def queue_record(operation : String, at : Number, content : String? = nil, session : String = "spec-session", reason : String? = nil) : String
  JSON.build do |json|
    json.object do
      json.field "type", "queue-operation"
      json.field "operation", operation
      json.field "timestamp", transcript_stamp(at)
      json.field "sessionId", session
      json.field "content", content if content
      json.field "reason", reason if reason
    end
  end
end

# A queued message delivered as a prompt of its own.
def delivered_record(text : String, queued_at : Number, at : Number, meta : Bool = false) : String
  {
    "type"         => "user",
    "timestamp"    => transcript_stamp(at),
    "promptSource" => "queued",
    "sentAtMs"     => transcript_ms(queued_at),
    "isMeta"       => meta,
    "message"      => {"role" => "user", "content" => text},
  }.to_json
end

# A queued message folded into the turn already running.
def folded_record(text : String, queued_at : Number, at : Number) : String
  {
    "type"       => "attachment",
    "timestamp"  => transcript_stamp(at),
    "attachment" => {"type" => "queued_command", "prompt" => text, "timestamp" => transcript_stamp(queued_at)},
  }.to_json
end

# A prompt sent to an idle agent, which was never queued.
def typed_record(text : String, at : Number) : String
  {"type" => "user", "timestamp" => transcript_stamp(at), "message" => {"role" => "user", "content" => text}}.to_json
end

def reply_record(at : Number, api_error : Bool = false) : String
  {
    "type"              => "assistant",
    "timestamp"         => transcript_stamp(at),
    "isApiErrorMessage" => api_error,
    "message"           => {"role" => "assistant", "content" => [{"type" => "text", "text" => "A reply."}]},
  }.to_json
end

def turn_end_record(at : Number, subtype : String = "turn_duration") : String
  {"type" => "system", "subtype" => subtype, "timestamp" => transcript_stamp(at)}.to_json
end

def with_transcript(lines : Array(String), &)
  file = File.tempfile("turn-transcript", ".jsonl") do |io|
    lines.each { |line| io.puts(line) }
  end
  begin
    yield file.path
  ensure
    file.delete rescue nil
  end
end

# Whether a line of a recorded timeline log is an `event_type` record whose
# arguments also hold `args`, such as the ledger session it should be on.
def record_of?(line : String, event_type : String, args : String = "") : Bool
  line.includes?("--event-type #{event_type} ") && line.includes?(args)
end

# The detail data of the first such record.
def recorded_detail(log : Path, event_type : String, args : String = "") : JSON::Any
  lines = File.read(log).lines
  index = lines.index! { |line| record_of?(line, event_type, args) }
  JSON.parse(lines[index + 1])
end

# A hook records without waiting, so its record lands a moment after it exits.
def wait_for_record(log : Path, event_type : String, args : String = "", timeout : Time::Span = 1.minute) : JSON::Any
  deadline = Time.monotonic + timeout
  until File.read(log).lines.any? { |line| record_of?(line, event_type, args) }
    raise "no #{event_type} record holding #{args.inspect} came within #{timeout}" if Time.monotonic > deadline
    sleep 20.milliseconds
  end
  recorded_detail(log, event_type, args)
end

# One transcript line for an API request, as Claude Code writes an assistant
# record: counts are input, output, cache write and cache read.
def usage_record(
  request_id : String,
  at : Time,
  counts : Array(Int32 | Int64),
  session : String = "spec-conv",
  model : String = "claude-spec-model",
) : String
  {
    "type"      => "assistant",
    "sessionId" => session,
    "requestId" => request_id,
    "timestamp" => at.to_utc.to_s("%Y-%m-%dT%H:%M:%S.%LZ"),
    "message"   => {
      "id"    => "msg_#{request_id}",
      "model" => model,
      "usage" => {
        "input_tokens"                => counts[0],
        "output_tokens"               => counts[1],
        "cache_creation_input_tokens" => counts[2],
        "cache_read_input_tokens"     => counts[3],
      },
    },
  }.to_json
end

# A session's 'transcripts' token columns summed over its records (or one
# day's): input, output, cache write, cache read.
def transcript_tokens(ledger_session_id : Int64, date : String? = nil) : Array(Int64)
  GalaxyLedger::Database.open do |db|
    db.query_one(
      <<-SQL,
        SELECT COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0),
               COALESCE(SUM(cache_write_tokens), 0), COALESCE(SUM(cache_read_tokens), 0)
        FROM ledger_session_daily_usages
        WHERE ledger_session_id = ? AND process_key = 'transcripts' AND (? IS NULL OR date = ?)
      SQL
      ledger_session_id, date, date,
      as: {Int64, Int64, Int64, Int64},
    ).to_a
  end
end

# The reader runs detached from a hook, so its counts land a moment later.
def wait_for_transcript_tokens(ledger_session_id : Int64, timeout : Time::Span = 1.minute) : Array(Int64)
  deadline = Time.monotonic + timeout
  loop do
    counts = transcript_tokens(ledger_session_id)
    return counts if counts.sum > 0 || Time.monotonic > deadline
    sleep 50.milliseconds
  end
end

# A folder for transcript fixtures, removed afterwards.
def with_transcript_dir(&)
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-transcripts-#{Random.rand(1_000_000)}"
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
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

# What the stand-in at `path` runs, or nil where there is none.
def stand_in_script(path : Path) : String?
  File.read("#{path}.body") if File.symlink?(path)
end

# Puts `script` at `path` for the block, then what was there before, if anything.
def with_stand_in(path : Path, script : String, &)
  before = stand_in_script(path)
  write_stand_in(path, script)
  begin
    yield
  ensure
    if before
      write_stand_in(path, before)
    else
      File.delete?(path)
      File.delete?("#{path}.body")
    end
  end
end

# A timeline program that does nothing, for where the ledger's next step hangs
# on one having run: with none, it writes no queued turn and drops no orphan.
def with_silent_timeline(&)
  with_stand_in(SPEC_TIMELINE_NOOP, "exit 0\n") { yield }
end

# Runs the block and returns once every program it started, and all those they
# started, have ended: each inherits the write end of a pipe, read to its end.
def to_the_last_child(&)
  reader, writer = IO.pipe
  # F_DUPFD: an inherited copy above 9, where no stand-in's redirection closes it.
  held = IO::FileDescriptor.new(LibC.fcntl(writer.fd, 0, 10))
  writer.close
  reader.read_timeout = 2.minutes
  begin
    result = yield
    held.close
    reader.gets_to_end
    result
  ensure
    held.close
    reader.close
  end
end

# Yields the log of a stand-in timeline, which appends each record under a lock
# (the one line in a named pipe), then runs `then_run` with it in "$*". It logs
# only for this block: an earlier example's hooks may still be recording.
def with_recorded_timeline(then_run : String = "", &)
  log = Path.new(Dir.tempdir) /
        "galaxy-ledger-timeline-#{Random.rand(100000)}.log"
  lock = "#{log}.lock"
  File.write(log, "")
  LibC.mkfifo(lock, 0o600).should eq(0)
  # Open both ways for the block, so the pipe keeps the line while nothing reads.
  holder = File.new(lock, "r+")
  holder.puts("lock")
  holder.flush
  ENV["GALAXY_SPEC_TIMELINE_LOG"] = log.to_s

  script = <<-SH
  [ "$GALAXY_SPEC_TIMELINE_LOG" = "#{log}" ] && [ -p "#{lock}" ] || exit 0
  body=
  separator=
  newline='
  '
  while IFS= read -r line || [ -n "$line" ]; do
    body=$body$separator$line
    separator=$newline
  done
  exec 3<>"#{lock}"
  IFS= read -r token <&3
  printf '%s\\n%s\\n' "$*" "$body" >> "#{log}"
  printf '%s\\n' "$token" >&3
  exec 3>&-
  #{then_run}
  exit 0
  SH

  begin
    with_stand_in(SPEC_TIMELINE_NOOP, script) { yield log }
  ensure
    ENV.delete("GALAXY_SPEC_TIMELINE_LOG")
    File.delete?(lock)
    holder.close
    File.delete?(log)
  end
end

# Over 200 KB in characters of one to four bytes, its lines numbered so a
# missing or repeated part shows.
def long_text : String
  String.build do |text|
    line = 0
    while text.bytesize <= 200 * 1024
      text << (line += 1) << " é — 漢字 🌌 \"quoted\"\n"
    end
  end
end

# The detail data a program was given: these fields, in this order.
def should_be_detail(received : String, expected)
  detail = JSON.parse(received)
  wanted = JSON.parse(expected.to_json)
  detail.as_h.keys.should eq(wanted.as_h.keys)
  # Not `eq`, which would print both long texts.
  (detail == wanted).should be_true
end

# One hook's hand-over of a turn's text, for `it_hands_over_whole`.
record Handover,
  hook : String,
  stdin : String,
  # Given the program's arguments, its input and what the hook printed.
  check : Proc(Array(String), String, String, Nil),
  # Given what the hook printed when the program isn't there.
  went_on : Proc(String, Nil),
  program : String = "GALAXY_TIMELINE_BIN",
  # The hook runs the program once before it hands the text over.
  runs_it_first : Bool = false

# What `stat` calls /dev/null, and so a closed stream.
def null_device : String
  output = IO::Memory.new
  Process.run("/usr/bin/stat", ["-f", "%HT %Hr,%Lr", "/dev/null"], output: output)
  output.to_s.strip
end

# A stand-in for the program a hook hands a turn's text to. It answers any
# other call as a recorded event, and holds the one with the text, unread,
# until `read` is called.
class StandIn
  getter bin : Path
  # The hook's TMPDIR, so whatever it leaves there shows.
  getter tmp : Path

  def initialize(@dir : Path)
    @bin = @dir / "program"
    @tmp = @dir / "tmp"
    Dir.mkdir_p(@tmp)
    write_stand_in(@bin, <<-SH)
    dir='#{@dir}'
    case " $* " in
      *-stdin" "*) ;;
      *)
        [ -e "$dir/leave" ] && rm "$0"
        echo '{"id":1}'
        exit 0 ;;
    esac
    printf '%s\\n' "$@" > "$dir/args.part" && mv "$dir/args.part" "$dir/args"
    while [ ! -e "$dir/read" ]; do [ -d "$dir" ] || exit 0; sleep 0.02; done
    /usr/bin/stat -f '%HT %Lp %l' > "$dir/stdin"
    /usr/bin/stat -f '%HT %Hr,%Lr' <&1 > "$dir/stdout"
    /usr/bin/stat -f '%HT %Hr,%Lr' <&2 > "$dir/stderr"
    cat > "$dir/text.part" && mv "$dir/text.part" "$dir/text"
    SH
  end

  # Removing the folder also ends a stand-in still holding its input.
  def self.open(&)
    dir = Path.new(File.tempname("galaxy-ledger-stand-in", nil))
    begin
      yield new(dir)
    ensure
      FileUtils.rm_rf(dir.to_s)
    end
  end

  def read
    File.write(@dir / "read", "")
  end

  def remove(runs_it_first : Bool)
    runs_it_first ? File.write(@dir / "leave", "") : File.delete(@bin)
  end

  # A file the stand-in writes, once it has.
  def wait_for(name : String) : String
    deadline = Time.monotonic + 1.minute
    until File.exists?(@dir / name)
      raise "the stand-in never wrote #{name}" if Time.monotonic > deadline
      sleep 20.milliseconds
    end
    File.read(@dir / name)
  end

  # Long, because a loaded machine makes a hook slow.
  def run(handover : Handover) : String
    ENV.delete("GALAXY_LEDGER_SKIP_CLI")
    output = IO::Memory.new
    hook = Process.new(
      BINARY_PATH.to_s,
      args: [handover.hook],
      env: binary_env.merge({handover.program => @bin.to_s, "TMPDIR" => @tmp.to_s}),
      input: IO::Memory.new(handover.stdin),
      output: output,
      error: Process::Redirect::Close,
    )
    ended = Channel(Process::Status).new(1)
    spawn { ended.send(hook.wait) }
    select
    when status = ended.receive
      status.success?.should be_true
    when timeout(2.minutes)
      # Gone already if it's the stand-in that still holds the hook's output.
      hook.signal(Signal::KILL) rescue nil
      read
      ended.receive
      raise "#{handover.hook} hadn't ended and let go of its output after 2 minutes"
    end
    output.to_s
  end
end

# The ways the program a hook hands a turn's text to can behave. The block
# leaves the session as the hook should find it, and says what the hook is
# given and what should come of it.
def it_hands_over_whole(file = __FILE__, line = __LINE__, end_line = __END_LINE__, &setup : -> Handover)
  it "is gone before a slow program reads a long text, which gets it whole as a file only its owner can read", file, line, end_line do
    handover = setup.call
    StandIn.open do |program|
      output = program.run(handover)
      Dir.children(program.tmp).should be_empty
      program.read
      received = program.wait_for("text")

      handover.check.call(program.wait_for("args").lines, received, output)
      # No links left: its name was gone before the program read it.
      program.wait_for("stdin").strip.should eq("Regular File 600 0")
      null = null_device
      program.wait_for("stdout").strip.should eq(null)
      program.wait_for("stderr").strip.should eq(null)
      Dir.children(program.tmp).should be_empty
    end
  end

  it "ends as it did when the program isn't there", file, line, end_line do
    handover = setup.call
    StandIn.open do |program|
      program.remove(handover.runs_it_first)
      output = program.run(handover)

      File.exists?(program.bin).should be_false
      handover.went_on.call(output)
      Dir.children(program.tmp).should be_empty
    end
  end
end

# A live process that `ps` reports as `claude`, yielded by pid and
# torn down afterwards.
#
# A symlink to /bin/sleep rather than a copy: `ps -o comm=` reports the
# path the process was executed by, so the symlink's name is what shows
# up, while the bytes being run are still the signed system binary. A
# *copy* named claude loses its code signature and is killed the
# instant it execs; a shell script named claude reports its interpreter
# (`/bin/sh`) instead of itself. Both were tried.
def with_fake_claude(&)
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-spec-claude-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  link = dir / "claude"
  File.symlink("/bin/sleep", link.to_s)

  # Long enough to outlive any give-up limit; the block's end kills it.
  process = Process.new(link.to_s, args: ["600"],
    output: Process::Redirect::Close,
    error: Process::Redirect::Close)

  # `ps` cannot see it until it has execed.
  deadline = Time.monotonic + 1.minute
  until GalaxyLedger::Hooks::TurnState.claude_process?(process.pid.to_i64) || Time.monotonic > deadline
    sleep 25.milliseconds
  end

  begin
    yield process.pid.to_i64
  ensure
    process.signal(Signal::KILL) rescue nil
    process.wait rescue nil
    FileUtils.rm_rf(dir.to_s)
  end
end

# Clean up entire test directory after all specs (includes sessions, config, data, etc.)
Spec.after_suite do
  FileUtils.rm_rf(SPEC_CLAUDE_CONFIG_DIR.to_s) if Dir.exists?(SPEC_CLAUDE_CONFIG_DIR)
end
