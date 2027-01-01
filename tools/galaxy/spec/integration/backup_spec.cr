require "../spec_helper"

# Integration tests for the `galaxy backups` command.
# Runs the actual binary against a sandboxed config
# directory with logging stubs for sub-tool binaries.

module BackupTestHelper
  TOOLS = {
    "GALAXY_LEDGER_BIN"    => "galaxy-ledger",
    "GALAXY_ARTIFACTS_BIN" => "galaxy-artifacts",
    "GALAXY_TIMELINE_BIN"  => "galaxy-timeline",
    "GALAXY_AGENTS_BIN"    => "galaxy-agents",
  }

  # Env vars pointing all 4 tools at one stand-in, through a link named for each.
  # It logs its args under that name, and fails as the tool `fails` names.
  def self.stub_env(fails : String = "") : Hash(String, String)
    script = stand_in("backup/tool", <<-'SH')
      printf '%s\n' "$*" >> "$STAND_IN_LOGS/${0##*/}.log"
      if [ "${0##*/}" = "$STAND_IN_FAILS" ]; then
        echo "simulated failure" >&2
        exit 1
      fi
      SH

    logs = SPEC_GALAXY_DIR / "backup-logs-#{Random.rand(1_000_000)}"
    Dir.mkdir_p(logs)
    env = {"STAND_IN_LOGS" => logs.to_s, "STAND_IN_FAILS" => fails}
    TOOLS.each do |variable, tool|
      link = Path[script].parent / tool
      File.symlink(script, link) unless File.symlink?(link)
      env[variable] = link.to_s
    end
    env
  end

  # What each tool's stand-in was run with, a line per run.
  def self.calls(env : Hash(String, String)) : Hash(String, Array(String))
    TOOLS.values.to_h do |tool|
      log = File.join(env["STAND_IN_LOGS"], "#{tool}.log")
      {tool, File.exists?(log) ? File.read_lines(log) : [] of String}
    end
  end

  def self.run_backups(
    args : Array(String) = [] of String,
    extra_env : Hash(String, String) = {} of String => String,
  ) : {Int32, String, String}
    full_args = ["backups"] + args
    run_binary(full_args, extra_env: extra_env)
  end

  private def self.run_binary(
    args : Array(String),
    extra_env : Hash(String, String) = {} of String => String,
  ) : {Int32, String, String}
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    env = {
      "GALAXY_DIR"         => SPEC_GALAXY_DIR.to_s,
      "CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s,
      "HOME"               => SPEC_EMPTY_HOME.to_s,
      "PATH"               => "",
    }.merge(extra_env)

    status = Process.run(
      galaxy_binary,
      args: args,
      output: stdout,
      error: stderr,
      env: env,
      clear_env: true,
    )

    {status.exit_code, stdout.to_s, stderr.to_s}
  end

  # Write shared config with backups enabled and
  # specified backup directory.
  def self.write_config(
    backup_dir : Path,
    enabled : Bool = true,
    retention_days : Int32 = 3,
  )
    config = Galaxy::SharedConfig.default
    config.backups.enabled = enabled
    config.backups.path = backup_dir.to_s
    config.backups.retention_days = retention_days
    config.save
  end

  # Create fake app data files in the test
  # APP_SUPPORT_DIR.
  def self.create_app_data(
    app_dir : Path,
  )
    Dir.mkdir_p(app_dir)
    File.write(
      app_dir / "sessions.json",
      %({"sessions": []}),
    )
    File.write(
      app_dir / "settings.json",
      %({"theme": "dark"}),
    )
    File.write(
      app_dir / "window-state.json",
      %({"x": 0, "y": 0}),
    )
  end
end

describe "galaxy backups" do
  Spec.before_each do
    config_file = SPEC_GALAXY_DIR / "config.json"
    File.delete(config_file) if File.exists?(config_file)
  end

  describe "help (no subcommand)" do
    it "shows help when called with no args" do
      exit_code, stdout, stderr =
        BackupTestHelper.run_backups
      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("galaxy backups")
      stdout.should contain("create")
      stdout.should contain("list")
      stdout.should contain("prune")
      stdout.should contain("--dry-run")
    end

    it "shows help with help subcommand" do
      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["help"])
      exit_code.should eq(0)
      stdout.should contain("galaxy backups")
      stdout.should contain("--session-id")
      stdout.should contain("CONFIGURATION")
      stdout.should contain("DESCRIPTION")
    end

    it "shows help with -h flag" do
      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["-h"])
      exit_code.should eq(0)
      stdout.should contain("galaxy backups")
    end

    it "shows help with --help flag" do
      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["--help"])
      exit_code.should eq(0)
      stdout.should contain("galaxy backups")
    end
  end

  describe "unknown subcommand" do
    it "exits with error for unknown subcommand" do
      exit_code, _, stderr =
        BackupTestHelper.run_backups(["bogus"])
      exit_code.should eq(1)
      stderr.should contain(
        "Unknown backups command",
      )
      stderr.should contain("galaxy backups help")
    end
  end

  describe "create" do
    it "invokes all 5 sub-tool backup commands" do
      backup_dir = SPEC_GALAXY_DIR / "backups"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      stubs = BackupTestHelper.stub_env
      app_dir = SPEC_GALAXY_DIR / "app-support"
      BackupTestHelper.create_app_data(app_dir)

      exit_code, stdout, stderr =
        BackupTestHelper.run_backups(
          ["create"],
          extra_env: stubs.merge({
            "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
          }),
        )
      exit_code.should eq(0)

      # With no --session-id, each is given 0
      BackupTestHelper.calls(stubs).each_value do |lines|
        lines.should eq(["backup --session-id 0"])
      end

      # Stdout should show success for each tool
      stdout.should contain("✓ ledger")
      stdout.should contain("✓ artifacts")
      stdout.should contain("✓ timeline")
      stdout.should contain("✓ agents")
      stdout.should contain("4/4 tools")
    end

    it "passes --session-id value to sub-tools" do
      backup_dir = SPEC_GALAXY_DIR / "backups-sid-custom"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      stubs = BackupTestHelper.stub_env
      app_dir = SPEC_GALAXY_DIR / "app-support-sid-custom"
      BackupTestHelper.create_app_data(app_dir)

      exit_code, _, _ =
        BackupTestHelper.run_backups(
          ["create", "--session-id", "42"],
          extra_env: stubs.merge({
            "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
          }),
        )
      exit_code.should eq(0)

      BackupTestHelper.calls(stubs).each_value do |lines|
        lines.should eq(["backup --session-id 42"])
      end
    end

    it "copies app data files into backup dir" do
      backup_dir = SPEC_GALAXY_DIR / "backups"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      stubs = BackupTestHelper.stub_env
      app_dir = SPEC_GALAXY_DIR / "app-support"
      BackupTestHelper.create_app_data(app_dir)

      today = Time.local.to_s("%Y-%m-%d")

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(
          ["create"],
          extra_env: stubs.merge({
            "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
          }),
        )
      exit_code.should eq(0)

      date_dir = backup_dir / today
      Dir.exists?(date_dir).should be_true

      # Check each app data file was copied
      File.exists?(
        date_dir / "galaxy-app-sessions.json",
      ).should be_true
      File.exists?(
        date_dir / "galaxy-app-settings.json",
      ).should be_true
      File.exists?(
        date_dir / "galaxy-app-window-state.json",
      ).should be_true

      # Verify content matches
      File.read(
        date_dir / "galaxy-app-sessions.json",
      ).should eq(%({"sessions": []}))

      stdout.should contain("3 app files")
    end

    it "skips missing app data files" do
      backup_dir = SPEC_GALAXY_DIR / "backups"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      stubs = BackupTestHelper.stub_env

      # Create app dir with only one file
      app_dir = SPEC_GALAXY_DIR / "app-support-partial"
      Dir.mkdir_p(app_dir)
      File.write(
        app_dir / "sessions.json",
        "{}",
      )

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(
          ["create"],
          extra_env: stubs.merge({
            "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
          }),
        )
      exit_code.should eq(0)
      stdout.should contain("1 app files")
    end

    it "continues when a tool fails" do
      backup_dir = SPEC_GALAXY_DIR / "backups"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      # Make ledger fail, rest succeed
      stubs = BackupTestHelper.stub_env(fails: "galaxy-ledger")

      app_dir = SPEC_GALAXY_DIR / "app-support-fail"
      BackupTestHelper.create_app_data(app_dir)

      env = stubs.merge({
        "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
      })

      exit_code, stdout, stderr =
        BackupTestHelper.run_backups(
          ["create"],
          extra_env: env,
        )

      # Should exit non-zero due to failure
      exit_code.should eq(1)

      # Ledger should show failure
      stderr.should contain("✗ ledger")

      # Other tools should still have run
      stdout.should contain("✓ artifacts")
      stdout.should contain("✓ timeline")
      stdout.should contain("✓ agents")

      # Summary should show partial success
      stdout.should contain("3/4 tools")
      stdout.should contain("Failures:")
    end

    it "shows disabled message when backups disabled" do
      backup_dir = SPEC_GALAXY_DIR / "backups"
      BackupTestHelper.write_config(
        backup_dir, enabled: false)

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["create"])
      exit_code.should eq(0)
      stdout.should contain("Backups are disabled")
      stdout.should contain("backups.enabled true")
    end

    describe "--dry-run" do
      it "shows what would be backed up, invoking no sub-tool" do
        backup_dir = SPEC_GALAXY_DIR / "backups"
        Dir.mkdir_p(backup_dir)
        BackupTestHelper.write_config(backup_dir)

        stubs = BackupTestHelper.stub_env
        app_dir = SPEC_GALAXY_DIR / "app-support-dry"
        BackupTestHelper.create_app_data(app_dir)

        exit_code, stdout, _ =
          BackupTestHelper.run_backups(
            ["create", "--dry-run"],
            extra_env: stubs.merge({
              "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
            }),
          )
        exit_code.should eq(0)
        stdout.should contain("Dry run")
        stdout.should contain("Backup directory:")
        stdout.should contain("Tool backups:")
        stdout.should contain(
          "backup --session-id 0",
        )
        stdout.should contain("App data copies:")
        stdout.should contain("galaxy-app-sessions.json")
        stdout.should contain("galaxy-app-settings.json")
        stdout.should contain(
          "galaxy-app-window-state.json",
        )
        BackupTestHelper.calls(stubs).values.flatten.should be_empty
      end

      it "shows custom session-id in dry run" do
        backup_dir = SPEC_GALAXY_DIR / "backups"
        Dir.mkdir_p(backup_dir)
        BackupTestHelper.write_config(backup_dir)

        stubs = BackupTestHelper.stub_env
        app_dir = SPEC_GALAXY_DIR / "app-support-dry-sid42"
        BackupTestHelper.create_app_data(app_dir)

        exit_code, stdout, _ =
          BackupTestHelper.run_backups(
            ["create", "--session-id", "42",
             "--dry-run"],
            extra_env: stubs.merge({
              "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
            }),
          )
        exit_code.should eq(0)
        stdout.should contain(
          "backup --session-id 42",
        )
        stdout.should_not contain(
          "backup --session-id 0",
        )
      end

      it "shows skip for missing app data files" do
        backup_dir = SPEC_GALAXY_DIR / "backups"
        Dir.mkdir_p(backup_dir)
        BackupTestHelper.write_config(backup_dir)

        stubs = BackupTestHelper.stub_env

        # Empty app dir — no files
        app_dir = SPEC_GALAXY_DIR / "app-support-empty"
        Dir.mkdir_p(app_dir)

        exit_code, stdout, _ =
          BackupTestHelper.run_backups(
            ["create", "--dry-run"],
            extra_env: stubs.merge({
              "GALAXY_APP_SUPPORT_DIR" => app_dir.to_s,
            }),
          )
        exit_code.should eq(0)
        stdout.should contain("skip: not found")
      end

      it "still shows disabled message" do
        backup_dir = SPEC_GALAXY_DIR / "backups"
        BackupTestHelper.write_config(
          backup_dir, enabled: false)

        exit_code, stdout, _ =
          BackupTestHelper.run_backups(
            ["create", "--dry-run"],
          )
        exit_code.should eq(0)
        stdout.should contain("Backups are disabled")
      end
    end
  end

  describe "list" do
    it "shows no backups message when dir empty" do
      backup_dir = SPEC_GALAXY_DIR / "backups-list"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["list"])
      exit_code.should eq(0)
      stdout.should contain("No backups found")
    end

    it "shows no backups when dir does not exist" do
      backup_dir = SPEC_GALAXY_DIR / "nonexistent-dir"
      BackupTestHelper.write_config(backup_dir)

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["list"])
      exit_code.should eq(0)
      stdout.should contain("No backups found")
    end

    it "lists backups grouped by date" do
      backup_dir = SPEC_GALAXY_DIR / "backups-list2"
      date_dir = backup_dir / "2026-04-04"
      Dir.mkdir_p(date_dir)

      # Create some fake backup files
      File.write(
        date_dir / "ledger-1.db", "x" * 1024,
      )
      File.write(
        date_dir / "galaxy-app-sessions.json", "{}",
      )

      BackupTestHelper.write_config(backup_dir)

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["list"])
      exit_code.should eq(0)
      stdout.should contain("2026-04-04")
      stdout.should contain("ledger-1.db")
      stdout.should contain(
        "galaxy-app-sessions.json",
      )
      stdout.should contain("2 files")
      stdout.should contain("retention:")
    end

    it "shows multiple date directories" do
      backup_dir = SPEC_GALAXY_DIR / "backups-list3"
      Dir.mkdir_p(backup_dir / "2026-04-03")
      Dir.mkdir_p(backup_dir / "2026-04-04")

      File.write(
        backup_dir / "2026-04-03" / "old.db",
        "old",
      )
      File.write(
        backup_dir / "2026-04-04" / "new.db",
        "new",
      )

      BackupTestHelper.write_config(backup_dir)

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["list"])
      exit_code.should eq(0)

      # Chronological order (oldest first)
      stdout.index("2026-04-03").not_nil!.should be < (
        stdout.index("2026-04-04").not_nil!
      )
    end
  end

  describe "prune" do
    it "invokes prune on all 5 sub-tools" do
      backup_dir = SPEC_GALAXY_DIR / "backups-prune"
      Dir.mkdir_p(backup_dir)
      BackupTestHelper.write_config(backup_dir)

      stubs = BackupTestHelper.stub_env

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(
          ["prune"],
          extra_env: stubs,
        )
      exit_code.should eq(0)

      BackupTestHelper.calls(stubs).each_value do |lines|
        lines.should eq(["backup --prune-only"])
      end

      stdout.should contain("✓ ledger: pruned")
      stdout.should contain("✓ artifacts: pruned")
      stdout.should contain("Prune complete")
    end

    it "removes stale date dirs with only json files, preserving recent ones" do
      backup_dir = SPEC_GALAXY_DIR / "backups-prune2"
      old_date = (Time.local - 10.days).to_s(
        "%Y-%m-%d",
      )
      old_dir = backup_dir / old_date
      today_dir = backup_dir / Time.local.to_s("%Y-%m-%d")

      # Only app data json — no .db files
      [old_dir, today_dir].each do |dir|
        Dir.mkdir_p(dir)
        File.write(
          dir / "galaxy-app-sessions.json", "{}",
        )
      end

      BackupTestHelper.write_config(
        backup_dir, retention_days: 3)

      exit_code, _, _ =
        BackupTestHelper.run_backups(
          ["prune"],
          extra_env: BackupTestHelper.stub_env,
        )
      exit_code.should eq(0)

      Dir.exists?(old_dir).should be_false
      Dir.exists?(today_dir).should be_true
    end

    it "shows disabled message when backups disabled" do
      backup_dir = SPEC_GALAXY_DIR / "backups"
      BackupTestHelper.write_config(
        backup_dir, enabled: false)

      exit_code, stdout, _ =
        BackupTestHelper.run_backups(["prune"])
      exit_code.should eq(0)
      stdout.should contain("Backups are disabled")
    end
  end

  # The ledger's hooks ask for this at every session start, so it has to be
  # cheap and idempotent within a day, and must retry a day left incomplete.
  describe "create --if-due" do
    it "tries again when a tool's backup is missing for today" do
      backup_dir = SPEC_GALAXY_DIR / "backups-if-due-#{Random.rand(100000)}"
      BackupTestHelper.write_config(backup_dir)
      today_dir = backup_dir / Time.local.to_s("%Y-%m-%d")
      Dir.mkdir_p(today_dir)
      %w[ledger artifacts timeline].each { |t| File.write(today_dir / "#{t}_3.db", "") }
      stubs = BackupTestHelper.stub_env

      exit_code, _, _ = BackupTestHelper.run_backups(
        ["create", "--if-due", "--session-id", "7"],
        extra_env: stubs,
      )
      exit_code.should eq(0)
      BackupTestHelper.calls(stubs).each_value do |lines|
        lines.should eq(["backup --session-id 7"])
      end
    end

    it "is due until today's folder holds every tool's backup" do
      today_dir = SPEC_GALAXY_DIR / "backups-due-#{Random.rand(100000)}" / Time.local.to_s("%Y-%m-%d")
      Galaxy::CLI.backed_up?(today_dir).should be_false

      Dir.mkdir_p(today_dir)
      %w[ledger artifacts timeline].each { |t| File.write(today_dir / "#{t}_3.db", "") }
      Galaxy::CLI.backed_up?(today_dir).should be_false

      File.write(today_dir / "agents_3.db", "")
      Galaxy::CLI.backed_up?(today_dir).should be_true
    end

    it "does nothing once every tool has a backup for today" do
      backup_dir = SPEC_GALAXY_DIR / "backups-if-due-#{Random.rand(100000)}"
      BackupTestHelper.write_config(backup_dir)
      today_dir = backup_dir / Time.local.to_s("%Y-%m-%d")
      Dir.mkdir_p(today_dir)
      %w[ledger artifacts timeline agents].each { |t| File.write(today_dir / "#{t}_3.db", "") }
      stubs = BackupTestHelper.stub_env

      exit_code, stdout, _ = BackupTestHelper.run_backups(
        ["create", "--if-due"],
        extra_env: stubs,
      )
      exit_code.should eq(0)
      stdout.should contain("Already backed up today")
      BackupTestHelper.calls(stubs).values.flatten.should be_empty
    end
  end
end
