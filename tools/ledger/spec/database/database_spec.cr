require "../spec_helper"

private FILES_TABLE_WITHOUT_BY_SESSION = <<-SQL
  CREATE TABLE ledger_session_files (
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
    UNIQUE(ledger_session_id, file_path, search_pattern),
    FOREIGN KEY (ledger_session_id) REFERENCES ledger_sessions(id) ON DELETE CASCADE
  )
SQL

describe GalaxyLedger::Database do
  # Clean database before each test
  before_each do
    db_path = GalaxyLedger::Database.database_path
    File.delete(db_path) if File.exists?(db_path)
  end

  describe ".database_path" do
    it "returns path from environment variable" do
      GalaxyLedger::Database.database_path.should eq(SPEC_DATABASE_PATH)
    end
  end

  describe ".ensure_database_exists" do
    it "creates data directory if it doesn't exist" do
      FileUtils.rm_rf(SPEC_DATA_DIR.to_s) if Dir.exists?(SPEC_DATA_DIR)
      Dir.exists?(SPEC_DATA_DIR).should be_false

      GalaxyLedger::Database.ensure_database_exists

      Dir.exists?(SPEC_DATA_DIR).should be_true
    end

    it "leaves the file for .open to create under the write lock" do
      db_path = GalaxyLedger::Database.database_path
      File.exists?(db_path).should be_false

      GalaxyLedger::Database.ensure_database_exists
      File.exists?(db_path).should be_false

      GalaxyLedger::Database.open { }
      File.exists?(db_path).should be_true
    end
  end

  describe ".create_schema" do
    it "creates ledger_sessions table" do
      GalaxyLedger::Database.create_schema

      GalaxyLedger::Database.open do |db|
        result = db.scalar(<<-SQL).as(Int64)
          SELECT COUNT(*) FROM sqlite_master
          WHERE type='table' AND name='ledger_sessions'
        SQL
        result.should eq(1)
      end
    end

    it "creates no notes tables" do
      GalaxyLedger::Database.create_schema

      GalaxyLedger::Database.open do |db|
        result = db.scalar(<<-SQL).as(Int64)
          SELECT COUNT(*) FROM sqlite_master
          WHERE name LIKE 'ledger_entries%' OR name LIKE 'ledger_fts%'
        SQL
        result.should eq(0)
      end
    end

    it "creates ledger_session_files table" do
      GalaxyLedger::Database.create_schema

      GalaxyLedger::Database.open do |db|
        result = db.scalar(<<-SQL).as(Int64)
          SELECT COUNT(*) FROM sqlite_master
          WHERE type='table' AND name='ledger_session_files'
        SQL
        result.should eq(1)
      end
    end

    it "counts a file saved without saying who opened it as the session's own" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-by-session-default")
      GalaxyLedger::Database.open do |db|
        db.exec(
          "INSERT INTO ledger_session_files (ledger_session_id, file_path) VALUES (?, '/work/user/app.cr')",
          ledger_session_id,
        )
      end

      GalaxyLedger::Database.session_files(ledger_session_id).map(&.by_session).should eq([true])
    end

    it "creates required indexes" do
      GalaxyLedger::Database.create_schema

      GalaxyLedger::Database.open do |db|
        indexes = [] of String
        db.query("SELECT name FROM sqlite_master WHERE type='index'") do |rs|
          rs.each do
            indexes << rs.read(String)
          end
        end

        # ledger_session_identifiers indexes
        indexes.should contain("idx_session_ids_session")

        # ledger_session_pids indexes
        indexes.should contain("idx_session_pids_session")

        # ledger_session_files indexes
        indexes.should contain("idx_files_session")
      end
    end

    it "creates the transcript token columns and the transcripts floor" do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)
      GalaxyLedger::Database.create_schema

      GalaxyLedger::Database.open do |db|
        columns = [] of String
        db.query("SELECT name FROM pragma_table_info('ledger_session_daily_usages')") do |rs|
          rs.each { columns << rs.read(String) }
        end
        columns.should contain("input_tokens")
        columns.should contain("output_tokens")
        columns.should contain("cache_write_tokens")
        columns.should contain("cache_read_tokens")
        db.query_one("SELECT value FROM schema_info WHERE key = 'transcripts_since'", as: String)
          .should eq(GalaxyLedger::LedgerTime.today_str)
      end
    end
  end

  describe ".delete_session" do
    it "deletes only the session named" do
      GalaxyLedger::Database.create_session("session-to-delete")
      GalaxyLedger::Database.create_session("other-session")

      GalaxyLedger::Database.delete_session("session-to-delete").should be_true

      GalaxyLedger::Database.get_session("session-to-delete").should be_nil
      GalaxyLedger::Database.get_session("other-session").should_not be_nil
    end

    it "returns false for empty session_id" do
      GalaxyLedger::Database.delete_session("").should be_false
    end

    it "returns false for non-existent session" do
      GalaxyLedger::Database.delete_session("non-existent").should be_false
    end
  end

  # ============================================================
  # Session Record Operations
  # ============================================================

  describe ".create_session" do
    it "creates a new session record and returns the PK" do
      id = GalaxyLedger::Database.create_session("sess-create-1")

      id.should be > 0_i64
    end

    it "creates two different sessions for the same identifier" do
      id1 = GalaxyLedger::Database.create_session("sess-create-2")
      id2 = GalaxyLedger::Database.create_session("sess-create-2b")

      id1.should_not eq(id2)
    end

    it "stores optional cwd, project_dir, git_branch" do
      GalaxyLedger::Database.create_session(
        "sess-create-3",
        cwd: "/work/user/project1",
        project_dir: "/work/user/project1",
        git_branch: "main",
      )

      session = GalaxyLedger::Database.get_session("sess-create-3")
      session.should_not be_nil
      session.not_nil!.cwd.should eq("/work/user/project1")
      session.not_nil!.project_dir.should eq("/work/user/project1")
      session.not_nil!.git_branch.should eq("main")
    end

    it "updates existing values via update_session" do
      ledger_session_id = GalaxyLedger::Database.create_session(
        "sess-create-4",
        cwd: "/work/user/project1",
        project_dir: "/work/user/project1",
      )
      # Update with nil cwd — should keep old value via COALESCE
      GalaxyLedger::Database.update_session(ledger_session_id)

      session = GalaxyLedger::Database.get_session("sess-create-4")
      session.should_not be_nil
      session.not_nil!.cwd.should eq("/work/user/project1")
    end

    it "returns 0 for empty session_identifier" do
      id = GalaxyLedger::Database.create_session("")
      id.should eq(0_i64)
    end

    it "stores the context it is given with the session itself" do
      GalaxyLedger::Database.create_session("sess-create-ctx", context: {"inherited_session_id" => "sess-root"}.to_json)

      session = GalaxyLedger::Database.get_session("sess-create-ctx").not_nil!
      JSON.parse(session.context)["inherited_session_id"].as_s.should eq("sess-root")
    end

    it "starts with an empty context when given none" do
      GalaxyLedger::Database.create_session("sess-create-no-ctx")

      GalaxyLedger::Database.get_session("sess-create-no-ctx").not_nil!.context.should eq("{}")
    end
  end

  describe ".session_context_value" do
    it "returns the string the context holds under the key" do
      id = GalaxyLedger::Database.create_session("sess-ctx-value", context: {"inherited_session_id" => "sess-root"}.to_json)

      GalaxyLedger::Database.session_context_value(id, "inherited_session_id").should eq("sess-root")
    end

    it "returns nil for a key the context lacks, or a session that does not exist" do
      id = GalaxyLedger::Database.create_session("sess-ctx-value-none")

      GalaxyLedger::Database.session_context_value(id, "inherited_session_id").should be_nil
      GalaxyLedger::Database.session_context_value(id + 1000, "inherited_session_id").should be_nil
    end

    it "raises when the value can't be read as a string" do
      id = GalaxyLedger::Database.create_session("sess-ctx-value-bad", context: {"inherited_session_id" => 5}.to_json)

      expect_raises(Exception) do
        GalaxyLedger::Database.session_context_value(id, "inherited_session_id")
      end
    end
  end

  describe ".lookup_session_identifier and .lookup_claude_pid" do
    it "find the session an identifier or pid is registered to" do
      id = GalaxyLedger::Database.create_session("sess-lookup", claude_pid: 61001_i64)

      GalaxyLedger::Database.lookup_session_identifier("sess-lookup").should eq(id)
      GalaxyLedger::Database.lookup_claude_pid(61001_i64).should eq(id)
    end

    it "return nil for an identifier or pid registered to none" do
      GalaxyLedger::Database.create_session("sess-lookup-some")

      GalaxyLedger::Database.lookup_session_identifier("sess-lookup-none").should be_nil
      GalaxyLedger::Database.lookup_claude_pid(61002_i64).should be_nil
    end

    it "raise when the mapping can't be read, where the resolve methods answer nil" do
      GalaxyLedger::Database.create_session("sess-lookup-bad", claude_pid: 61003_i64)
      unreadable_identifier("sess-lookup-bad")
      unreadable_pid(61003_i64)

      expect_raises(Exception) { GalaxyLedger::Database.lookup_session_identifier("sess-lookup-bad") }
      expect_raises(Exception) { GalaxyLedger::Database.lookup_claude_pid(61003_i64) }
      GalaxyLedger::Database.resolve_session_identifier("sess-lookup-bad").should be_nil
      GalaxyLedger::Database.resolve_claude_pid(61003_i64).should be_nil
    end
  end

  describe ".ensure_session" do
    it "returns existing session PK when identifier is already registered" do
      id1 = GalaxyLedger::Database.create_session("sess-ensure-1")
      id2 = GalaxyLedger::Database.ensure_session("sess-ensure-1")

      id1.should eq(id2)
    end

    it "creates a new session when identifier is not registered" do
      id = GalaxyLedger::Database.ensure_session("sess-ensure-new")
      id.should be > 0_i64
    end

    it "returns 0 for empty session_identifier" do
      id = GalaxyLedger::Database.ensure_session("")
      id.should eq(0_i64)
    end
  end

  describe ".update_session_metrics" do
    it "updates metrics from a ContextStatus object" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-1")

      status_json = %({"session_id":"sess-metrics-1","timestamp":1000,"model":{"id":"claude-opus-4-6","display_name":"Claude Opus 4.6"},"claude_version":"1.0.20","context":{"percentage":42.5,"tokens_used":50000,"tokens_max":200000},"cost":{"usd":0.15,"lines_added":100,"lines_removed":25}})
      status = GalaxyLedger::ContextStatus.from_json(status_json)

      result = GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)
      result.should be_true

      session = GalaxyLedger::Database.get_session("sess-metrics-1")
      session.should_not be_nil
      s = session.not_nil!
      s.model_id.should eq("claude-opus-4-6")
      s.model_display_name.should eq("Claude Opus 4.6")
      s.claude_version.should eq("1.0.20")
      s.context_percentage.should eq(42.5)
      s.tokens_used.should eq(50000_i64)
      s.tokens_max.should eq(200000_i64)
      s.cost_usd.should eq(0.15)
      s.lines_added.should eq(100_i64)
      s.lines_removed.should eq(25_i64)
    end

    it "updates cwd, project_dir, and git_branch from ContextStatus" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-pd")

      status_json = %({"session_id":"sess-metrics-pd","cwd":"/work/user/project/subdir","git_branch":"kr/feature-01","workspace":{"project_dir":"/work/user/project"},"context":{"percentage":30.0}})
      status = GalaxyLedger::ContextStatus.from_json(status_json)

      result = GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)
      result.should be_true

      session = GalaxyLedger::Database.get_session("sess-metrics-pd")
      session.should_not be_nil
      s = session.not_nil!
      s.cwd.should eq("/work/user/project/subdir")
      s.project_dir.should eq("/work/user/project")
      s.git_branch.should eq("kr/feature-01")
      s.context_percentage.should eq(30.0)
    end

    it "preserves existing cwd, project_dir, and git_branch when nil in update" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-preserve",
        cwd: "/existing/dir",
        project_dir: "/existing/project",
        git_branch: "main",
      )

      # Update with nil cwd, project_dir, and git_branch — should preserve existing
      status_json = %({"session_id":"spec-proc","context":{"percentage":55.0}})
      status = GalaxyLedger::ContextStatus.from_json(status_json)

      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      session = GalaxyLedger::Database.get_session("sess-metrics-preserve")
      session.should_not be_nil
      s = session.not_nil!
      s.cwd.should eq("/existing/dir")
      s.project_dir.should eq("/existing/project")
      s.git_branch.should eq("main")
      s.context_percentage.should eq(55.0)
    end

    it "forgets git_branch when an update names a cwd and no branch" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-no-repo",
        cwd: "/existing/repo",
        project_dir: "/existing/project",
        git_branch: "main",
      )

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/plain/folder","git_branch":null}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      s = GalaxyLedger::Database.get_session("sess-metrics-no-repo").not_nil!
      s.git_branch.should be_nil
      s.cwd.should eq("/plain/folder")
      s.project_dir.should eq("/existing/project")
    end

    it "stores the git_branch an update names along with a cwd" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-new-repo",
        cwd: "/existing/repo",
        git_branch: "main",
      )

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/other/repo","git_branch":"kr/feature-01"}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      s = GalaxyLedger::Database.get_session("sess-metrics-new-repo").not_nil!
      s.git_branch.should eq("kr/feature-01")
    end

    it "stores a git_branch named without a cwd" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-branch-only",
        cwd: "/existing/repo",
        git_branch: "main",
      )

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","git_branch":"kr/feature-01"}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      s = GalaxyLedger::Database.get_session("sess-metrics-branch-only").not_nil!
      s.git_branch.should eq("kr/feature-01")
      s.cwd.should eq("/existing/repo")
    end

    it "keeps the metrics an update with only a cwd leaves out" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-partial")

      full = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","model":{"id":"claude-opus-4-6","display_name":"Claude Opus 4.6"},"claude_version":"1.0.20","context":{"percentage":42.5,"tokens_used":50000,"tokens_max":200000},"cost":{"usd":0.15,"lines_added":100,"lines_removed":25}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, full)
      bare = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/plain/folder"}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, bare)

      s = GalaxyLedger::Database.get_session("sess-metrics-partial").not_nil!
      s.model_id.should eq("claude-opus-4-6")
      s.model_display_name.should eq("Claude Opus 4.6")
      s.claude_version.should eq("1.0.20")
      s.context_percentage.should eq(42.5)
      s.tokens_used.should eq(50000_i64)
      s.tokens_max.should eq(200000_i64)
      s.cost_usd.should eq(0.15)
      s.lines_added.should eq(100_i64)
      s.lines_removed.should eq(25_i64)
    end

    it "saves previous_cwd in context JSON before overwriting cwd" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-prev-cwd",
        cwd: "/work/user/projects/galaxy",
      )

      # Simulate status line pushing a new cwd (e.g., after context reset)
      status_json = %({"session_id":"spec-proc","cwd":"/work/user/projects/my-app","context":{"percentage":10.0}})
      status = GalaxyLedger::ContextStatus.from_json(status_json)

      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      session = GalaxyLedger::Database.get_session("sess-metrics-prev-cwd")
      session.should_not be_nil
      s = session.not_nil!
      # cwd should be the new value
      s.cwd.should eq("/work/user/projects/my-app")
      # previous_cwd should be the old value, saved in context JSON
      ctx = JSON.parse(s.context)
      ctx["previous_cwd"]?.should_not be_nil
      ctx["previous_cwd"].as_s.should eq("/work/user/projects/galaxy")
    end

    it "preserves previous_cwd across successive cwd updates" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-prev-chain",
        cwd: "/dir/a",
      )

      # First update: /dir/a → /dir/b
      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/dir/b","context":{"percentage":20.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      s1 = GalaxyLedger::Database.get_session("sess-metrics-prev-chain").not_nil!
      JSON.parse(s1.context)["previous_cwd"].as_s.should eq("/dir/a")

      # Second update: /dir/b → /dir/c
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/dir/c","context":{"percentage":30.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      s2 = GalaxyLedger::Database.get_session("sess-metrics-prev-chain").not_nil!
      s2.cwd.should eq("/dir/c")
      JSON.parse(s2.context)["previous_cwd"].as_s.should eq("/dir/b")
    end

    it "does not overwrite previous_cwd when cwd is unchanged" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-same-cwd",
        cwd: "/dir/original",
      )

      # First update: /dir/original → /dir/new (previous_cwd = /dir/original)
      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/dir/new","context":{"percentage":20.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      s1 = GalaxyLedger::Database.get_session("sess-metrics-same-cwd").not_nil!
      JSON.parse(s1.context)["previous_cwd"].as_s.should eq("/dir/original")

      # Second update: same cwd /dir/new — previous_cwd should stay /dir/original
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/dir/new","context":{"percentage":30.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      s2 = GalaxyLedger::Database.get_session("sess-metrics-same-cwd").not_nil!
      s2.cwd.should eq("/dir/new")
      JSON.parse(s2.context)["previous_cwd"].as_s.should eq("/dir/original")
    end

    it "does not overwrite context JSON when cwd is null" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-no-cwd")

      # No cwd in the status update — context should remain untouched
      status_json = %({"session_id":"spec-proc","context":{"percentage":50.0}})
      status = GalaxyLedger::ContextStatus.from_json(status_json)

      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      session = GalaxyLedger::Database.get_session("sess-metrics-no-cwd").not_nil!
      ctx = JSON.parse(session.context)
      ctx["previous_cwd"]?.should be_nil
    end

    it "preserves existing context keys when saving previous_cwd" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-metrics-ctx-merge",
        cwd: "/work/user/galaxy",
      )
      # Pre-populate context with an existing key
      GalaxyLedger::Database.merge_session_context(ledger_session_id, "injected_context", "some data")

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/work/user/my-app","context":{"percentage":10.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      session = GalaxyLedger::Database.get_session("sess-metrics-ctx-merge").not_nil!
      ctx = JSON.parse(session.context)
      ctx["injected_context"].as_s.should eq("some data")
      ctx["previous_cwd"].as_s.should eq("/work/user/galaxy")
    end

    it "returns false for empty session_identifier" do
      status_json = %({"session_id":"x"})
      status = GalaxyLedger::ContextStatus.from_json(status_json)

      result = GalaxyLedger::Database.update_session_metrics(0_i64, status)
      result.should be_false
    end
  end

  describe ".stamp_stop_cwd" do
    it "writes last_stop_cwd into context JSON" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-stop-cwd-basic",
        cwd: "/work/user/projects/my-app",
      )

      result = GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/work/user/projects/galaxy")
      result.should be_true

      session = GalaxyLedger::Database.get_session("sess-stop-cwd-basic").not_nil!
      ctx = JSON.parse(session.context)
      ctx["last_stop_cwd"]?.should_not be_nil
      ctx["last_stop_cwd"].as_s.should eq("/work/user/projects/galaxy")
    end

    it "overwrites last_stop_cwd on successive calls" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-stop-cwd-overwrite")

      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/dir/first")
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/dir/second")

      session = GalaxyLedger::Database.get_session("sess-stop-cwd-overwrite").not_nil!
      ctx = JSON.parse(session.context)
      ctx["last_stop_cwd"].as_s.should eq("/dir/second")
    end

    it "preserves existing context keys when stamping" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-stop-cwd-preserve")
      GalaxyLedger::Database.merge_session_context(ledger_session_id, "injected_context", "some data")

      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/work/user/galaxy")

      session = GalaxyLedger::Database.get_session("sess-stop-cwd-preserve").not_nil!
      ctx = JSON.parse(session.context)
      ctx["injected_context"].as_s.should eq("some data")
      ctx["last_stop_cwd"].as_s.should eq("/work/user/galaxy")
    end

    it "coexists with previous_cwd from status line updates" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-stop-cwd-coexist",
        cwd: "/dir/original",
      )

      # Status line changes cwd, setting previous_cwd
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/dir/new","context":{"percentage":10.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      # Stop hook stamps last_stop_cwd
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/dir/stop")

      session = GalaxyLedger::Database.get_session("sess-stop-cwd-coexist").not_nil!
      ctx = JSON.parse(session.context)
      ctx["previous_cwd"].as_s.should eq("/dir/original")
      ctx["last_stop_cwd"].as_s.should eq("/dir/stop")
    end

    it "returns false for empty cwd" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-stop-cwd-empty")

      result = GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "")
      result.should be_false
    end

    it "returns false for invalid session ID" do
      result = GalaxyLedger::Database.stamp_stop_cwd(0_i64, "/some/dir")
      result.should be_false

      result = GalaxyLedger::Database.stamp_stop_cwd(-1_i64, "/some/dir")
      result.should be_false
    end

    it "is not clobbered by a subsequent status line update" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-stop-cwd-no-clobber",
        cwd: "/dir/working",
      )

      # Stop hook stamps last_stop_cwd
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/dir/working")

      # Status line fires after reset with project root cwd
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cwd":"/dir/project-root","context":{"percentage":5.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      session = GalaxyLedger::Database.get_session("sess-stop-cwd-no-clobber").not_nil!
      ctx = JSON.parse(session.context)
      # last_stop_cwd should survive — status line only touches previous_cwd
      ctx["last_stop_cwd"].as_s.should eq("/dir/working")
      # previous_cwd reflects the pre-reset cwd (correct for its purpose)
      ctx["previous_cwd"].as_s.should eq("/dir/working")
      # live cwd is now the project root (post-reset)
      session.cwd.should eq("/dir/project-root")
    end
  end

  describe ".merge_session_context" do
    it "adds a key to the session context JSON" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ctx-1")

      result = GalaxyLedger::Database.merge_session_context(ledger_session_id, "initial_task", "Fix the bug")
      result.should be_true

      session = GalaxyLedger::Database.get_session("sess-ctx-1")
      session.should_not be_nil
      ctx = JSON.parse(session.not_nil!.context)
      ctx["initial_task"].as_s.should eq("Fix the bug")
    end

    it "merges multiple keys into context" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ctx-2")

      GalaxyLedger::Database.merge_session_context(ledger_session_id, "key1", "value1")
      GalaxyLedger::Database.merge_session_context(ledger_session_id, "key2", "value2")

      session = GalaxyLedger::Database.get_session("sess-ctx-2")
      ctx = JSON.parse(session.not_nil!.context)
      ctx["key1"].as_s.should eq("value1")
      ctx["key2"].as_s.should eq("value2")
    end

    it "overwrites existing key when write_once is false" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ctx-3")

      GalaxyLedger::Database.merge_session_context(ledger_session_id, "key1", "original")
      GalaxyLedger::Database.merge_session_context(ledger_session_id, "key1", "updated", write_once: false)

      session = GalaxyLedger::Database.get_session("sess-ctx-3")
      ctx = JSON.parse(session.not_nil!.context)
      ctx["key1"].as_s.should eq("updated")
    end

    it "does not overwrite existing key when write_once is true" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ctx-4")

      GalaxyLedger::Database.merge_session_context(ledger_session_id, "key1", "original")
      GalaxyLedger::Database.merge_session_context(ledger_session_id, "key1", "should-not-appear", write_once: true)

      session = GalaxyLedger::Database.get_session("sess-ctx-4")
      ctx = JSON.parse(session.not_nil!.context)
      ctx["key1"].as_s.should eq("original")
    end

    it "returns false for empty session_identifier" do
      result = GalaxyLedger::Database.merge_session_context(0_i64, "key", "value")
      result.should be_false
    end

    it "preserves keys written by stamp_stop_cwd" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ctx-coexist")

      # stamp_stop_cwd writes last_stop_cwd via its own json_set
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "/work/user/galaxy")

      # merge_session_context writes a different key via json_set
      GalaxyLedger::Database.merge_session_context(ledger_session_id, "injected_context", "some data")

      session = GalaxyLedger::Database.get_session("sess-ctx-coexist").not_nil!
      ctx = JSON.parse(session.context)
      ctx["last_stop_cwd"].as_s.should eq("/work/user/galaxy")
      ctx["injected_context"].as_s.should eq("some data")
    end
  end

  # ============================================================
  # Session File Operations
  # ============================================================

  describe ".upsert_session_file" do
    it "inserts a file read record" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-1")

      result = GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :read)
      result.should be_true

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(1)
      files[0].file_path.should eq("/path/to/file.cr")
      files[0].is_read.should be_true
      files[0].is_edited.should be_false
      files[0].is_written.should be_false
      files[0].is_searched.should be_false
      files[0].access_count.should eq(1_i64)
    end

    it "inserts a file edit record" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-2")

      result = GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :edit)
      result.should be_true

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(1)
      files[0].is_edited.should be_true
    end

    it "inserts a file write record" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-3")

      result = GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :write)
      result.should be_true

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(1)
      files[0].is_written.should be_true
    end

    it "inserts a search record with pattern" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-4")

      result = GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/dir", :search, search_pattern: "TODO")
      result.should be_true

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(1)
      files[0].is_searched.should be_true
      files[0].search_pattern.should eq("TODO")
    end

    it "deduplicates on (ledger_session_id, file_path, search_pattern) and increments access_count" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-5")

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :read)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :read)

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(1)
      files[0].access_count.should eq(2_i64)
    end

    it "accumulates operation flags across upserts" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-6")

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :read)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :edit)

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(1)
      files[0].is_read.should be_true
      files[0].is_edited.should be_true
    end

    it "keeps whether the session itself ever opened the file" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-by-session")
      {
        "/path/to/agents.cr"             => [false, false],
        "/path/to/agent-then-session.cr" => [false, true],
        "/path/to/session-then-agent.cr" => [true, false],
      }.each do |path, openers|
        openers.each do |by_session|
          GalaxyLedger::Database.upsert_session_file(
            ledger_session_id, path, :read, by_session: by_session)
        end
      end
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/unsaid.cr", :read)

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.to_h { |f| {f.file_path, f.by_session} }.should eq({
        "/path/to/agents.cr"             => false,
        "/path/to/agent-then-session.cr" => true,
        "/path/to/session-then-agent.cr" => true,
        "/path/to/unsaid.cr"             => true,
      })
    end

    it "returns false for empty session_identifier" do
      result = GalaxyLedger::Database.upsert_session_file(0_i64, "/path/to/file.cr", :read)
      result.should be_false
    end

    it "returns false for empty file_path" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-file-7")
      result = GalaxyLedger::Database.upsert_session_file(ledger_session_id, "", :read)
      result.should be_false
    end
  end

  describe ".get_session" do
    it "returns the session record when found" do
      GalaxyLedger::Database.create_session("sess-get-1", cwd: "/work/user/proj1")

      session = GalaxyLedger::Database.get_session("sess-get-1")
      session.should_not be_nil
      session.not_nil!.current_session_identifier.should eq("sess-get-1")
      session.not_nil!.cwd.should eq("/work/user/proj1")
      session.not_nil!.suggested_name.should be_nil
    end

    it "returns nil when session does not exist" do
      session = GalaxyLedger::Database.get_session("non-existent-session")
      session.should be_nil
    end

    it "returns nil for empty session_identifier" do
      session = GalaxyLedger::Database.get_session("")
      session.should be_nil
    end
  end

  describe ".list_sessions" do
    it "returns all sessions" do
      GalaxyLedger::Database.create_session("sess-list-1")
      GalaxyLedger::Database.create_session("sess-list-2")
      GalaxyLedger::Database.create_session("sess-list-3")

      sessions = GalaxyLedger::Database.list_sessions
      sessions.size.should eq(3)
      identifiers = sessions.map(&.current_session_identifier)
      identifiers.should contain("sess-list-1")
      identifiers.should contain("sess-list-2")
      identifiers.should contain("sess-list-3")
    end

    it "respects limit parameter" do
      5.times do |i|
        GalaxyLedger::Database.create_session("sess-limit-#{i}")
      end

      sessions = GalaxyLedger::Database.list_sessions(limit: 3)
      sessions.size.should eq(3)
    end

    it "returns empty array when no sessions exist" do
      GalaxyLedger::Database.ensure_database_exists
      sessions = GalaxyLedger::Database.list_sessions
      sessions.should be_empty
    end
  end

  describe ".session_identifiers" do
    it "returns all identifiers registered to a session" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ids-1")
      # create_session registers "sess-ids-1" automatically
      GalaxyLedger::Database.register_session_identifier(ledger_session_id, "extra-id-1")
      GalaxyLedger::Database.register_session_identifier(ledger_session_id, "extra-id-2")

      ids = GalaxyLedger::Database.session_identifiers(ledger_session_id)
      ids.size.should eq(3)
      ids.should contain("sess-ids-1")
      ids.should contain("extra-id-1")
      ids.should contain("extra-id-2")
    end

    it "returns array with just the create_session identifier when no extras registered" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-ids-2")

      ids = GalaxyLedger::Database.session_identifiers(ledger_session_id)
      ids.size.should eq(1)
      ids.should contain("sess-ids-2")
    end

    it "returns empty array for invalid session id" do
      GalaxyLedger::Database.session_identifiers(0_i64).should be_empty
      GalaxyLedger::Database.session_identifiers(-1_i64).should be_empty
    end
  end

  describe ".session_pids" do
    it "returns all PIDs registered to a session" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-pids-1", claude_pid: 12345_i64)
      GalaxyLedger::Database.register_claude_pid(ledger_session_id, 67890_i64)

      pids = GalaxyLedger::Database.session_pids(ledger_session_id)
      pids.size.should eq(2)
      pids.should contain(12345_i64)
      pids.should contain(67890_i64)
    end

    it "returns empty array for session with no PIDs" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-pids-2")

      pids = GalaxyLedger::Database.session_pids(ledger_session_id)
      pids.should be_empty
    end

    it "returns empty array for invalid session id" do
      GalaxyLedger::Database.session_pids(0_i64).should be_empty
      GalaxyLedger::Database.session_pids(-1_i64).should be_empty
    end
  end

  describe ".session_files" do
    it "returns file records for a session" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-files-1")
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file1.cr", :read)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file2.cr", :edit)

      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.size.should eq(2)
      file_paths = files.map(&.file_path)
      file_paths.should contain("/path/to/file1.cr")
      file_paths.should contain("/path/to/file2.cr")
    end

    it "returns empty array for empty session_identifier" do
      files = GalaxyLedger::Database.session_files(0_i64)
      files.should be_empty
    end

    it "returns empty array when no files tracked" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-files-2")
      files = GalaxyLedger::Database.session_files(ledger_session_id)
      files.should be_empty
    end
  end

  describe ".delete_session cascade" do
    it "cascade deletes session_files" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-cascade-1")
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/path/to/file.cr", :read)

      # Verify data exists before delete
      GalaxyLedger::Database.session_files(ledger_session_id).size.should eq(1)

      GalaxyLedger::Database.delete_session("sess-cascade-1").should be_true

      # Verify cascade: files gone
      GalaxyLedger::Database.session_files(ledger_session_id).should be_empty
      # Verify cascade: session record gone
      GalaxyLedger::Database.get_session("sess-cascade-1").should be_nil
    end
  end

  # ============================================================
  # Daily Usage Recording
  # ============================================================

  describe "daily usage recording" do
    # These read today's context-growth figure, which a floor of today hides.
    before_each { GalaxyLedger::Database.open { |db| db.exec("DELETE FROM schema_info WHERE key = 'transcripts_since'") } }

    it "creates a daily usage record on first metrics update" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-1")

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      daily[0].cost.should eq(0.50)
      daily[0].tokens.should eq(5000_i64)
    end

    it "updates cumulative values on same-day updates" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-2")

      # First update
      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      # Second update — cost and tokens increase
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":12000},"cost":{"usd":1.20}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      # Cost: 0.50 + (1.20 - 0.50) = 1.20 via dynamic diffing
      daily[0].cost.should eq(1.20)
      # Tokens: 5000 + (12000 - 5000) = 12000 via incremental diffs
      daily[0].tokens.should eq(12000_i64)
    end

    it "handles compaction correctly — tokens drop, cumulative preserved" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-compact")

      # Update 1: tokens=5000
      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      # Update 2: tokens=12000
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":12000},"cost":{"usd":1.00}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      # Update 3: tokens=3000 (COMPACTION — tokens dropped)
      status3 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":3000},"cost":{"usd":1.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status3)

      # Update 4: tokens=9000
      status4 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":9000},"cost":{"usd":2.00}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status4)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      # Cost: monotonic, just 2.00 - 0.0 = 2.00
      daily[0].cost.should eq(2.00)
      # Tokens: 5000 + 7000 + 0(compaction) + 6000 = 18000
      daily[0].tokens.should eq(18000_i64)
    end

    it "tracks multiple sessions independently on same day" do
      lid1 = GalaxyLedger::Database.create_session("sess-daily-multi-1")
      lid2 = GalaxyLedger::Database.create_session("sess-daily-multi-2")

      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":1.00}}))
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":3000},"cost":{"usd":0.75}}))

      GalaxyLedger::Database.update_session_metrics(lid1, status1)
      GalaxyLedger::Database.update_session_metrics(lid2, status2)

      today = GalaxyLedger::LedgerTime.today_str
      summary = GalaxyLedger::Database.spend_summary(today, today)
      summary.total_cost.should eq(1.75)
      summary.total_tokens.should eq(8000_i64)
      summary.active_sessions.should eq(2)
      summary.active_days.should eq(1)
    end

    it "handles nil cost and token values gracefully" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-nil")

      # Both nil — should skip recording
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"percentage":42.0}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(0)
    end

    it "handles nil tokens with non-nil cost" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-partial")

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      daily[0].cost.should eq(0.50)
      daily[0].tokens.should eq(0_i64)
    end

    it "returns empty results for date range with no data" do
      GalaxyLedger::Database.ensure_database_exists
      summary = GalaxyLedger::Database.spend_summary("2020-01-01", "2020-01-31")
      summary.total_cost.should eq(0.0)
      summary.total_tokens.should eq(0_i64)
      summary.active_days.should eq(0)
      summary.active_sessions.should eq(0)

      daily = GalaxyLedger::Database.spend_daily("2020-01-01", "2020-01-31")
      daily.should be_empty
    end

    it "computes correct avg daily cost" do
      lid = GalaxyLedger::Database.create_session("sess-daily-avg")

      # Simulate two different days by inserting directly
      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', ?, ?, ?, ?, ?, ?)
          SQL
          lid, "2025-02-01", 0.0, 6.0, 6.0, 0_i64, 100_i64, 100_i64,
        )
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', ?, ?, ?, ?, ?, ?)
          SQL
          lid, "2025-02-02", 6.0, 10.0, 4.0, 100_i64, 200_i64, 100_i64,
        )
      end

      avg = GalaxyLedger::Database.spend_avg_daily("2025-02-01", "2025-02-02")
      # (6.0 + 4.0) / 2 = 5.0
      avg.should eq(5.0)
    end

    it "cascades daily usage records on session delete" do
      lid = GalaxyLedger::Database.create_session("sess-daily-cascade")

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":1.00}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)

      today = GalaxyLedger::LedgerTime.today_str
      GalaxyLedger::Database.spend_daily(today, today).size.should eq(1)

      GalaxyLedger::Database.delete_session("sess-daily-cascade")

      GalaxyLedger::Database.spend_daily(today, today).size.should eq(0)
    end

    it "handles multiple cost resets in one day — accumulates all segments" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-multi-reset")

      # Tick 1: cost=0.50
      s1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, s1)

      # Tick 2: cost=1.00 (normal increase)
      s2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":12000},"cost":{"usd":1.00}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, s2)

      # Tick 3: cost=0.30 (first reset)
      s3 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":3000},"cost":{"usd":0.30}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, s3)

      # Tick 4: cost=0.80 (first reset process accumulates)
      s4 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":9000},"cost":{"usd":0.80}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, s4)

      # Tick 5: cost=0.20 (second reset)
      s5 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":2000},"cost":{"usd":0.20}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, s5)

      # Tick 6: cost=0.60 (second reset process accumulates)
      s6 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":7000},"cost":{"usd":0.60}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, s6)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      # Cost: 1.00(segment1) + 0.80(segment2) + 0.60(segment3) = 2.40
      daily[0].cost.should eq(2.40)
      # Tokens: 5000 + 7000 + 0(compact) + 6000 + 0(compact) + 5000 = 23000
      daily[0].tokens.should eq(23000_i64)
    end

    it "handles cost compaction correctly — cost drops mid-day, cumulative preserved" do
      ledger_session_id = GalaxyLedger::Database.create_session("sess-daily-cost-compact")

      # Update 1: cost=0.50
      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      # Update 2: cost=1.00 (normal increase)
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":12000},"cost":{"usd":1.00}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      # Update 3: cost=0.30 (RESET — session resumed with new process)
      status3 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":3000},"cost":{"usd":0.30}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status3)

      # Update 4: cost=0.80 (new process accumulates)
      status4 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":9000},"cost":{"usd":0.80}}))
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status4)

      today = GalaxyLedger::LedgerTime.today_str
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      # Cost: 1.00 (before reset) + 0.80 (after reset) = 1.80
      daily[0].cost.should eq(1.80)
      # Tokens: 5000 + 7000 + 0(compaction) + 6000 = 18000
      daily[0].tokens.should eq(18000_i64)
    end

    it "handles cross-day cost reset — session resumed on new day with lower cost" do
      lid = GalaxyLedger::Database.create_session("sess-daily-crossday-reset")
      today = GalaxyLedger::LedgerTime.today_str
      yesterday = (GalaxyLedger::LedgerTime.now - 1.day).to_s("%Y-%m-%d")

      # Simulate Day 1: session ran with cost=2.50, tokens=10000
      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', 0.0, 2.50, 2.50, 10000, 10000, 10000)
          SQL
          lid, yesterday,
        )
      end

      # Day 2: session resumed — cost counter reset, reports 0.75
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":3000},"cost":{"usd":0.75}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)

      # Verify Day 2 record has non-negative cumulative
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      daily[0].cost.should eq(0.75)
      # Tokens: 3000 < 10000 (previous day) → token compaction resets diff to 0
      daily[0].tokens.should eq(0_i64)

      # Verify Day 1 record is unchanged
      daily_prev = GalaxyLedger::Database.spend_daily(yesterday, yesterday)
      daily_prev.size.should eq(1)
      daily_prev[0].cost.should eq(2.50)
    end

    it "handles cross-day cost reset to zero — session resumed with no activity" do
      lid = GalaxyLedger::Database.create_session("sess-daily-crossday-zero")
      today = GalaxyLedger::LedgerTime.today_str
      yesterday = (GalaxyLedger::LedgerTime.now - 1.day).to_s("%Y-%m-%d")

      # Simulate Day 1: session ran with cost=1.00
      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', 0.0, 1.00, 1.00, 5000, 5000, 5000)
          SQL
          lid, yesterday,
        )
      end

      # Day 2: session resumed, statusline reports cost=0 (no activity yet)
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":0},"cost":{"usd":0.0}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)

      # Verify Day 2 record has zero cumulative, not negative
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      daily[0].cost.should eq(0.0)
      daily[0].tokens.should eq(0_i64)
    end

    it "handles cross-day cost reset with multiple Day 2 ticks" do
      lid = GalaxyLedger::Database.create_session("sess-daily-crossday-multi")
      today = GalaxyLedger::LedgerTime.today_str
      yesterday = (GalaxyLedger::LedgerTime.now - 1.day).to_s("%Y-%m-%d")

      # Day 1: session ran with cost=2.50, tokens=10000
      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', 2.50, 2.50, 2.50, 10000, 10000, 10000)
          SQL
          lid, yesterday,
        )
      end

      # Day 2, tick 1: reset detected (cost=0.75 < prev day's 2.50)
      s1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":3000},"cost":{"usd":0.75}}))
      GalaxyLedger::Database.update_session_metrics(lid, s1)

      # Day 2, tick 2: normal increase within new process
      s2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":8000},"cost":{"usd":1.50}}))
      GalaxyLedger::Database.update_session_metrics(lid, s2)

      # Day 2, tick 3: another reset mid-day (second process)
      s3 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":2000},"cost":{"usd":0.40}}))
      GalaxyLedger::Database.update_session_metrics(lid, s3)

      # Day 2, tick 4: second process accumulates
      s4 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":6000},"cost":{"usd":0.90}}))
      GalaxyLedger::Database.update_session_metrics(lid, s4)

      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      # Cost: 0.75(initial) + 0.75(increase) + 0.40(reset) + 0.50(increase) = 2.40
      daily[0].cost.should eq(2.40)
      # Tokens: 0(cross-day reset) + 5000 + 0(compaction) + 4000 = 9000
      daily[0].tokens.should eq(9000_i64)

      # Day 1 unchanged
      daily_prev = GalaxyLedger::Database.spend_daily(yesterday, yesterday)
      daily_prev[0].cost.should eq(2.50)
    end

    it "handles cross-day normal continuation — cost increases monotonically" do
      lid = GalaxyLedger::Database.create_session("sess-daily-crossday-normal")
      today = GalaxyLedger::LedgerTime.today_str
      yesterday = (GalaxyLedger::LedgerTime.now - 1.day).to_s("%Y-%m-%d")

      # Simulate Day 1: session ran with cost=3.00, tokens=15000
      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', 0.0, 3.00, 3.00, 15000, 15000, 15000)
          SQL
          lid, yesterday,
        )
      end

      # Day 2: same process continues — cost is cumulative (5.00 > 3.00)
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":25000},"cost":{"usd":5.00}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)

      # Verify Day 2: cumulative = 5.00 - 3.00 = 2.00 (normal diff)
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      daily[0].cost.should eq(2.00)
      daily[0].tokens.should eq(10000_i64)

      # Verify Day 1 unchanged
      daily_prev = GalaxyLedger::Database.spend_daily(yesterday, yesterday)
      daily_prev[0].cost.should eq(3.00)
    end
  end

  # ============================================================
  # Spend Aggregation Queries
  # ============================================================

  describe ".spend_summary" do
    it "aggregates across multiple sessions and days" do
      lid1 = GalaxyLedger::Database.create_session("sess-agg-1")
      lid2 = GalaxyLedger::Database.create_session("sess-agg-2")

      GalaxyLedger::Database.open do |db|
        # Session 1, day 1
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          lid1, "2025-02-01", 0.0, 5.0, 5.0, 0_i64, 1000_i64, 1000_i64,
        )
        # Session 1, day 2
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          lid1, "2025-02-02", 5.0, 8.0, 3.0, 1000_i64, 2000_i64, 1000_i64,
        )
        # Session 2, day 1
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          lid2, "2025-02-01", 0.0, 2.0, 2.0, 0_i64, 500_i64, 500_i64,
        )
      end

      summary = GalaxyLedger::Database.spend_summary("2025-02-01", "2025-02-28")
      summary.total_cost.should eq(10.0)   # 5 + 3 + 2
      summary.total_tokens.should eq(2500) # 1000 + 1000 + 500
      summary.active_days.should eq(2)     # Feb 1 and Feb 2
      summary.active_sessions.should eq(2) # Two sessions
    end
  end

  describe "spend token figures around the transcripts floor" do
    seed = ->(date : String) {
      lid = GalaxyLedger::Database.create_session("sess-floor-#{date}")
      GalaxyLedger::Database.open do |db|
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, process_key, cumulative_cost_usd, cumulative_tokens) VALUES (?, ?, 'conv-a', 1.0, 1000)",
          lid, date,
        )
      end
      GalaxyLedger::Database.add_transcript_usage(lid, {date => GalaxyLedger::TranscriptUsage::Counts.new(10, 20, 30, 40)})
    }

    it "counts the four transcript columns from the floor on" do
      seed.call("2025-03-02")
      GalaxyLedger::Database.set_transcript_floor("2025-03-02")

      summary = GalaxyLedger::Database.spend_summary("2025-03-02", "2025-03-02")
      summary.total_tokens.should eq(100)
      summary.context_growth_tokens.should eq(1000)
      day = GalaxyLedger::Database.spend_daily("2025-03-02", "2025-03-02")[0]
      day.tokens.should eq(100)
      day.context_growth_tokens.should eq(1000)
    end

    it "keeps the old figure before the floor" do
      seed.call("2025-03-01")
      GalaxyLedger::Database.set_transcript_floor("2025-03-02")

      GalaxyLedger::Database.spend_summary("2025-03-01", "2025-03-01").total_tokens.should eq(1000)
      GalaxyLedger::Database.spend_daily("2025-03-01", "2025-03-01")[0].tokens.should eq(1000)
    end

    it "keeps the old figure everywhere with no floor set" do
      seed.call("2025-03-02")
      GalaxyLedger::Database.open { |db| db.exec("DELETE FROM schema_info WHERE key = 'transcripts_since'") }

      GalaxyLedger::Database.spend_summary("2025-03-02", "2025-03-02").total_tokens.should eq(1000)
      GalaxyLedger::Database.spend_daily("2025-03-02", "2025-03-02")[0].tokens.should eq(1000)
    end
  end

  describe ".spend_daily" do
    it "groups by date and sums across sessions" do
      lid1 = GalaxyLedger::Database.create_session("sess-daily-grp-1")
      lid2 = GalaxyLedger::Database.create_session("sess-daily-grp-2")

      GalaxyLedger::Database.open do |db|
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          lid1, "2025-02-01", 0.0, 3.0, 3.0, 0_i64, 100_i64, 100_i64,
        )
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          lid2, "2025-02-01", 0.0, 2.0, 2.0, 0_i64, 50_i64, 50_i64,
        )
      end

      daily = GalaxyLedger::Database.spend_daily("2025-02-01", "2025-02-01")
      daily.size.should eq(1)
      daily[0].date.should eq("2025-02-01")
      daily[0].cost.should eq(5.0)       # 3 + 2
      daily[0].tokens.should eq(150_i64) # 100 + 50
    end
  end

  # ============================================================
  # One-Shot Usage Rows
  # ============================================================

  describe "one-shot usage rows" do
    before_each { GalaxyLedger::Database.open { |db| db.exec("DELETE FROM schema_info WHERE key = 'transcripts_since'") } }

    it "oneshot columns are independent of status line columns" do
      lid = GalaxyLedger::Database.create_session("sess-oneshot-indep")

      # Status line tick first
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)

      # Then one-shot
      seed_oneshot_usage(lid, 0.10, 3000_i64)

      today = GalaxyLedger::LedgerTime.today_str
      GalaxyLedger::Database.open do |db|
        # One-shots own the 'oneshot' partition and status line ticks own
        # their process's partition, so the day's totals are the sum
        # across both — which is exactly how the spend queries read them.
        row = db.query_one?(
          <<-SQL,
            SELECT SUM(cumulative_cost_usd), SUM(cumulative_tokens),
                   SUM(oneshot_cost_usd), SUM(oneshot_tokens), COUNT(*)
            FROM ledger_session_daily_usages
            WHERE ledger_session_id = ? AND date = ?
          SQL
          lid, today,
        ) do |rs|
          {
            cumulative_cost: rs.read(Float64),
            cumulative_tok:  rs.read(Int64),
            oneshot_cost:    rs.read(Float64),
            oneshot_tok:     rs.read(Int64),
            rows:            rs.read(Int64),
          }
        end
        row.should_not be_nil
        row = row.not_nil!
        row[:cumulative_cost].should eq(0.50)
        row[:cumulative_tok].should eq(5000_i64)
        row[:oneshot_cost].should eq(0.10)
        row[:oneshot_tok].should eq(3000_i64)
        # Separate partitions: one for the status line process, one for one-shots
        row[:rows].should eq(2_i64)
      end
    end

    it "status line updates don't stomp oneshot columns" do
      lid = GalaxyLedger::Database.create_session("sess-oneshot-nostomp")

      # One-shot first
      seed_oneshot_usage(lid, 0.10, 3000_i64)

      # Then status line tick
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":10000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)

      today = GalaxyLedger::LedgerTime.today_str
      GalaxyLedger::Database.open do |db|
        row = db.query_one?(
          "SELECT SUM(oneshot_cost_usd), SUM(oneshot_tokens) FROM ledger_session_daily_usages WHERE ledger_session_id = ? AND date = ?",
          lid, today,
        ) do |rs|
          {cost: rs.read(Float64), tokens: rs.read(Int64)}
        end
        row.should_not be_nil
        row = row.not_nil!
        row[:cost].should eq(0.10)
        row[:tokens].should eq(3000_i64)
      end
    end

    it "interleaved updates: realistic scenario" do
      lid = GalaxyLedger::Database.create_session("sess-oneshot-interleave")
      today = GalaxyLedger::LedgerTime.today_str

      # Status tick 1: cost=0.50, tokens=5000
      status1 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":0.50}}))
      GalaxyLedger::Database.update_session_metrics(lid, status1)

      # One-shot: cost=0.15, tokens=4000
      seed_oneshot_usage(lid, 0.15, 4000_i64)

      # Status tick 2: cost=1.00, tokens=12000
      status2 = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":12000},"cost":{"usd":1.00}}))
      GalaxyLedger::Database.update_session_metrics(lid, status2)

      GalaxyLedger::Database.open do |db|
        row = db.query_one?(
          <<-SQL,
            SELECT SUM(cumulative_cost_usd), SUM(cumulative_tokens),
                   SUM(oneshot_cost_usd), SUM(oneshot_tokens)
            FROM ledger_session_daily_usages
            WHERE ledger_session_id = ? AND date = ?
          SQL
          lid, today,
        ) do |rs|
          {
            cumulative_cost: rs.read(Float64),
            cumulative_tok:  rs.read(Int64),
            oneshot_cost:    rs.read(Float64),
            oneshot_tok:     rs.read(Int64),
          }
        end
        row.should_not be_nil
        row = row.not_nil!
        row[:cumulative_cost].should eq(1.00)
        row[:cumulative_tok].should eq(12000_i64)
        row[:oneshot_cost].should be_close(0.15, 0.001)
        row[:oneshot_tok].should eq(4000_i64)
      end
    end

    it "a oneshot row landing first does not dump session lifetime into today" do
      # A multi-day session crosses midnight and the first row of the new
      # day is a one-shot's, landing before any status line tick.
      #
      # The hazard is that the day's first row gets created with a zero
      # baseline, so the next status line tick computes
      # cost_diff = lifetime_cost - 0 and books the session's entire
      # lifetime as today's spend.
      #
      # Partitioning removes the hazard structurally: the one-shot has
      # its own row, and the status line process seeds its baseline from
      # its own previous-day row, so it still diffs against yesterday's
      # carry-over and books only today's incremental spend.
      lid = GalaxyLedger::Database.create_session("sess-oneshot-crossday-seed")
      today = GalaxyLedger::LedgerTime.today_str
      yesterday = (GalaxyLedger::LedgerTime.now - 1.day).to_s("%Y-%m-%d")

      # Simulate yesterday: session ended with lifetime cost $73.87,
      # context at 497077 tokens.
      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', 73.87, 73.87, 9.99, 497077, 497077, 18000)
          SQL
          lid, yesterday,
        )
      end

      # Today: the one-shot row lands first (no status line tick yet).
      seed_oneshot_usage(lid, 0.15, 5000_i64)

      # The one-shot sits on its own 'oneshot' partition and carries no
      # status line baseline at all, so it cannot influence what the
      # status line process diffs against.
      GalaxyLedger::Database.open do |db|
        row = db.query_one?(
          <<-SQL,
            SELECT process_key, cumulative_cost_usd, oneshot_cost_usd, oneshot_tokens
            FROM ledger_session_daily_usages
            WHERE ledger_session_id = ? AND date = ?
          SQL
          lid, today,
        ) do |rs|
          {
            process_key:     rs.read(String),
            cumulative_cost: rs.read(Float64),
            oneshot_cost:    rs.read(Float64),
            oneshot_tok:     rs.read(Int64),
          }
        end
        row.should_not be_nil
        row = row.not_nil!

        row[:process_key].should eq("oneshot")
        row[:cumulative_cost].should eq(0.0)
        row[:oneshot_cost].should eq(0.15)
        row[:oneshot_tok].should eq(5000_i64)
      end

      # Status line tick: session lifetime cost has grown to $76.98
      # (a $3.11 increment), context now 522077 tokens (+25000).
      status = GalaxyLedger::ContextStatus.from_json(
        %({"session_id":"spec-proc","context":{"tokens_used":522077},"cost":{"usd":76.98}})
      )
      GalaxyLedger::Database.update_session_metrics(lid, status)

      # Today's daily total should reflect just the incremental spend
      # plus the oneshot — NOT the full session lifetime.
      daily = GalaxyLedger::Database.spend_daily(today, today)
      daily.size.should eq(1)
      # cost: $3.11 cumulative + $0.15 oneshot = $3.26
      daily[0].cost.should be_close(3.26, 0.001)
      # tokens: 25000 cumulative + 5000 oneshot = 30000
      daily[0].tokens.should eq(30000_i64)
    end
  end

  # ============================================================
  # Spend Aggregation with Oneshot Data
  # ============================================================

  describe "transcript usage records" do
    counts = GalaxyLedger::TranscriptUsage::Counts

    it "adds each day's counts to the 'transcripts' record" do
      lid = GalaxyLedger::Database.create_session("sess-transcripts-add")
      today = GalaxyLedger::LedgerTime.today_str
      2.times { GalaxyLedger::Database.add_transcript_usage(lid, {today => counts.new(1, 2, 3, 4)}) }

      GalaxyLedger::Database.open do |db|
        rows = [] of {String, Float64, Int64, Float64, Int64}
        db.query(
          "SELECT process_key, cumulative_cost_usd, cumulative_tokens, oneshot_cost_usd, oneshot_tokens " \
          "FROM ledger_session_daily_usages WHERE ledger_session_id = ?", lid,
        ) do |rs|
          rs.each { rows << {rs.read(String), rs.read(Float64), rs.read(Int64), rs.read(Float64), rs.read(Int64)} }
        end
        rows.should eq([{"transcripts", 0.0, 0_i64, 0.0, 0_i64}])
      end
      transcript_tokens(lid, today).should eq([2, 4, 6, 8])
    end

    it "moves the marker in the same write, and refuses a marker another reader moved" do
      lid = GalaxyLedger::Database.create_session("sess-transcripts-marker")
      today = GalaxyLedger::LedgerTime.today_str
      path = "/spec/proj/conv-a.jsonl"

      GalaxyLedger::Database.book_transcript_usage(lid, path, nil, %({"offset":10}), {today => counts.new(1, 1, 1, 1)}).should be_true
      GalaxyLedger::Database.book_transcript_usage(lid, path, nil, %({"offset":20}), {today => counts.new(5, 5, 5, 5)}).should be_false
      transcript_tokens(lid).should eq([1, 1, 1, 1])

      stored = GalaxyLedger::Database.transcript_marker(lid, path)
      GalaxyLedger::Database.book_transcript_usage(lid, path, stored, %({"offset":20}), {today => counts.new(5, 5, 5, 5)}).should be_true
      transcript_tokens(lid).should eq([6, 6, 6, 6])
      JSON.parse(GalaxyLedger::Database.transcript_marker(lid, path).not_nil!)["offset"].as_i.should eq(20)
    end

    it "keeps a marker per path beside the status line's keys" do
      lid = GalaxyLedger::Database.create_session("sess-transcripts-paths")
      GalaxyLedger::Database.merge_session_context(lid, "previous_cwd", "/spec/cwd")
      today = GalaxyLedger::LedgerTime.today_str
      one = "/spec/proj/conv-a.jsonl"
      two = "/spec/proj/conv-a/subagents/agent-a1.jsonl"

      GalaxyLedger::Database.book_transcript_usage(lid, one, nil, %({"offset":1}), {today => counts.new(1, 0, 0, 0)})
      GalaxyLedger::Database.book_transcript_usage(lid, two, nil, %({"offset":2}), {today => counts.new(1, 0, 0, 0)})

      context = JSON.parse(GalaxyLedger::Database.get_session_by_id(lid).not_nil!.context)
      context["previous_cwd"].as_s.should eq("/spec/cwd")
      context["transcript_reads"][one]["offset"].as_i.should eq(1)
      context["transcript_reads"][two]["offset"].as_i.should eq(2)
    end

    it "skips a day whose counts are all zero" do
      lid = GalaxyLedger::Database.create_session("sess-transcripts-zero")
      GalaxyLedger::Database.add_transcript_usage(lid, {GalaxyLedger::LedgerTime.today_str => counts.new})

      GalaxyLedger::Database.open do |db|
        db.scalar("SELECT COUNT(*) FROM ledger_session_daily_usages WHERE ledger_session_id = ?", lid).as(Int64).should eq(0)
      end
    end
  end

  describe ".set_lead_cost" do
    lead_record = ->(lid : Int64, date : String) {
      GalaxyLedger::Database.open do |db|
        db.query_one(
          "SELECT process_key, cumulative_cost_usd, current_cost_usd, baseline_cost_usd, cumulative_tokens, " \
          "input_tokens + output_tokens + cache_write_tokens + cache_read_tokens " \
          "FROM ledger_session_daily_usages WHERE ledger_session_id = ? AND date = ?",
          lid, date, as: {String, Float64, Float64, Float64, Int64, Int64})
      end
    }

    it "sets the day's cost and the conversation's total" do
      lid = GalaxyLedger::Database.create_session("sess-lead-set")
      GalaxyLedger::Database.set_lead_cost(lid, "2026-12-14", 12.7953674, 30.0).should be_true

      lead_record.call(lid, "2026-12-14").should eq({"a-plus-lead", 12.7953674, 30.0, 30.0, 0_i64, 0_i64})
    end

    it "sets rather than adds" do
      lid = GalaxyLedger::Database.create_session("sess-lead-sets")
      GalaxyLedger::Database.set_lead_cost(lid, "2026-12-14", 12.80, 12.80)
      GalaxyLedger::Database.set_lead_cost(lid, "2026-12-14", 13.10, 13.10).should be_true

      lead_record.call(lid, "2026-12-14")[1].should eq(13.10)
    end

    it "returns false when the record already holds the figures" do
      lid = GalaxyLedger::Database.create_session("sess-lead-same")
      GalaxyLedger::Database.set_lead_cost(lid, "2026-12-14", 2.5, 4.0).should be_true
      GalaxyLedger::Database.set_lead_cost(lid, "2026-12-14", 2.5, 4.0).should be_false
    end

    it "is summed by spend like any cost" do
      lid = GalaxyLedger::Database.create_session("sess-lead-spend")
      today = GalaxyLedger::LedgerTime.today_str
      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":5.00}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)
      GalaxyLedger::Database.set_lead_cost(lid, today, 2.50, 2.50)

      GalaxyLedger::Database.spend_daily(today, today)[0].cost.should be_close(7.50, 0.0001)
    end
  end

  describe ".transcript_floor" do
    it "is nil when none is set" do
      GalaxyLedger::Database.open { |db| db.exec("DELETE FROM schema_info WHERE key = 'transcripts_since'") }
      GalaxyLedger::Database.transcript_floor.should be_nil
    end

    it "is the stamped date once set" do
      GalaxyLedger::Database.set_transcript_floor("2026-11-16")
      GalaxyLedger::Database.transcript_floor.should eq("2026-11-16")
    end
  end

  describe "spend aggregation with oneshot data" do
    it "spend_summary includes oneshot costs in totals" do
      lid = GalaxyLedger::Database.create_session("sess-spend-oneshot-1")

      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            ) VALUES (?, ?, 0.0, 5.0, 5.0, 0, 100000, 100000, 0.50, 10000)
          SQL
          lid, "2025-03-01",
        )
      end

      summary = GalaxyLedger::Database.spend_summary("2025-03-01", "2025-03-01")
      summary.total_cost.should eq(5.50)
      summary.total_tokens.should eq(110000_i64)
    end

    it "spend_daily includes oneshot costs in daily totals" do
      lid = GalaxyLedger::Database.create_session("sess-spend-oneshot-2")

      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            ) VALUES (?, ?, 0.0, 3.0, 3.0, 0, 50000, 50000, 0.25, 5000)
          SQL
          lid, "2025-03-01",
        )
      end

      daily = GalaxyLedger::Database.spend_daily("2025-03-01", "2025-03-01")
      daily.size.should eq(1)
      daily[0].cost.should eq(3.25)
      daily[0].tokens.should eq(55000_i64)
    end

    it "spend_avg_daily includes oneshot costs" do
      lid = GalaxyLedger::Database.create_session("sess-spend-oneshot-3")

      GalaxyLedger::Database.open do |db|
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            ) VALUES (?, ?, 0.0, 6.0, 6.0, 0, 100, 100, 1.0, 10)
          SQL
          lid, "2025-03-01",
        )
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            ) VALUES (?, ?, 6.0, 10.0, 4.0, 100, 200, 100, 0.50, 5)
          SQL
          lid, "2025-03-02",
        )
      end

      avg = GalaxyLedger::Database.spend_avg_daily("2025-03-01", "2025-03-02")
      # Day 1: 6.0 + 1.0 = 7.0; Day 2: 4.0 + 0.50 = 4.50; Avg: (7.0 + 4.50) / 2 = 5.75
      avg.should eq(5.75)
    end

    it "multiple sessions with mixed oneshot" do
      lid1 = GalaxyLedger::Database.create_session("sess-spend-mix-1")
      lid2 = GalaxyLedger::Database.create_session("sess-spend-mix-2")

      GalaxyLedger::Database.open do |db|
        # Session 1 has oneshot data
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens,
              oneshot_cost_usd, oneshot_tokens
            ) VALUES (?, ?, 0.0, 5.0, 5.0, 0, 100000, 100000, 0.50, 10000)
          SQL
          lid1, "2025-03-01",
        )
        # Session 2 has no oneshot data (defaults to 0)
        db.exec(
          <<-SQL,
            INSERT INTO ledger_session_daily_usages (
              ledger_session_id, date, process_key,
              baseline_cost_usd, current_cost_usd, cumulative_cost_usd,
              baseline_tokens, current_tokens, cumulative_tokens
            ) VALUES (?, ?, 'spec-proc', 0.0, 2.0, 2.0, 0, 50000, 50000)
          SQL
          lid2, "2025-03-01",
        )
      end

      summary = GalaxyLedger::Database.spend_summary("2025-03-01", "2025-03-01")
      summary.total_cost.should eq(7.50)     # 5.0 + 0.50 + 2.0
      summary.total_tokens.should eq(160000) # 100000 + 10000 + 50000
    end

    it "cascade delete includes oneshot data" do
      lid = GalaxyLedger::Database.create_session("sess-oneshot-cascade")

      status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":1.00}}))
      GalaxyLedger::Database.update_session_metrics(lid, status)
      seed_oneshot_usage(lid, 0.25, 5000_i64)

      today = GalaxyLedger::LedgerTime.today_str
      GalaxyLedger::Database.spend_daily(today, today).size.should eq(1)

      GalaxyLedger::Database.delete_session("sess-oneshot-cascade")
      GalaxyLedger::Database.spend_daily(today, today).size.should eq(0)
    end
  end

  # ============================================================
  # Migration: 0.10.0
  # ============================================================

  describe "0.10.0 migration" do
    after_each do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)
    end

    it "adds the transcript token columns and stamps the floor, keeping every figure" do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)

      DB.open("sqlite3://#{db_path}") do |db|
        db.exec("PRAGMA journal_mode=WAL")
        db.exec("CREATE TABLE schema_info (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        db.exec("INSERT INTO schema_info (key, value) VALUES ('version', '0.9.0')")
        db.exec("CREATE TABLE ledger_sessions (id INTEGER PRIMARY KEY AUTOINCREMENT, current_session_identifier TEXT, context TEXT NOT NULL DEFAULT '{}')")
        db.exec(<<-SQL)
          CREATE TABLE ledger_session_daily_usages (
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
        db.exec("INSERT INTO ledger_sessions (current_session_identifier) VALUES ('migration-0-10-0')")
        db.exec(
          "INSERT INTO ledger_session_daily_usages (ledger_session_id, date, process_key, baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens, oneshot_cost_usd, oneshot_tokens) " \
          "VALUES (1, '2026-12-14', 'conv-a', 30.0, 35.2, 35.2, 250000, 253524, 253524, 0.5, 1200)"
        )
        db.exec(FILES_TABLE_WITHOUT_BY_SESSION)
      end

      read_row = ->(db : DB::Database) {
        db.query_one(
          "SELECT baseline_cost_usd, current_cost_usd, cumulative_cost_usd, baseline_tokens, current_tokens, cumulative_tokens, " \
          "oneshot_cost_usd, oneshot_tokens, input_tokens, output_tokens, cache_write_tokens, cache_read_tokens " \
          "FROM ledger_session_daily_usages WHERE ledger_session_id = 1",
          as: {Float64, Float64, Float64, Int64, Int64, Int64, Float64, Int64, Int64, Int64, Int64, Int64},
        )
      }

      GalaxyLedger::Database.open do |db|
        GalaxyLedger::Migrations.get_database_version(db).should eq(GalaxyLedger::VERSION)
        db.query_one("SELECT value FROM schema_info WHERE key = 'transcripts_since'", as: String)
          .should eq(GalaxyLedger::LedgerTime.today_str)
        read_row.call(db).should eq({30.0, 35.2, 35.2, 250000_i64, 253524_i64, 253524_i64, 0.5, 1200_i64, 0_i64, 0_i64, 0_i64, 0_i64})

        GalaxyLedger::Database.write_transaction(db) do |cnn|
          GalaxyLedger::Migrations.migrations["0.10.0"].call(cnn)
        end
        read_row.call(db).should eq({30.0, 35.2, 35.2, 250000_i64, 253524_i64, 253524_i64, 0.5, 1200_i64, 0_i64, 0_i64, 0_i64, 0_i64})
        db.scalar("SELECT COUNT(*) FROM schema_info WHERE key = 'transcripts_since'").as(Int64).should eq(1)
      end
    end
  end

  # ============================================================
  # Migration: 0.11.0
  # ============================================================

  describe "0.11.0 migration" do
    after_each do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)
    end

    it "counts the files already recorded as the session's own, and changes nothing when run again" do
      db_path = GalaxyLedger::Database.database_path
      guide = "/work/user/agent-guidelines/ruby.md"

      DB.open("sqlite3://#{db_path}") do |db|
        db.exec("PRAGMA journal_mode=WAL")
        db.exec("CREATE TABLE schema_info (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        db.exec("INSERT INTO schema_info (key, value) VALUES ('version', '0.10.0')")
        db.exec("CREATE TABLE ledger_sessions (id INTEGER PRIMARY KEY AUTOINCREMENT, current_session_identifier TEXT, context TEXT NOT NULL DEFAULT '{}')")
        db.exec(FILES_TABLE_WITHOUT_BY_SESSION)
        db.exec("INSERT INTO ledger_sessions (current_session_identifier) VALUES ('migration-0-11-0')")
        db.exec(
          "INSERT INTO ledger_session_files (ledger_session_id, file_path, is_read, first_seen_at, last_seen_at, access_count, file_type) " \
          "VALUES (1, ?, 1, '2026-12-14 09:00:00', '2026-12-15 10:30:00', 3, 'guideline')",
          guide,
        )
      end

      read_record = -> {
        files = GalaxyLedger::Database.session_files(1_i64)
        files.size.should eq(1)
        file = files.first
        {file.file_path, file.is_read, file.first_seen_at, file.last_seen_at, file.access_count, file.file_type, file.by_session}
      }

      GalaxyLedger::Database.open do |db|
        GalaxyLedger::Migrations.get_database_version(db).should eq(GalaxyLedger::VERSION)
      end
      read_record.call.should eq({guide, true, "2026-12-14 09:00:00", "2026-12-15 10:30:00", 3_i64, "guideline", true})

      GalaxyLedger::Database.open do |db|
        db.exec("UPDATE ledger_session_files SET by_session = 0")
        GalaxyLedger::Database.write_transaction(db) do |cnn|
          GalaxyLedger::Migrations.migrations["0.11.0"].call(cnn)
        end
      end
      read_record.call.should eq({guide, true, "2026-12-14 09:00:00", "2026-12-15 10:30:00", 3_i64, "guideline", false})
    end
  end
end
