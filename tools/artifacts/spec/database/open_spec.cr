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
            "#{GalaxyArtifacts::Database::BUSY_TIMEOUT.total_milliseconds.to_i} ms"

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

module GalaxyArtifacts::Database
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

# Saves an artifact for session 1, and says whether it went in.
private def save_opened : Bool
  GalaxyArtifacts::Database.save_artifact(
    1_i64, title: "Opened", artifact_type: "text", mime_type: "text/plain",
    original_filename: "a.txt", stored_path: "", source_path: nil,
    file_size: 1_i64, content_hash: "h1",
  ).action.insert?
end

# In a block, so that no example below shares a variable with it.
SPEC_OPENER_PATH.try do |database|
  ENV["GALAXY_ARTIFACTS_DATABASE_PATH"] = database
  ENV["GALAXY_ARTIFACTS_SPEC_OPENER_STOPS_AFTER"]?.try do |sql|
    SpecPartway.after(sql) { SpecOpener.stop_at(SpecOpener::PARTWAY) }
  end
  STDOUT.puts(save_opened ? "recorded" : "not recorded")
  STDOUT.flush
  LibC._exit(0)
end

# One opener, driven from here: a process of its own, so the locks it meets are
# those two programs meet.
private class Opener
  @ended = false

  def initialize(path : Path, stops_after : String? = nil)
    @process = Process.new(
      Process.executable_path.not_nil!,
      input: :pipe, output: :pipe, error: :pipe,
      env: {
        "GALAXY_ARTIFACTS_SPEC_OPENER"             => path.to_s,
        "GALAXY_ARTIFACTS_SPEC_OPENER_STOPS_AFTER" => stops_after,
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

private def with_opener(path : Path, stops_after : String? = nil, &)
  opener = Opener.new(path, stops_after)
  begin
    yield opener
  ensure
    opener.close
  end
end

# A second opener arrives while the first is partway, then the first ends before
# the second goes on. Returns where the second stopped, and what each came to.
private def race(path : Path, stops_after : String) : Array(String)
  with_opener(path, stops_after) do |first|
    first.point.should eq(SpecOpener::PARTWAY)
    with_opener(path) do |second|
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

# Runs the block with the artifacts database one in a folder of its own, where
# there is no file yet.
private def with_database_in(name : String, &)
  dir = SPEC_DATA_DIR / name
  Dir.mkdir_p(dir)
  before = ENV["GALAXY_ARTIFACTS_DATABASE_PATH"]
  ENV["GALAXY_ARTIFACTS_DATABASE_PATH"] = (dir / "artifacts.db").to_s
  begin
    yield dir / "artifacts.db"
  ensure
    ENV["GALAXY_ARTIFACTS_DATABASE_PATH"] = before
    GalaxyArtifacts::Database.on_wal_refused = nil
    SpecPartway.clear
    Time.spec_ahead = Time::Span.zero
    FileUtils.rm_rf(dir.to_s)
  end
end

# What the releases created, kept apart from create_schema so that a change to
# the schema leaves these files as people have them.
private RELEASED_ARTIFACTS = <<-SQL
  CREATE TABLE IF NOT EXISTS artifacts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ledger_session_id INTEGER NOT NULL,
    number INTEGER NOT NULL,
    created_at TEXT NOT NULL DEFAULT (datetime('now')),
    updated_at TEXT NOT NULL DEFAULT (datetime('now')),
    title TEXT NOT NULL,
    artifact_type TEXT NOT NULL,
    mime_type TEXT NOT NULL,
    original_filename TEXT NOT NULL,
    stored_path TEXT NOT NULL,
    source_path TEXT,
    file_size INTEGER NOT NULL DEFAULT 0,
    content_hash TEXT NOT NULL,
    description TEXT,
    metadata TEXT,
    UNIQUE(ledger_session_id, number)
  )
  SQL

private RELEASED_ARTIFACTS_INDEXES = [
  "CREATE INDEX IF NOT EXISTS idx_artifacts_session ON artifacts(ledger_session_id)",
  "CREATE UNIQUE INDEX IF NOT EXISTS idx_artifacts_source_path " \
  "ON artifacts(ledger_session_id, source_path) WHERE source_path IS NOT NULL",
]

private RELEASED_REVIEWS = [
  <<-SQL,
    CREATE TABLE IF NOT EXISTS artifact_annotations (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now')),
      artifact_id INTEGER NOT NULL,
      number INTEGER NOT NULL,
      content TEXT NOT NULL,
      anchor_data TEXT NOT NULL,
      content_hash TEXT NOT NULL,
      stale INTEGER NOT NULL DEFAULT 0,
      artifact_review_id INTEGER
        REFERENCES artifact_reviews(id) ON DELETE SET NULL,
      UNIQUE(artifact_id, number),
      FOREIGN KEY (artifact_id)
        REFERENCES artifacts(id) ON DELETE CASCADE
    )
  SQL
  "CREATE INDEX IF NOT EXISTS idx_artifact_annotations_artifact ON artifact_annotations(artifact_id)",
  <<-SQL,
    CREATE TABLE IF NOT EXISTS artifact_reviews (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now')),
      artifact_id INTEGER NOT NULL,
      number INTEGER NOT NULL,
      reviewed_at TEXT,
      UNIQUE(artifact_id, number),
      FOREIGN KEY (artifact_id)
        REFERENCES artifacts(id) ON DELETE CASCADE
    )
  SQL
  "CREATE INDEX IF NOT EXISTS idx_artifact_reviews_artifact ON artifact_reviews(artifact_id)",
]

private VERSION_TABLE = "CREATE TABLE IF NOT EXISTS schema_info ( key TEXT PRIMARY KEY, value TEXT NOT NULL )"

# In each table, one row with every column filled, and one with each left empty
# that can be.
private ARTIFACT_ROWS = [
  <<-SQL,
    INSERT INTO artifacts VALUES (
      7, 45, 1, '2026-03-23 10:00:00', '2026-03-23 10:05:00',
      'It''s "quoted" ✓', 'csv', 'text/csv', 'a.csv', '/kept/001_a.csv',
      '/made-up/a.csv', 123, 'hash-1', 'Two
    lines', '{"rows":2}'
    )
  SQL
  <<-SQL,
    INSERT INTO artifacts VALUES (
      9, 45, 3, '2026-03-24 10:00:00', '2026-03-24 10:00:01',
      'Kept too', 'text', 'text/plain', 'b.txt', '',
      NULL, 0, 'hash-2', NULL, NULL
    )
  SQL
]

private REVIEW_ROWS = [
  "INSERT INTO artifact_reviews VALUES (4, '2026-04-09 10:00:00', '2026-04-09 10:00:01', 7, 1, '2026-04-09 11:00:00')",
  "INSERT INTO artifact_reviews VALUES (6, '2026-04-10 10:00:00', '2026-04-10 10:00:01', 7, 2, NULL)",
  "INSERT INTO artifact_annotations VALUES (3, '2026-04-09 09:00:00', '2026-04-09 09:00:01', 7, 1, 'Why?', '{\"type\":\"whole_file\"}', 'hash-0', 1, 4)",
  "INSERT INTO artifact_annotations VALUES (5, '2026-04-10 09:00:00', '2026-04-10 09:00:01', 9, 1, 'Later', '{}', 'hash-2', 0, NULL)",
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
# Releases to 0.1.1 had no reviews.
private def database_at(version : String, path : Path, reviews : Bool = true)
  statements = [VERSION_TABLE, RELEASED_ARTIFACTS] + RELEASED_ARTIFACTS_INDEXES
  statements += RELEASED_REVIEWS if reviews
  statements << stamped(version)
  statements += ARTIFACT_ROWS
  statements += REVIEW_ROWS if reviews
  write_database(path, statements)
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

# The rows of every table that has any, but for the version.
private def kept(path : Path) : Hash(String, Array(Array(DB::Any)))
  contents(path).reject { |table, rows| table == "schema_info" || rows.empty? }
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
    GalaxyArtifacts::Database.open { }
    schema(path)
  end
end

private def openers_rows(path : Path) : Int32
  contents(path)["artifacts"].count { |row| row[2] == 1 }
end

describe GalaxyArtifacts::Database do
  describe ".open" do
    it "opens a new file once another's write lets go" do
      with_database_in("wal-refused") do |path|
        DB.connect("sqlite3://#{path}") do |holder|
          holder.exec("BEGIN IMMEDIATE")
          refused = 0
          GalaxyArtifacts::Database.on_wal_refused = -> do
            refused += 1
            holder.exec("ROLLBACK")
          end

          GalaxyArtifacts::Database.open do |db|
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
          GalaxyArtifacts::Database.on_wal_refused = -> do
            refused += 1
            Time.spec_ahead += 1.second
            holder.exec("ROLLBACK") if refused == 20
          end

          expect_raises(SQLite3::Exception, "database is locked") do
            GalaxyArtifacts::Database.open { }
          end

          refused.should be > 0
          refused.should be <= 5
        end
      end
    end

    it "gives its connection a busy timeout and foreign keys, in WAL" do
      with_database_in("wal-settings") do
        GalaxyArtifacts::Database.open do |db|
          db.scalar("PRAGMA busy_timeout").should eq(5000)
          db.scalar("PRAGMA foreign_keys").should eq(1)
          db.scalar("PRAGMA journal_mode").should eq("wal")
        end
      end
    end

    it "creates a new file once when a second program arrives partway" do
      alone = with_database_in("new-alone") do |path|
        GalaxyArtifacts::Database.open { }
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
      alone = with_database_in("older-alone") do |path|
        database_at("0.1.1", path, reviews: false)
        GalaxyArtifacts::Database.open { }
        schema_writes(path)
      end

      with_database_in("older-race") do |path|
        database_at("0.1.1", path, reviews: false)
        before = contents(path)["artifacts"]

        outcome = race(path, stops_after: "CREATE TABLE IF NOT EXISTS artifact_annotations")

        {outcome, schema_writes(path), openers_rows(path)}.should eq(
          {[SpecOpener::REFUSED, "recorded", "recorded"], alone, 2},
        )
        contents(path)["artifacts"].reject { |row| row[2] == 1 }.should eq(before)
      end
    end

    it "leaves nothing of a creation that fails partway, and does it all at the next open" do
      whole = new_schema

      with_database_in("creation-fails") do |path|
        SpecPartway.after("CREATE TABLE IF NOT EXISTS schema_info") { raise "cut off" }
        expect_raises(Exception, "cut off") { GalaxyArtifacts::Database.open { } }
        left = schema(path)

        GalaxyArtifacts::Database.open { }

        {left, schema(path)}.should eq({[] of String, whole})
      end
    end

    it "leaves the old version and tables when an update fails partway, and does it all at the next open" do
      whole = new_schema

      with_database_in("update-fails") do |path|
        database_at("0.1.1", path, reviews: false)
        before = {schema(path), contents(path)}
        rows = kept(path)
        SpecPartway.after("CREATE TABLE IF NOT EXISTS artifact_annotations") { raise "cut off" }

        expect_raises(Exception, "cut off") { GalaxyArtifacts::Database.open { } }
        {schema(path), contents(path)}.should eq(before)

        GalaxyArtifacts::Database.open { }
        {schema(path), kept(path)}.should eq({whole, rows})
        schema_writes(path)[:version].should eq(GalaxyArtifacts::VERSION)
      end
    end

    it "leaves the old version and tables when the program updating it ends partway, and does it all at the next open" do
      whole = new_schema

      with_database_in("updater-ends") do |path|
        database_at("0.1.1", path, reviews: false)
        before = {schema(path), contents(path)}
        rows = kept(path)

        with_opener(path, stops_after: "CREATE TABLE IF NOT EXISTS artifact_annotations") do |opener|
          opener.point.should eq(SpecOpener::PARTWAY)
          opener.finish.should start_with("exit 1")
        end
        {schema(path), contents(path)}.should eq(before)

        GalaxyArtifacts::Database.open { }
        {schema(path), kept(path)}.should eq({whole, rows})
        schema_writes(path)[:version].should eq(GalaxyArtifacts::VERSION)
      end
    end

    # 0.1.2 created the review tables in a new file, and stamped an older one
    # without adding them.
    [
      {"0.1.0", false}, {"0.1.1", false}, {"0.1.2", false}, {"0.1.2", true},
      {"0.1.3", true}, {"0.1.4", true}, {"0.1.5", true}, {"0.2.0", true},
    ].each do |(version, reviews)|
      it "updates a file from #{version} #{reviews ? "with" : "without"} reviews, keeping every row" do
        whole = new_schema

        with_database_in("older") do |path|
          database_at(version, path, reviews: reviews)
          before = kept(path)

          GalaxyArtifacts::Database.open { }

          kept(path).should eq(before)
          schema(path).should eq(whole)
          schema_writes(path)[:version].should eq(GalaxyArtifacts::VERSION)
        end
      end
    end

    it "changes nothing in a current file, and opens it while another holds the write lock" do
      with_database_in("current") do |path|
        database_at(GalaxyArtifacts::VERSION, path)
        before = {schema_writes(path), contents(path)}
        bytes = File.open(path, "rb", &.getb_to_end)

        DB.connect("sqlite3://#{path}") do |writer|
          writer.exec("BEGIN IMMEDIATE")
          GalaxyArtifacts::Database.open do |db|
            db.scalar("SELECT COUNT(*) FROM artifacts").should eq(2)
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
          extra_env: {"GALAXY_ARTIFACTS_DATABASE_PATH" => path.to_s},
        )

        result[:output].should contain("Kept too")
        result[:error].should eq(
          "[galaxy-artifacts] Warning: Database schema version (99.0.0) " \
          "is newer than CLI version (#{GalaxyArtifacts::VERSION})\n",
        )
        (File.open(path, "rb", &.getb_to_end) == bytes).should be_true
      end
    end

    # 0.0.1 was never released: it is what an open wrote on a file it found
    # without a version.
    {
      "an empty file"                            => [] of String,
      "a version table and no version"           => [VERSION_TABLE],
      "an unfinished creation marked 0.0.1"      => [VERSION_TABLE, RELEASED_ARTIFACTS, stamped("0.0.1")],
      "rows and no version"                      => [RELEASED_ARTIFACTS] + ARTIFACT_ROWS,
      "an older version and no table of its own" => [VERSION_TABLE, stamped("0.1.0")],
    }.each do |left, statements|
      it "makes #{left} whole, keeping what it holds" do
        whole = new_schema

        with_database_in("unfinished") do |path|
          statements.empty? ? File.write(path, "") : write_database(path, statements)
          before = contents(path)["artifacts"]? || [] of Array(DB::Any)

          GalaxyArtifacts::Database.open { }

          schema(path).should eq(whole)
          contents(path)["artifacts"].should eq(before)
          schema_writes(path)[:version].should eq(GalaxyArtifacts::VERSION)
        end
      end
    end

    # A creation another opener cut off before the index let two saves of one
    # file both go in.
    it "updates an older file whose rows the source path index would refuse" do
      with_database_in("no-index") do |path|
        write_database(path, [VERSION_TABLE, RELEASED_ARTIFACTS, stamped("0.2.0")] + ARTIFACT_ROWS + [
          "UPDATE artifacts SET source_path = '/made-up/a.csv'",
        ])
        before = contents(path)["artifacts"]

        GalaxyArtifacts::Database.open { }

        contents(path)["artifacts"].should eq(before)
        schema_writes(path)[:version].should eq(GalaxyArtifacts::VERSION)
      end
    end
  end
end
