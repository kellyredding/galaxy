require "../spec_helper"

describe "CLI backup command", tags: "integration" do
  describe "--list" do
    it "shows no backups message when backup dir does not exist" do
      result = run_binary(["backup", "--list"])

      result[:status].should eq(0)
      result[:output].should contain("No backups found")
    end

    it "shows each backup's time in the Mac's own time zone, not UTC" do
      backup_dir = Path.new(Dir.tempdir) / "galaxy-timeline-list-tz-#{Random.rand(100000)}"
      begin
        File.write(SPEC_GALAXY_DIR / "config.json", {
          "_schema_version" => "0.0.1",
          "backups"         => {"enabled" => true, "retention_days" => 3, "path" => backup_dir.to_s},
        }.to_json)
        Dir.mkdir_p(backup_dir / "2026-12-01")
        file = backup_dir / "2026-12-01" / "timeline_1.db"
        File.write(file, "")
        made = Time.utc(2026, 12, 1, 19, 45)
        File.utime(made, made, file)

        result = run_binary(["backup", "--list"], extra_env: {"TZ" => "America/Chicago"})

        result[:status].should eq(0)
        result[:output].should contain("1:45 pm")
        result[:output].should_not contain("7:45 pm")
      ensure
        FileUtils.rm_rf(backup_dir.to_s)
      end
    end
  end

  describe "create and prune" do
    it "creates a backup when backups are enabled" do
      backup_dir = Path.new(Dir.tempdir) / "galaxy-timeline-backup-cli-#{Random.rand(100000)}"
      begin
        # Enable backups with custom path in shared Galaxy config
        shared_config = {
          "_schema_version" => "0.0.1",
          "backups"         => {
            "enabled"        => true,
            "retention_days" => 3,
            "path"           => backup_dir.to_s,
          },
        }.to_json
        File.write(SPEC_GALAXY_DIR / "config.json", shared_config)

        # Record an event so the DB has data
        run_binary([
          "record", "--ledger-session-id", "1",
          "--event-type", "session:started",
          "--source", "test",
        ])

        result = run_binary(["backup", "--session-id", "1"])

        result[:status].should eq(0)
        result[:output].should contain("Backup created")
      ensure
        FileUtils.rm_rf(backup_dir.to_s)
      end
    end

    it "shows disabled message when backups are disabled" do
      result = run_binary(["backup", "--session-id", "1"])

      result[:status].should eq(0)
      result[:output].should contain("Backups are disabled")
    end
  end

  describe "--prune-only" do
    it "prunes old backup directories" do
      backup_dir = Path.new(Dir.tempdir) / "galaxy-timeline-prune-cli-#{Random.rand(100000)}"
      begin
        Dir.mkdir_p(backup_dir)

        # Create old directory (10 days ago)
        old_date = (Time.local - 10.days).to_s("%Y-%m-%d")
        old_dir = backup_dir / old_date
        Dir.mkdir_p(old_dir)
        File.write(old_dir / "timeline_1.db", "fake backup")

        # Configure custom backup path in shared Galaxy config
        shared_config = {
          "_schema_version" => "0.0.1",
          "backups"         => {
            "enabled"        => true,
            "retention_days" => 3,
            "path"           => backup_dir.to_s,
          },
        }.to_json
        File.write(SPEC_GALAXY_DIR / "config.json", shared_config)

        result = run_binary(["backup", "--prune-only"])

        result[:status].should eq(0)
        result[:output].should contain("Pruned 1 old backup directory")
      ensure
        FileUtils.rm_rf(backup_dir.to_s)
      end
    end

    it "shows nothing to prune message when empty" do
      backup_dir = Path.new(Dir.tempdir) / "galaxy-timeline-prune-empty-cli-#{Random.rand(100000)}"
      begin
        Dir.mkdir_p(backup_dir)

        shared_config = {
          "_schema_version" => "0.0.1",
          "backups"         => {
            "enabled"        => true,
            "retention_days" => 3,
            "path"           => backup_dir.to_s,
          },
        }.to_json
        File.write(SPEC_GALAXY_DIR / "config.json", shared_config)

        result = run_binary(["backup", "--prune-only"])

        result[:status].should eq(0)
        result[:output].should contain("No backups to prune")
      ensure
        FileUtils.rm_rf(backup_dir.to_s)
      end
    end
  end

  describe "help" do
    it "shows backup help with galaxy config references" do
      result = run_binary(["backup", "--help"])

      result[:status].should eq(0)
      result[:output].should contain("backup")
      result[:output].should contain("CONFIGURATION")
      result[:output].should contain("galaxy config")
      result[:output].should contain("galaxy config set")
    end
  end
end
