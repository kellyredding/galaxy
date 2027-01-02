require "../spec_helper"

lib LibSQLite3
  fun busy_handler = sqlite3_busy_handler(db : SQLite3, handler : (Void*, Int32) -> Int32, arg : Void*) : Int32
end

# How far a spec has put the clock ahead.
struct Time
  class_property spec_ahead = Time::Span.zero

  def self.monotonic : Time::Span
    previous_def + spec_ahead
  end
end

# Acts partway through a creation or a migration: once, as soon as a statement
# that starts as given has run.
module SpecPartway
  @@start : String?
  @@act : Proc(Nil)?

  def self.after(start : String, &act : -> Nil)
    @@start = start
    @@act = act
  end

  def self.clear
    @@start = nil
  end

  def self.ran(sql : String)
    return unless (start = @@start) && sql.lstrip.starts_with?(start)

    clear
    @@act.try(&.call)
  end
end

class SQLite3::Statement
  protected def perform_exec(args : Enumerable) : DB::ExecResult
    result = previous_def
    SpecPartway.ran(command)
    result
  end
end

# The specs' program run as an opener of a database, which says where it is and
# stops there until told to go on: partway, and at each refused write lock.
module SpecOpener
  PARTWAY = "partway"
  REFUSED = "refused the write lock, willing to wait " \
            "#{GalaxyAgents::Database::BUSY_TIMEOUT.total_milliseconds.to_i} ms"

  class_property busy_timeout = 0_i64

  def self.stop_at(point : String)
    STDOUT.puts point
    STDOUT.flush
    STDIN.gets || LibC._exit(1)
  end

  # Stops in place of SQLite's own wait, whose length it keeps to say.
  def self.stop_when_refused(cnn : DB::Connection)
    self.busy_timeout = cnn.scalar("PRAGMA busy_timeout").as(Int64)
    handler = ->(_arg : Void*, _tries : Int32) do
      SpecOpener.stop_at("refused the write lock, willing to wait #{SpecOpener.busy_timeout} ms")
      1
    end
    LibSQLite3.busy_handler(cnn.as(SQLite3::Connection), handler, Pointer(Void).null)
  end
end

module GalaxyAgents::Database
  # Set by an example that acts at a refused switch to WAL.
  class_property on_wal_refused : Proc(Nil)?

  # The pause before a refused switch to WAL is tried again.
  private def self.sleep(span : Time::Span)
    (hook = on_wal_refused) ? hook.call : ::sleep(span)
  end

  private def self.use_wal(cnn : DB::Connection)
    SpecOpener.stop_when_refused(cnn) if SPEC_OPENER_PATH
    previous_def
  end
end

# The tool has no migration of its own, so the specs give it one: run twice it
# fails, and run halfway it leaves rows it hasn't changed.
private SPEC_MIGRATION = "0.2.9"

private def add_spec_migration
  GalaxyAgents::Migrations::DATABASE_MIGRATIONS[SPEC_MIGRATION] = ->(db : DB::Connection) do
    db.exec("ALTER TABLE agents ADD COLUMN spec_note TEXT")
    db.exec("UPDATE agents SET description = description || '!', spec_note = agent_type")
    nil
  end
end

private def with_spec_migration(&)
  add_spec_migration
  yield
ensure
  GalaxyAgents::Migrations::DATABASE_MIGRATIONS.delete(SPEC_MIGRATION)
end

# In a block, so that no example below shares a variable with it.
SPEC_OPENER_PATH.try do |database|
  ENV["GALAXY_AGENTS_DATABASE_PATH"] = database
  add_spec_migration if ENV["GALAXY_AGENTS_SPEC_OPENER_MIGRATES"]?
  ENV["GALAXY_AGENTS_SPEC_OPENER_STOPS_AFTER"]?.try do |sql|
    SpecPartway.after(sql) { SpecOpener.stop_at(SpecOpener::PARTWAY) }
  end
  started = GalaxyAgents::Database.start_agent(1_i64, "opener-#{Process.pid}", "Explore")
  STDOUT.puts(started ? "recorded" : "not recorded")
  STDOUT.flush
  LibC._exit(0)
end

# One opener, driven from here: a process of its own, so the locks it meets are
# those two programs meet.
private class Opener
  @ended = false

  def initialize(path : Path, stops_after : String? = nil, migrates : Bool = false)
    @process = Process.new(
      Process.executable_path.not_nil!,
      input: :pipe, output: :pipe, error: :pipe,
      env: {
        "GALAXY_AGENTS_SPEC_OPENER"             => path.to_s,
        "GALAXY_AGENTS_SPEC_OPENER_STOPS_AFTER" => stops_after,
        "GALAXY_AGENTS_SPEC_OPENER_MIGRATES"    => migrates ? "1" : nil,
      },
    )
    # Only so that an opener that hangs fails the example.
    @process.output.read_timeout = 2.minutes
  end

  # Where it has stopped, or what it said as it ended instead.
  def point : String
    @process.output.gets || "ended: #{@process.error.gets_to_end.strip}"
  end

  def go : Nil
    @process.input.puts
    @process.input.flush
  end

  # Lets it end, there and then if it has stopped, and returns what it
  # complained of.
  def finish : String
    @process.input.close
    error = @process.error.gets_to_end
    status = @process.wait
    @ended = true
    status.success? ? error : "exit #{status.exit_code?}: #{error}"
  end

  def close : Nil
    finish unless @ended
  end
end

private def with_opener(path : Path, **options, &)
  opener = Opener.new(path, **options)
  begin
    yield opener
  ensure
    opener.close
  end
end

# A second opener arrives while the first is partway, then the first ends before
# the second goes on. Returns where the second stopped, and what each came to.
private def race(path : Path, stops_after : String, migrates : Bool = false) : Array(String)
  with_opener(path, stops_after: stops_after, migrates: migrates) do |first|
    first.point.should eq(SpecOpener::PARTWAY)
    with_opener(path, migrates: migrates) do |second|
      met = second.point
      first.go
      outcome = [met, first.point]
      if met == SpecOpener::REFUSED
        second.go
        outcome << second.point
      end
      outcome.concat([first.finish, second.finish].reject(&.empty?))
    end
  end
end

# Runs the block with the agents database one in a folder of its own, where
# there is no file yet.
private def with_database_in(name : String, &)
  dir = SPEC_DATA_DIR / name
  Dir.mkdir_p(dir)
  before = ENV["GALAXY_AGENTS_DATABASE_PATH"]
  ENV["GALAXY_AGENTS_DATABASE_PATH"] = (dir / "agents.db").to_s
  begin
    yield dir / "agents.db"
  ensure
    ENV["GALAXY_AGENTS_DATABASE_PATH"] = before
    GalaxyAgents::Database.on_wal_refused = nil
    SpecPartway.clear
    Time.spec_ahead = Time::Span.zero
    FileUtils.rm_rf(dir.to_s)
  end
end

# What every release to 0.3.0 created, kept apart from create_schema so that a
# change to the schema leaves these files as people have them.
private RELEASED_TABLE = <<-SQL
  CREATE TABLE IF NOT EXISTS agents (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ledger_session_id INTEGER NOT NULL,
    agent_id TEXT NOT NULL,
    agent_type TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'running',
    description TEXT,
    started_at TEXT NOT NULL
      DEFAULT (datetime('now')),
    completed_at TEXT,
    duration_ms INTEGER,
    prompt TEXT,
    last_message TEXT,
    transcript_path TEXT,
    created_at TEXT NOT NULL
      DEFAULT (datetime('now')),
    updated_at TEXT NOT NULL
      DEFAULT (datetime('now')),
    UNIQUE(ledger_session_id, agent_id)
  )
  SQL

private RELEASED_INDEXES = [
  "CREATE INDEX IF NOT EXISTS idx_agents_session ON agents(ledger_session_id)",
  "CREATE INDEX IF NOT EXISTS idx_agents_status ON agents(status)",
  "CREATE INDEX IF NOT EXISTS idx_agents_agent_id ON agents(agent_id)",
]

private VERSION_TABLE = "CREATE TABLE IF NOT EXISTS schema_info ( key TEXT PRIMARY KEY, value TEXT NOT NULL )"

# One row with every column filled, and one with each left empty that can be.
private ROWS = [
  <<-SQL,
    INSERT INTO agents VALUES (
      7, 45, 'kept-1', 'Explore', 'stopped', 'It''s "quoted" ✓',
      '2026-04-03 10:00:00', '2026-04-03 10:05:00', 300000,
      'Find
    files', 'Found 15', '/kept/agent-1.jsonl',
      '2026-04-03 10:00:01', '2026-04-03 10:05:01'
    )
  SQL
  <<-SQL,
    INSERT INTO agents VALUES (
      9, 45, 'kept-2', 'fork', 'running', NULL,
      '2026-04-04 10:00:00', NULL, NULL, NULL, NULL, NULL,
      '2026-04-04 10:00:01', '2026-04-04 10:00:02'
    )
  SQL
]

private def stamped(version : String) : String
  "INSERT INTO schema_info (key, value) VALUES ('version', '#{version}')"
end

private def write_database(path : Path, statements : Array(String))
  DB.open("sqlite3://#{path}?journal_mode=wal") do |db|
    statements.each { |sql| db.exec(sql) }
  end
end

# A database as the release with that version left it, holding made-up rows.
private def database_at(version : String, path : Path)
  write_database(path, [VERSION_TABLE, RELEASED_TABLE] + RELEASED_INDEXES + [stamped(version)] + ROWS)
end

# Every table's rows, whole.
private def contents(path : Path) : Hash(String, Array(Array(DB::Any)))
  DB.open("sqlite3://#{path}") do |db|
    tables = db.query_all("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name", as: String)
    tables.to_h do |table|
      rows = [] of Array(DB::Any)
      db.query("SELECT rowid, * FROM #{table} ORDER BY rowid") do |rs|
        rs.each { rows << Array(DB::Any).new(rs.column_count) { rs.read } }
      end
      {table, rows}
    end
  end
end

private def kept(path : Path) : Hash(String, Array(Array(DB::Any)))
  contents(path).reject("schema_info")
end

# Every table and index as SQLite holds it, whatever its layout.
private def schema(path : Path) : Array(String)
  DB.open("sqlite3://#{path}") do |db|
    db.query_all("SELECT type || ' ' || name || ': ' || COALESCE(sql, '') FROM sqlite_master ORDER BY type, name", as: String)
      .map(&.gsub(/\s+/, " "))
  end
end

# The schema cookie counts schema changes, and each version stamp (an INSERT
# OR REPLACE) gives the version row a new rowid.
private def schema_writes(path : Path)
  DB.open("sqlite3://#{path}") do |db|
    rowid, version = db.query_one("SELECT rowid, value FROM schema_info WHERE key = 'version'", as: {Int64, String})
    {cookie: db.scalar("PRAGMA schema_version").as(Int64), version_rowid: rowid, version: version}
  end
end

private def new_schema : Array(String)
  with_database_in("new") do |path|
    GalaxyAgents::Database.open { }
    schema(path)
  end
end

# The rows as the specs' migration leaves them when it has run once.
private def migrated(rows : Array(Array(DB::Any))) : Array(Array(DB::Any))
  rows.map do |row|
    changed = row.dup
    changed[6] = row[6].as(String?).try { |description| "#{description}!" }
    changed << row[4]
  end
end

private def openers_rows(path : Path) : Int32
  contents(path)["agents"].count { |row| row[2] == 1 }
end

describe GalaxyAgents::Database do
  describe ".open" do
    it "opens a new file once another's write lets go" do
      with_database_in("wal-refused") do |path|
        DB.connect("sqlite3://#{path}") do |holder|
          holder.exec("BEGIN IMMEDIATE")
          refused = 0
          GalaxyAgents::Database.on_wal_refused = -> do
            refused += 1
            holder.exec("ROLLBACK")
          end

          GalaxyAgents::Database.open do |db|
            db.scalar("PRAGMA journal_mode").should eq("wal")
          end

          refused.should eq(1)
        end
      end
    end

    it "gives up on a new file once the busy timeout has passed" do
      with_database_in("wal-held") do |path|
        DB.connect("sqlite3://#{path}") do |holder|
          holder.exec("BEGIN IMMEDIATE")
          refused = 0
          # Each pause takes a second. The lock goes late only to end a retry
          # that has no limit.
          GalaxyAgents::Database.on_wal_refused = -> do
            refused += 1
            Time.spec_ahead += 1.second
            holder.exec("ROLLBACK") if refused == 20
          end

          expect_raises(SQLite3::Exception, "database is locked") do
            GalaxyAgents::Database.open { }
          end

          refused.should be > 0
          refused.should be <= 5
        end
      end
    end

    it "gives its connection a busy timeout and foreign keys, in WAL" do
      with_database_in("wal-settings") do
        GalaxyAgents::Database.open do |db|
          db.scalar("PRAGMA busy_timeout").should eq(5000)
          db.scalar("PRAGMA foreign_keys").should eq(1)
          db.scalar("PRAGMA journal_mode").should eq("wal")
        end
      end
    end

    it "creates a new file once when a second program arrives partway" do
      alone = with_database_in("new-alone") do |path|
        GalaxyAgents::Database.open { }
        schema_writes(path)
      end

      with_database_in("new-race") do |path|
        outcome = race(path, stops_after: "CREATE TABLE IF NOT EXISTS schema_info")

        {outcome, schema_writes(path), openers_rows(path)}.should eq(
          {[SpecOpener::REFUSED, "recorded", "recorded"], alone, 2},
        )
      end
    end

    it "updates an older file once when a second program arrives partway" do
      with_spec_migration do
        alone = with_database_in("older-alone") do |path|
          database_at("0.2.0", path)
          GalaxyAgents::Database.open { }
          schema_writes(path)
        end

        with_database_in("older-race") do |path|
          database_at("0.2.0", path)
          before = contents(path)["agents"]

          outcome = race(path, stops_after: "ALTER TABLE agents", migrates: true)

          {outcome, schema_writes(path), openers_rows(path)}.should eq(
            {[SpecOpener::REFUSED, "recorded", "recorded"], alone, 2},
          )
          contents(path)["agents"].reject { |row| row[2] == 1 }.should eq(migrated(before))
        end
      end
    end

    it "leaves nothing of a creation that fails partway, and does it all at the next open" do
      whole = new_schema

      with_database_in("creation-fails") do |path|
        SpecPartway.after("CREATE TABLE IF NOT EXISTS schema_info") { raise "cut off" }
        expect_raises(Exception, "cut off") { GalaxyAgents::Database.open { } }
        left = schema(path)

        GalaxyAgents::Database.open { }

        {left, schema(path)}.should eq({[] of String, whole})
      end
    end

    it "leaves the old version and rows when an update fails partway, and does it all at the next open" do
      with_spec_migration do
        with_database_in("update-fails") do |path|
          database_at("0.2.0", path)
          before = {schema(path), contents(path)}
          SpecPartway.after("ALTER TABLE agents") { raise "cut off" }

          expect_raises(Exception, "cut off") { GalaxyAgents::Database.open { } }
          {schema(path), contents(path)}.should eq(before)

          GalaxyAgents::Database.open { }
          contents(path)["agents"].should eq(migrated(before[1]["agents"]))
          schema_writes(path)[:version].should eq(GalaxyAgents::VERSION)
        end
      end
    end

    it "leaves the old version and rows when the program updating it ends partway, and does it all at the next open" do
      with_spec_migration do
        with_database_in("updater-ends") do |path|
          database_at("0.2.0", path)
          before = {schema(path), contents(path)}

          with_opener(path, stops_after: "ALTER TABLE agents", migrates: true) do |opener|
            opener.point.should eq(SpecOpener::PARTWAY)
            opener.finish.should start_with("exit 1")
          end
          {schema(path), contents(path)}.should eq(before)

          GalaxyAgents::Database.open { }
          contents(path)["agents"].should eq(migrated(before[1]["agents"]))
          schema_writes(path)[:version].should eq(GalaxyAgents::VERSION)
        end
      end
    end

    %w(0.1.0 0.1.1 0.1.2 0.2.0).each do |version|
      it "updates a file from #{version}, keeping every row" do
        whole = new_schema

        with_database_in("older") do |path|
          database_at(version, path)
          before = kept(path)

          GalaxyAgents::Database.open { }

          kept(path).should eq(before)
          schema(path).should eq(whole)
          schema_writes(path)[:version].should eq(GalaxyAgents::VERSION)
        end
      end
    end

    it "changes nothing in a current file, and opens it while another holds the write lock" do
      with_database_in("current") do |path|
        database_at(GalaxyAgents::VERSION, path)
        before = {schema_writes(path), contents(path)}
        bytes = File.open(path, "rb", &.getb_to_end)

        DB.connect("sqlite3://#{path}") do |writer|
          writer.exec("BEGIN IMMEDIATE")
          GalaxyAgents::Database.open do |db|
            db.scalar("SELECT COUNT(*) FROM agents").should eq(2)
          end
          writer.exec("ROLLBACK")
        end

        {schema_writes(path), contents(path)}.should eq(before)
        (File.open(path, "rb", &.getb_to_end) == bytes).should be_true
      end
    end

    it "warns about a file from a newer version, and reads it without changing it" do
      with_database_in("newer") do |path|
        database_at("99.0.0", path)
        bytes = File.open(path, "rb", &.getb_to_end)

        result = run_here(
          ["list", "--ledger-session-id", "45", "--json"],
          extra_env: {"GALAXY_AGENTS_DATABASE_PATH" => path.to_s},
        )

        result[:output].should contain("kept-1")
        result[:error].should eq(
          "[galaxy-agents] Warning: Database schema version (99.0.0) " \
          "is newer than CLI version (#{GalaxyAgents::VERSION})\n",
        )
        (File.open(path, "rb", &.getb_to_end) == bytes).should be_true
      end
    end

    # 0.0.1 was never released: it is what an open wrote on a file it found
    # without a version.
    {
      "an empty file"                            => [] of String,
      "a version table and no version"           => [VERSION_TABLE],
      "an unfinished creation marked 0.0.1"      => [VERSION_TABLE, RELEASED_TABLE, stamped("0.0.1")],
      "rows and no version"                      => [RELEASED_TABLE] + ROWS,
      "an older version and no table of its own" => [VERSION_TABLE, stamped("0.1.0")],
    }.each do |left, statements|
      it "makes #{left} whole, keeping what it holds" do
        whole = new_schema

        with_database_in("unfinished") do |path|
          statements.empty? ? File.write(path, "") : write_database(path, statements)
          before = contents(path)["agents"]? || [] of Array(DB::Any)

          GalaxyAgents::Database.open { }

          schema(path).should eq(whole)
          contents(path)["agents"].should eq(before)
          schema_writes(path)[:version].should eq(GalaxyAgents::VERSION)
        end
      end
    end
  end
end
