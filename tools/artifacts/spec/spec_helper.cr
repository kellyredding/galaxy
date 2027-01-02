require "spec"
require "file_utils"

# Use a temporary directory for config during tests
# SPEC_CLAUDE_CONFIG_DIR simulates ~/.claude for testing skills install/uninstall
# Path must contain ".claude/galaxy" for SkillsManager.galaxy_symlink? to
# recognise our symlinks as Galaxy-managed (GALAXY_MARKER = ".claude/galaxy").
# open_spec.cr runs the specs' own program again to open a database beside
# another, which uses the first's scratch folder and makes none of its own.
SPEC_OPENER_PATH       = ENV["GALAXY_ARTIFACTS_SPEC_OPENER"]?
SPEC_CLAUDE_CONFIG_DIR = SPEC_OPENER_PATH ? Path.new(ENV["GALAXY_CLAUDE_CONFIG_DIR"]) : Path.new(Dir.tempdir) / "galaxy-artifacts-test-#{Random.rand(100000)}" / ".claude"
SPEC_GALAXY_DIR        = SPEC_CLAUDE_CONFIG_DIR / "galaxy"
SPEC_CONFIG_DIR        = SPEC_GALAXY_DIR / "artifacts"
SPEC_DATA_DIR          = SPEC_GALAXY_DIR / "data"
SPEC_DATABASE_PATH     = SPEC_DATA_DIR / "artifacts.db"

# Set all environment variables BEFORE requiring the module
ENV["GALAXY_CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_CONFIG_DIR.to_s
ENV["GALAXY_ARTIFACTS_CONFIG_DIR"] = SPEC_CONFIG_DIR.to_s
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s
ENV["GALAXY_ARTIFACTS_DATABASE_PATH"] = SPEC_DATABASE_PATH.to_s

# Nothing is installed here, so publishing starts no program and reaches no real
# timeline. A spec that needs a galaxy-timeline puts one there.
SPEC_TIMELINE_BIN = SPEC_GALAXY_DIR / "bin" /
                    "galaxy-timeline"
ENV["GALAXY_TIMELINE_BIN"] = SPEC_TIMELINE_BIN.to_s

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

# Tool-level config (no longer includes backup settings).
SPEC_DEFAULT_CONFIG = {
  "_schema_version" => "0.0.0",
  "enabled"         => true,
  "auto_detect"     => true,
}.to_json
File.write(SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG)

# Shared Galaxy config with backups disabled by default for test safety.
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
ENV["GALAXY_ARTIFACTS_SKIP_CLI"] = "1"

require "../src/galaxy_artifacts"

# Helper for running the binary in integration tests
# __DIR__ is the spec/ directory, so we go up one level to find build/
BINARY_PATH = Path[__DIR__].parent / "build" / "galaxy-artifacts"

lib LibC
  fun dup(fd : Int) : Int
end

# What a command is given, as a program or in this process.
def binary_env : Hash(String, String)
  {
    "GALAXY_CLAUDE_CONFIG_DIR"       => SPEC_CLAUDE_CONFIG_DIR.to_s,
    "GALAXY_ARTIFACTS_CONFIG_DIR"    => SPEC_CONFIG_DIR.to_s,
    "GALAXY_DIR"                     => SPEC_GALAXY_DIR.to_s,
    "GALAXY_ARTIFACTS_DATABASE_PATH" => SPEC_DATABASE_PATH.to_s,
    "GALAXY_TIMELINE_BIN"            => SPEC_TIMELINE_BIN.to_s,
    "GALAXY_DRIVEN"                  => "",
    "HOME"                           => ENV["HOME"],
    "PATH"                           => ENV["PATH"],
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
  ENV.delete("GALAXY_ARTIFACTS_SKIP_CLI")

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
  input = File.tempfile("galaxy-artifacts-spec-input", &.print(stdin))
  output = File.tempfile("galaxy-artifacts-spec-output")
  error = File.tempfile("galaxy-artifacts-spec-error")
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
    GalaxyArtifacts::CLI.run(args.dup)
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
    db.exec("DELETE FROM artifact_annotations")
    db.exec("DELETE FROM artifact_reviews")
    db.exec("DELETE FROM artifacts")
    # Flush WAL back to main DB to prevent unbounded WAL growth from
    # run_binary subprocess writes.
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close
  rescue
    # DB may not exist yet or table may not exist for early specs
  end

  # Reset config files to defaults.
  File.write(SPEC_CONFIG_DIR / "config.json", SPEC_DEFAULT_CONFIG)
  File.write(SPEC_GALAXY_DIR / "config.json", SPEC_DEFAULT_SHARED_CONFIG)

  # Clean up artifact storage directory
  artifacts_dir = SPEC_DATA_DIR / "artifacts"
  FileUtils.rm_rf(artifacts_dir.to_s) if Dir.exists?(artifacts_dir)
end

# Flush WAL to main DB so subprocess connections see recently committed data.
# Use after Database writes that precede run_binary() subprocess calls.
def flush_wal
  GalaxyArtifacts::Database.open do |db|
    db.exec("PRAGMA wal_checkpoint(PASSIVE)")
  end
end

# The row and stored copy `save --source-path` leaves, written by this process.
# artifact_spec.cr holds it to the program's.
def seed_artifact(
  source : String,
  title : String,
  artifact_type : String? = nil,
  mime_type : String? = nil,
  ledger_session_id : Int64 = 1_i64,
) : Int32
  path = File.expand_path(source, home: true)
  filename = File.basename(path)
  result = GalaxyArtifacts::Database.save_artifact(
    ledger_session_id,
    title: title,
    artifact_type: artifact_type || GalaxyArtifacts::CLI.default_artifact_type(filename, path),
    mime_type: mime_type || GalaxyArtifacts::CLI.mime_type_from_extension(filename),
    original_filename: filename,
    stored_path: "",
    source_path: path,
    file_size: GalaxyArtifacts::ArtifactStorage.file_size(path),
    content_hash: GalaxyArtifacts::ArtifactStorage.file_hash(path),
  )
  result.action.insert?.should be_true
  stored = GalaxyArtifacts::ArtifactStorage.store(ledger_session_id, result.number, path, filename)
  GalaxyArtifacts::Database.update_artifact_stored_path(ledger_session_id, result.number, stored.not_nil!)
  result.number
end

# The rows `annotation create` and `review create` write, written by this
# process. review_spec.cr holds them to the program's.
def seed_annotation(
  artifact_id : Int64,
  content : String,
  anchor_data : String = %({"type":"whole_file"}),
) : Nil
  content_hash = GalaxyArtifacts::Database.open do |db|
    db.query_one("SELECT content_hash FROM artifacts WHERE id = ?", artifact_id, as: String)
  end
  GalaxyArtifacts::Database.save_annotation(
    artifact_id, content, JSON.parse(anchor_data).to_json, content_hash,
  ).should_not be_nil
end

def seed_review(artifact_id : Int64) : Nil
  GalaxyArtifacts::Database.save_review(artifact_id).should_not be_nil
end

# Installs a timeline that writes down each record it is given, and yields a
# wait for the record holding the given text: publishing is detached.
def with_recording_timeline(& : Proc(String, String) ->)
  log = (SPEC_GALAXY_DIR / "recorded_timeline.log").to_s
  File.delete?(log)
  write_stand_in(
    SPEC_TIMELINE_BIN,
    "IFS= read -r detail\nprintf '%s %s\\n' \"$*\" \"$detail\" >> '#{log}'\n",
  )
  wait_for = ->(text : String) do
    deadline = Time.monotonic + 1.minute
    loop do
      records = File.exists?(log) ? File.read_lines(log, chomp: false) : [] of String
      found = records.find { |line| line.includes?(text) && line.ends_with?('\n') }
      break found.chomp if found
      raise "no timeline record holding #{text}" if Time.monotonic > deadline
      sleep 25.milliseconds
    end
  end
  begin
    yield wait_for
  ensure
    File.delete?(SPEC_TIMELINE_BIN)
  end
end

# Create a temporary test file and return its path.
def create_test_file(
  filename : String = "test-artifact.csv",
  content : String = "name,value\nfoo,42\nbar,99",
) : String
  dir = Path.new(Dir.tempdir) / "galaxy-artifacts-test-files"
  Dir.mkdir_p(dir) unless Dir.exists?(dir)
  path = (dir / filename).to_s
  File.write(path, content)
  path
end

# Create a temp file from raw bytes rather than a String.
#
# `File.write` with a String cannot express the case that
# matters here — content that is not valid UTF-8. A Crystal
# String tolerates such bytes, but building one to hand to
# `File.write` obscures what is being tested; writing bytes
# says it plainly.
def create_test_binary_file(
  filename : String,
  bytes : Bytes,
) : String
  dir = Path.new(Dir.tempdir) / "galaxy-artifacts-test-files"
  Dir.mkdir_p(dir) unless Dir.exists?(dir)
  path = (dir / filename).to_s
  File.open(path, "wb") { |f| f.write(bytes) }
  path
end

# Clean up entire test directory after all specs
Spec.after_suite do
  FileUtils.rm_rf(SPEC_CLAUDE_CONFIG_DIR.to_s) if Dir.exists?(SPEC_CLAUDE_CONFIG_DIR)
  test_files_dir = Path.new(Dir.tempdir) / "galaxy-artifacts-test-files"
  FileUtils.rm_rf(test_files_dir.to_s) if Dir.exists?(test_files_dir)
end
