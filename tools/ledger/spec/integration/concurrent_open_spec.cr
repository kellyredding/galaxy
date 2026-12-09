require "../spec_helper"

private CURRENT_TABLES = %w(
  ledger_artifacts
  ledger_session_daily_usages
  ledger_session_files
  ledger_session_identifiers
  ledger_session_pids
  ledger_sessions
  schema_info
)

private OPENERS = 8
private ROUNDS  = 4

describe "CLI Integration: openers racing on a new database" do
  it "leave it whole and current, and the next session start works" do
    ENV.delete("GALAXY_LEDGER_SKIP_CLI")

    ROUNDS.times do |round|
      dir = SPEC_CLAUDE_CONFIG_DIR / "concurrent-open-#{round}"
      Dir.mkdir_p(dir)
      env = binary_env.merge({"GALAXY_LEDGER_DATABASE_PATH" => (dir / "ledger.db").to_s})

      begin
        openers = Array.new(OPENERS) do |i|
          Process.new(
            BINARY_PATH.to_s,
            args: ["resolve-session", "--session", "race-#{round}-#{i}"],
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
            env: env,
          )
        end
        openers.each(&.wait)

        DB.open("sqlite3://#{dir / "ledger.db"}") do |db|
          db.query_one("SELECT value FROM schema_info WHERE key = 'version'", as: String)
            .should eq(GalaxyLedger::VERSION)
          tables = [] of String
          db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") do |rs|
            rs.each { tables << rs.read(String) }
          end
          tables.should eq(CURRENT_TABLES)
        end

        result = run_binary(
          ["on-startup"],
          stdin: {"session_id" => "after-race-#{round}"}.to_json,
          extra_env: {"GALAXY_LEDGER_DATABASE_PATH" => (dir / "ledger.db").to_s},
        )
        JSON.parse(result[:output])["systemMessage"].as_s.should contain("Ledger active")
      ensure
        FileUtils.rm_rf(dir.to_s)
      end
    end
  end
end
