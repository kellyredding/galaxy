require "../spec_helper"

# Helper to create a session with a registered PID for CLI tests.
# Returns the ledger_session_id (Int64).
def create_session_with_pid(pid : Int64) : Int64
  session_id = "snap-cli-#{Random.rand(100000)}"
  GalaxyLedger::Database.create_session(session_id, claude_pid: pid)
end

private HOOK_COMMANDS = %w(
  on-startup
  on-resume
  on-fork
  on-clear
  on-compact
  on-stop
  on-stop-failure
  on-idle
  on-session-end
  on-post-tool-use
  on-user-prompt-submit
  on-message-display
  on-subagent-start
  on-subagent-stop
  on-permission-request
)

# What --help says beyond its first line, for the commands checked for it.
private HOOK_HELP_SECTIONS = {
  "on-startup" => ["SessionStart", "INPUT", "OUTPUT", "HOOK CONFIGURATION"],
  "on-stop"    => ["Stop hook", "INPUT", "OUTPUT", "HOOK CONFIGURATION"],
  "on-clear"   => ["SessionStart", "INPUT", "OUTPUT", "HOOK CONFIGURATION"],
  "on-compact" => ["SessionStart", "INPUT", "OUTPUT", "HOOK CONFIGURATION"],
  "on-resume"  => ["SessionStart", "INPUT", "OUTPUT", "HOOK CONFIGURATION"],
}

# Yields the path of a ledger an earlier version left, holding one session.
private def with_older_ledger(&)
  dir = SPEC_CLAUDE_CONFIG_DIR / "older-ledger-#{Random.rand(1_000_000)}"
  Dir.mkdir_p(dir)
  path = (dir / "ledger.db").to_s

  DB.open("sqlite3://#{path}?journal_mode=wal") do |db|
    GalaxyLedger::Database.write_transaction(db) do |cnn|
      GalaxyLedger::Database.create_schema(cnn)
    end
    db.exec("INSERT INTO ledger_sessions (current_session_identifier) VALUES ('kept')")
    GalaxyLedger::Migrations.set_database_version(db, "0.5.1")
  end

  begin
    yield path
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end

private def ledger_version(path : String) : String?
  DB.open("sqlite3://#{path}") do |db|
    GalaxyLedger::Migrations.stored_version(db)
  end
end

private def run_here_hook(stdin : String)
  run_here(["on-post-tool-use"], stdin: stdin)
end

private def run_binary_hook(stdin : String)
  run_binary(["on-post-tool-use"], stdin: stdin)
end

private def run_through_cli_hook(stdin : String)
  run_here(["on-post-tool-use"], stdin: stdin, through_cli: true)
end

private def run_on_ledger(
  args : Array(String),
  path : String,
  skip_hooks : String = "",
  here : Bool = false,
)
  env = {
    "GALAXY_LEDGER_DATABASE_PATH" => path,
    "GALAXY_SKIP_HOOKS"           => skip_hooks,
  }
  here ? run_here(args, extra_env: env, through_cli: true) : run_binary(args, extra_env: env)
end

describe "CLI Integration" do
  # Specs that call code directly rely on it saying what the program says.
  describe "a command or hook run in the spec process" do
    it "prints what the program prints, and leaves the environment as it was" do
      ENV["CLAUDE_CLI_SESSION_ID"] = "left-as-it-was"
      ["--help", "--version"].each do |flag|
        run_here([flag]).should eq(run_binary([flag]))
      end
      ENV["CLAUDE_CLI_SESSION_ID"].should eq("left-as-it-was")
    ensure
      ENV.delete("CLAUDE_CLI_SESSION_ID")
    end

    it "gives a hook its stdin and records what the program records" do
      facts = [->run_here_hook(String), ->run_binary_hook(String), ->run_through_cli_hook(String)].map do |run|
        session_id = "here-#{Random.rand(1_000_000)}"
        ledger_session_id = GalaxyLedger::Database.create_session(session_id)
        flush_wal
        run.call({"session_id" => session_id, "tool_name" => "Read", "tool_input" => {"file_path" => "/work/user/a.cr"}}.to_json)
        files = GalaxyLedger::Database.session_files(ledger_session_id).map { |f| {f.file_path, f.file_type, f.is_read} }
        # The parent a hook sees is these specs, whichever way it ran.
        pids = GalaxyLedger::Database.session_pids(ledger_session_id)
        # Or the second run would resolve to it by that pid.
        GalaxyLedger::Database.delete_session(session_id)
        {files, pids}
      end

      facts[0][0].size.should eq(1)
      facts[0][1].should eq([Process.pid.to_i64])
      facts[0].should eq(facts[1])
      facts[2].should eq(facts[1])
    end

    it "refuses a hook it has no direct call for" do
      expect_raises(Exception, "no direct call") { run_here(["on-nothing"]) }
    end
  end

  describe "version subcommand" do
    it "outputs version" do
      result = run_binary(["version"])
      result[:output].should contain(GalaxyLedger::VERSION)
      result[:status].should eq(0)
    end
  end

  describe "--version flag" do
    it "outputs version" do
      result = run_here(["--version"])
      result[:output].should contain(GalaxyLedger::VERSION)
      result[:status].should eq(0)
    end
  end

  describe "help subcommand" do
    it "outputs usage information" do
      result = run_here(["help"])
      result[:output].should contain("galaxy-ledger")
      result[:output].should contain("Commands:")
      result[:status].should eq(0)
    end
  end

  describe "--help flag" do
    it "outputs usage information, listing the commands and hook commands" do
      result = run_here(["--help"])
      result[:status].should eq(0)
      output = result[:output]
      output.should contain("galaxy-ledger")

      output.should contain("list-files")
      output.should contain("prune")
      output.should contain("config")
      output.should_not contain("list-entries")

      output.should contain("Hook Commands")
      %w(on-startup on-resume on-clear on-compact on-stop).each { |command| output.should contain(command) }

      output.should contain("--help")
      output.should contain("detailed command usage")
    end
  end

  describe "no arguments" do
    it "shows help when no arguments provided" do
      result = run_here([] of String)
      result[:output].should contain("galaxy-ledger")
      result[:output].should contain("Commands:")
      result[:status].should eq(0)
    end
  end

  describe "unknown command" do
    it "outputs error and exits non-zero" do
      result = run_binary(["unknown"])
      result[:error].should contain("Unknown command")
      result[:status].should_not eq(0)
    end
  end

  describe "config subcommand" do
    describe "config (no args)" do
      it "outputs current config as JSON" do
        result = run_here(["config"])
        result[:output].should contain("version")
        result[:output].should contain("thresholds")
        result[:output].should contain("warnings")
        result[:status].should eq(0)
      end
    end

    describe "config path" do
      it "outputs config file path" do
        result = run_here(["config", "path"])
        result[:output].should contain("config.json")
        result[:status].should eq(0)
      end
    end

    describe "config help" do
      it "outputs configuration documentation" do
        result = run_here(["config", "help"])
        result[:output].should contain("AVAILABLE SETTINGS")
        result[:output].should contain("thresholds")
        result[:output].should contain("warnings")
        result[:status].should eq(0)
      end

      it "documents the guideline folders setting" do
        output = run_here(["config", "help"])[:output]
        help = output.gsub(/\s+/, " ")

        help.should contain("guidelines.folders")
        help.should contain("Comma-separated list")
        help.should contain("(default: agent-guidelines)")
        help.should contain("files opened from then on")
      end
    end

    describe "config set KEY VALUE" do
      it "round-trips the guideline folders" do
        result = run_binary(["config", "set", "guidelines.folders", "team-rules, agent-guidelines"])
        result[:status].should eq(0)

        result = run_here(["config", "get", "guidelines.folders"])
        result[:output].strip.should eq("team-rules,agent-guidelines")
      end

      it "updates config" do
        result = run_here(["config", "set", "thresholds.warning", "75"])
        result[:output].should contain("Set thresholds.warning")
        result[:status].should eq(0)

        # Verify it was set
        result = run_here(["config", "get", "thresholds.warning"])
        result[:output].strip.should eq("75")
      end

      it "handles nested keys" do
        result = run_here(["config", "set", "storage.postgres_enabled", "true"])
        result[:status].should eq(0)

        result = run_here(["config", "get", "storage.postgres_enabled"])
        result[:output].strip.should eq("true")
      end

      it "outputs error for invalid value" do
        result = run_binary(["config", "set", "thresholds.warning", "invalid"])
        result[:error].should contain("must be integer")
        result[:status].should_not eq(0)
      end
    end

    describe "config get KEY" do
      it "outputs value for valid key" do
        result = run_here(["config", "get", "thresholds.warning"])
        result[:status].should eq(0)
        result[:output].should_not be_empty
      end

      it "outputs error for invalid key" do
        result = run_binary(["config", "get", "nonexistent"])
        result[:error].should contain("Unknown")
        result[:status].should_not eq(0)
      end
    end

    describe "config reset" do
      it "resets config to defaults" do
        # First change something
        run_here(["config", "set", "thresholds.warning", "80"])

        # Reset
        result = run_here(["config", "reset"])
        result[:output].should contain("reset to defaults")
        result[:status].should eq(0)

        # Verify it's back to default
        result = run_here(["config", "get", "thresholds.warning"])
        result[:output].strip.should eq("70")
      end
    end
  end

  describe "on-startup subcommand" do
    it "includes ledger awareness information" do
      hook_input = {"session_id" => "cli-startup-aware-#{rand(100000)}"}.to_json
      result = run_here(["on-startup"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      context = output["hookSpecificOutput"]["additionalContext"].as_s
      context.should contain("The Galaxy Ledger saves this session's messages")
      context.should contain("galaxy:recall")
    end
  end

  describe "the notes commands" do
    it "are gone" do
      %w(search list-entries add extract-user extract-assistant).each do |command|
        result = run_binary([command, "--help"])
        result[:error].should contain("Unknown command '#{command}'")
        result[:status].should_not eq(0)
      end
    end
  end

  describe "help flag coverage for all commands" do
    describe "config --help" do
      it "shows help with --help flag" do
        result = run_here(["config", "--help"])
        result[:status].should eq(0)
        result[:output].should contain("USAGE")
        result[:output].should contain("AVAILABLE SETTINGS")
      end

      it "shows help with -h flag" do
        result = run_here(["config", "-h"])
        result[:status].should eq(0)
        result[:output].should contain("USAGE")
      end

      it "shows subcommand help for config set --help" do
        result = run_here(["config", "set", "--help"])
        result[:status].should eq(0)
        result[:output].should contain("config set")
        result[:output].should contain("KEY")
        result[:output].should contain("VALUE")
      end

      it "shows subcommand help for config get --help" do
        result = run_here(["config", "get", "--help"])
        result[:status].should eq(0)
        result[:output].should contain("config get")
        result[:output].should contain("KEY")
      end

      it "shows subcommand help for config reset --help" do
        result = run_here(["config", "reset", "--help"])
        result[:status].should eq(0)
        result[:output].should contain("config reset")
      end

      it "shows subcommand help for config path --help" do
        result = run_here(["config", "path", "--help"])
        result[:status].should eq(0)
        result[:output].should contain("config path")
      end
    end
  end

  # -h meets an older ledger with hooks not skipped, so that a flag not taken as
  # help upgrades it; --help meets none, skipped.
  describe "help on the hook commands" do
    HOOK_COMMANDS.each do |command|
      it "prints #{command}'s help for -h and leaves an older ledger as it was" do
        with_older_ledger do |path|
          before = File.read(path)

          result = run_on_ledger([command, "-h"], path, here: true)

          result[:status].should eq(0)
          result[:output].should start_with("galaxy-ledger #{command} - ")
          ledger_version(path).should eq("0.5.1")
          (File.read(path) == before).should be_true
        end
      end

      it "prints #{command}'s help for --help with GALAXY_SKIP_HOOKS set, creating no ledger" do
        dir = SPEC_CLAUDE_CONFIG_DIR / "no-ledger-#{Random.rand(1_000_000)}"

        result = run_on_ledger([command, "--help"], (dir / "ledger.db").to_s, skip_hooks: "1", here: true)

        result[:status].should eq(0)
        result[:output].should start_with("galaxy-ledger #{command} - ")
        HOOK_HELP_SECTIONS[command]?.try(&.each { |words| result[:output].should contain(words) })
        Dir.exists?(dir).should be_false
      end
    end

    it "prints a hook command's help as a program too, for either flag" do
      with_older_ledger do |path|
        before = File.read(path)

        result = run_on_ledger(["on-stop", "-h"], path)

        result[:status].should eq(0)
        result[:output].should start_with("galaxy-ledger on-stop - ")
        (File.read(path) == before).should be_true
      end

      dir = SPEC_CLAUDE_CONFIG_DIR / "no-ledger-#{Random.rand(1_000_000)}"
      result = run_on_ledger(["on-stop", "--help"], (dir / "ledger.db").to_s, skip_hooks: "1")

      result[:status].should eq(0)
      result[:output].should start_with("galaxy-ledger on-stop - ")
      Dir.exists?(dir).should be_false
    end

    it "still skips a hook under GALAXY_SKIP_HOOKS without opening the ledger" do
      with_older_ledger do |path|
        before = File.read(path)

        HOOK_COMMANDS.each do |command|
          result = run_on_ledger([command], path, skip_hooks: "1", here: true)

          result[:status].should eq(0)
          result[:output].should be_empty
        end

        result = run_on_ledger(["on-stop"], path, skip_hooks: "1")
        result[:status].should eq(0)
        result[:output].should be_empty
        (File.read(path) == before).should be_true
      end
    end

    it "still takes any other arguments as a hook run, which opens the ledger" do
      [[] of String, ["help"], ["extra", "--help"]].each do |args|
        with_older_ledger do |path|
          # One of them as a program.
          result = run_on_ledger(["on-post-tool-use"] + args, path, here: args != ["help"])

          result[:output].should_not contain("USAGE:")
          ledger_version(path).should eq(GalaxyLedger::VERSION)
        end
      end
    end
  end

  describe "list-files subcommand" do
    before_each do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)
    end

    it "lists session files with operation flags" do
      session_id = "list-files-test-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/src/app.cr", :edit)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/src/app.cr", :read)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/README.md", :read)

      result = run_binary(["list-files", "--session", session_id])
      result[:status].should eq(0)
      result[:output].should contain("Session files for session ##{ledger_session_id}")
      result[:output].should contain("edited")
      result[:output].should contain("read")
      result[:output].should contain("app.cr")
      result[:output].should contain("README.md")

      GalaxyLedger::Database.delete_session(session_id)
    end

    it "lists a stored implementation_plan record with its type" do
      session_id = "list-files-plan-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)
      path = "/work/user/plans/feature.md"

      GalaxyLedger::Database.upsert_session_file(
        ledger_session_id, path, :read, file_type: "implementation_plan")
      # A later access, typed as the path reads now, keeps the stored type
      GalaxyLedger::Database.upsert_session_file(
        ledger_session_id, path, :edit, file_type: "doc")

      result = run_here(["list-files", "--session", session_id])
      result[:status].should eq(0)
      result[:output].should contain("#{path} [implementation_plan]")

      result = run_here(["list-files", "--json", "--session", session_id])
      result[:status].should eq(0)
      files = JSON.parse(result[:output])["files"].as_a
      files.map(&.["file_type"].as_s).should eq(["implementation_plan"])

      GalaxyLedger::Database.delete_session(session_id)
    end

    it "shows search patterns for searched files" do
      session_id = "list-files-search-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      GalaxyLedger::Database.upsert_session_file(
        ledger_session_id, "/work/user/src/", :search,
        search_pattern: "session_marker"
      )

      result = run_here(["list-files", "--session", session_id])
      result[:status].should eq(0)
      result[:output].should contain("searched")
      result[:output].should contain("session_marker")

      GalaxyLedger::Database.delete_session(session_id)
    end

    it "shows empty message when no files found" do
      session_id = "list-files-empty-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      result = run_here(["list-files", "--session", session_id])
      result[:status].should eq(0)
      result[:output].should contain("No session files found")

      GalaxyLedger::Database.delete_session(session_id)
    end

    it "requires --session, --pid, or --ledger-session-id flag" do
      result = run_binary(["list-files"])
      result[:error].should contain("--session, --pid, or --ledger-session-id is required")
      result[:status].should_not eq(0)
    end

    it "respects --limit flag" do
      session_id = "list-files-limit-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      5.times do |i|
        GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/file#{i}.rb", :read)
      end

      result = run_here(["list-files", "--session", session_id, "--limit", "2"])
      result[:status].should eq(0)
      result[:output].should contain("showing 2 of 5")

      GalaxyLedger::Database.delete_session(session_id)
    end

    it "shows the 50 touched most recently by default, as many as the handoff says" do
      session_id = "list-files-default-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)
      55.times do |i|
        GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/file-#{100 + i}.rb", :read)
      end
      # One second apart, the higher number the later
      GalaxyLedger::Database.open do |db|
        db.exec("UPDATE ledger_session_files SET last_seen_at = '2026-01-01 00:00:' || substr(file_path, -5, 2)")
      end

      result = run_here(["list-files", "--session", session_id])
      result[:status].should eq(0)
      result[:output].should start_with(
        "Session files for session ##{ledger_session_id} (showing 50 of 55):\n\n" \
        "  [read]  /work/user/file-154.rb\n" \
        "              (1 access, last: 2026-01-01 00:00:54)\n")
      result[:output].should contain("file-105.rb")
      result[:output].should_not contain("file-104.rb")

      handoff = GalaxyLedger::Hooks::HandoffText.new(
        claude_pid: 99_i64, cwd: nil, git_branch: nil,
        files: GalaxyLedger::Database.session_files(ledger_session_id),
        artifacts: [] of JSON::Any, driven: false,
      ).to_s
      said = handoff.match!(/The (\d+) touched most recently/)[1]
      result[:output].should contain("(showing #{said} of 55)")

      result = run_here(["list-files", "--json", "--session", session_id])
      JSON.parse(result[:output])["files"].as_a.size.should eq(55)

      GalaxyLedger::Database.delete_session(session_id)
    end

    it "shows help with --help flag" do
      result = run_here(["list-files", "--help"])
      result[:status].should eq(0)
      result[:output].should contain("USAGE")
      result[:output].should contain("--session SESSION_ID")
      result[:output].should contain("Maximum files to show (default: 50, all with --json)")
    end

    it "shows help with -h flag" do
      result = run_here(["list-files", "-h"])
      result[:status].should eq(0)
      result[:output].should contain("USAGE")
    end
  end

  describe "update-session-metrics subcommand" do
    before_each do
      db_path = GalaxyLedger::Database.database_path
      File.delete(db_path) if File.exists?(db_path)
    end

    it "updates session metrics from stdin JSON" do
      session_id = "metrics-test-#{Random.rand(100000)}"

      # Create the session record first
      GalaxyLedger::Database.create_session(session_id)

      metrics_json = {
        "session_id" => session_id,
        "timestamp"  => 1234567890,
        "context"    => {
          "percentage"  => 45.2,
          "tokens_used" => 50000,
          "tokens_max"  => 200000,
        },
        "cost" => {
          "usd" => 0.15,
        },
        "model" => {
          "id"           => "claude-opus-4-6",
          "display_name" => "Claude Opus 4.6",
        },
      }.to_json

      result = run_binary(
        ["update-session-metrics", "--session", session_id],
        stdin: metrics_json,
      )
      result[:status].should eq(0)

      # Verify metrics were persisted
      session = GalaxyLedger::Database.get_session(session_id)
      session.should_not be_nil
      if s = session
        s.context_percentage.should eq(45.2)
        s.tokens_used.should eq(50000)
        s.tokens_max.should eq(200000)
        s.cost_usd.should eq(0.15)
        s.model_id.should eq("claude-opus-4-6")
        s.model_display_name.should eq("Claude Opus 4.6")
      end
    end

    it "updates cwd, project_dir, and git_branch from stdin JSON" do
      session_id = "metrics-branch-#{Random.rand(100000)}"

      # Create the session record first
      GalaxyLedger::Database.create_session(session_id)

      metrics_json = {
        "session_id" => session_id,
        "cwd"        => "/work/user/project/subdir",
        "git_branch" => "kr/feature-01",
        "workspace"  => {
          "project_dir" => "/work/user/project",
        },
        "context" => {
          "percentage" => 30.0,
        },
      }.to_json

      result = run_here(
        ["update-session-metrics", "--session", session_id],
        stdin: metrics_json,
      )
      result[:status].should eq(0)

      # Verify cwd, project_dir, and git_branch were persisted
      session = GalaxyLedger::Database.get_session(session_id)
      session.should_not be_nil
      if s = session
        s.cwd.should eq("/work/user/project/subdir")
        s.project_dir.should eq("/work/user/project")
        s.git_branch.should eq("kr/feature-01")
        s.context_percentage.should eq(30.0)
      end
    end

    it "forgets git_branch when stdin JSON names a cwd and a null branch" do
      session_id = "metrics-no-repo-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(session_id,
        cwd: "/work/user/project",
        git_branch: "main",
      )

      result = run_here(
        ["update-session-metrics", "--session", session_id],
        stdin: {"session_id" => session_id, "cwd" => "/work/user/notes", "git_branch" => nil}.to_json,
      )
      result[:status].should eq(0)

      s = GalaxyLedger::Database.get_session(session_id).not_nil!
      s.cwd.should eq("/work/user/notes")
      s.git_branch.should be_nil
    end

    it "exits non-zero when --session or --pid is missing" do
      metrics_json = {"context" => {"percentage" => 10.0}}.to_json
      result = run_binary(["update-session-metrics"], stdin: metrics_json)
      result[:status].should_not eq(0)
      result[:error].should contain("--session or --pid is required")
    end

    it "exits non-zero when no JSON provided on stdin" do
      session_id = "metrics-empty-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(session_id)

      result = run_binary(["update-session-metrics", "--session", session_id])
      result[:status].should_not eq(0)
      result[:error].should contain("no JSON provided")
    end

    it "shows help with --help flag" do
      result = run_here(["update-session-metrics", "--help"])
      result[:status].should eq(0)
      result[:output].should contain("update-session-metrics")
      result[:output].should contain("--session SESSION_ID")
      result[:output].should contain("ContextStatus")
      result[:output].split.join(" ").should contain(
        "An update that names a cwd and no git_branch clears the branch, and one that names neither keeps it.")
    end

    it "shows help with -h flag" do
      result = run_here(["update-session-metrics", "-h"])
      result[:status].should eq(0)
      result[:output].should contain("update-session-metrics")
    end
  end

  describe "backup subcommand" do
    # Use the test data dir for backup isolation
    backup_dir = SPEC_DATA_DIR / "backups"

    before_each do
      FileUtils.rm_rf(backup_dir) if Dir.exists?(backup_dir)
      # Ensure shared Galaxy config has backups enabled pointing to test dir
      shared_config = {
        "_schema_version" => "0.0.1",
        "backups"         => {
          "enabled"        => true,
          "retention_days" => 3,
          "path"           => backup_dir.to_s,
        },
      }
      File.write(SPEC_GALAXY_DIR / "config.json", shared_config.to_json)
    end

    it "shows help with --help" do
      result = run_here(["backup", "--help"])
      result[:status].should eq(0)
      result[:output].should contain("galaxy-ledger backup")
      result[:output].should contain("--list")
      result[:output].should contain("--prune-only")
      result[:output].should contain("--session-id")
    end

    it "creates a backup file" do
      result = run_binary(["backup"])
      result[:status].should eq(0)
      result[:output].should contain("Backup created")

      # Verify backup file exists in today's directory
      today = Time.local.to_s("%Y-%m-%d")
      today_dir = backup_dir / today
      Dir.exists?(today_dir).should be_true

      # Should have at least one .db file
      db_files = Dir.children(today_dir).select(&.ends_with?(".db"))
      db_files.size.should be >= 1
    end

    it "uses provided session ID in filename" do
      result = run_here(["backup", "--session-id", "42"])
      result[:status].should eq(0)

      today = Time.local.to_s("%Y-%m-%d")
      File.exists?(backup_dir / today / "ledger_42.db").should be_true
    end

    it "lists backups" do
      # Create a backup first
      run_here(["backup", "--session-id", "99"])

      result = run_here(["backup", "--list"])
      result[:status].should eq(0)
      result[:output].should contain("Backups in")
      result[:output].should contain("ledger_99.db")
      result[:output].should contain("Total:")
    end

    it "shows empty state when no backups exist" do
      result = run_here(["backup", "--list"])
      result[:status].should eq(0)
      result[:output].should contain("No backups found")
    end

    it "prunes without creating a backup" do
      result = run_here(["backup", "--prune-only"])
      result[:status].should eq(0)
      result[:output].should contain("No backups to prune")
    end

    it "reports disabled state" do
      # Write shared Galaxy config with backups disabled
      shared_config = {
        "_schema_version" => "0.0.1",
        "backups"         => {
          "enabled"        => false,
          "retention_days" => 3,
          "path"           => backup_dir.to_s,
        },
      }
      File.write(SPEC_GALAXY_DIR / "config.json", shared_config.to_json)

      result = run_here(["backup"])
      result[:status].should eq(0)
      result[:output].should contain("disabled")
    end
  end

  describe "list-files --json" do
    it "outputs valid JSON with files array" do
      session_id = "json-files-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/src/app.cr", :edit)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/src/app.cr", :read)
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/README.md", :read)

      result = run_here(["list-files", "--json", "--session", session_id])
      result[:status].should eq(0)

      parsed = JSON.parse(result[:output])
      files = parsed["files"].as_a
      files.size.should eq(2)

      app_file = files.find { |f| f["file_path"].as_s.includes?("app.cr") }
      app_file.should_not be_nil
      if af = app_file
        af["id"].as_i64.should be > 0
        af["file_path"].as_s.should eq("/work/user/src/app.cr")
        af["is_read"].as_bool.should be_true
        af["is_edited"].as_bool.should be_true
        af["is_written"].as_bool.should be_false
        af["is_searched"].as_bool.should be_false
        af["access_count"].as_i64.should be >= 2
      end
    end

    it "outputs empty files array when no data" do
      session_id = "json-files-empty-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(session_id)

      result = run_here(["list-files", "--json", "--session", session_id])
      result[:status].should eq(0)

      parsed = JSON.parse(result[:output])
      parsed["files"].as_a.size.should eq(0)
    end

    it "fetches all files without limit when --json is used" do
      session_id = "json-files-nolimit-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      60.times do |i|
        GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/file#{i}.rb", :read)
      end

      result = run_here(["list-files", "--json", "--session", session_id])
      result[:status].should eq(0)

      files = JSON.parse(result[:output])["files"].as_a
      files.size.should eq(60)
    end

    it "lists a file only an agent opened, with no field saying so" do
      session_id = "json-files-agent-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      GalaxyLedger::Database.upsert_session_file(
        ledger_session_id, "/work/user/src/app.cr", :read, by_session: false)

      result = run_here(["list-files", "--json", "--session", session_id])

      files = JSON.parse(result[:output])["files"].as_a
      files.size.should eq(1)
      files[0].as_h.keys.should eq(%w[
        id file_path search_pattern is_read is_edited is_written is_searched
        first_seen_at last_seen_at access_count file_type
      ])
    end

    it "includes search_pattern for searched files" do
      session_id = "json-files-search-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      GalaxyLedger::Database.upsert_session_file(
        ledger_session_id, "/work/user/src/", :search,
        search_pattern: "session_marker"
      )

      result = run_here(["list-files", "--json", "--session", session_id])
      result[:status].should eq(0)

      f = JSON.parse(result[:output])["files"].as_a[0]
      f["is_searched"].as_bool.should be_true
      f["search_pattern"].as_s.should eq("session_marker")
    end
  end

  describe "list-files --ledger-session-id" do
    it "resolves session by internal DB ID" do
      session_id = "lsid-files-#{Random.rand(100000)}"
      ledger_session_id = GalaxyLedger::Database.create_session(session_id)

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/test.rb", :read)

      result = run_here(["list-files", "--json", "--ledger-session-id", ledger_session_id.to_s])
      result[:status].should eq(0)

      files = JSON.parse(result[:output])["files"].as_a
      files.size.should eq(1)
      files[0]["file_path"].as_s.should eq("/work/user/test.rb")
    end
  end
end
