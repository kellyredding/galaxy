require "db"
require "sqlite3"
require "file_utils"

module GalaxyTimeline
  # SQLite database for timeline event storage
  # Location: ~/.claude/galaxy/data/timeline.db
  #
  # Provides:
  # - Schema creation and migration
  # - Event records with session reference (ledger_session_id)
  # - Backup and prune operations
  module Database
    # Database file path
    DATABASE_PATH = GalaxyTimeline::DATA_DIR / "timeline.db"

    # Get database path (allows override via env for testing)
    def self.database_path : Path
      Path.new(
        ENV.fetch(
          "GALAXY_TIMELINE_DATABASE_PATH",
          DATABASE_PATH.to_s,
        ),
      )
    end

    # How long an opener waits for another's lock.
    BUSY_TIMEOUT = 5.seconds

    # Open a database connection: the busy timeout, then WAL, then, unless the
    # version is current, the schema created or upgraded under the write lock
    # (Migrations.migrate_database).
    def self.open(&)
      Dir.mkdir_p(database_path.parent)
      DB.open(connection_uri) do |db|
        db.using_connection { |cnn| use_wal(cnn) }
        Migrations.migrate_database(db)
        yield db
      end
    end

    # crystal-sqlite3 runs these pragmas as each connection opens, before any
    # statement.
    def self.connection_uri : String
      "sqlite3://#{database_path}?busy_timeout=#{BUSY_TIMEOUT.total_milliseconds.to_i}&foreign_keys=on"
    end

    # WAL can't be set in a transaction, and on a new file SQLite fails its
    # header write at once, busy timeout or not, while another opener writes.
    private def self.use_wal(cnn : DB::Connection)
      deadline = Time.monotonic + BUSY_TIMEOUT
      loop do
        begin
          cnn.exec("PRAGMA journal_mode=WAL")
          return
        rescue ex : SQLite3::Exception
          raise ex unless ex.code == LibSQLite3::Code::BUSY.value && Time.monotonic < deadline
          sleep 10.milliseconds
        end
      end
    end

    # Run the block in a transaction that takes the write lock at its start.
    def self.write_transaction(db : DB::Database, &)
      db.using_connection do |cnn|
        cnn.exec("BEGIN IMMEDIATE")
        committed = false
        begin
          result = yield cnn
          cnn.exec("COMMIT")
          committed = true
          result
        ensure
          # SQLite ends the transaction itself on some errors; raise the
          # original rather than ROLLBACK's complaint.
          (cnn.exec("ROLLBACK") rescue nil) unless committed
        end
      end
    end

    # The latest schema, every statement IF NOT EXISTS, so it also fills in
    # what an interrupted creation left out. Run by Migrations under the lock.
    def self.create_schema(db : DB::Connection)
      # Schema version tracking table
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS schema_info (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      SQL

      # Events table — created_at and updated_at first, then business columns
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS events (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          created_at TEXT NOT NULL DEFAULT (datetime('now')),
          updated_at TEXT NOT NULL DEFAULT (datetime('now')),
          ledger_session_id INTEGER NOT NULL,
          event_type TEXT NOT NULL,
          occurred_at TEXT NOT NULL DEFAULT (datetime('now')),
          detail_data TEXT,
          source TEXT NOT NULL,
          duration_identifier TEXT
        )
      SQL

      db.exec(<<-SQL)
        CREATE INDEX IF NOT EXISTS idx_events_session
        ON events(ledger_session_id)
      SQL

      db.exec(<<-SQL)
        CREATE INDEX IF NOT EXISTS idx_events_type
        ON events(event_type)
      SQL

      db.exec(<<-SQL)
        CREATE INDEX IF NOT EXISTS idx_events_occurred
        ON events(occurred_at)
      SQL

      db.exec(<<-SQL)
        CREATE INDEX IF NOT EXISTS
          idx_events_duration_identifier
        ON events(duration_identifier)
      SQL
    end

    # Get the database file size in bytes.
    def self.database_file_size : Int64
      path = database_path
      return 0_i64 unless File.exists?(path)
      File.size(path)
    rescue
      0_i64
    end

    # ============================================================
    # Event Operations
    # ============================================================

    # Record a new timeline event. Returns the event ID on success, 0 on failure.
    def self.record_event(
      ledger_session_id : Int64,
      event_type : String,
      source : String,
      occurred_at : String? = nil,
      detail_data : String? = nil,
      duration_identifier : String? = nil,
    ) : Int64
      return 0_i64 if ledger_session_id <= 0
      return 0_i64 if event_type.empty?
      return 0_i64 if source.empty?

      begin
        open do |db|
          if ts = occurred_at
            db.exec(
              <<-SQL,
                INSERT INTO events (
                  ledger_session_id, event_type,
                  occurred_at, detail_data, source,
                  duration_identifier
                )
                VALUES (?, ?, ?, ?, ?, ?)
              SQL
              ledger_session_id,
              event_type,
              ts,
              detail_data,
              source,
              duration_identifier,
            )
          else
            db.exec(
              <<-SQL,
                INSERT INTO events (
                  ledger_session_id, event_type,
                  detail_data, source,
                  duration_identifier
                )
                VALUES (?, ?, ?, ?, ?)
              SQL
              ledger_session_id,
              event_type,
              detail_data,
              source,
              duration_identifier,
            )
          end

          id = db.query_one?(
            "SELECT last_insert_rowid()",
            as: Int64,
          ) || 0_i64
          id
        end
      rescue
        0_i64
      end
    end

    # List events for a session, ordered by occurred_at.
    #
    # Filtering:
    # - event_type: single type string (backward compat)
    # - event_types: array of type strings (IN query)
    # - If both provided, event_types takes precedence
    # - duration_identifier: exact-match on the pairing key
    #   that links turn:initiated and turn:completed events
    # - since_time: inclusive lower bound on occurred_at
    #   (YYYY-MM-DD HH:MM:SS format, compared lexically)
    # - until_time: inclusive upper bound on occurred_at
    # - after_id: exclusive lower bound on the row id
    #
    # Ordering:
    # - reverse: true returns most recent first (DESC)
    # - with after_id, rows come in id order rather than occurred_at order.
    #   A reader paging by id takes the highest id it saw as its next
    #   cursor; occurred_at order under a limit could leave a lower id
    #   unread behind that cursor for good.
    def self.list_events(
      ledger_session_id : Int64,
      event_type : String? = nil,
      event_types : Array(String)? = nil,
      duration_identifier : String? = nil,
      since_time : String? = nil,
      until_time : String? = nil,
      limit : Int32 = 5000,
      reverse : Bool = false,
      after_id : Int64? = nil,
    ) : Array(Event)
      events = [] of Event
      return events if ledger_session_id <= 0

      begin
        open do |db|
          order = reverse ? "DESC" : "ASC"
          sql = String.build do |s|
            s << "SELECT id, created_at, updated_at,"
            s << " ledger_session_id, event_type,"
            s << " occurred_at, detail_data, source,"
            s << " duration_identifier"
            s << " FROM events"
            s << " WHERE ledger_session_id = ?"

            if ets = event_types
              unless ets.empty?
                placeholders = ets.map { "?" }.join(", ")
                s << " AND event_type IN ("
                s << placeholders << ")"
              end
            elsif et = event_type
              s << " AND event_type = ?"
            end

            if duration_identifier
              s << " AND duration_identifier = ?"
            end

            if since_time
              s << " AND occurred_at >= ?"
            end

            if until_time
              s << " AND occurred_at <= ?"
            end

            if after_id
              s << " AND id > ?"
            end

            s << " ORDER BY " << (after_id ? "id " : "occurred_at ") << order
            s << " LIMIT ?"
          end

          # Build args array
          args = [] of DB::Any
          args << ledger_session_id

          if ets = event_types
            unless ets.empty?
              ets.each { |t| args << t }
            end
          elsif et = event_type
            args << et
          end

          if di = duration_identifier
            args << di
          end

          if st = since_time
            args << st
          end

          if ut = until_time
            args << ut
          end

          if aid = after_id
            args << aid
          end

          args << limit

          db.query(sql, args: args) do |rs|
            rs.each do
              events << Event.from_row(rs)
            end
          end
        end
      rescue
        # Return empty on error
      end
      events
    end

    # Get a single event by ID.
    def self.get_event(id : Int64) : Event?
      return nil if id <= 0

      begin
        open do |db|
          db.query_one?(
            <<-SQL,
              SELECT id, created_at, updated_at,
                     ledger_session_id, event_type,
                     occurred_at, detail_data, source,
                     duration_identifier
              FROM events
              WHERE id = ?
            SQL
            id,
          ) do |rs|
            Event.from_row(rs)
          end
        end
      rescue
        nil
      end
    end

    # Update detail_data on an existing event (replace).
    # Returns true if the event was found and updated.
    def self.update_event(
      id : Int64,
      detail_data : String?,
    ) : Bool
      return false if id <= 0

      begin
        open do |db|
          result = db.exec(
            <<-SQL,
              UPDATE events
              SET detail_data = ?,
                  updated_at = datetime('now')
              WHERE id = ?
            SQL
            detail_data,
            id,
          )
          result.rows_affected > 0
        end
      rescue
        false
      end
    end

    # Delete an event by ID. Returns true if deleted.
    def self.delete_event(id : Int64) : Bool
      return false if id <= 0

      begin
        open do |db|
          result = db.exec(
            "DELETE FROM events WHERE id = ?",
            id,
          )
          result.rows_affected > 0
        end
      rescue
        false
      end
    end

    # Get event count for a session.
    def self.session_event_count(
      ledger_session_id : Int64,
    ) : Int32
      return 0 if ledger_session_id <= 0

      begin
        open do |db|
          db.query_one?(
            <<-SQL,
              SELECT COUNT(*)
              FROM events
              WHERE ledger_session_id = ?
            SQL
            ledger_session_id,
            as: Int64,
          ).try(&.to_i) || 0
        end
      rescue
        0
      end
    end

    # ============================================================
    # Backup Operations
    # ============================================================

    # Run VACUUM to reclaim disk space. Must be in its own connection.
    # Returns {before_bytes, after_bytes}.
    def self.vacuum_database : NamedTuple(before: Int64, after: Int64)
      before = database_file_size
      begin
        open do |db|
          db.exec("VACUUM")
        end
      rescue ex
        return {before: before, after: before}
      end
      {before: before, after: database_file_size}
    end

    # Create a point-in-time backup of the database using VACUUM INTO.
    # Returns the backup file path on success, nil on failure.
    #
    # Layout: backup_dir/YYYY-MM-DD/timeline_SESSION_ID.db
    #
    # VACUUM INTO acquires only a shared read lock (same as SELECT),
    # so it is safe to run while other processes write to the database.
    # The backup is a clean, compacted, standalone .db file with no
    # WAL or SHM sidecars.
    def self.backup(
      backup_dir : Path,
      session_id : Int64,
    ) : Path?
      today = Time.local.to_s("%Y-%m-%d")
      date_dir = backup_dir / today
      Dir.mkdir_p(date_dir) unless Dir.exists?(date_dir)

      backup_file = date_dir / "timeline_#{session_id}.db"

      # Remove existing backup so VACUUM INTO can write a fresh file.
      File.delete(backup_file) if File.exists?(backup_file)

      open do |db|
        db.exec("VACUUM INTO '#{backup_file}'")
      end

      backup_file
    rescue ex
      STDERR.puts "[galaxy-timeline] Backup failed: #{ex.message}"
      nil
    end

    # Remove backup directories older than retention_days.
    # Returns the number of directories pruned.
    #
    # Only deletes directories whose names parse as dates. Non-date entries
    # in the backup directory are ignored.
    def self.prune_backups(
      backup_dir : Path,
      retention_days : Int32,
    ) : Int32
      return 0 unless Dir.exists?(backup_dir)

      cutoff = Time.local - retention_days.days
      pruned = 0

      Dir.each_child(backup_dir) do |entry|
        entry_path = backup_dir / entry
        next unless File.directory?(entry_path)

        begin
          dir_date = Time.parse(entry, "%Y-%m-%d", Time::Location.local)
          if dir_date < cutoff
            FileUtils.rm_rf(entry_path)
            pruned += 1
          end
        rescue Time::Format::Error
          # Not a date-named directory — skip
        end
      end

      pruned
    rescue ex
      STDERR.puts "[galaxy-timeline] Prune failed: #{ex.message}"
      0
    end

    # ============================================================
    # Data Structs
    # ============================================================

    # A timeline event record from the database
    struct Event
      getter id : Int64
      getter created_at : String
      getter updated_at : String
      getter ledger_session_id : Int64
      getter event_type : String
      getter occurred_at : String
      getter detail_data : String?
      getter source : String
      getter duration_identifier : String?

      def initialize(
        @id,
        @created_at,
        @updated_at,
        @ledger_session_id,
        @event_type,
        @occurred_at,
        @detail_data,
        @source,
        @duration_identifier = nil,
      )
      end

      def self.from_row(rs) : Event
        Event.new(
          id: rs.read(Int64),
          created_at: rs.read(String),
          updated_at: rs.read(String),
          ledger_session_id: rs.read(Int64),
          event_type: rs.read(String),
          occurred_at: rs.read(String),
          detail_data: rs.read(String?),
          source: rs.read(String),
          duration_identifier: rs.read(String?),
        )
      end
    end
  end
end
