require "../spec_helper"

# A database from before the notes were removed: the full schema of its day,
# notes and all, stamped 0.8.0.
private def notes_era_database(rows : Int32 = 0)
  db_path = GalaxyLedger::Database.database_path
  File.delete(db_path) if File.exists?(db_path)
  GalaxyLedger::Database.create_schema

  DB.open("sqlite3://#{db_path}") do |db|
    db.exec(<<-SQL)
      CREATE TABLE ledger_entries (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at TEXT DEFAULT (datetime('now')),
        ledger_session_id INTEGER NOT NULL,
        entry_type TEXT NOT NULL,
        source TEXT,
        content TEXT NOT NULL,
        content_hash TEXT NOT NULL,
        metadata TEXT,
        importance TEXT DEFAULT 'medium',
        category TEXT,
        keywords TEXT,
        applies_when TEXT,
        source_file TEXT,
        stale INTEGER DEFAULT 0,
        FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE
      )
    SQL
    db.exec("CREATE INDEX idx_entries_session ON ledger_entries(ledger_session_id)")
    db.exec("CREATE UNIQUE INDEX idx_content_dedup ON ledger_entries(ledger_session_id, entry_type, content_hash)")
    db.exec(<<-SQL)
      CREATE VIRTUAL TABLE ledger_fts USING fts5(
        content, entry_type, category, keywords, source_file,
        content='ledger_entries', content_rowid='id'
      )
    SQL
    db.exec(<<-SQL)
      CREATE TRIGGER ledger_ai AFTER INSERT ON ledger_entries BEGIN
        INSERT INTO ledger_fts(rowid, content, entry_type, category, keywords, source_file)
        VALUES (new.id, new.content, new.entry_type, new.category, new.keywords, new.source_file);
      END
    SQL
    db.exec("INSERT OR REPLACE INTO schema_info (key, value) VALUES ('version', '0.8.0')")

    db.exec("INSERT INTO ledger_sessions (current_session_identifier) VALUES ('kept')")
    db.exec("INSERT INTO ledger_session_files (ledger_session_id, file_path) VALUES (1, '/kept.cr')")
    filler = "a learning worth keeping " * 80
    db.transaction do |tx|
      rows.times do |i|
        tx.connection.exec(
          "INSERT INTO ledger_entries (ledger_session_id, entry_type, content, content_hash) VALUES (1, 'learning', ?, ?)",
          "#{i} #{filler}", "hash-#{i}",
        )
      end
    end
  end
end

private def names_in_schema : Array(String)
  names = [] of String
  GalaxyLedger::Database.open do |db|
    db.query("SELECT name FROM sqlite_master") { |rs| rs.each { names << rs.read(String) } }
  end
  names
end

describe "dropping the notes" do
  after_each do
    db_path = GalaxyLedger::Database.database_path
    File.delete(db_path) if File.exists?(db_path)
  end

  it "drops the notes tables, their full-text index, triggers and indexes" do
    notes_era_database(rows: 10)

    names = names_in_schema
    names.select(&.starts_with?("ledger_entries")).should be_empty
    names.select(&.starts_with?("ledger_fts")).should be_empty
    names.should_not contain("ledger_ai")
    names.should_not contain("idx_entries_session")
    names.should_not contain("idx_content_dedup")
  end

  it "keeps sessions and their files" do
    notes_era_database(rows: 10)

    GalaxyLedger::Database.get_session_by_id(1_i64).try(&.current_session_identifier).should eq("kept")
    GalaxyLedger::Database.session_files(1_i64).map(&.file_path).should eq(["/kept.cr"])
  end

  it "leaves reclaiming the space for later, rather than vacuuming on open" do
    notes_era_database(rows: 10)

    GalaxyLedger::Database.open do |db|
      GalaxyLedger::Migrations.vacuum_pending?(db).should be_true
    end
  end

  it "marks nothing for a database that never had notes" do
    db_path = GalaxyLedger::Database.database_path
    File.delete(db_path) if File.exists?(db_path)
    GalaxyLedger::Database.create_schema
    GalaxyLedger::Database.open do |db|
      GalaxyLedger::Migrations.set_database_version(db, "0.8.0")
    end

    GalaxyLedger::Database.open do |db|
      GalaxyLedger::Migrations.vacuum_pending?(db).should be_false
    end
  end

  describe ".reclaim_freed_space" do
    it "shrinks the file once, and only once" do
      notes_era_database(rows: 2000)

      result = GalaxyLedger::Database.reclaim_freed_space.not_nil!
      result[:after].should be < result[:before] // 2

      GalaxyLedger::Database.reclaim_freed_space.should be_nil
      GalaxyLedger::Database.session_files(1_i64).size.should eq(1)
    end

    it "leaves no copy of the database in the write-ahead log" do
      notes_era_database(rows: 2000)

      GalaxyLedger::Database.reclaim_freed_space
      wal = "#{GalaxyLedger::Database.database_path}-wal"
      (File.exists?(wal) ? File.size(wal) : 0).should be < 64 * 1024
    end

    it "does nothing, and creates nothing, without a database" do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)

      GalaxyLedger::Database.reclaim_freed_space.should be_nil
      File.exists?(db_path).should be_false
    end
  end
end
