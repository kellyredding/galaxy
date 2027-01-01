require "../spec_helper"

private RACE_ROUNDS = 20

# Far more than a pipe holds.
private RACE_DETAIL = "x" * 1_048_576

private CURRENT_EVENT_COLUMNS = %w(
  id created_at updated_at ledger_session_id event_type
  occurred_at detail_data source duration_identifier
)

private CURRENT_INDEXES = %w(
  idx_events_duration_identifier
  idx_events_occurred
  idx_events_session
  idx_events_type
)

private def event_columns(db) : Array(String)
  columns = [] of String
  db.query("SELECT name FROM pragma_table_info('events') ORDER BY cid") do |rs|
    rs.each { columns << rs.read(String) }
  end
  columns
end

private def index_names(db) : Array(String)
  names = [] of String
  db.query("SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name") do |rs|
    rs.each { names << rs.read(String) }
  end
  names
end

# The schema cookie counts schema changes, and each version stamp (an INSERT
# OR REPLACE) gives the version row a new rowid.
private def schema_writes(db) : NamedTuple(schema_version: Int64, version_rowid: Int64)
  {
    schema_version: db.scalar("PRAGMA schema_version").as(Int64),
    version_rowid:  db.scalar("SELECT rowid FROM schema_info WHERE key = 'version'").as(Int64),
  }
end

# A database as 0.1.0 left it, without 0.1.1's duration_identifier column.
private def database_at_0_1_0(path : Path)
  DB.open("sqlite3://#{path}?journal_mode=wal") do |db|
    db.exec("CREATE TABLE schema_info (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
    db.exec(<<-SQL)
      CREATE TABLE events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at TEXT NOT NULL DEFAULT (datetime('now')),
        ledger_session_id INTEGER NOT NULL,
        event_type TEXT NOT NULL,
        occurred_at TEXT NOT NULL DEFAULT (datetime('now')),
        detail_data TEXT,
        source TEXT NOT NULL
      )
    SQL
    db.exec("CREATE INDEX idx_events_session ON events(ledger_session_id)")
    db.exec("CREATE INDEX idx_events_type ON events(event_type)")
    db.exec("CREATE INDEX idx_events_occurred ON events(occurred_at)")
    db.exec("INSERT INTO schema_info (key, value) VALUES ('version', '0.1.0')")
  end
end

# A `galaxy-timeline record` that opens the database once its stdin closes.
private def record_process(path : Path, ledger_session_id : Int32) : Process
  Process.new(
    BINARY_PATH.to_s,
    args: [
      "record",
      "--ledger-session-id", ledger_session_id.to_s,
      "--event-type", "database:opened",
      "--source", "spec",
      "--detail-data-stdin",
    ],
    input: Process::Redirect::Pipe,
    output: Process::Redirect::Pipe,
    error: Process::Redirect::Pipe,
    env: {
      "GALAXY_TIMELINE_DATABASE_PATH" => path.to_s,
      "GALAXY_TIMELINE_SKIP_CLI"      => nil,
    },
  )
end

# Starts two `galaxy-timeline record` processes, writes each its detail, which
# returns only once it is reading, then closes both stdins at once, so they open
# the database together. Returns what went wrong for either: its exit status and
# stderr.
private def race_two_records(path : Path) : Array(String)
  recorders = [1, 2].map { |n| record_process(path, n) }
  recorders.each do |recorder|
    recorder.input << RACE_DETAIL
    recorder.input.flush
  end
  recorders.each(&.input.close)
  recorders.compact_map do |recorder|
    recorder.output.gets_to_end
    error = recorder.error.gets_to_end
    status = recorder.wait
    "exit #{status.exit_code?}: #{error.strip}" unless status.success? && error.empty?
  end
end

# Races two records on the database and returns everything wrong after: a
# failed recorder, a lost event, or a schema or version not current.
private def race_problems(path : Path, migrated_once = nil) : Array(String)
  problems = race_two_records(path)
  begin
    DB.open("sqlite3://#{path}") do |db|
      count = db.scalar("SELECT COUNT(*) FROM events")
      problems << "#{count} events recorded" unless count == 2
      problems << "columns #{event_columns(db)}" unless event_columns(db) == CURRENT_EVENT_COLUMNS
      problems << "indexes #{index_names(db)}" unless index_names(db) == CURRENT_INDEXES
      version = GalaxyTimeline::Migrations.get_database_version(db)
      problems << "version #{version}" unless version == GalaxyTimeline::VERSION
      journal_mode = db.scalar("PRAGMA journal_mode")
      problems << "journal mode #{journal_mode}" unless journal_mode == "wal"
      if migrated_once && (writes = schema_writes(db)) != migrated_once
        problems << "schema writes #{writes}, not #{migrated_once}"
      end
    end
  rescue ex
    problems << "unreadable: #{ex.message}"
  end
  problems
end

describe GalaxyTimeline::Database do
  describe ".open" do
    context "when two processes open a new file at once" do
      it "records both events in a whole, current database" do
        failures = [] of String

        RACE_ROUNDS.times do |round|
          dir = SPEC_DATA_DIR / "open-race-new-#{round}"
          Dir.mkdir_p(dir)
          path = dir / "timeline.db"
          begin
            race_problems(path).each { |problem| failures << "round #{round}: #{problem}" }
          ensure
            FileUtils.rm_rf(dir.to_s)
          end
        end

        failures.should be_empty
      end
    end

    context "when two processes open an older version at once" do
      it "migrates it once and records both events" do
        dir = SPEC_DATA_DIR / "open-race-upgrade"
        Dir.mkdir_p(dir)
        begin
          solo_path = dir / "solo.db"
          database_at_0_1_0(solo_path)
          solo = record_process(solo_path, 1)
          solo.input.close
          solo.wait.success?.should be_true
          migrated_once = DB.open("sqlite3://#{solo_path}") { |db| schema_writes(db) }

          failures = [] of String
          RACE_ROUNDS.times do |round|
            path = dir / "race-#{round}.db"
            database_at_0_1_0(path)
            race_problems(path, migrated_once).each { |problem| failures << "round #{round}: #{problem}" }
          end

          failures.should be_empty
        ensure
          FileUtils.rm_rf(dir.to_s)
        end
      end
    end

    context "when the database is at the current version" do
      it "changes neither its schema nor its version" do
        GalaxyTimeline::Database.open { }

        DB.connect(GalaxyTimeline::Database.connection_uri) do |watcher|
          before = schema_writes(watcher)
          data_version = watcher.scalar("PRAGMA data_version")

          GalaxyTimeline::Database.open { }

          schema_writes(watcher).should eq(before)
          watcher.scalar("PRAGMA data_version").should eq(data_version)
          GalaxyTimeline::Migrations.get_database_version(watcher).should eq(GalaxyTimeline::VERSION)
        end
      end
    end

    context "when another connection is writing to a current database" do
      it "reads its events without waiting for the write" do
        GalaxyTimeline::Database.record_event(
          1_i64,
          event_type: "session:started",
          source: "galaxy-ledger/hooks/on_startup",
        )

        DB.connect(GalaxyTimeline::Database.connection_uri) do |writer|
          writer.exec("BEGIN IMMEDIATE")
          begin
            # The fastest of three: a wait for the writer costs every read the
            # whole busy timeout, where a slow machine seldom costs all three.
            fastest = (1..3).min_of do
              Time.measure do
                GalaxyTimeline::Database.list_events(1_i64).map(&.event_type).should eq(["session:started"])
              end
            end

            fastest.should be < GalaxyTimeline::Database::BUSY_TIMEOUT
          ensure
            writer.exec("ROLLBACK")
          end
        end
      end
    end

    context "when a newer binary stamped the database" do
      it "leaves its version alone" do
        dir = SPEC_DATA_DIR / "open-newer-version"
        Dir.mkdir_p(dir)
        begin
          DB.open("sqlite3://#{dir / "timeline.db"}") do |db|
            db.exec("CREATE TABLE schema_info (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            GalaxyTimeline::Migrations.set_database_version(db, "99.0.0")

            GalaxyTimeline::Migrations.migrate_database(db)

            GalaxyTimeline::Migrations.get_database_version(db).should eq("99.0.0")
          end
        ensure
          FileUtils.rm_rf(dir.to_s)
        end
      end
    end

    # Openers racing on the old open path could stamp a half-made current
    # schema 0.0.1, and every later open failed replaying 0.1.1's ALTER.
    context "when an older version already has a migration's change" do
      it "makes it whole and current, keeping its rows" do
        dir = SPEC_DATA_DIR / "open-applied-migration"
        Dir.mkdir_p(dir)
        begin
          DB.open("sqlite3://#{dir / "timeline.db"}") do |db|
            db.using_connection { |cnn| GalaxyTimeline::Database.create_schema(cnn) }
            db.exec("DROP INDEX idx_events_type")
            db.exec("DROP INDEX idx_events_occurred")
            db.exec("DROP INDEX idx_events_duration_identifier")
            GalaxyTimeline::Migrations.set_database_version(db, "0.0.1")
            db.exec("INSERT INTO events (ledger_session_id, event_type, source) VALUES (1, 'kept', 'spec')")

            GalaxyTimeline::Migrations.migrate_database(db)

            GalaxyTimeline::Migrations.get_database_version(db).should eq(GalaxyTimeline::VERSION)
            event_columns(db).should eq(CURRENT_EVENT_COLUMNS)
            index_names(db).should eq(CURRENT_INDEXES)
            db.scalar("SELECT event_type FROM events").should eq("kept")
          end
        ensure
          FileUtils.rm_rf(dir.to_s)
        end
      end
    end
  end

  describe ".record_event" do
    it "records an event and returns its ID" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      id.should be > 0_i64
    end

    it "records an event with detail_data" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        detail_data: %({"git_branch":"main"}),
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.detail_data.should eq(%({"git_branch":"main"}))
    end

    it "records an event with custom occurred_at" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        occurred_at: "2026-01-15 10:30:00",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.occurred_at.should eq("2026-01-15 10:30:00")
    end

    it "returns 0 for invalid ledger_session_id" do
      id = GalaxyTimeline::Database.record_event(
        0_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      id.should eq(0_i64)
    end

    it "returns 0 for negative ledger_session_id" do
      id = GalaxyTimeline::Database.record_event(
        -1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      id.should eq(0_i64)
    end

    it "returns 0 for empty event_type" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "",
        source: "galaxy-ledger/hooks/on_startup",
      )
      id.should eq(0_i64)
    end

    it "returns 0 for empty source" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "",
      )
      id.should eq(0_i64)
    end

    it "records event with nil detail_data" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.detail_data.should be_nil
    end

    it "records an event with duration_identifier" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        duration_identifier: "ledger-session-id--1",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.duration_identifier.should eq(
        "ledger-session-id--1",
      )
    end

    it "records event with nil duration_identifier by default" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "context:cleared",
        source: "galaxy-ledger/hooks/on_clear",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.duration_identifier.should be_nil
    end

    it "records event with both detail_data and duration_identifier" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        detail_data: %({"cwd":"/tmp"}),
        duration_identifier: "ledger-session-id--42",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.detail_data.should eq(%({"cwd":"/tmp"}))
      event.not_nil!.duration_identifier.should eq(
        "ledger-session-id--42",
      )
    end

    it "records event with occurred_at and duration_identifier" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        occurred_at: "2026-01-15 10:30:00",
        duration_identifier: "ledger-session-id--5",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.occurred_at.should eq("2026-01-15 10:30:00")
      event.not_nil!.duration_identifier.should eq(
        "ledger-session-id--5",
      )
    end
  end

  describe ".list_events" do
    it "lists events ordered by occurred_at" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        occurred_at: "2026-01-15 10:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "context:cleared",
        source: "galaxy-ledger/hooks/on_clear",
        occurred_at: "2026-01-15 11:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "snapshot:created",
        source: "galaxy-snapshots/cli",
        occurred_at: "2026-01-15 10:30:00",
      )

      events = GalaxyTimeline::Database.list_events(1_i64)
      events.size.should eq(3)
      events[0].event_type.should eq("session:started")
      events[1].event_type.should eq("snapshot:created")
      events[2].event_type.should eq("context:cleared")
    end

    it "filters by event_type" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "context:cleared",
        source: "galaxy-ledger/hooks/on_clear",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64, event_type: "session:started")
      events.size.should eq(1)
      events[0].event_type.should eq("session:started")
    end

    it "returns empty for invalid session" do
      events = GalaxyTimeline::Database.list_events(0_i64)
      events.should be_empty
    end

    it "scopes to ledger_session_id" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      GalaxyTimeline::Database.record_event(
        2_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )

      events = GalaxyTimeline::Database.list_events(1_i64)
      events.size.should eq(1)
    end

    it "includes duration_identifier in listed events" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        duration_identifier: "ledger-session-id--1",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "context:cleared",
        source: "galaxy-ledger/hooks/on_clear",
      )

      events = GalaxyTimeline::Database.list_events(1_i64)
      events.size.should eq(2)
      events[0].duration_identifier.should eq(
        "ledger-session-id--1",
      )
      events[1].duration_identifier.should be_nil
    end

    it "respects limit" do
      5.times do |i|
        GalaxyTimeline::Database.record_event(
          1_i64,
          event_type: "test:event",
          source: "test",
          occurred_at: "2026-01-15 10:0#{i}:00",
        )
      end

      events = GalaxyTimeline::Database.list_events(1_i64, limit: 3)
      events.size.should eq(3)
    end

    it "filters by multiple event_types" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:failed",
        source: "test",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "test",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        event_types: ["turn:completed", "turn:failed"],
      )
      events.size.should eq(2)
      types = events.map(&.event_type)
      types.should contain("turn:completed")
      types.should contain("turn:failed")
    end

    it "event_types takes precedence over event_type" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:failed",
        source: "test",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        event_type: "turn:completed",
        event_types: ["turn:failed"],
      )
      events.size.should eq(1)
      events[0].event_type.should eq("turn:failed")
    end

    it "ignores empty event_types array" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "test",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        event_types: [] of String,
      )
      events.size.should eq(2)
    end

    it "returns results in reverse order" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 11:00:00",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64, reverse: true)
      events[0].occurred_at.should eq(
        "2026-01-15 11:00:00",
      )
      events[1].occurred_at.should eq(
        "2026-01-15 10:00:00",
      )
    end

    it "combines reverse with limit" do
      5.times do |i|
        GalaxyTimeline::Database.record_event(
          1_i64,
          event_type: "turn:completed",
          source: "test",
          occurred_at: "2026-01-15 10:0#{i}:00",
        )
      end

      events = GalaxyTimeline::Database.list_events(
        1_i64, limit: 2, reverse: true)
      events.size.should eq(2)
      # Most recent first
      events[0].occurred_at.should eq(
        "2026-01-15 10:04:00",
      )
      events[1].occurred_at.should eq(
        "2026-01-15 10:03:00",
      )
    end

    it "combines event_types with reverse and limit" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "test",
        occurred_at: "2026-01-15 10:01:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:failed",
        source: "test",
        occurred_at: "2026-01-15 10:02:00",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        event_types: [
          "turn:completed", "turn:failed",
        ],
        limit: 5,
        reverse: true,
      )
      events.size.should eq(2)
      events[0].event_type.should eq("turn:failed")
      events[1].event_type.should eq("turn:completed")
    end

    it "filters by duration_identifier" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:initiated",
        source: "test",
        duration_identifier: "turn--abc-1",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        duration_identifier: "turn--abc-1",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:initiated",
        source: "test",
        duration_identifier: "turn--abc-2",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        duration_identifier: "turn--abc-1",
      )
      events.size.should eq(2)
      events.map(&.event_type).should eq([
        "turn:initiated", "turn:completed",
      ])
    end

    it "filters by since_time (inclusive lower bound)" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 09:59:59",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 11:00:00",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        since_time: "2026-01-15 10:00:00",
      )
      events.size.should eq(2)
      events[0].occurred_at.should eq(
        "2026-01-15 10:00:00",
      )
      events[1].occurred_at.should eq(
        "2026-01-15 11:00:00",
      )
    end

    it "filters by until_time (inclusive upper bound)" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 09:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:01",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        until_time: "2026-01-15 10:00:00",
      )
      events.size.should eq(2)
      events[0].occurred_at.should eq(
        "2026-01-15 09:00:00",
      )
      events[1].occurred_at.should eq(
        "2026-01-15 10:00:00",
      )
    end

    it "filters by since_time + until_time range" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 09:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:30:00",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 11:00:00",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        since_time: "2026-01-15 10:00:00",
        until_time: "2026-01-15 10:30:00",
      )
      events.size.should eq(2)
      events[0].occurred_at.should eq(
        "2026-01-15 10:00:00",
      )
      events[1].occurred_at.should eq(
        "2026-01-15 10:30:00",
      )
    end

    it "combines duration_identifier with event_type, " \
       "reverse, and limit" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:initiated",
        source: "test",
        occurred_at: "2026-01-15 10:00:00",
        duration_identifier: "turn--xyz",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:05",
        duration_identifier: "turn--xyz",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "test",
        occurred_at: "2026-01-15 10:00:10",
        duration_identifier: "turn--other",
      )

      events = GalaxyTimeline::Database.list_events(
        1_i64,
        event_type: "turn:completed",
        duration_identifier: "turn--xyz",
        reverse: true,
        limit: 10,
      )
      events.size.should eq(1)
      events[0].event_type.should eq("turn:completed")
      events[0].duration_identifier.should eq("turn--xyz")
    end
  end

  describe ".get_event" do
    it "returns the event by ID" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.event_type.should eq("session:started")
      event.not_nil!.source.should eq("galaxy-ledger/hooks/on_startup")
    end

    it "includes duration_identifier" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        duration_identifier: "ledger-session-id--10",
      )
      event = GalaxyTimeline::Database.get_event(id)
      event.should_not be_nil
      event.not_nil!.duration_identifier.should eq(
        "ledger-session-id--10",
      )
    end

    it "returns nil for nonexistent ID" do
      event = GalaxyTimeline::Database.get_event(99999_i64)
      event.should be_nil
    end

    it "returns nil for zero ID" do
      event = GalaxyTimeline::Database.get_event(0_i64)
      event.should be_nil
    end

    it "returns nil for negative ID" do
      event = GalaxyTimeline::Database.get_event(-1_i64)
      event.should be_nil
    end
  end

  describe ".update_event" do
    it "replaces detail_data" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        detail_data: %({"old":"data"}),
      )
      result = GalaxyTimeline::Database.update_event(id, %({"new":"data"}))
      result.should be_true

      event = GalaxyTimeline::Database.get_event(id)
      event.not_nil!.detail_data.should eq(%({"new":"data"}))
    end

    it "sets detail_data to nil" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        detail_data: %({"old":"data"}),
      )
      result = GalaxyTimeline::Database.update_event(id, nil)
      result.should be_true

      event = GalaxyTimeline::Database.get_event(id)
      event.not_nil!.detail_data.should be_nil
    end

    it "updates updated_at timestamp" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      event_before = GalaxyTimeline::Database.get_event(id)

      # Set back a second, as waiting one out would: the column holds seconds.
      backdated = GalaxyTimeline::Database.open do |db|
        db.exec("UPDATE events SET updated_at = datetime(updated_at, '-1 second') WHERE id = ?", id)
        db.scalar("SELECT updated_at FROM events WHERE id = ?", id).as(String)
      end

      GalaxyTimeline::Database.update_event(id, %({"updated":true}))
      event_after = GalaxyTimeline::Database.get_event(id)

      event_after.not_nil!.updated_at.should_not eq(backdated)
      event_after.not_nil!.updated_at.should be >= event_before.not_nil!.updated_at
    end

    it "returns false for nonexistent ID" do
      result = GalaxyTimeline::Database.update_event(99999_i64, %({"x":1}))
      result.should be_false
    end

    it "returns false for zero ID" do
      result = GalaxyTimeline::Database.update_event(0_i64, %({"x":1}))
      result.should be_false
    end
  end

  describe ".delete_event" do
    it "deletes an event" do
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      result = GalaxyTimeline::Database.delete_event(id)
      result.should be_true

      GalaxyTimeline::Database.get_event(id).should be_nil
    end

    it "returns false for nonexistent ID" do
      result = GalaxyTimeline::Database.delete_event(99999_i64)
      result.should be_false
    end

    it "returns false for zero ID" do
      result = GalaxyTimeline::Database.delete_event(0_i64)
      result.should be_false
    end
  end

  describe ".session_event_count" do
    it "counts events for a session" do
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )
      GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "context:cleared",
        source: "galaxy-ledger/hooks/on_clear",
      )
      GalaxyTimeline::Database.record_event(
        2_i64,
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
      )

      GalaxyTimeline::Database.session_event_count(1_i64).should eq(2)
      GalaxyTimeline::Database.session_event_count(2_i64).should eq(1)
    end

    it "returns 0 for empty session" do
      GalaxyTimeline::Database.session_event_count(999_i64).should eq(0)
    end

    it "returns 0 for invalid session" do
      GalaxyTimeline::Database.session_event_count(0_i64).should eq(0)
    end
  end
end
