# Galaxy Ledger Migration System
#
# This module handles schema versioning and migrations for both the SQLite database
# and the config.json file. All schema versions are tied to the CLI version in shard.yml.
#
# ## How Versioning Works
#
# - The CLI version (e.g., "0.1.0") from shard.yml is the schema version
# - The database stores its version in a `schema_info` table
# - The config stores its version in a `_schema_version` field
# - On access, if stored version < CLI version, migrations run
# - Fresh installs create the latest schema directly and stamp with current version
#
# ## How to Add a Migration
#
# When you need to change the database or config schema:
#
# 1. Update `version:` in shard.yml with the new version number (e.g., "0.2.0")
#
# 2. For DATABASE changes, add an entry to DATABASE_MIGRATIONS:
#
#    ```
# DATABASE_MIGRATIONS = {
#   "0.2.0" => ->(db : DB::Connection) {
#     # Add your migration SQL here
#     # This runs when upgrading TO version 0.2.0
#     db.exec("ALTER TABLE ledger_sessions ADD COLUMN new_field TEXT")
#   },
# } of String => Proc(DB::Connection, Nil)
#    ```
#
# 3. For CONFIG changes, add an entry to CONFIG_MIGRATIONS:
#
#    ```
#    CONFIG_MIGRATIONS = {
#      "0.2.0" => ->(config_json : JSON::Any) -> JSON::Any {
#        # Transform the config JSON and return the new version
#        # This runs when upgrading TO version 0.2.0
#        obj = config_json.as_h.dup
#        obj["new_section"] = JSON::Any.new({"enabled" => JSON::Any.new(true)})
#        JSON::Any.new(obj)
#      },
#    }
#    ```
#
# 4. Also update the default schema creation code (in database.cr's create_schema
#    or config.cr's default method) so fresh installs get the new schema directly.
#
# ## Migration Order
#
# Migrations are run in semver order. If upgrading from 0.0.1 to 0.2.0:
# - First runs 0.1.0 migration (if exists)
# - Then runs 0.2.0 migration (if exists)
#
# ## Important Notes
#
# - Database migrations must be idempotent (use IF NOT EXISTS, column?, etc.):
#   repairing a half-made database runs them all, over tables already current
# - Database migrations receive the DB::Connection that holds the write lock,
#   inside one transaction with the version stamp. Run every statement on it
#   and open no transaction of your own: another pooled connection would wait
#   on that same lock.
# - Config migrations receive JSON::Any and must return transformed JSON::Any
# - Migrations below FLOOR are removed: a database or config older than it is
#   refused, not migrated, so the code to carry it forward can go
#

require "db"
require "json"

module GalaxyLedger
  module Migrations
    # The oldest database or config this ledger reads.
    FLOOR = "0.5.0"

    class TooOldError < Exception
    end

    # ==========================================================================
    # DATABASE MIGRATIONS
    # ==========================================================================
    #
    # Add database schema migrations here, keyed by the version they upgrade TO.
    # Each migration receives the DB::Connection holding the write lock.
    #
    # Example:
    #   "0.2.0" => ->(db : DB::Connection) {
    #     db.exec("ALTER TABLE ledger_sessions ADD COLUMN new_field TEXT")
    #   },
    #
    DATABASE_MIGRATIONS = {
      "0.5.1" => ->(db : DB::Connection) {
        # Drop the vestigial last_interaction column.
        # No code reads or writes it since 0.5.0 removed the
        # exchange/summary pipeline.
        begin
          db.exec(
            "ALTER TABLE ledger_sessions " \
            "DROP COLUMN last_interaction"
          )
        rescue
          # Column already gone — ignore
        end
      },
      "0.6.0" => ->(db : DB::Connection) {
        # Partition daily usage by the Claude process that reported it.
        #
        # Usage was keyed on (ledger_session_id, date), so every process
        # mapped to a session shared one cost/token baseline. A process
        # reporting a low counter reset that shared baseline, and the next
        # tick from a process with a high counter then diffed against the
        # reset value and re-added its whole accumulated total. Starting a
        # session in a terminal pane and abandoning it was enough to fire
        # this: it reports $0, does no work, and still resets the baseline
        # the working process depends on.
        #
        # Adding process_key to the uniqueness constraint isolates each
        # process's baseline. The accumulation algorithm is unchanged; the
        # daily total is now the sum across a session's process rows,
        # which the spend queries already computed as a SUM.
        #
        # SQLite cannot alter a UNIQUE constraint in place, so this is the
        # standard table rebuild. Existing rows are attributed to 'legacy'
        # — historical rows never accrue again, and today's in-flight rows
        # keep their totals while new ticks open their own process rows.
        # Either way the day total is a SUM and stays continuous.
        # Idempotency guard: skip if a previous run already rebuilt the
        # table (partial failure, or a rerun against a migrated database).
        already_partitioned = (db.query_one?(
          "SELECT COUNT(*) FROM pragma_table_info('ledger_session_daily_usages') " \
          "WHERE name = 'process_key'",
          as: Int64,
        ) || 0_i64) > 0
        return if already_partitioned

        db.exec("PRAGMA foreign_keys=OFF")
        begin
          db.exec(<<-SQL)
            CREATE TABLE ledger_session_daily_usages_new (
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
              FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE,
              UNIQUE(ledger_session_id, date, process_key)
            )
          SQL

          db.exec(<<-SQL)
            INSERT INTO ledger_session_daily_usages_new (
              id, ledger_session_id, date, process_key, created_at, updated_at,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            )
            SELECT
              id, ledger_session_id, date, 'legacy', created_at, updated_at,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            FROM ledger_session_daily_usages
          SQL

          db.exec("DROP TABLE ledger_session_daily_usages")
          db.exec(
            "ALTER TABLE ledger_session_daily_usages_new " \
            "RENAME TO ledger_session_daily_usages"
          )

          # Indexes were dropped with the old table
          db.exec("CREATE INDEX IF NOT EXISTS idx_daily_usages_date ON ledger_session_daily_usages(date)")
          db.exec("CREATE INDEX IF NOT EXISTS idx_daily_usages_session ON ledger_session_daily_usages(ledger_session_id)")
        ensure
          db.exec("PRAGMA foreign_keys=ON")
        end
      },
      "0.9.0" => ->(db : DB::Connection) {
        # Drop the notes: background Claude runs saved decisions, learnings
        # and directions here, and nothing writes or reads them any more.
        had_notes = (db.query_one?(
          "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('ledger_entries', 'ledger_fts')",
          as: Int64,
        ) || 0_i64) > 0

        %w(ledger_ai ledger_ad ledger_au).each { |t| db.exec("DROP TRIGGER IF EXISTS #{t}") }
        db.exec("DROP TABLE IF EXISTS ledger_fts")
        db.exec("DROP TABLE IF EXISTS ledger_entries")
        %w(
          idx_entries_session idx_entries_session_type idx_entries_source
          idx_entries_created idx_entries_importance idx_entries_category
          idx_content_dedup
        ).each { |i| db.exec("DROP INDEX IF EXISTS #{i}") }
        mark_vacuum_pending(db) if had_notes
      },
      "0.10.0" => ->(db : DB::Connection) {
        # Every token each request used, read from the session's transcripts
        # onto a 'transcripts' record of its own. Columns are only added, each
        # defaulting to 0, so every existing record keeps its figures.
        %w(input_tokens output_tokens cache_write_tokens cache_read_tokens).each do |name|
          next if column?(db, "ledger_session_daily_usages", name)
          db.exec("ALTER TABLE ledger_session_daily_usages ADD COLUMN #{name} INTEGER NOT NULL DEFAULT 0")
        end
        # Spend counts transcript tokens from this day on and keeps the old
        # figure before it; backfill-usage moves it back.
        db.exec(
          "INSERT OR IGNORE INTO schema_info (key, value) VALUES ('transcripts_since', ?)",
          LedgerTime.today_str,
        )
      },
      "0.11.0" => ->(db : DB::Connection) {
        # Earlier records can't say who opened them, so they count as the
        # session's own.
        unless column?(db, "ledger_session_files", "by_session")
          db.exec("ALTER TABLE ledger_session_files ADD COLUMN by_session INTEGER NOT NULL DEFAULT 1")
        end
      },
    } of String => Proc(DB::Connection, Nil)

    # Swappable so specs can run migrations of their own, and act between the
    # version check and the write lock.
    class_property migrations : Hash(String, Proc(DB::Connection, Nil)) = DATABASE_MIGRATIONS
    class_property before_lock : Proc(Nil) = -> { }

    # ==========================================================================
    # CONFIG MIGRATIONS
    # ==========================================================================
    #
    # Add config.json schema migrations here, keyed by the version they upgrade TO.
    # Each migration receives JSON::Any and must return the transformed JSON::Any.
    #
    # Example:
    #   "0.2.0" => ->(config_json : JSON::Any) -> JSON::Any {
    #     obj = config_json.as_h.dup
    #     obj["new_setting"] = JSON::Any.new("default_value")
    #     JSON::Any.new(obj)
    #   },
    #
    CONFIG_MIGRATIONS = {} of String => Proc(JSON::Any, JSON::Any)

    # ==========================================================================
    # VERSION UTILITIES
    # ==========================================================================

    # Parse a semver string into comparable tuple
    # "1.2.3" => {1, 2, 3}
    def self.parse_version(version : String) : Tuple(Int32, Int32, Int32)
      parts = version.split(".")
      major = parts[0]?.try(&.to_i?) || 0
      minor = parts[1]?.try(&.to_i?) || 0
      patch = parts[2]?.try(&.to_i?) || 0
      {major, minor, patch}
    end

    # Compare two version strings
    # Returns -1 if a < b, 0 if a == b, 1 if a > b
    def self.compare_versions(a : String, b : String) : Int32
      va = parse_version(a)
      vb = parse_version(b)
      va <=> vb
    end

    # Check if version a is less than version b
    def self.version_less_than?(a : String, b : String) : Bool
      compare_versions(a, b) < 0
    end

    # Check if version a is greater than version b
    def self.version_greater_than?(a : String, b : String) : Bool
      compare_versions(a, b) > 0
    end

    @@refusals_reported = Set(String).new

    # Most callers swallow a failed open, so the refusal is printed here, once.
    def self.refuse_below_floor(what : String, path : Path, stored : String) : Nil
      return unless version_less_than?(stored, FLOOR)

      message = "The #{what} at #{path} is at version #{stored}, older than " \
                "#{FLOOR}, the oldest this Galaxy reads. Open it once with an " \
                "earlier Galaxy to bring it up to date, or move it aside to " \
                "start a new one."
      STDERR.puts "[galaxy-ledger] Error: #{message}" if @@refusals_reported.add?(message)
      raise TooOldError.new(message)
    end

    # Get migration versions between from_version and to_version (exclusive of from, inclusive of to)
    # Returns versions sorted in ascending order
    def self.migrations_between(
      migrations : Hash(String, T),
      from_version : String,
      to_version : String,
    ) : Array(String) forall T
      migrations.keys.select do |v|
        version_greater_than?(v, from_version) && !version_greater_than?(v, to_version)
      end.sort { |a, b| compare_versions(a, b) }
    end

    # ==========================================================================
    # DATABASE MIGRATION
    # ==========================================================================

    # Create, migrate or repair the database, called from Database.open.
    # Hooks often open it several at once, so the work happens under the write
    # lock, decided again once it is held: another opener may have done it.
    def self.migrate_database(db : DB::Database)
      return unless migration_due?(stored_version(db))

      before_lock.call
      Database.write_transaction(db) do |cnn|
        migrate_under_lock(cnn) if migration_due?(stored_version(cnn))
      end
    end

    # No version (a new database) is due; one newer than this binary is left
    # to the binary that wrote it.
    private def self.migration_due?(stored : String?) : Bool
      return true if stored.nil?

      if version_greater_than?(stored, GalaxyLedger::VERSION)
        STDERR.puts "[galaxy-ledger] Warning: Database schema version (#{stored}) is newer than CLI version (#{GalaxyLedger::VERSION})"
        return false
      end

      stored != GalaxyLedger::VERSION
    end

    private def self.migrate_under_lock(cnn : DB::Connection)
      unless table?(cnn, "ledger_sessions")
        complete_schema(cnn)
        return
      end

      ensure_schema_info_table(cnn)
      # Tables without a version are from before versioning began at 0.0.1.
      stored = get_database_version(cnn) || "0.0.1"

      if stored == "0.0.1" && broken_by_open_race?(cnn)
        complete_schema(cnn)
        # Tables already there keep the shape of the version that made them, and
        # nothing says which, so every migration runs.
        stored = FLOOR
      end

      refuse_below_floor("ledger database", Database.database_path, stored)

      migrations_between(migrations, stored, GalaxyLedger::VERSION).each do |version|
        migrations[version].call(cnn)
      end
      set_database_version(cnn, GalaxyLedger::VERSION)
    end

    # Openers racing on a new database without the write lock could stamp it
    # 0.0.1 over a partly made current schema, and every open after failed
    # replaying migrations. A real 0.0.1 database has no column a later
    # migration adds, nor 0.2.0's snapshots table.
    private def self.broken_by_open_race?(cnn : DB::Connection) : Bool
      table?(cnn, "ledger_snapshots") ||
        column?(cnn, "ledger_sessions", "suggested_name") ||
        column?(cnn, "ledger_session_files", "file_type") ||
        column?(cnn, "ledger_session_daily_usages", "oneshot_cost_usd")
    end

    # Build the current schema around whatever is there, keeping its rows: a
    # new database, or one the race left half made. A snapshots table there
    # came from a replayed 0.2.0, which nothing wrote to after.
    private def self.complete_schema(cnn : DB::Connection)
      if table?(cnn, "ledger_snapshots") &&
         cnn.scalar("SELECT COUNT(*) FROM ledger_snapshots").as(Int64) == 0
        cnn.exec("DROP TABLE ledger_snapshots")
      end
      Database.create_schema(cnn)
    end

    # The stored version, or nil for a database with none yet.
    def self.stored_version(db : DB::Database | DB::Connection) : String?
      return nil unless table?(db, "schema_info")

      get_database_version(db)
    end

    private def self.table?(db : DB::Database | DB::Connection, name : String) : Bool
      db.scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
        name,
      ).as(Int64) > 0
    end

    private def self.column?(db : DB::Connection, table : String, column : String) : Bool
      db.scalar(
        "SELECT COUNT(*) FROM pragma_table_info(?) WHERE name = ?",
        table,
        column,
      ).as(Int64) > 0
    end

    # Ensure schema_info table exists
    private def self.ensure_schema_info_table(db : DB::Connection)
      db.exec(<<-SQL)
        CREATE TABLE IF NOT EXISTS schema_info (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      SQL
    end

    # Get the current database schema version
    def self.get_database_version(db : DB::Database | DB::Connection) : String?
      result = db.query_one?(
        "SELECT value FROM schema_info WHERE key = 'version'",
        as: String
      )
      result
    end

    # Set the database schema version
    def self.set_database_version(db : DB::Database | DB::Connection, version : String)
      db.exec(
        "INSERT OR REPLACE INTO schema_info (key, value) VALUES ('version', ?)",
        version
      )
    end

    # A migration that frees a lot of space marks it here rather than running
    # VACUUM itself; Database.reclaim_freed_space runs it and clears the mark.
    def self.mark_vacuum_pending(db : DB::Database | DB::Connection)
      db.exec("INSERT OR REPLACE INTO schema_info (key, value) VALUES ('vacuum_pending', '1')")
    end

    def self.vacuum_pending?(db : DB::Database) : Bool
      !db.query_one?("SELECT value FROM schema_info WHERE key = 'vacuum_pending'", as: String).nil?
    end

    def self.clear_vacuum_pending(db : DB::Database)
      db.exec("DELETE FROM schema_info WHERE key = 'vacuum_pending'")
    end

    # ==========================================================================
    # CONFIG MIGRATION
    # ==========================================================================

    # Migrate config JSON if needed
    # Returns the migrated JSON (may be unchanged)
    def self.migrate_config(config_json : JSON::Any) : {JSON::Any, Bool}
      stored_version = config_json["_schema_version"]?.try(&.as_s?) || "0.0.1"
      current_version = GalaxyLedger::VERSION
      changed = false

      # Check for downgrade
      if version_greater_than?(stored_version, current_version)
        STDERR.puts "[galaxy-ledger] Warning: Config schema version (#{stored_version}) is newer than CLI version (#{current_version})"
        return {config_json, false}
      end

      refuse_below_floor("ledger config", GalaxyLedger::CONFIG_FILE, stored_version)

      result = config_json

      # Run any needed migrations
      if version_less_than?(stored_version, current_version)
        versions_to_run = migrations_between(CONFIG_MIGRATIONS, stored_version, current_version)

        versions_to_run.each do |version|
          if migration = CONFIG_MIGRATIONS[version]?
            result = migration.call(result)
            changed = true
          end
        end

        # Update version in config
        obj = result.as_h.dup
        obj["_schema_version"] = JSON::Any.new(current_version)
        result = JSON::Any.new(obj)
        changed = true
      end

      {result, changed}
    end

    # Add schema version to config JSON if not present
    def self.ensure_config_version(config_json : JSON::Any) : JSON::Any
      if config_json["_schema_version"]?
        config_json
      else
        obj = config_json.as_h.dup
        obj["_schema_version"] = JSON::Any.new(GalaxyLedger::VERSION)
        JSON::Any.new(obj)
      end
    end
  end
end
