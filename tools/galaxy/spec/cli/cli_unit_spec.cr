require "../spec_helper"

# Unit tests for CLI module internals
# Tests logic without running the full binary

describe Galaxy::CLI do
  describe ".open_session" do
    # Note: We can't easily test open_session directly without mocking Process.run
    # The integration specs test the actual URL scheme invocation behavior
    # Here we test the URL construction logic indirectly through constants

    it "uses the correct URL scheme constant" do
      Galaxy::URL_SCHEME.should eq("galaxy")
    end

    it "has a valid app bundle ID" do
      Galaxy::APP_BUNDLE_ID.should eq("com.kellyredding.galaxy")
    end
  end

  describe "VERSION" do
    it "has a valid semver format" do
      Galaxy::VERSION.should match(/^\d+\.\d+\.\d+$/)
    end

    it "is the version in shard.yml" do
      shard = File.read(File.join(__DIR__, "../../shard.yml"))
      Galaxy::VERSION.should eq(shard.match!(/^version: *"?([\d.]+)"?\s*$/m)[1])
    end

    it "is the suite's version in the repository's VERSION" do
      Galaxy::VERSION.should eq(File.read(File.join(__DIR__, "../../../../VERSION")).strip)
    end
  end

  describe "GALAXY_DIR" do
    it "respects env var override" do
      # spec_helper sets GALAXY_DIR to a temp directory
      Galaxy::GALAXY_DIR.to_s.should eq(
        SPEC_GALAXY_DIR.to_s,
      )
    end
  end

  describe "CLAUDE_PERSONA_DIR" do
    it "respects env var override" do
      # spec_helper sets CLAUDE_PERSONA_DIR to spec/fixtures
      Galaxy::CLAUDE_PERSONA_DIR.to_s.should eq(SPEC_FIXTURES.to_s)
    end
  end

  describe "PERSONAS_DIR" do
    it "is a subdirectory of CLAUDE_PERSONA_DIR" do
      Galaxy::PERSONAS_DIR.to_s.should eq((SPEC_FIXTURES / "personas").to_s)
    end
  end

  describe ".persona_file_exists?" do
    it "returns true when persona TOML exists" do
      # Uses SPEC_FIXTURES/personas/test-basic.toml
      Galaxy::CLI.persona_file_exists?("test-basic").should be_true
    end

    it "returns false when persona TOML does not exist" do
      Galaxy::CLI.persona_file_exists?("nonexistent").should be_false
    end

    it "returns false for empty string" do
      Galaxy::CLI.persona_file_exists?("").should be_false
    end
  end

  describe ".build_session_url" do
    it "constructs vanilla session URL" do
      url = Galaxy::CLI.build_session_url("/tmp/test")
      url.should eq("galaxy://new-session?path=/tmp/test")
    end

    it "encodes path with special characters" do
      url = Galaxy::CLI.build_session_url("/Users/foo/My Projects")
      url.should contain("path=/Users/foo/My%20Projects")
    end

    it "constructs persona session URL" do
      url = Galaxy::CLI.build_session_url("/tmp/test", persona: "dev")
      url.should eq("galaxy://new-session?path=/tmp/test&persona=dev")
    end

    it "includes vibe param when set" do
      url = Galaxy::CLI.build_session_url("/tmp/test", persona: "dev", vibe: true)
      url.should eq("galaxy://new-session?path=/tmp/test&persona=dev&vibe=true")
    end

    it "omits vibe param when false" do
      url = Galaxy::CLI.build_session_url("/tmp/test", persona: "dev", vibe: false)
      url.should_not contain("vibe")
    end

    it "includes resume param when set" do
      url = Galaxy::CLI.build_session_url("/tmp/test", persona: "dev", resume: "abc-123")
      url.should eq("galaxy://new-session?path=/tmp/test&persona=dev&resume=abc-123")
    end

    it "constructs vanilla resume URL without persona" do
      url = Galaxy::CLI.build_session_url("/tmp/test", resume: "abc-123")
      url.should eq("galaxy://new-session?path=/tmp/test&resume=abc-123")
      url.should_not contain("persona")
    end

    it "constructs full URL with all params" do
      url = Galaxy::CLI.build_session_url("/tmp/test", persona: "dev", vibe: true, resume: "abc-123")
      url.should eq("galaxy://new-session?path=/tmp/test&persona=dev&vibe=true&resume=abc-123")
    end
  end

  # A child that exits is held to its code by cli_spec's delegation examples.
  describe ".exit_code_for" do
    it "returns 128 + the signal number for a child killed by a signal" do
      status = Process.run("/bin/dash", args: ["-c", "kill -TERM $$"])
      Galaxy::CLI.exit_code_for(status).should eq(128 + Signal::TERM.value)
    end
  end

  describe ".find_claude_persona_path" do
    it "returns a path when claude-persona is installed" do
      with_scratch_home do |home|
        installed = home / ".local" / "bin" / "claude-persona"
        Dir.mkdir_p(installed.parent)
        write_script(installed, "exit 0", shell: "/bin/dash")

        Galaxy::CLI.find_claude_persona_path.should eq(installed.to_s)
      end
    end

    it "asks `which` for one on PATH when HOME holds none" do
      pending!("one in /usr/local/bin is found first") if File.exists?("/usr/local/bin/claude-persona")
      found = nil

      run_here({"PATH" => "#{persona_home}/.local/bin:/usr/bin:/bin"}) do
        found = Galaxy::CLI.find_claude_persona_path
      end

      found.should eq("#{persona_home}/.local/bin/claude-persona")
    end
  end

  describe ".command_exists?" do
    it "returns true for commands that exist" do
      Galaxy::CLI.command_exists?("bash").should be_true
    end

    it "returns false for commands that don't exist" do
      Galaxy::CLI.command_exists?("nonexistent-command-abc123").should be_false
    end
  end

  describe "GALAXY_COMMANDS" do
    it "includes Galaxy's own commands" do
      Galaxy::CLI::GALAXY_COMMANDS.should contain("help")
      Galaxy::CLI::GALAXY_COMMANDS.should contain("version")
      Galaxy::CLI::GALAXY_COMMANDS.should contain("update")
      Galaxy::CLI::GALAXY_COMMANDS.should contain("config")
      Galaxy::CLI::GALAXY_COMMANDS.should contain("backups")
    end
  end

  describe "CONFIG_FILE" do
    it "is under GALAXY_DIR" do
      Galaxy::CONFIG_FILE.to_s.should start_with(
        Galaxy::GALAXY_DIR.to_s,
      )
    end

    it "ends with config.json" do
      Galaxy::CONFIG_FILE.to_s.should end_with(
        "config.json",
      )
    end
  end

  describe "BACKUP_TOOLS" do
    it "contains all 4 sub-tool entries" do
      Galaxy::BACKUP_TOOLS.size.should eq(4)
    end

    it "includes ledger, artifacts, timeline, agents" do
      names = Galaxy::BACKUP_TOOLS.map(&.[0])
      names.should contain("ledger")
      names.should contain("artifacts")
      names.should contain("timeline")
      names.should contain("agents")
      names.should_not contain("snapshots")
    end

    it "has bin paths under GALAXY_DIR" do
      Galaxy::BACKUP_TOOLS.each do |_, bin|
        bin.to_s.should start_with(
          Galaxy::GALAXY_DIR.to_s,
        )
      end
    end
  end

  describe "APP_SUPPORT_DIR" do
    # Commands run inside the spec process back up whatever is there, so this
    # also holds them to the specs' own folder.
    it "respects env var override" do
      Galaxy::APP_SUPPORT_DIR.should eq(SPEC_APP_SUPPORT)
    end
  end

  describe "APP_DATA_FILES" do
    it "contains the 4 expected files" do
      Galaxy::APP_DATA_FILES.size.should eq(4)
      Galaxy::APP_DATA_FILES.should contain(
        "sessions.json",
      )
      Galaxy::APP_DATA_FILES.should contain(
        "settings.json",
      )
      Galaxy::APP_DATA_FILES.should contain(
        "window-state.json",
      )
      Galaxy::APP_DATA_FILES.should contain(
        "viewed-artifact-files.json",
      )
    end
  end
end
