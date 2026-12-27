require "../spec_helper"

describe GalaxyLedger::Config do
  describe ".default" do
    it "creates a config with default values" do
      config = GalaxyLedger::Config.default

      config.version.should eq(GalaxyLedger::VERSION)
      config.thresholds.warning.should eq(70)
      config.thresholds.critical.should eq(85)
      config.warnings.at_warning_threshold.should eq(true)
      config.warnings.at_critical_threshold.should eq(true)
      config.storage.postgres_enabled.should eq(false)
      config.storage.postgres_host_port.should eq(5433)
      config.storage.embeddings_enabled.should eq(false)
      config.storage.openai_api_key_env_var.should eq("GALAXY_OPENAI_API_KEY")
    end

    it "looks for guides in agent-guidelines" do
      GalaxyLedger::Config.default.guidelines.folders.should eq(["agent-guidelines"])
    end
  end

  describe ".load" do
    it "gives a file without the guidelines key the default, keeping its other settings" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json.delete("guidelines")
      json["_schema_version"] = JSON::Any.new("0.10.0")
      json["thresholds"] = JSON.parse(%({"warning":60,"critical":90}))
      File.write(GalaxyLedger::CONFIG_FILE, json.to_json)

      config = GalaxyLedger::Config.load
      config.thresholds.warning.should eq(60)
      config.guidelines.folders.should eq(["agent-guidelines"])

      saved = JSON.parse(File.read(GalaxyLedger::CONFIG_FILE))
      saved["guidelines"]["folders"].as_a.map(&.as_s).should eq(["agent-guidelines"])
    end

    it "gives an empty guidelines section the default folder, keeping its other settings" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json["thresholds"] = JSON.parse(%({"warning":60,"critical":90}))
      json["guidelines"] = JSON.parse("{}")
      File.write(GalaxyLedger::CONFIG_FILE, json.to_json)

      config = GalaxyLedger::Config.load
      config.guidelines.folders.should eq(["agent-guidelines"])
      config.thresholds.warning.should eq(60)
      config.thresholds.critical.should eq(90)
    end

    it "gives all defaults when the folders are a string, not a list" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json["thresholds"] = JSON.parse(%({"warning":60,"critical":90}))
      json["guidelines"] = JSON.parse(%({"folders":"team-rules"}))
      File.write(GalaxyLedger::CONFIG_FILE, json.to_json)

      config = GalaxyLedger::Config.load
      config.thresholds.warning.should eq(70)
      config.guidelines.folders.should eq(["agent-guidelines"])
    end

    it "creates default config when file doesn't exist" do
      # Clean up any existing config
      FileUtils.rm_rf(GalaxyLedger::CONFIG_DIR.to_s)

      config = GalaxyLedger::Config.load
      config.thresholds.warning.should eq(70)

      # Should have created the file
      File.exists?(GalaxyLedger::CONFIG_FILE).should eq(true)
    end

    it "loads a file that still has the notes settings, and drops them" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json["_schema_version"] = JSON::Any.new("0.8.0")
      json["thresholds"] = JSON.parse(%({"warning":60,"critical":90}))
      json["extraction"] = JSON.parse(%({"enabled":true,"on_stop":true,"on_guideline_read":true}))
      json["restoration"] = JSON.parse(%({"max_essential_tokens":2000,"tier1_limits":{"high_importance_decisions":10},"tier2_limits":{"learnings":5,"medium_importance_decisions":5}}))
      File.write(GalaxyLedger::CONFIG_FILE, json.to_json)

      config = GalaxyLedger::Config.load
      config.thresholds.warning.should eq(60)
      config.thresholds.critical.should eq(90)

      saved = JSON.parse(File.read(GalaxyLedger::CONFIG_FILE))
      saved["extraction"]?.should be_nil
      saved["restoration"]?.should be_nil
      saved["thresholds"]["warning"].as_i.should eq(60)
    end

    it "loads a file that still has the suggested_name setting" do
      json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
      json["thresholds"] = JSON.parse(%({"warning":60,"critical":90}))
      json["suggested_name"] = JSON.parse(%({"enabled":false}))
      File.write(GalaxyLedger::CONFIG_FILE, json.to_json)

      # Defaults would mean the file failed to parse.
      config = GalaxyLedger::Config.load
      config.thresholds.warning.should eq(60)
      config.thresholds.critical.should eq(90)
    end
  end

  describe "#set and #get" do
    it "sets and gets threshold values" do
      config = GalaxyLedger::Config.default
      config.set("thresholds.warning", "75")
      config.get("thresholds.warning").should eq("75")
    end

    it "sets and gets warnings values" do
      config = GalaxyLedger::Config.default
      config.set("warnings.at_warning_threshold", "false")
      config.get("warnings.at_warning_threshold").should eq("false")
    end

    it "sets and gets storage values" do
      config = GalaxyLedger::Config.default
      config.set("storage.postgres_enabled", "true")
      config.get("storage.postgres_enabled").should eq("true")

      config.set("storage.postgres_host_port", "5434")
      config.get("storage.postgres_host_port").should eq("5434")

      config.set("storage.openai_api_key_env_var", "MY_KEY")
      config.get("storage.openai_api_key_env_var").should eq("MY_KEY")
    end

    it "sets and gets the guideline folders as a comma-separated list" do
      config = GalaxyLedger::Config.default
      config.set("guidelines.folders", " team-rules , agent-guidelines,, ")

      config.guidelines.folders.should eq(["team-rules", "agent-guidelines"])
      config.get("guidelines.folders").should eq("team-rules,agent-guidelines")
    end

    it "sets an empty list of guideline folders from a blank value" do
      config = GalaxyLedger::Config.default
      config.set("guidelines.folders", "")

      config.guidelines.folders.should be_empty
      config.get("guidelines.folders").should eq("")
    end

    it "no longer knows the notes settings" do
      config = GalaxyLedger::Config.default
      expect_raises(Exception, /Unknown setting/) do
        config.set("extraction.enabled", "true")
      end
      expect_raises(Exception, /Unknown setting/) do
        config.get("restoration.max_essential_tokens")
      end
    end

    it "no longer knows the suggested_name setting" do
      config = GalaxyLedger::Config.default
      expect_raises(Exception, /Unknown setting/) do
        config.set("suggested_name.enabled", "true")
      end
      expect_raises(Exception, /Unknown setting/) do
        config.get("suggested_name.enabled")
      end
    end

    it "validates threshold range" do
      config = GalaxyLedger::Config.default
      expect_raises(Exception, /between 0 and 100/) do
        config.set("thresholds.warning", "150")
      end
    end

    it "raises for unknown keys" do
      config = GalaxyLedger::Config.default
      expect_raises(Exception, /Unknown setting/) do
        config.set("nonexistent", "value")
      end
    end
  end

  describe "#save" do
    it "writes through a symlinked settings file, leaving the link in place" do
      target = GalaxyLedger::CONFIG_DIR / "linked-config.json"
      link = GalaxyLedger::CONFIG_FILE.to_s
      File.write(target, GalaxyLedger::Config.default.to_pretty_json)
      File.delete(link) if File.exists?(link)
      File.symlink(target.to_s, link)

      begin
        config = GalaxyLedger::Config.default
        config.set("thresholds.warning", "60")
        config.save

        File.symlink?(link).should be_true
        JSON.parse(File.read(target))["thresholds"]["warning"].as_i.should eq(60)
      ensure
        File.delete(link)
        File.delete(target)
      end
    end
  end

  describe "#to_pretty_json" do
    it "produces valid JSON" do
      config = GalaxyLedger::Config.default
      json = config.to_pretty_json

      # Should be valid JSON that can be parsed back
      parsed = GalaxyLedger::Config.from_json(json)
      parsed.thresholds.warning.should eq(70)
    end
  end
end
