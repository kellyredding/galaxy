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

# The specs' program run as an opener of a database: at each place another
# opener could make it wait, it says where it is and stops until told to go on.
module SpecOpener
  class_property busy_timeout = 0_i64

  def self.stop_at(point : String)
    STDOUT.puts point
    STDOUT.flush
    STDIN.gets || LibC._exit(1)
  end

  # Stops on each refused lock in place of SQLite's own wait, whose length it
  # keeps for what it says.
  def self.stop_when_refused(cnn : DB::Connection)
    self.busy_timeout = cnn.scalar("PRAGMA busy_timeout").as(Int64)
    handler = ->(_arg : Void*, _tries : Int32) do
      SpecOpener.stop_at("refused the write lock, willing to wait #{SpecOpener.busy_timeout} ms")
      1
    end
    LibSQLite3.busy_handler(cnn.as(SQLite3::Connection), handler, Pointer(Void).null)
  end
end

module GalaxyLedger::Database
  # Set by an example that acts at a refused switch to WAL.
  class_property on_wal_refused : Proc(Nil)?

  # The pause before a refused switch to WAL is tried again.
  private def self.sleep(span : Time::Span)
    return SpecOpener.stop_at("refused the journal mode") if SPEC_OPENER_PATH

    (hook = on_wal_refused) ? hook.call : ::sleep(span)
  end
end

module GalaxyLedger::Migrations
  def self.migrate_database(db : DB::Database)
    db.using_connection { |cnn| SpecOpener.stop_when_refused(cnn) } if SPEC_OPENER_PATH
    previous_def
  end
end

# In a block, so that no example below shares a variable with it.
SPEC_OPENER_PATH.try do |path|
  begin
    ENV["GALAXY_LEDGER_DATABASE_PATH"] = path
    GalaxyLedger::Migrations.before_lock = -> { SpecOpener.stop_at("due") }
    GalaxyLedger::Database.open { }
    STDOUT.puts "opened"
    STDOUT.flush
    LibC._exit(0)
  rescue ex
    # Never on to the examples.
    STDERR.puts ex.inspect_with_backtrace
    STDERR.flush
    LibC._exit(1)
  end
end

private REFUSED_LOCK = "refused the write lock, willing to wait 5000 ms"

private CURRENT_TABLES = %w(
  ledger_session_daily_usages
  ledger_session_files
  ledger_session_identifiers
  ledger_session_pids
  ledger_sessions
  schema_info
)

# One opener, driven from here: a process of its own, so the locks it meets are
# those two programs meet.
private class Opener
  @ended = false

  def initialize(path : Path)
    @process = Process.new(
      Process.executable_path.not_nil!,
      input: :pipe, output: :pipe, error: :pipe,
      env: {"GALAXY_LEDGER_SPEC_OPENER" => path.to_s},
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

  # Lets it end, and returns what it complained of.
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

# The schema cookie counts schema changes, and each version stamp (an INSERT
# OR REPLACE) gives the version row a new rowid.
private def schema_writes(db) : NamedTuple(schema_version: Int64, version_rowid: Int64)
  {
    schema_version: db.scalar("PRAGMA schema_version").as(Int64),
    version_rowid:  db.scalar("SELECT rowid FROM schema_info WHERE key = 'version'").as(Int64),
  }
end

# Runs the block with the ledger's database a new one in a folder of its own.
private def with_database_in(name : String, &)
  dir = SPEC_CLAUDE_CONFIG_DIR / name
  Dir.mkdir_p(dir)
  before = ENV["GALAXY_LEDGER_DATABASE_PATH"]
  ENV["GALAXY_LEDGER_DATABASE_PATH"] = (dir / "ledger.db").to_s
  begin
    yield dir / "ledger.db"
  ensure
    ENV["GALAXY_LEDGER_DATABASE_PATH"] = before
    GalaxyLedger::Database.on_wal_refused = nil
    Time.spec_ahead = Time::Span.zero
    FileUtils.rm_rf(dir.to_s)
  end
end

describe "opening a database" do
  it "opens a new file once another's write lets go" do
    with_database_in("wal-refused") do |path|
      DB.connect("sqlite3://#{path}") do |holder|
        holder.exec("BEGIN IMMEDIATE")
        refused = 0
        GalaxyLedger::Database.on_wal_refused = -> do
          refused += 1
          holder.exec("ROLLBACK")
        end

        GalaxyLedger::Database.open do |db|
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
        GalaxyLedger::Database.on_wal_refused = -> do
          refused += 1
          Time.spec_ahead += 1.second
          holder.exec("ROLLBACK") if refused == 20
        end

        expect_raises(SQLite3::Exception, "database is locked") do
          GalaxyLedger::Database.open { }
        end

        refused.should be > 0
        refused.should be <= 5
      end
    end
  end

  it "opens one already in WAL during another's write, without a refusal" do
    with_database_in("wal-current") do |path|
      GalaxyLedger::Database.open { }
      refused = 0
      GalaxyLedger::Database.on_wal_refused = -> { refused += 1 }

      DB.connect("sqlite3://#{path}") do |writer|
        writer.exec("BEGIN IMMEDIATE")
        GalaxyLedger::Database.open do |db|
          db.scalar("SELECT COUNT(*) FROM ledger_sessions").should eq(0)
        end
        writer.exec("ROLLBACK")
      end

      refused.should eq(0)
    end
  end

  it "gives every pooled connection its busy timeout and foreign keys, in WAL" do
    with_database_in("wal-pooled") do
      GalaxyLedger::Database.open do |db|
        db.using_connection do |first|
          db.using_connection do |second|
            second.should_not be(first)
            [first, second].each do |cnn|
              cnn.scalar("PRAGMA busy_timeout").should eq(5000)
              cnn.scalar("PRAGMA foreign_keys").should eq(1)
              cnn.scalar("PRAGMA journal_mode").should eq("wal")
            end
          end
        end
      end
    end
  end

  it "creates a schema on a new file in WAL" do
    with_database_in("wal-created") do |path|
      GalaxyLedger::Database.create_schema

      DB.connect("sqlite3://#{path}") do |cnn|
        cnn.scalar("PRAGMA journal_mode").should eq("wal")
      end
    end
  end
end

describe "CLI Integration: openers racing on a new database" do
  it "leave it whole and current, and the next session start works" do
    dir = SPEC_CLAUDE_CONFIG_DIR / "concurrent-open"
    Dir.mkdir_p(dir)
    openers = [] of Opener

    begin
      # The schema writes one opener alone leaves behind.
      migrated_once = DB.open("sqlite3://#{dir / "solo.db"}") do |db|
        GalaxyLedger::Migrations.migrate_database(db)
        schema_writes(db)
      end

      path = dir / "ledger.db"
      DB.connect("sqlite3://#{path}") do |holder|
        # Held before either starts, so each is refused the switch to WAL.
        holder.exec("BEGIN IMMEDIATE")
        2.times { openers << Opener.new(path) }
        openers.each { |opener| opener.point.should eq("refused the journal mode") }
        holder.exec("ROLLBACK")

        # Both have found no version before either makes anything.
        openers.each do |opener|
          opener.go
          opener.point.should eq("due")
        end

        # The lock goes only once each has been refused it.
        holder.exec("BEGIN IMMEDIATE")
        openers.each do |opener|
          opener.go
          opener.point.should eq(REFUSED_LOCK)
        end
        holder.exec("ROLLBACK")
      end
      openers.each do |opener|
        opener.go
        opener.point.should eq("opened")
        opener.finish.should eq("")
      end

      DB.open("sqlite3://#{path}") do |db|
        db.query_one("SELECT value FROM schema_info WHERE key = 'version'", as: String)
          .should eq(GalaxyLedger::VERSION)
        tables = [] of String
        db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") do |rs|
          rs.each { tables << rs.read(String) }
        end
        tables.should eq(CURRENT_TABLES)
        # Made by one of them, and left alone by the other.
        schema_writes(db).should eq(migrated_once)
      end

      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => "after-race"}.to_json,
        extra_env: {"GALAXY_LEDGER_DATABASE_PATH" => path.to_s},
      )
      JSON.parse(result[:output])["systemMessage"].as_s.should contain("Ledger active")
    ensure
      openers.each(&.close)
      FileUtils.rm_rf(dir.to_s)
    end
  end
end
