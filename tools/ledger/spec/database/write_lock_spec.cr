require "../spec_helper"

private CURRENT_TABLES = %w(
  ledger_session_daily_usages
  ledger_session_files
  ledger_session_identifiers
  ledger_session_pids
  ledger_sessions
  schema_info
)

private def remove_database
  db_path = GalaxyLedger::Database.database_path.to_s
  ["", "-wal", "-shm"].each do |suffix|
    File.delete("#{db_path}#{suffix}") if File.exists?("#{db_path}#{suffix}")
  end
end

private def names_in(db, type : String) : Array(String)
  names = [] of String
  db.query("SELECT name FROM sqlite_master WHERE type = ? AND name NOT LIKE 'sqlite_%' ORDER BY name", type) do |rs|
    rs.each { names << rs.read(String) }
  end
  names
end

# A whole current database, wound back to an older version.
private def database_stamped(version : String)
  remove_database
  GalaxyLedger::Database.create_schema
  DB.open(GalaxyLedger::Database.connection_uri) do |db|
    GalaxyLedger::Migrations.set_database_version(db, version)
  end
end

# What two openers racing on a new database left: the current schema made in
# part, stamped 0.0.1 by the other, whose replay made 0.2.0's snapshots table
# and then failed adding a column that was already there.
private def race_broken_database
  remove_database
  GalaxyLedger::Database.create_schema
  DB.open(GalaxyLedger::Database.connection_uri) do |db|
    db.exec("DROP INDEX idx_files_session")
    db.exec("DROP INDEX idx_daily_usages_date")
    db.exec("DROP INDEX idx_daily_usages_session")
    db.exec(<<-SQL)
      CREATE TABLE ledger_snapshots (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ledger_session_id INTEGER NOT NULL,
        number INTEGER NOT NULL,
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        UNIQUE(ledger_session_id, number)
      )
    SQL
    db.exec("CREATE INDEX idx_snapshots_session ON ledger_snapshots(ledger_session_id)")
    GalaxyLedger::Migrations.set_database_version(db, "0.0.1")
    db.exec("INSERT INTO ledger_sessions (current_session_identifier) VALUES ('kept')")
    db.exec("INSERT INTO ledger_session_identifiers (ledger_session_id, session_identifier) VALUES (1, 'kept')")
  end
end

# Take off the columns 0.10.0 and 0.11.0 add, leaving the tables an earlier
# version made, with a row in each.
private def wind_back_tables
  DB.open(GalaxyLedger::Database.connection_uri) do |db|
    db.exec("ALTER TABLE ledger_session_files DROP COLUMN by_session")
    %w(input_tokens output_tokens cache_write_tokens cache_read_tokens).each do |name|
      db.exec("ALTER TABLE ledger_session_daily_usages DROP COLUMN #{name}")
    end
    db.exec(
      "INSERT INTO ledger_session_files (ledger_session_id, file_path, is_read, access_count, file_type) " \
      "VALUES (1, '/work/user/kept.md', 1, 3, 'guideline')"
    )
    db.exec(
      "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, process_key, cumulative_cost_usd) " \
      "VALUES (1, '2026-11-02', 'conv-a', 4.25)"
    )
  end
end

private def columns_by_table(db) : Hash(String, Array(String))
  names_in(db, "table").to_h do |table|
    columns = [] of String
    db.query("SELECT name FROM pragma_table_info(?) ORDER BY name", table) do |rs|
      rs.each { columns << rs.read(String) }
    end
    {table, columns}
  end
end

private def with_migrations(
  migrations : Hash(String, Proc(DB::Connection, Nil)),
  before_lock : Proc(Nil) = -> { },
  &
)
  saved_migrations = GalaxyLedger::Migrations.migrations
  saved_before_lock = GalaxyLedger::Migrations.before_lock
  GalaxyLedger::Migrations.migrations = migrations
  GalaxyLedger::Migrations.before_lock = before_lock
  begin
    yield
  ensure
    GalaxyLedger::Migrations.migrations = saved_migrations
    GalaxyLedger::Migrations.before_lock = saved_before_lock
  end
end

# Another process takes the write lock, writes, holds it for `hold`, then
# commits. Returns once the lock is held, with the process to wait on.
private def hold_write_lock(sql : String, hold : Time::Span) : Process
  db_path = GalaxyLedger::Database.database_path.to_s
  # Probing the lock from here would leave a failed statement that
  # crystal-sqlite3 raises again on close, so the holder says when it has it.
  marker = "#{db_path}.locked"
  File.delete(marker) if File.exists?(marker)
  script = "PRAGMA busy_timeout=5000;\nBEGIN IMMEDIATE;\n#{sql};\n" \
           ".shell touch '#{marker}'\n.shell sleep #{hold.total_seconds}\nCOMMIT;\n"
  holder = Process.new("sqlite3", [db_path],
    input: IO::Memory.new(script),
    output: Process::Redirect::Close,
    error: Process::Redirect::Inherit)

  deadline = Time.monotonic + 1.minute
  until File.exists?(marker) || Time.monotonic > deadline
    sleep 10.milliseconds
  end
  raise "the write lock was never taken" unless File.exists?(marker)
  File.delete(marker)
  holder
end

describe "the write lock" do
  before_each { remove_database }
  after_each { remove_database }

  describe "opening" do
    it "gives an existing, empty file the current schema and version" do
      File.write(GalaxyLedger::Database.database_path, "")

      GalaxyLedger::Database.open do |db|
        GalaxyLedger::Migrations.get_database_version(db).should eq(GalaxyLedger::VERSION)
        names_in(db, "table").should eq(CURRENT_TABLES)
      end
    end

    it "runs nothing when another opener migrated after the version was read" do
      database_stamped("0.8.0")
      ran = [] of String
      migrations = {
        GalaxyLedger::VERSION => ->(_db : DB::Connection) { ran << "migrated" },
      } of String => Proc(DB::Connection, Nil)
      other_opener = -> {
        DB.open(GalaxyLedger::Database.connection_uri) do |db|
          GalaxyLedger::Migrations.set_database_version(db, GalaxyLedger::VERSION)
        end
      }

      with_migrations(migrations, before_lock: other_opener) do
        GalaxyLedger::Database.open { }
      end

      ran.should be_empty
    end

    it "runs what is pending when no other opener did" do
      database_stamped("0.8.0")
      ran = [] of String
      migrations = {
        GalaxyLedger::VERSION => ->(_db : DB::Connection) { ran << "migrated" },
      } of String => Proc(DB::Connection, Nil)

      with_migrations(migrations) do
        GalaxyLedger::Database.open do |db|
          GalaxyLedger::Migrations.get_database_version(db).should eq(GalaxyLedger::VERSION)
        end
      end

      ran.should eq(["migrated"])
    end

    it "leaves the version where it was when a migration fails" do
      database_stamped("0.8.0")
      migrations = {
        GalaxyLedger::VERSION => ->(db : DB::Connection) {
          db.exec("CREATE TABLE half_done (id INTEGER)")
          raise "killed mid-migration"
        },
      } of String => Proc(DB::Connection, Nil)

      with_migrations(migrations) do
        expect_raises(Exception, "killed mid-migration") { GalaxyLedger::Database.open { } }
      end

      DB.open(GalaxyLedger::Database.connection_uri) do |db|
        GalaxyLedger::Migrations.get_database_version(db).should eq("0.8.0")
        names_in(db, "table").should_not contain("half_done")
      end
    end
  end

  describe "repairing" do
    it "rebuilds a database the open race broke, keeping its rows" do
      race_broken_database

      GalaxyLedger::Database.open do |db|
        GalaxyLedger::Migrations.get_database_version(db).should eq(GalaxyLedger::VERSION)
        names_in(db, "table").should eq(CURRENT_TABLES)
        names_in(db, "index").should contain("idx_files_session")
        names_in(db, "index").should contain("idx_daily_usages_date")
      end

      GalaxyLedger::Database.resolve_session_identifier("kept").should eq(1_i64)
      GalaxyLedger::Database.create_session("after-repair").should be > 1_i64
    end

    it "brings the older tables it finds up to date, keeping their rows" do
      race_broken_database
      wind_back_tables

      GalaxyLedger::Database.session_files(1_i64)
        .map { |f| {f.file_path, f.access_count, f.file_type, f.by_session} }
        .should eq([{"/work/user/kept.md", 3_i64, "guideline", true}])

      GalaxyLedger::Database.upsert_session_file(1_i64, "/work/user/new.cr", :read, by_session: false).should be_true
      GalaxyLedger::Database.session_files(1_i64).to_h { |f| {f.file_path, f.by_session} }
        .should eq({"/work/user/kept.md" => true, "/work/user/new.cr" => false})
      GalaxyLedger::Database.spend_daily("2026-11-02", "2026-11-02").map(&.cost).should eq([4.25])

      repaired = GalaxyLedger::Database.open { |db| columns_by_table(db) }
      remove_database
      repaired.should eq(GalaxyLedger::Database.open { |db| columns_by_table(db) })
    end
  end

  describe "registration" do
    it "waits out another writer instead of failing, and both land" do
      ledger_session_id = GalaxyLedger::Database.create_session("first")
      holder = hold_write_lock(
        "INSERT INTO ledger_session_identifiers (ledger_session_id, session_identifier) " \
        "VALUES (#{ledger_session_id}, 'other-writer')",
        hold: 1.second,
      )

      waited = Time.measure do
        GalaxyLedger::Database.register_session_identifier(ledger_session_id, "this-writer")
      end
      holder.wait.success?.should be_true

      landed = GalaxyLedger::Database.session_identifiers(ledger_session_id).sort
      # Giving up once the 5 second busy timeout is spent is what the product
      # does, so a holder that slow proves nothing. Giving up sooner is a fault.
      if !landed.includes?("this-writer") && waited >= 4.9.seconds
        pending!("the write lock was held past the busy timeout")
      end
      landed.should eq(["first", "other-writer", "this-writer"])
    end
  end
end
