require "db"

module GalaxyTimeline
  module Migrations
    # ==========================================================================
    # DATABASE MIGRATIONS
    # ==========================================================================
    #
    # Add database schema migrations here, keyed by the version they upgrade TO.
    # Each migration receives the connection holding the write lock, and
    # tolerates finding its change already made.
    #
    # Database.create_schema, the latest schema, runs after them on every open
    # and makes a new database whole. Migrations upgrade an older one's tables.
    #
    DATABASE_MIGRATIONS = {
      "0.1.1" => ->(db : DB::Connection) {
        unless Migrations.column?(db, "events", "duration_identifier")
          db.exec(<<-SQL)
            ALTER TABLE events
            ADD COLUMN duration_identifier TEXT
          SQL
        end
        db.exec(<<-SQL)
          CREATE INDEX IF NOT EXISTS
            idx_events_duration_identifier
          ON events(duration_identifier)
        SQL
      },
    } of String => Proc(DB::Connection, Nil)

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

    # Create or migrate the database, called from Database.open. Hooks open it
    # several at once, so every open does this under the write lock: a second
    # opener waits, then finds the work done and changes nothing.
    def self.migrate_database(db : DB::Database)
      Database.write_transaction(db) { |cnn| migrate_under_lock(cnn) }
    end

    private def self.migrate_under_lock(db : DB::Connection)
      current_version = GalaxyTimeline::VERSION
      stored_version = nil

      if table?(db, "events")
        ensure_schema_info_table(db)

        # Tables without a version are from before versioning began at 0.0.1.
        stored_version = get_database_version(db) || "0.0.1"

        # Check for downgrade
        if version_greater_than?(stored_version, current_version)
          STDERR.puts "[galaxy-timeline] Warning: Database schema version (#{stored_version}) is newer than CLI version (#{current_version})"
          return
        end

        migrations_between(DATABASE_MIGRATIONS, stored_version, current_version).each do |version|
          DATABASE_MIGRATIONS[version].call(db)
        end
      end

      Database.create_schema(db)
      set_database_version(db, current_version) unless stored_version == current_version
    end

    private def self.table?(db : DB::Connection, name : String) : Bool
      db.scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
        name,
      ).as(Int64) > 0
    end

    def self.column?(db : DB::Connection, table : String, column : String) : Bool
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
        as: String,
      )
      result
    end

    # Set the database schema version
    def self.set_database_version(db : DB::Database | DB::Connection, version : String)
      db.exec(
        "INSERT OR REPLACE INTO schema_info (key, value) VALUES ('version', ?)",
        version,
      )
    end
  end
end
