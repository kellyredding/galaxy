require "db"

module GalaxyArtifacts
  module Migrations
    # ==========================================================================
    # DATABASE MIGRATIONS
    # ==========================================================================
    #
    # Add database schema migrations here, keyed by the version they upgrade TO.
    # Each migration receives the connection holding the write lock, and
    # tolerates finding its change already made.
    #
    # Database.create_schema makes a new database whole, and one whose creation
    # never finished.
    #
    DATABASE_MIGRATIONS = {
      # 0.1.3: Add artifact_annotations and artifact_reviews
      # tables. These were added to create_schema in 0.1.2
      # but no migration was registered, so existing databases
      # never got the tables.
      "0.1.3" => ->(db : DB::Connection) {
        db.exec(<<-SQL)
          CREATE TABLE IF NOT EXISTS artifact_annotations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at TEXT NOT NULL
              DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL
              DEFAULT (datetime('now')),
            artifact_id INTEGER NOT NULL,
            number INTEGER NOT NULL,
            content TEXT NOT NULL,
            anchor_data TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            stale INTEGER NOT NULL DEFAULT 0,
            artifact_review_id INTEGER
              REFERENCES artifact_reviews(id)
              ON DELETE SET NULL,
            UNIQUE(artifact_id, number),
            FOREIGN KEY (artifact_id)
              REFERENCES artifacts(id)
              ON DELETE CASCADE
          )
        SQL

        db.exec(<<-SQL)
          CREATE INDEX IF NOT EXISTS
            idx_artifact_annotations_artifact
          ON artifact_annotations(artifact_id)
        SQL

        db.exec(<<-SQL)
          CREATE TABLE IF NOT EXISTS artifact_reviews (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at TEXT NOT NULL
              DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL
              DEFAULT (datetime('now')),
            artifact_id INTEGER NOT NULL,
            number INTEGER NOT NULL,
            reviewed_at TEXT,
            UNIQUE(artifact_id, number),
            FOREIGN KEY (artifact_id)
              REFERENCES artifacts(id)
              ON DELETE CASCADE
          )
        SQL

        db.exec(<<-SQL)
          CREATE INDEX IF NOT EXISTS
            idx_artifact_reviews_artifact
          ON artifact_reviews(artifact_id)
        SQL

        nil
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

    # Create or migrate the database, called from Database.open. Decided again
    # once the write lock is held, as another opener may have done it. A current
    # database takes no lock, so reads never wait behind a writer.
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

      if version_greater_than?(stored, GalaxyArtifacts::VERSION)
        STDERR.puts "[galaxy-artifacts] Warning: Database schema version (#{stored}) is newer than CLI version (#{GalaxyArtifacts::VERSION})"
        return false
      end

      version_less_than?(stored, GalaxyArtifacts::VERSION)
    end

    private def self.migrate_under_lock(cnn : DB::Connection, stored : String?)
      # No release was 0.0.1: older openers stamped it on a file they found with
      # no version, which a creation that never finished had left.
      unfinished = stored.nil? || stored == "0.0.1"
      made = table?(cnn, "artifacts")

      if made
        migrations_between(DATABASE_MIGRATIONS, stored || "0.0.1", GalaxyArtifacts::VERSION).each do |version|
          DATABASE_MIGRATIONS[version].call(cnn)
        end
      end

      # Not for every older file: one that lost idx_artifacts_source_path can hold
      # rows it refuses, and would never open again.
      Database.create_schema(cnn) if unfinished || !made
      set_database_version(cnn, GalaxyArtifacts::VERSION)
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
