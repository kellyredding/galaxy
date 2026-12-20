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
    # Database.create_schema, the latest schema, runs after them whenever the
    # version isn't current, and makes a new database whole.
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
    # several at once, so the work happens under the write lock, decided again
    # once it is held: a second opener waits, then finds the work done. A
    # current database takes no lock, so reads never wait behind a writer.
    def self.migrate_database(db : DB::Database)
      return unless migration_due?(stored_version(db))

      Database.write_transaction(db) do |cnn|
        stored = stored_version(cnn)
        migrate_under_lock(cnn, stored) if migration_due?(stored)
      end
    end

    # No version (a new database) is due; one newer than this binary is left
    # to the binary that wrote it.
    private def self.migration_due?(stored : String?) : Bool
      return true if stored.nil?

      if version_greater_than?(stored, GalaxyTimeline::VERSION)
        STDERR.puts "[galaxy-timeline] Warning: Database schema version (#{stored}) is newer than CLI version (#{GalaxyTimeline::VERSION})"
        return false
      end

      stored != GalaxyTimeline::VERSION
    end

    private def self.migrate_under_lock(db : DB::Connection, stored : String?)
      if table?(db, "events")
        # Tables without a version are from before versioning began at 0.0.1.
        migrations_between(DATABASE_MIGRATIONS, stored || "0.0.1", GalaxyTimeline::VERSION).each do |version|
          DATABASE_MIGRATIONS[version].call(db)
        end
      end

      Database.create_schema(db)
      set_database_version(db, GalaxyTimeline::VERSION)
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

    def self.column?(db : DB::Connection, table : String, column : String) : Bool
      db.scalar(
        "SELECT COUNT(*) FROM pragma_table_info(?) WHERE name = ?",
        table,
        column,
      ).as(Int64) > 0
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
