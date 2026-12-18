require "../spec_helper"

private def remove_floor_database
  db_path = GalaxyLedger::Database.database_path.to_s
  ["", "-wal", "-shm"].each do |suffix|
    File.delete("#{db_path}#{suffix}") if File.exists?("#{db_path}#{suffix}")
  end
end

# A whole current database, wound back to an older version.
private def floor_database_stamped(version : String)
  remove_floor_database
  GalaxyLedger::Database.create_schema
  DB.open(GalaxyLedger::Database.connection_uri) do |db|
    GalaxyLedger::Migrations.set_database_version(db, version)
  end
end

private def floor_stored_version : String?
  DB.open(GalaxyLedger::Database.connection_uri) do |db|
    GalaxyLedger::Migrations.stored_version(db)
  end
end

describe "the migration floor" do
  before_each { remove_floor_database }
  after_each { remove_floor_database }

  describe "a database" do
    it "refuses one older than the floor, and leaves it as it was" do
      floor_database_stamped("0.4.1")

      expect_raises(GalaxyLedger::Migrations::TooOldError, /at version 0\.4\.1, older than 0\.5\.0.*move it aside/) do
        GalaxyLedger::Database.open { }
      end

      floor_stored_version.should eq("0.4.1")
    end

    it "refuses an unstamped one with tables, which reads as 0.0.1" do
      DB.open(GalaxyLedger::Database.connection_uri) do |db|
        db.exec("CREATE TABLE ledger_sessions (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)")
      end

      expect_raises(GalaxyLedger::Migrations::TooOldError, /at version 0\.0\.1/) do
        GalaxyLedger::Database.open { }
      end
    end

    it "creates a new one at the current version" do
      File.exists?(GalaxyLedger::Database.database_path).should be_false

      GalaxyLedger::Database.open { }

      floor_stored_version.should eq(GalaxyLedger::VERSION)
    end

    it "still migrates one from 0.5.1 to the current version" do
      floor_database_stamped("0.5.1")

      GalaxyLedger::Database.open { }

      floor_stored_version.should eq(GalaxyLedger::VERSION)
    end

    it "says so once from the CLI, even where the open's failure is swallowed" do
      floor_database_stamped("0.4.1")

      result = run_binary(["spend", "--json"])

      result[:error].scan("older than 0.5.0").size.should eq(1)
      result[:error].should contain("[galaxy-ledger] Error: The ledger database at #{GalaxyLedger::Database.database_path}")
      result[:error].should_not contain("Unhandled exception")
    end
  end

  describe "a config" do
    it "refuses one older than the floor" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json["_schema_version"] = JSON::Any.new("0.4.1")

      expect_raises(GalaxyLedger::Migrations::TooOldError, /ledger config .* at version 0\.4\.1, older than 0\.5\.0/) do
        GalaxyLedger::Migrations.migrate_config(JSON::Any.new(json))
      end
    end

    it "loads the defaults in place of one older than the floor, leaving the file alone" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json["_schema_version"] = JSON::Any.new("0.4.1")
      json["thresholds"] = JSON.parse(%({"warning":60,"critical":90}))
      File.write(GalaxyLedger::CONFIG_FILE, json.to_json)
      written = File.read(GalaxyLedger::CONFIG_FILE)

      config = GalaxyLedger::Config.load

      config.thresholds.warning.should eq(70)
      File.read(GalaxyLedger::CONFIG_FILE).should eq(written)
    end
  end
end
