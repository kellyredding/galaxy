require "spec"
require "file_utils"

# Use a temporary directory for config during tests
# SPEC_CLAUDE_CONFIG_DIR simulates ~/.claude for testing.
# Path must contain ".claude/galaxy" for consistency with other Galaxy tools.
# events_spec.cr runs the specs' own program again to open a database beside
# another, which uses the first's scratch folder and makes none of its own.
SPEC_OPENER_PATH       = ENV["GALAXY_TIMELINE_SPEC_OPENER"]?
SPEC_CLAUDE_CONFIG_DIR = SPEC_OPENER_PATH ? Path.new(ENV["GALAXY_CLAUDE_CONFIG_DIR"]) : Path.new(Dir.tempdir) / "galaxy-timeline-test-#{Random.rand(100000)}" / ".claude"
SPEC_GALAXY_DIR        = SPEC_CLAUDE_CONFIG_DIR / "galaxy"
SPEC_CONFIG_DIR        = SPEC_GALAXY_DIR / "timeline"
SPEC_DATA_DIR          = SPEC_GALAXY_DIR / "data"
SPEC_DATABASE_PATH     = SPEC_DATA_DIR / "timeline.db"

# Set all environment variables BEFORE requiring the module
ENV["GALAXY_CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_CONFIG_DIR.to_s
ENV["GALAXY_TIMELINE_CONFIG_DIR"] = SPEC_CONFIG_DIR.to_s
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
ENV["GALAXY_TIMELINE_DATABASE_PATH"] = SPEC_DATABASE_PATH.to_s

# Ensure test directories exist
Dir.mkdir_p(SPEC_CLAUDE_CONFIG_DIR)
Dir.mkdir_p(SPEC_GALAXY_DIR)
Dir.mkdir_p(SPEC_CONFIG_DIR)
Dir.mkdir_p(SPEC_DATA_DIR)

# Tool-level config (no backup settings — those live in shared Galaxy config).
SPEC_DEFAULT_CONFIG = {
  "_schema_version" => "0.0.0",
  "enabled"         => true,
}.to_json
File.write(SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG)

# Shared Galaxy config — disable backups by default in tests to prevent
# real backup operations. This is also reset by Spec.before_each.
SPEC_SHARED_CONFIG = {
  "_schema_version" => "0.0.1",
  "backups"         => {
    "enabled"        => false,
    "retention_days" => 3,
    "path"           => "",
  },
}.to_json
File.write(SPEC_GALAXY_DIR / "config.json", SPEC_SHARED_CONFIG)

# Skip CLI auto-run when loading module for specs
ENV["GALAXY_TIMELINE_SKIP_CLI"] = "1"

require "../src/galaxy_timeline"

# Helper for running the binary in integration tests
# __DIR__ is the spec/ directory, so we go up one level to find build/
BINARY_PATH = Path[__DIR__].parent / "build" / "galaxy-timeline"

lib LibC
  fun dup(fd : Int) : Int
end

# What a command is given, as a program or in this process.
def binary_env : Hash(String, String)
  {
    "GALAXY_CLAUDE_CONFIG_DIR"      => SPEC_CLAUDE_CONFIG_DIR.to_s,
    "GALAXY_TIMELINE_CONFIG_DIR"    => SPEC_CONFIG_DIR.to_s,
    "GALAXY_DIR"                    => SPEC_GALAXY_DIR.to_s,
    "GALAXY_TIMELINE_DATABASE_PATH" => SPEC_DATABASE_PATH.to_s,
    "HOME"                          => ENV["HOME"],
    "PATH"                          => ENV["PATH"],
  }
end

def run_binary(
  args : Array(String) = [] of String,
  stdin : String? = nil,
  extra_env : Hash(String, String) = {} of String => String,
) : NamedTuple(output: String, error: String, status: Int32)
  unless File.exists?(BINARY_PATH)
    raise "Binary not found at #{BINARY_PATH}. Run 'make dev' first."
  end

  # Unset skip cli if it was set
  ENV.delete("GALAXY_TIMELINE_SKIP_CLI")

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

# Runs a command in this process, where another example proves the program. Only
# for one that returns, as an `exit` in it ends the specs, so the status says no
# more. Paths are fixed when the specs load, so extra_env can't move one.
def run_here(
  args : Array(String),
  stdin : String = "",
  extra_env : Hash(String, String) = {} of String => String,
) : NamedTuple(output: String, error: String, status: Int32)
  env = binary_env.merge(extra_env)
  before = env.keys.map { |name| {name, ENV[name]?} }
  input = File.tempfile("galaxy-timeline-spec-input", &.print(stdin))
  output = File.tempfile("galaxy-timeline-spec-output")
  error = File.tempfile("galaxy-timeline-spec-error")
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
    GalaxyTimeline::CLI.run(args.dup)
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

# Clear all data before each test. Integration tests that call
# run_binary can leave behind data. Rather than relying on per-test
# cleanup (which is skipped on assertion failure), wipe everything
# between tests for full isolation.
Spec.before_each do
  db_path = SPEC_DATABASE_PATH.to_s
  next unless File.exists?(db_path)

  begin
    db = DB.open("sqlite3://#{db_path}")
    db.exec("PRAGMA busy_timeout=5000")
    db.exec("DELETE FROM events")
    # Flush WAL back to main DB to prevent unbounded WAL growth from
    # run_binary subprocess writes.
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close
  rescue
    # DB may not exist yet or table may not exist for early specs
  end

  # Reset config files to defaults.
  File.write(SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG)
  File.write(SPEC_GALAXY_DIR / "config.json", SPEC_SHARED_CONFIG)
end

# The row `record` leaves, written by this process. event_spec.cr holds it to
# the program's.
def seed_event(
  event_type : String = "turn:completed",
  source : String = "test",
  occurred_at : String? = nil,
  detail_data : String? = nil,
  duration_identifier : String? = nil,
  ledger_session_id : Int64 = 1_i64,
) : Int64
  id = GalaxyTimeline::Database.record_event(
    ledger_session_id,
    event_type: event_type,
    source: source,
    occurred_at: occurred_at,
    detail_data: detail_data,
    duration_identifier: duration_identifier,
  )
  id.should be > 0
  id
end

# Flush WAL to main DB so subprocess connections see recently committed data.
# Use after Database writes that precede run_binary() subprocess calls.
def flush_wal
  GalaxyTimeline::Database.open do |db|
    db.exec("PRAGMA wal_checkpoint(PASSIVE)")
  end
end

# Clean up entire test directory after all specs
Spec.after_suite do
  FileUtils.rm_rf(SPEC_CLAUDE_CONFIG_DIR.to_s) if Dir.exists?(SPEC_CLAUDE_CONFIG_DIR)
end
