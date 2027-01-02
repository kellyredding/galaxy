require "db"
require "sqlite3"
require "file_utils"
require "json"

module GalaxyLedger
  # SQLite database for persistent ledger storage
  # Location: ~/.claude/galaxy/data/ledger.db
  #
  # Provides:
  # - Session records (ledger_sessions) with metrics and context
  # - Session identity mapping tables (identifiers + PIDs)
  # - File access tracking (ledger_session_files)
  # - Daily usage (ledger_session_daily_usages)
  module Database
    # Database file path
    DATABASE_PATH = GalaxyLedger::GALAXY_DIR / "data" / "ledger.db"

    # Get database path (allows override via env for testing)
    def self.database_path : Path
      if custom = ENV["GALAXY_LEDGER_DATABASE_PATH"]?
        Path.new(custom)
      else
        DATABASE_PATH
      end
    end

    # How long an opener waits for another's lock.
    BUSY_TIMEOUT = 5.seconds

    # Open a database connection (creates database and schema if needed)
    def self.open(&)
      ensure_database_exists
      DB.open(connection_uri) do |db|
        db.using_connection { |cnn| use_wal(cnn) }
        Migrations.migrate_database(db)
        yield db
      end
    end

    # Settings every pooled connection opens with, the one that creates the
    # file included: crystal-sqlite3 sets no busy timeout, so without one the
    # first lock clash between hooks fails rather than waits.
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

    # Ensure the database's directory exists. The file and its schema are made
    # by Database.open, under the write lock.
    def self.ensure_database_exists
      data_dir = database_path.parent
      Dir.mkdir_p(data_dir) unless Dir.exists?(data_dir)
    end

    # Run the block in a transaction that takes the write lock up front. SQLite
    # fails a deferred transaction's first write at once, without the busy
    # timeout, when another connection is writing or has written since it read.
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

    # Create a database with the latest schema, stamped with the current
    # version. For migrations from older versions, see the Migrations module.
    def self.create_schema
      ensure_database_exists
      DB.open(connection_uri) do |db|
        db.using_connection { |cnn| use_wal(cnn) }
        write_transaction(db) { |cnn| create_schema(cnn) }
      end
    end

    # The latest schema, every statement IF NOT EXISTS, stamped with the
    # current version, inside the caller's transaction.
    def self.create_schema(db : DB::Connection)
      # Schema version tracking table
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS schema_info (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      SQL

      # Session records table
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS ledger_sessions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          suggested_name TEXT,
          suggested_name_data TEXT NOT NULL DEFAULT '{}',
          current_session_identifier TEXT,
          current_claude_pid INTEGER,
          started_at TEXT DEFAULT (datetime('now')),
          updated_at TEXT DEFAULT (datetime('now')),
          cwd TEXT,
          project_dir TEXT,
          git_branch TEXT,
          model_id TEXT,
          model_display_name TEXT,
          claude_version TEXT,
          context_percentage REAL DEFAULT 0.0,
          tokens_used INTEGER DEFAULT 0,
          tokens_max INTEGER DEFAULT 0,
          cost_usd REAL DEFAULT 0.0,
          lines_added INTEGER DEFAULT 0,
          lines_removed INTEGER DEFAULT 0,
          context TEXT NOT NULL DEFAULT '{}'
        )
      SQL

      # Session identifier mapping table (many-to-one: identifiers → session)
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS ledger_session_identifiers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ledger_session_id INTEGER NOT NULL,
          session_identifier TEXT NOT NULL UNIQUE,
          registered_at TEXT DEFAULT (datetime('now')),
          FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE
        )
      SQL

      # Session PID mapping table (many-to-one: PIDs → session)
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS ledger_session_pids (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ledger_session_id INTEGER NOT NULL,
          claude_pid INTEGER NOT NULL UNIQUE,
          registered_at TEXT DEFAULT (datetime('now')),
          FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE
        )
      SQL

      # Session file access tracking table
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS ledger_session_files (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ledger_session_id INTEGER NOT NULL,
          file_path TEXT NOT NULL,
          search_pattern TEXT NOT NULL DEFAULT '',
          is_read INTEGER DEFAULT 0,
          is_edited INTEGER DEFAULT 0,
          is_written INTEGER DEFAULT 0,
          is_searched INTEGER DEFAULT 0,
          first_seen_at TEXT DEFAULT (datetime('now')),
          last_seen_at TEXT DEFAULT (datetime('now')),
          access_count INTEGER DEFAULT 1,
          metadata TEXT,
          file_type TEXT NOT NULL DEFAULT 'other',
          by_session INTEGER NOT NULL DEFAULT 1,
          UNIQUE(ledger_session_id, file_path, search_pattern),
          FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE
        )
      SQL

      # Daily usage tracking table (one record per session per reporting
      # process per local day). Partitioning on process_key keeps each
      # Claude process's cost and token baselines isolated — without it,
      # a process reporting a low counter resets the baseline a second
      # process is diffing against, and that second process re-adds its
      # entire accumulated total on its next tick.
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS ledger_session_daily_usages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ledger_session_id INTEGER NOT NULL,
          date TEXT NOT NULL,
          process_key TEXT NOT NULL DEFAULT 'legacy',
          created_at TEXT NOT NULL DEFAULT (datetime('now')),
          updated_at TEXT NOT NULL DEFAULT (datetime('now')),
          baseline_cost_usd REAL NOT NULL DEFAULT 0.0,
          current_cost_usd REAL NOT NULL DEFAULT 0.0,
          cumulative_cost_usd REAL NOT NULL DEFAULT 0.0,
          baseline_tokens INTEGER NOT NULL DEFAULT 0,
          current_tokens INTEGER NOT NULL DEFAULT 0,
          cumulative_tokens INTEGER NOT NULL DEFAULT 0,
          oneshot_cost_usd REAL NOT NULL DEFAULT 0.0,
          oneshot_tokens INTEGER NOT NULL DEFAULT 0,
          input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          cache_write_tokens INTEGER NOT NULL DEFAULT 0,
          cache_read_tokens INTEGER NOT NULL DEFAULT 0,
          FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE,
          UNIQUE(ledger_session_id, date, process_key)
        )
      SQL

      # Indexes for mapping tables
      db.exec("CREATE INDEX IF NOT EXISTS idx_session_ids_session ON ledger_session_identifiers(ledger_session_id)")
      db.exec("CREATE INDEX IF NOT EXISTS idx_session_pids_session ON ledger_session_pids(ledger_session_id)")

      # Indexes for ledger_session_daily_usages
      db.exec("CREATE INDEX IF NOT EXISTS idx_daily_usages_date ON ledger_session_daily_usages(date)")
      db.exec("CREATE INDEX IF NOT EXISTS idx_daily_usages_session ON ledger_session_daily_usages(ledger_session_id)")

      # Indexes for ledger_session_files
      db.exec("CREATE INDEX IF NOT EXISTS idx_files_session ON ledger_session_files(ledger_session_id)")

      db.exec(
        "INSERT OR IGNORE INTO schema_info (key, value) VALUES ('transcripts_since', ?)",
        LedgerTime.today_str,
      )

      # Stamp with current version (fresh installs get latest schema)
      Migrations.set_database_version(db, GalaxyLedger::VERSION)
    end

    # ============================================================
    # Session Identity Resolution & Registration
    # ============================================================

    # Resolve a Claude session identifier to a ledger_session_id via mapping table.
    def self.resolve_session_identifier(session_identifier : String) : Int64?
      lookup_session_identifier(session_identifier)
    rescue
      nil
    end

    # Resolve a Claude Code PID to a ledger_session_id via mapping table.
    def self.resolve_claude_pid(claude_pid : Int64) : Int64?
      lookup_claude_pid(claude_pid)
    rescue
      nil
    end

    # As resolve_session_identifier, but raises on a read error, for a caller
    # that must tell an id registered to no session from one it couldn't read.
    def self.lookup_session_identifier(session_identifier : String) : Int64?
      return nil if session_identifier.empty?

      open do |db|
        db.query_one?(
          "SELECT ledger_session_id FROM ledger_session_identifiers WHERE session_identifier = ?",
          session_identifier,
          as: Int64,
        )
      end
    end

    # As resolve_claude_pid, but raises on a read error.
    def self.lookup_claude_pid(claude_pid : Int64) : Int64?
      return nil if claude_pid <= 0

      open do |db|
        db.query_one?(
          "SELECT ledger_session_id FROM ledger_session_pids WHERE claude_pid = ?",
          claude_pid,
          as: Int64,
        )
      end
    end

    # Register a session identifier mapping (public, opens own connection).
    def self.register_session_identifier(ledger_session_id : Int64, session_identifier : String)
      return if ledger_session_id <= 0 || session_identifier.empty?

      begin
        open do |db|
          register_session_identifier_in(db, ledger_session_id, session_identifier)
        end
      rescue
        # Silently ignore
      end
    end

    # Register a PID mapping (public, opens own connection).
    def self.register_claude_pid(ledger_session_id : Int64, claude_pid : Int64)
      return if ledger_session_id <= 0 || claude_pid <= 0

      begin
        open do |db|
          register_claude_pid_in(db, ledger_session_id, claude_pid)
        end
      rescue
        # Silently ignore
      end
    end

    # Internal: register session identifier within an existing connection.
    # Wrapped in a write transaction to make the check-then-write atomic,
    # preventing TOCTOU races when hooks and statusline fire concurrently.
    # Queries first to avoid burning autoincrement IDs on redundant
    # re-registrations (SQLite bumps the counter even on ON CONFLICT
    # no-ops).  Only INSERTs for genuinely new identifiers, UPDATEs
    # when an identifier moves to a different session.
    private def self.register_session_identifier_in(db, ledger_session_id : Int64, session_identifier : String)
      write_transaction(db) do |c|
        existing = c.query_one?(
          "SELECT ledger_session_id FROM ledger_session_identifiers WHERE session_identifier = ?",
          session_identifier,
          as: Int64,
        )
        if existing == ledger_session_id
          next # Already mapped correctly
        elsif existing
          # Identifier moved to different session — update in place
          c.exec(
            "UPDATE ledger_session_identifiers SET ledger_session_id = ?, registered_at = datetime('now') WHERE session_identifier = ?",
            ledger_session_id,
            session_identifier,
          )
        else
          # New identifier
          c.exec(
            "INSERT INTO ledger_session_identifiers (ledger_session_id, session_identifier) VALUES (?, ?)",
            ledger_session_id,
            session_identifier,
          )
        end
      end
    end

    # Internal: register PID within an existing connection.
    # Wrapped in a write transaction to make the check-then-write atomic,
    # preventing TOCTOU races when hooks and statusline fire concurrently.
    # Queries first to avoid burning autoincrement IDs on redundant
    # re-registrations (SQLite bumps the counter even on ON CONFLICT
    # no-ops).  Only INSERTs for genuinely new PIDs, UPDATEs when a
    # PID moves to a different session (stale PID recycling).
    private def self.register_claude_pid_in(db, ledger_session_id : Int64, claude_pid : Int64)
      write_transaction(db) do |c|
        existing = c.query_one?(
          "SELECT ledger_session_id FROM ledger_session_pids WHERE claude_pid = ?",
          claude_pid,
          as: Int64,
        )
        if existing == ledger_session_id
          next # Already mapped correctly
        elsif existing
          # PID moved to different session — update in place
          c.exec(
            "UPDATE ledger_session_pids SET ledger_session_id = ?, registered_at = datetime('now') WHERE claude_pid = ?",
            ledger_session_id,
            claude_pid,
          )
        else
          # New PID
          c.exec(
            "INSERT INTO ledger_session_pids (ledger_session_id, claude_pid) VALUES (?, ?)",
            ledger_session_id,
            claude_pid,
          )
        end
      end
    end

    # Return all session identifiers registered to a session.
    def self.session_identifiers(ledger_session_id : Int64) : Array(String)
      return [] of String if ledger_session_id <= 0

      begin
        open do |db|
          results = [] of String
          db.query(
            "SELECT session_identifier FROM ledger_session_identifiers WHERE ledger_session_id = ?",
            ledger_session_id,
          ) do |rs|
            rs.each { results << rs.read(String) }
          end
          results
        end
      rescue
        [] of String
      end
    end

    # Return all Claude PIDs registered to a session.
    def self.session_pids(ledger_session_id : Int64) : Array(Int64)
      return [] of Int64 if ledger_session_id <= 0

      begin
        open do |db|
          results = [] of Int64
          db.query(
            "SELECT claude_pid FROM ledger_session_pids WHERE ledger_session_id = ?",
            ledger_session_id,
          ) do |rs|
            rs.each { results << rs.read(Int64) }
          end
          results
        end
      rescue
        [] of Int64
      end
    end

    # ============================================================
    # Session Record Operations
    # ============================================================

    # Create a new session record. Returns the integer PK (ledger_sessions.id).
    # Registers the session_identifier and optional claude_pid in mapping tables.
    def self.create_session(
      session_identifier : String,
      claude_pid : Int64? = nil,
      cwd : String? = nil,
      project_dir : String? = nil,
      git_branch : String? = nil,
      context : String = "{}",
    ) : Int64
      return 0_i64 if session_identifier.empty?

      begin
        open do |db|
          db.exec(
            <<-SQL,
              INSERT INTO ledger_sessions (current_session_identifier, current_claude_pid, cwd, project_dir, git_branch, context)
              VALUES (?, ?, ?, ?, ?, ?)
            SQL
            session_identifier,
            claude_pid,
            cwd,
            project_dir,
            git_branch,
            context,
          )
          ledger_session_id = db.scalar("SELECT last_insert_rowid()").as(Int64)

          # Register mappings
          register_session_identifier_in(db, ledger_session_id, session_identifier)
          if pid = claude_pid
            register_claude_pid_in(db, ledger_session_id, pid)
          end

          ledger_session_id
        end
      rescue
        0_i64
      end
    end

    # Update an existing session record by PK.
    # Registers any new session_identifier or claude_pid in mapping tables.
    def self.update_session(
      ledger_session_id : Int64,
      session_identifier : String? = nil,
      claude_pid : Int64? = nil,
      cwd : String? = nil,
      project_dir : String? = nil,
      git_branch : String? = nil,
    ) : Bool
      return false if ledger_session_id <= 0

      begin
        open do |db|
          db.exec(
            <<-SQL,
              UPDATE ledger_sessions SET
                updated_at = datetime('now'),
                current_session_identifier = COALESCE(?, current_session_identifier),
                current_claude_pid = COALESCE(?, current_claude_pid),
                cwd = COALESCE(?, cwd),
                project_dir = COALESCE(?, project_dir),
                git_branch = COALESCE(?, git_branch)
              WHERE id = ?
            SQL
            session_identifier,
            claude_pid,
            cwd,
            project_dir,
            git_branch,
            ledger_session_id,
          )

          # Register new mappings if provided
          if sid = session_identifier
            register_session_identifier_in(db, ledger_session_id, sid)
          end
          if pid = claude_pid
            register_claude_pid_in(db, ledger_session_id, pid)
          end

          true
        end
      rescue
        false
      end
    end

    # Makes an identifier current if `claude_pid` is the session's current one
    # and the session registered it after its current identifier. One statement,
    # so nothing can move the session between the test and the write.
    def self.take_later_identifier(
      ledger_session_id : Int64,
      session_identifier : String,
      claude_pid : Int64,
    ) : Bool
      open do |db|
        db.exec(
          <<-SQL,
            UPDATE ledger_sessions SET
              updated_at = datetime('now'),
              current_session_identifier = ?
            WHERE id = ? AND current_claude_pid = ? AND (
              SELECT id FROM ledger_session_identifiers
              WHERE ledger_session_id = ledger_sessions.id AND session_identifier = ?
            ) > (
              SELECT id FROM ledger_session_identifiers
              WHERE ledger_session_id = ledger_sessions.id
                AND session_identifier = ledger_sessions.current_session_identifier
            )
          SQL
          session_identifier,
          ledger_session_id,
          claude_pid,
          session_identifier,
        ).rows_affected > 0
      end
    rescue
      false
    end

    # Convenience: resolve an existing session by identifier, or create a new one.
    # Used by CLI commands (like `add`) that need a session to exist.
    def self.ensure_session(
      session_identifier : String,
      claude_pid : Int64? = nil,
      cwd : String? = nil,
      project_dir : String? = nil,
      git_branch : String? = nil,
    ) : Int64
      return 0_i64 if session_identifier.empty?

      # Try to resolve existing
      if id = resolve_session_identifier(session_identifier)
        return id
      end

      # Create new
      create_session(session_identifier, claude_pid: claude_pid, cwd: cwd, project_dir: project_dir, git_branch: git_branch)
    end

    # Update session metrics from a ContextStatus payload (received via stdin from statusline)
    def self.update_session_metrics(
      ledger_session_id : Int64,
      status : ContextStatus,
    ) : Bool
      return false if ledger_session_id <= 0

      begin
        open do |db|
          # Beside a cwd, a null branch says that folder has none.
          db.exec(
            <<-SQL,
              UPDATE ledger_sessions SET
                updated_at = datetime('now'),
                context = CASE
                  WHEN ? IS NOT NULL AND cwd IS NOT NULL AND ? != cwd
                    THEN json_set(context, '$.previous_cwd', cwd)
                  ELSE context
                END,
                cwd = COALESCE(?, cwd),
                project_dir = COALESCE(?, project_dir),
                git_branch = CASE WHEN ? IS NOT NULL THEN ? ELSE COALESCE(?, git_branch) END,
                model_id = COALESCE(?, model_id),
                model_display_name = COALESCE(?, model_display_name),
                claude_version = COALESCE(?, claude_version),
                context_percentage = COALESCE(?, context_percentage),
                tokens_used = COALESCE(?, tokens_used),
                tokens_max = COALESCE(?, tokens_max),
                cost_usd = COALESCE(?, cost_usd),
                lines_added = COALESCE(?, lines_added),
                lines_removed = COALESCE(?, lines_removed)
              WHERE id = ?
            SQL
            status.cwd,
            status.cwd,
            status.cwd,
            status.project_dir,
            status.cwd,
            status.git_branch,
            status.git_branch,
            status.model_id,
            status.model_display_name,
            status.claude_version,
            status.percentage,
            status.tokens_used,
            status.tokens_max,
            status.cost_usd,
            status.lines_added,
            status.lines_removed,
            ledger_session_id,
          )

          # Record daily usage
          record_daily_usage(db, ledger_session_id, status)

          true
        end
      rescue
        false
      end
    end

    # Record daily usage for the current local day, partitioned by the
    # Claude process that reported it.
    #
    # Each Claude process carries its own cost and token counters. Keying
    # the accumulator on (session, date) alone let one process's counter
    # overwrite another's baseline: a process reporting a low value reset
    # the shared baseline, and the next tick from a process with a high
    # value then diffed against that reset baseline and re-added its
    # entire accumulated total. A session started and abandoned in a
    # terminal pane — reporting $0 and doing no work — was enough to
    # trigger it. Partitioning on process_key confines every baseline to
    # the process that owns it, so a foreign counter cannot reach it.
    #
    # The accumulation algorithm below is deliberately unchanged: each
    # tick diffs from the last observed value and accumulates positive
    # deltas. On reset (compaction/new process), the baseline resets to
    # the new value and previously accumulated totals are preserved.
    private def self.record_daily_usage(
      db : DB::Database,
      ledger_session_id : Int64,
      status : ContextStatus,
    )
      new_cost = status.cost_usd
      new_tokens = status.tokens_used

      # Skip if we don't have any values to record
      return if new_cost.nil? && new_tokens.nil?

      # A tick with no session identifier cannot be attributed to the
      # process that produced it. Recording it under a shared placeholder
      # would let unrelated processes collide on one baseline again, so
      # drop the tick rather than reintroduce that failure mode.
      process_key = status.session_id
      if process_key.nil? || process_key.empty?
        STDERR.puts(
          "galaxy-ledger: dropped usage tick for session #{ledger_session_id} " \
          "(status payload carried no session_id)"
        )
        return
      end

      # Default nil values to 0
      cost_val = new_cost || 0.0
      tokens_val = new_tokens || 0_i64

      today = LedgerTime.today_str

      # Check for an existing record today for THIS process
      existing = db.query_one?(
        <<-SQL,
          SELECT id, baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
                 baseline_tokens, current_tokens, cumulative_tokens
          FROM ledger_session_daily_usages
          WHERE ledger_session_id = ? AND date = ? AND process_key = ?
        SQL
        ledger_session_id, today, process_key,
      ) do |rs|
        {
          id:                  rs.read(Int64),
          baseline_cost_usd:   rs.read(Float64),
          current_cost_usd:    rs.read(Float64),
          cumulative_cost_usd: rs.read(Float64),
          baseline_tokens:     rs.read(Int64),
          current_tokens:      rs.read(Int64),
          cumulative_tokens:   rs.read(Int64),
        }
      end

      if existing.nil?
        # --- First tick from this process today ---
        #
        # Seeding matters because a resumed process inherits the
        # conversation's cost counter rather than restarting at zero. Its
        # first observation is therefore not new spend, and diffing it
        # against zero would book the whole inherited total a second time.
        #
        # Look up this process's own carry-over from a previous day.
        # Scoping to process_key matters: seeding from whatever process
        # happened to tick last would diff against a foreign counter,
        # which is the collision this partition exists to prevent.
        prev = db.query_one?(
          <<-SQL,
            SELECT current_cost_usd, current_tokens
            FROM ledger_session_daily_usages
            WHERE ledger_session_id = ? AND date < ? AND process_key = ?
            ORDER BY date DESC LIMIT 1
          SQL
          ledger_session_id, today, process_key,
        ) do |rs|
          {cost: rs.read(Float64), tokens: rs.read(Int64)}
        end

        # If this process has no history of its own, fall back to a
        # session-level anchor.
        #
        # A resumed process inherits the conversation's counter, so its
        # opening observation is mostly spend that has already been
        # booked. Diffing against the anchor cancels the inherited
        # portion and accrues only what is genuinely new.
        #
        # The ordering matters. A process's own history always wins, so
        # two processes that both ran yesterday each continue from their
        # own carry-over rather than from each other's. The session
        # anchor is consulted only when there is no better reference.
        reference = prev
        if reference.nil?
          # The anchor is a single day: today if the session has already
          # reported today, otherwise its most recent prior day. Never a
          # max across both, and never across all history — an older
          # day's counter can sit well above the session's present one
          # (an expensive earlier conversation, or a counter that has
          # since reset), and anchoring high drives the diff negative,
          # trips the reset branch, and books the whole counter as new
          # spend. Within the chosen day a MAX is safe, because those
          # rows all belong to the same day's concurrent processes.
          #
          # 'transcripts' records hold tokens only, with 0 in every cost
          # column: as a session's only record of a day they would anchor a
          # resumed process on $0. Each condition is needed: in the outer
          # filter alone, a subquery still picks their day and the MAX finds
          # nothing. An 'a-plus-lead' record stays in: its current_cost_usd
          # is the lead conversation's total, which a terminal resuming it
          # inherits.
          reference = db.query_one?(
            <<-SQL,
              SELECT MAX(current_cost_usd), MAX(current_tokens)
              FROM ledger_session_daily_usages
              WHERE ledger_session_id = ? AND process_key <> 'transcripts'
                AND date = COALESCE(
                  (SELECT date FROM ledger_session_daily_usages
                    WHERE ledger_session_id = ? AND date = ? AND process_key <> 'transcripts' LIMIT 1),
                  (SELECT MAX(date) FROM ledger_session_daily_usages
                    WHERE ledger_session_id = ? AND date < ? AND process_key <> 'transcripts')
                )
            SQL
            ledger_session_id, ledger_session_id, today, ledger_session_id, today,
          ) do |rs|
            c = rs.read(Float64?)
            t = rs.read(Int64?)
            c.nil? ? nil : {cost: c, tokens: t || 0_i64}
          end
        end

        if reference
          cost_diff = cost_val - reference[:cost]
          if cost_diff < 0
            # Counter reset — this process's own value is the new spend
            cost_diff = cost_val
          end
          cumulative_cost = cost_diff

          token_diff = tokens_val - reference[:tokens]
          if token_diff < 0
            # Compaction — context shrank, nothing new to accrue
            token_diff = 0_i64
          end
          cumulative_tokens = token_diff
        else
          # Nothing has ever been recorded for this session, so there is
          # no prior total this could duplicate. Book the opening
          # observation, matching pre-partition behaviour for the first
          # tick of a brand-new session.
          cumulative_cost = cost_val
          cumulative_tokens = tokens_val
        end

        # Store baselines as current values for dynamic diffing
        insert_baseline_cost = cost_val
        insert_baseline_tokens = tokens_val

        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
          ledger_session_id, today, process_key,
          insert_baseline_cost, cost_val, cumulative_cost,
          insert_baseline_tokens, tokens_val, cumulative_tokens,
        )
      else
        # --- Existing record for today ---

        # Cost: incremental diff from dynamic baseline
        cost_diff = cost_val - existing[:baseline_cost_usd]
        if cost_diff >= 0
          cumulative_cost = existing[:cumulative_cost_usd] + cost_diff
          new_baseline_cost = cost_val
        else
          # Cost counter reset (new process) — preserve accumulated total
          # and add the new process's initial cost (already incurred but
          # not yet counted since this is our first observation of it)
          cumulative_cost = existing[:cumulative_cost_usd] + cost_val
          new_baseline_cost = cost_val
        end

        # Tokens: incremental diff from dynamic baseline
        token_diff = tokens_val - existing[:baseline_tokens]
        if token_diff >= 0
          cumulative_tokens = existing[:cumulative_tokens] + token_diff
          new_baseline_tokens = tokens_val
        else
          # Compaction detected — reset baseline, preserve cumulative
          cumulative_tokens = existing[:cumulative_tokens]
          new_baseline_tokens = tokens_val
        end

        db.exec(
          <<-SQL,
            UPDATE ledger_session_daily_usages SET
              baseline_cost_usd = ?,
              current_cost_usd = ?,
              cumulative_cost_usd = ?,
              baseline_tokens = ?,
              current_tokens = ?,
              cumulative_tokens = ?,
              updated_at = datetime('now')
            WHERE id = ?
          SQL
          new_baseline_cost, cost_val, cumulative_cost,
          new_baseline_tokens, tokens_val, cumulative_tokens,
          existing[:id],
        )
      end
    end

    # ============================================================
    # Daily Usage Aggregation Queries
    # ============================================================

    # Summary stats for a date range
    struct SpendSummary
      getter total_cost : Float64
      getter total_tokens : Int64
      getter active_days : Int32
      getter active_sessions : Int32
      getter context_growth_tokens : Int64

      def initialize(@total_cost, @total_tokens, @active_days, @active_sessions, @context_growth_tokens = 0_i64)
      end
    end

    # Daily breakdown row
    struct SpendDay
      getter date : String
      getter cost : Float64
      getter tokens : Int64
      getter context_growth_tokens : Int64

      def initialize(@date, @cost, @tokens, @context_growth_tokens = 0_i64)
      end
    end

    # The token figure Spend prints, per record: every token the transcripts
    # counted on days from the floor on; before it, the old figure (context
    # growth plus the old one-shots). A status line's record holds 0 in the
    # four columns and a 'transcripts' record 0 in the old ones, so a day's
    # sum is exactly one or the other. Takes the floor as its one parameter.
    SPEND_TOKENS_SQL = <<-SQL
      CASE WHEN date >= ?
        THEN input_tokens + output_tokens + cache_write_tokens + cache_read_tokens
        ELSE cumulative_tokens + oneshot_tokens
      END
    SQL

    # No floor set: every day keeps the old figure.
    NO_FLOOR = "9999-12-31"

    # Returns summary stats for a date range
    def self.spend_summary(from_date : String, to_date : String) : SpendSummary
      begin
        floor = transcript_floor || NO_FLOOR
        open do |db|
          summary = SpendSummary.new(0.0, 0_i64, 0, 0)

          db.query_one?(
            <<-SQL,
              SELECT
                COALESCE(SUM(cumulative_cost_usd + oneshot_cost_usd), 0.0) as total_cost,
                COALESCE(SUM(#{SPEND_TOKENS_SQL}), 0) as total_tokens,
                COUNT(DISTINCT date) as active_days,
                COUNT(DISTINCT ledger_session_id) as active_sessions,
                COALESCE(SUM(cumulative_tokens + oneshot_tokens), 0) as context_growth_tokens
              FROM ledger_session_daily_usages
              WHERE date >= ? AND date <= ?
            SQL
            floor, from_date, to_date,
          ) do |rs|
            summary = SpendSummary.new(
              rs.read(Float64), rs.read(Int64), rs.read(Int64).to_i, rs.read(Int64).to_i, rs.read(Int64),
            )
          end

          summary
        end
      rescue
        SpendSummary.new(0.0, 0_i64, 0, 0)
      end
    end

    # Returns daily breakdown for a date range
    def self.spend_daily(from_date : String, to_date : String) : Array(SpendDay)
      days = [] of SpendDay
      begin
        floor = transcript_floor || NO_FLOOR
        open do |db|
          db.query(
            <<-SQL,
              SELECT
                date,
                SUM(cumulative_cost_usd + oneshot_cost_usd) as daily_cost,
                SUM(#{SPEND_TOKENS_SQL}) as daily_tokens,
                SUM(cumulative_tokens + oneshot_tokens) as daily_context_growth
              FROM ledger_session_daily_usages
              WHERE date >= ? AND date <= ?
              GROUP BY date ORDER BY date
            SQL
            floor, from_date, to_date,
          ) do |rs|
            rs.each do
              days << SpendDay.new(
                date: rs.read(String),
                cost: rs.read(Float64),
                tokens: rs.read(Int64),
                context_growth_tokens: rs.read(Int64),
              )
            end
          end
        end
      rescue
        # Return empty on error
      end
      days
    end

    # Returns average daily cost over a period
    def self.spend_avg_daily(from_date : String, to_date : String) : Float64
      begin
        open do |db|
          result = db.query_one?(
            <<-SQL,
              SELECT AVG(daily_cost) FROM (
                SELECT SUM(cumulative_cost_usd + oneshot_cost_usd) as daily_cost
                FROM ledger_session_daily_usages
                WHERE date >= ? AND date <= ?
                GROUP BY date
                HAVING daily_cost > 0
              )
            SQL
            from_date, to_date,
          ) do |rs|
            rs.read(Float64?)
          end
          result || 0.0
        end
      rescue
        0.0
      end
    end

    # ============================================================
    # Transcript Usage
    # ============================================================

    # The record a transcript reader writes, which the status line never does.
    TRANSCRIPTS_KEY = "transcripts"

    # The first day Spend counts tokens from transcripts, or nil when none is
    # set (every day keeps the old figure).
    def self.transcript_floor : String?
      open do |db|
        db.query_one?("SELECT value FROM schema_info WHERE key = 'transcripts_since'", as: String)
      end
    rescue
      nil
    end

    def self.set_transcript_floor(date : String)
      open do |db|
        db.exec("INSERT OR REPLACE INTO schema_info (key, value) VALUES ('transcripts_since', ?)", date)
      end
    end

    # A transcript's read marker as stored, the exact text json_extract
    # returns, or nil before its first read. book_transcript_usage compares
    # against this same text, so no JSON is compared reformatted.
    def self.transcript_marker(ledger_session_id : Int64, path : String) : String?
      open do |db|
        stored_marker(db, ledger_session_id, path)
      end
    rescue
      nil
    end

    # Adds a read's counts to the session's 'transcripts' records, day by day,
    # and moves the file's marker in the same write, only while the marker is
    # still `expected`: two readers of one file never both book the same
    # lines. False when another reader moved it first, or on any error.
    def self.book_transcript_usage(
      ledger_session_id : Int64,
      path : String,
      expected : String?,
      marker : String,
      by_day : Hash(String, TranscriptUsage::Counts),
    ) : Bool
      booked = open do |db|
        write_transaction(db) do |cnn|
          next false unless stored_marker(cnn, ledger_session_id, path) == expected
          add_transcript_counts(cnn, ledger_session_id, by_day)
          cnn.exec(
            "UPDATE ledger_sessions SET context = json_set(context, ?, json(?)) WHERE id = ?",
            marker_path(path), marker, ledger_session_id,
          )
          true
        end
      end
      booked == true
    rescue
      false
    end

    # Adds counts with no marker: the backfill's days before the floor, which
    # no live read books.
    def self.add_transcript_usage(ledger_session_id : Int64, by_day : Hash(String, TranscriptUsage::Counts)) : Bool
      open do |db|
        write_transaction(db) { |cnn| add_transcript_counts(cnn, ledger_session_id, by_day) }
      end
      true
    rescue
      false
    end

    private def self.stored_marker(db : DB::Database | DB::Connection, ledger_session_id : Int64, path : String) : String?
      db.query_one?(
        "SELECT json_extract(context, ?) FROM ledger_sessions WHERE id = ?",
        marker_path(path), ledger_session_id, as: String?)
    end

    private def self.add_transcript_counts(cnn : DB::Connection, ledger_session_id : Int64, by_day : Hash(String, TranscriptUsage::Counts))
      by_day.each do |date, c|
        next if c.zero?
        cnn.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              input_tokens, output_tokens, cache_write_tokens, cache_read_tokens
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (ledger_session_id, date, process_key) DO UPDATE SET
              input_tokens = ledger_session_daily_usages.input_tokens + excluded.input_tokens,
              output_tokens = ledger_session_daily_usages.output_tokens + excluded.output_tokens,
              cache_write_tokens = ledger_session_daily_usages.cache_write_tokens + excluded.cache_write_tokens,
              cache_read_tokens = ledger_session_daily_usages.cache_read_tokens + excluded.cache_read_tokens,
              updated_at = datetime('now')
          SQL
          ledger_session_id, date, TRANSCRIPTS_KEY, c.input, c.output, c.cache_write, c.cache_read,
        )
      end
    end

    # Keyed by the file's full path: one conversation id can have files in
    # two project folders. Quoted, since a path holds slashes and dots.
    private def self.marker_path(path : String) : String
      %($.transcript_reads."#{path}")
    end

    # ============================================================
    # Leads' Cost
    # ============================================================

    # The record A+ sets for a lead conversation, which has no status line.
    LEAD_KEY = "a-plus-lead"

    # Sets a lead conversation's cost for one local day, from A+'s per-turn
    # record: `cost_usd` the day's turns, `total_cost_usd` the conversation's
    # turns from its first through that day. It sets and never adds, so a
    # repeat or A+'s daily re-send leaves the same figures. The total goes in
    # current_cost_usd and baseline_cost_usd, as a status line's record holds
    # its last running total, so a terminal resuming the conversation anchors
    # on it and books only new spend. True when it changed the record, false
    # when it already held these figures, nil on a database error.
    def self.set_lead_cost(ledger_session_id : Int64, date : String, cost_usd : Float64, total_cost_usd : Float64) : Bool?
      changed = open do |db|
        write_transaction(db) do |cnn|
          held = cnn.query_one?(
            "SELECT cumulative_cost_usd, current_cost_usd FROM ledger_session_daily_usages " \
            "WHERE ledger_session_id = ? AND date = ? AND process_key = ?",
            ledger_session_id, date, LEAD_KEY, as: {Float64, Float64})
          next false if held == {cost_usd, total_cost_usd}
          cnn.exec(
            <<-SQL,
              INSERT INTO ledger_session_daily_usages (
                ledger_session_id, date, process_key,
                baseline_cost_usd, current_cost_usd, cumulative_cost_usd
              ) VALUES (?, ?, ?, ?, ?, ?)
              ON CONFLICT (ledger_session_id, date, process_key) DO UPDATE SET
                baseline_cost_usd = excluded.baseline_cost_usd,
                current_cost_usd = excluded.current_cost_usd,
                cumulative_cost_usd = excluded.cumulative_cost_usd,
                updated_at = datetime('now')
            SQL
            ledger_session_id, date, LEAD_KEY, total_cost_usd, total_cost_usd, cost_usd,
          )
          true
        end
      end
      changed == true
    rescue
      nil
    end

    # Every Claude conversation id this ledger knows, with its session: the
    # backfill reads only these, never another machine's synced files.
    def self.session_identifier_map : Hash(String, Int64)
      map = {} of String => Int64
      open do |db|
        db.query("SELECT session_identifier, ledger_session_id FROM ledger_session_identifiers") do |rs|
          rs.each { map[rs.read(String)] = rs.read(Int64) }
        end
      end
      map
    rescue
      {} of String => Int64
    end

    # Atomically stamp last_stop_cwd into the session's context JSON.
    # Uses json_set in SQL — no read-modify-write, safe against concurrent
    # writes from the status line (which uses the same json_set pattern for
    # previous_cwd).  WAL + busy_timeout serializes the two writers.
    def self.stamp_stop_cwd(ledger_session_id : Int64, cwd : String) : Bool
      return false if ledger_session_id <= 0 || cwd.empty?

      begin
        open do |db|
          db.exec(
            <<-SQL,
              UPDATE ledger_sessions SET
                context = json_set(context, '$.last_stop_cwd', ?),
                updated_at = datetime('now')
              WHERE id = ?
            SQL
            cwd,
            ledger_session_id,
          )
          true
        end
      rescue
        false
      end
    end

    # Merge a key/value into the session's context JSON column.
    # Uses json_set in SQL — no read-modify-write, safe against concurrent
    # writes from other hooks and the status line.
    # If write_once is true, only sets the key when it doesn't already exist.
    def self.merge_session_context(
      ledger_session_id : Int64,
      key : String,
      value : String,
      write_once : Bool = false,
    ) : Bool
      return false if ledger_session_id <= 0

      begin
        open do |db|
          if write_once
            # Atomic write-once: only set if key is absent in the JSON.
            # json_extract returns NULL for missing keys; existing keys
            # (even empty strings) are preserved.
            db.exec(
              <<-SQL,
                UPDATE ledger_sessions SET
                  context = CASE
                    WHEN json_extract(context, ?) IS NULL
                      THEN json_set(context, ?, ?)
                    ELSE context
                  END,
                  updated_at = datetime('now')
                WHERE id = ?
              SQL
              "$.#{key}",
              "$.#{key}",
              value,
              ledger_session_id,
            )
          else
            db.exec(
              <<-SQL,
                UPDATE ledger_sessions SET
                  context = json_set(context, ?, ?),
                  updated_at = datetime('now')
                WHERE id = ?
              SQL
              "$.#{key}",
              value,
              ledger_session_id,
            )
          end
          true
        end
      rescue
        false
      end
    end

    # The string a session's context holds under key, or nil when it holds
    # none. Unlike the lookups around it, raises on a read error.
    def self.session_context_value(ledger_session_id : Int64, key : String) : String?
      open do |db|
        db.query_one?(
          "SELECT json_extract(context, ?) FROM ledger_sessions WHERE id = ?",
          "$.#{key}", ledger_session_id,
          as: String?,
        )
      end
    end

    # Get a session record by PK
    def self.get_session_by_id(ledger_session_id : Int64) : SessionRecord?
      return nil if ledger_session_id <= 0

      begin
        open do |db|
          db.query_one?(
            <<-SQL,
              SELECT id, suggested_name, suggested_name_data, current_session_identifier, current_claude_pid, started_at, updated_at, cwd, project_dir,
                     git_branch, model_id, model_display_name, claude_version,
                     context_percentage, tokens_used, tokens_max, cost_usd,
                     lines_added, lines_removed, context
              FROM ledger_sessions
              WHERE id = ?
            SQL
            ledger_session_id,
          ) do |rs|
            SessionRecord.from_row(rs)
          end
        end
      rescue
        nil
      end
    end

    # Convenience: get a session record by identifier (resolves through mapping table)
    def self.get_session(session_identifier : String) : SessionRecord?
      return nil if session_identifier.empty?

      ledger_session_id = resolve_session_identifier(session_identifier)
      return nil unless ledger_session_id

      get_session_by_id(ledger_session_id)
    end

    # List session records, most recent first
    def self.list_sessions(limit : Int32 = 50) : Array(SessionRecord)
      sessions = [] of SessionRecord
      begin
        open do |db|
          db.query(
            <<-SQL,
              SELECT id, suggested_name, suggested_name_data, current_session_identifier, current_claude_pid, started_at, updated_at, cwd, project_dir,
                     git_branch, model_id, model_display_name, claude_version,
                     context_percentage, tokens_used, tokens_max, cost_usd,
                     lines_added, lines_removed, context
              FROM ledger_sessions
              ORDER BY updated_at DESC
              LIMIT ?
            SQL
            limit,
          ) do |rs|
            rs.each do
              sessions << SessionRecord.from_row(rs)
            end
          end
        end
      rescue
        # Return empty on error
      end
      sessions
    end

    # ============================================================
    # Session File Operations
    # ============================================================

    # Upsert a file access record for a session.
    # File ops dedup on (ledger_session_id, file_path, '').
    # Search ops dedup on (ledger_session_id, directory_path, pattern).
    def self.upsert_session_file(
      ledger_session_id : Int64,
      file_path : String,
      operation : Symbol,
      search_pattern : String = "",
      metadata : String? = nil,
      file_type : String = "other",
      by_session : Bool = true,
    ) : Bool
      return false if ledger_session_id <= 0 || file_path.empty?

      is_read = operation == :read ? 1 : 0
      is_edited = operation == :edit ? 1 : 0
      is_written = operation == :write ? 1 : 0
      is_searched = operation == :search ? 1 : 0

      begin
        open do |db|
          db.exec(
            <<-SQL,
              INSERT INTO ledger_session_files (
                ledger_session_id, file_path, search_pattern,
                is_read, is_edited, is_written, is_searched,
                metadata, file_type, by_session
              )
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              ON CONFLICT (ledger_session_id, file_path, search_pattern) DO UPDATE SET
                is_read = MAX(ledger_session_files.is_read, excluded.is_read),
                is_edited = MAX(ledger_session_files.is_edited, excluded.is_edited),
                is_written = MAX(ledger_session_files.is_written, excluded.is_written),
                is_searched = MAX(ledger_session_files.is_searched, excluded.is_searched),
                last_seen_at = datetime('now'),
                access_count = ledger_session_files.access_count + 1,
                metadata = COALESCE(excluded.metadata, ledger_session_files.metadata),
                by_session = MAX(ledger_session_files.by_session, excluded.by_session)
            SQL
            ledger_session_id,
            file_path,
            search_pattern,
            is_read,
            is_edited,
            is_written,
            is_searched,
            metadata,
            file_type,
            by_session ? 1 : 0,
          )
          true
        end
      rescue
        false
      end
    end

    # Get all file access records for a session
    def self.session_files(ledger_session_id : Int64) : Array(SessionFile)
      files = [] of SessionFile
      return files if ledger_session_id <= 0

      begin
        open do |db|
          db.query(
            <<-SQL,
              SELECT id, ledger_session_id, file_path, search_pattern,
                     is_read, is_edited, is_written, is_searched,
                     first_seen_at, last_seen_at, access_count, metadata,
                     file_type, by_session
              FROM ledger_session_files
              WHERE ledger_session_id = ?
              ORDER BY last_seen_at DESC
            SQL
            ledger_session_id,
          ) do |rs|
            rs.each do
              files << SessionFile.from_row(rs)
            end
          end
        end
      rescue
        # Return empty on error
      end
      files
    end

    # ============================================================
    # Session Deletion
    # ============================================================

    # Delete a session and all associated data (files + mappings cascade
    # via FK). Returns whether a session row was deleted.
    def self.delete_session(ledger_session_id : Int64) : Bool
      return false if ledger_session_id <= 0

      begin
        open do |db|
          db.exec("DELETE FROM ledger_sessions WHERE id = ?", ledger_session_id).rows_affected > 0
        end
      rescue
        false
      end
    end

    # Convenience: delete a session by identifier (resolves through mapping table)
    def self.delete_session(session_identifier : String) : Bool
      return false if session_identifier.empty?

      ledger_session_id = resolve_session_identifier(session_identifier)
      return false unless ledger_session_id

      delete_session(ledger_session_id)
    end

    # ============================================================
    # Prune Operations
    # ============================================================

    # Standard prune duration periods and their day counts
    PRUNE_PERIODS = {
      "1w" => 7,
      "2w" => 14,
      "1m" => 30,
      "2m" => 60,
      "3m" => 90,
      "6m" => 180,
      "1y" => 365,
      "2y" => 730,
      "5y" => 1825,
    }

    # Counts for a single prune period
    struct PruneCounts
      getter sessions : Int32
      getter files : Int32
      getter daily_usages : Int32

      def initialize(@sessions, @files, @daily_usages)
      end
    end

    # Count prunable data for all standard periods at once.
    # Returns a hash of period label => PruneCounts.
    def self.count_prunable_summary : Hash(String, PruneCounts)
      result = {} of String => PruneCounts

      begin
        open do |db|
          PRUNE_PERIODS.each do |label, days|
            cutoff = (Time.utc - days.days).to_s("%Y-%m-%d %H:%M:%S")
            result[label] = count_prunable_for_cutoff(db, cutoff)
          end
        end
      rescue
        # Return whatever we have on error
      end

      result
    end

    # Count prunable data for a specific cutoff date string.
    def self.count_prunable_data(cutoff_date : String) : PruneCounts
      begin
        open do |db|
          count_prunable_for_cutoff(db, cutoff_date)
        end
      rescue
        PruneCounts.new(0, 0, 0)
      end
    end

    # Internal: count prunable + preserved data for a cutoff, using an existing db connection.
    private def self.count_prunable_for_cutoff(db : DB::Database, cutoff : String) : PruneCounts
      sessions = db.scalar(
        "SELECT COUNT(*) FROM ledger_sessions WHERE updated_at < ?", cutoff
      ).as(Int64).to_i

      files = db.scalar(
        "SELECT COUNT(*) FROM ledger_session_files WHERE ledger_session_id IN (SELECT id FROM ledger_sessions WHERE updated_at < ?)", cutoff
      ).as(Int64).to_i

      daily_usages = db.scalar(
        "SELECT COUNT(*) FROM ledger_session_daily_usages WHERE ledger_session_id IN (SELECT id FROM ledger_sessions WHERE updated_at < ?)", cutoff
      ).as(Int64).to_i

      PruneCounts.new(sessions, files, daily_usages)
    end

    # Prune file access records for sessions older than cutoff.
    # Returns the number of records deleted.
    def self.prune_session_data(cutoff_date : String) : Int32
      begin
        open do |db|
          db.exec(
            "DELETE FROM ledger_session_files WHERE ledger_session_id IN (SELECT id FROM ledger_sessions WHERE updated_at < ?)",
            cutoff_date,
          )
          files_deleted = db.scalar("SELECT changes()").as(Int64).to_i

          db.exec("PRAGMA optimize")

          files_deleted
        end
      rescue
        0
      end
    end

    # Run VACUUM to reclaim disk space. Must be in its own connection.
    # Returns {before_bytes, after_bytes}.
    def self.vacuum_database : NamedTuple(before: Int64, after: Int64)
      before = database_file_size
      begin
        open do |db|
          db.exec("VACUUM")
          # VACUUM rewrites the whole database through the WAL, and a plain
          # checkpoint leaves the WAL file at that size.
          db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        end
      rescue ex
        return {before: before, after: before}
      end
      {before: before, after: database_file_size}
    end

    # Reclaim the space a migration freed, once. A migration only marks it:
    # VACUUM holds the write lock for its whole run, and a migration runs in
    # whichever hook opens the database first, so every other hook would wait
    # on it. `galaxy-ledger install`, which every install runs, calls this.
    def self.reclaim_freed_space : NamedTuple(before: Int64, after: Int64)?
      return nil unless File.exists?(database_path)

      before = database_file_size
      open do |db|
        return nil unless Migrations.vacuum_pending?(db)
        db.exec("VACUUM")
        db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        Migrations.clear_vacuum_pending(db)
      end
      {before: before, after: database_file_size}
    rescue ex
      STDERR.puts "[galaxy-ledger] Could not reclaim freed space: #{ex.message}"
      nil
    end

    # Get the database file size in bytes.
    def self.database_file_size : Int64
      File.size(database_path).to_i64
    rescue
      0_i64
    end

    # Count sessions likely still active (updated within last 5 minutes).
    def self.active_session_count : Int32
      begin
        open do |db|
          db.scalar(
            "SELECT COUNT(*) FROM ledger_sessions WHERE updated_at > datetime('now', '-5 minutes')"
          ).as(Int64).to_i
        end
      rescue
        0
      end
    end

    # ============================================================
    # Backup Operations
    # ============================================================

    # Create a point-in-time backup of the database using VACUUM INTO.
    # Returns the backup file path on success, nil on failure.
    #
    # Layout: backup_dir/YYYY-MM-DD/ledger_SESSION_ID.db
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

      backup_file = date_dir / "ledger_#{session_id}.db"

      # Remove any existing backup so VACUUM INTO can write a
      # fresh file (SQLite refuses to overwrite).
      File.delete(backup_file) if File.exists?(backup_file)

      open do |db|
        db.exec("VACUUM INTO '#{backup_file}'")
      end

      backup_file
    rescue ex
      STDERR.puts "[galaxy-ledger] Backup failed: #{ex.message}"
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
      STDERR.puts "[galaxy-ledger] Prune failed: #{ex.message}"
      0
    end

    # ============================================================
    # Data Structs
    # ============================================================

    # A session record from the database
    struct SessionRecord
      getter id : Int64
      getter suggested_name : String?
      getter suggested_name_data : String
      getter current_session_identifier : String?
      getter current_claude_pid : Int64?
      getter started_at : String?
      getter updated_at : String?
      getter cwd : String?
      getter project_dir : String?
      getter git_branch : String?
      getter model_id : String?
      getter model_display_name : String?
      getter claude_version : String?
      getter context_percentage : Float64
      getter tokens_used : Int64
      getter tokens_max : Int64
      getter cost_usd : Float64
      getter lines_added : Int64
      getter lines_removed : Int64
      getter context : String

      def initialize(
        @id, @suggested_name, @suggested_name_data, @current_session_identifier, @current_claude_pid, @started_at, @updated_at,
        @cwd, @project_dir, @git_branch,
        @model_id, @model_display_name, @claude_version,
        @context_percentage, @tokens_used, @tokens_max, @cost_usd,
        @lines_added, @lines_removed, @context,
      )
      end

      def self.from_row(rs) : SessionRecord
        SessionRecord.new(
          id: rs.read(Int64),
          suggested_name: rs.read(String?),
          suggested_name_data: rs.read(String),
          current_session_identifier: rs.read(String?),
          current_claude_pid: rs.read(Int64?),
          started_at: rs.read(String?),
          updated_at: rs.read(String?),
          cwd: rs.read(String?),
          project_dir: rs.read(String?),
          git_branch: rs.read(String?),
          model_id: rs.read(String?),
          model_display_name: rs.read(String?),
          claude_version: rs.read(String?),
          context_percentage: rs.read(Float64),
          tokens_used: rs.read(Int64),
          tokens_max: rs.read(Int64),
          cost_usd: rs.read(Float64),
          lines_added: rs.read(Int64),
          lines_removed: rs.read(Int64),
          context: rs.read(String),
        )
      end
    end

    # A file access record from the database
    struct SessionFile
      getter id : Int64
      getter ledger_session_id : Int64
      getter file_path : String
      getter search_pattern : String
      getter is_read : Bool
      getter is_edited : Bool
      getter is_written : Bool
      getter is_searched : Bool
      getter first_seen_at : String?
      getter last_seen_at : String?
      getter access_count : Int64
      getter metadata : String?
      getter file_type : String
      getter by_session : Bool

      def initialize(
        @id, @ledger_session_id, @file_path, @search_pattern,
        @is_read, @is_edited, @is_written, @is_searched,
        @first_seen_at, @last_seen_at, @access_count, @metadata,
        @file_type = "other", @by_session = true,
      )
      end

      # A guide the session has to reread after a reset: one it opened itself.
      def required_reading? : Bool
        file_type == "guideline" && by_session
      end

      def self.from_row(rs) : SessionFile
        SessionFile.new(
          id: rs.read(Int64),
          ledger_session_id: rs.read(Int64),
          file_path: rs.read(String),
          search_pattern: rs.read(String),
          is_read: rs.read(Int64) == 1,
          is_edited: rs.read(Int64) == 1,
          is_written: rs.read(Int64) == 1,
          is_searched: rs.read(Int64) == 1,
          first_seen_at: rs.read(String?),
          last_seen_at: rs.read(String?),
          access_count: rs.read(Int64),
          metadata: rs.read(String?),
          file_type: rs.read(String),
          by_session: rs.read(Int64) == 1,
        )
      end
    end
  end
end
