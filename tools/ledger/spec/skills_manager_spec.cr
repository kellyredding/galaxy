require "./spec_helper"

describe GalaxyLedger::SkillsManager do
  # Tests use SPEC_CLAUDE_CONFIG_DIR and SPEC_GALAXY_DIR via env vars
  # set in spec_helper.cr. All paths resolve under the temp test directory.

  # Clean up skills artifacts before each test for isolation
  before_each do
    skills_dir = GalaxyLedger::SKILLS_DIR
    claude_skills_dir = GalaxyLedger::CLAUDE_SKILLS_DIR

    FileUtils.rm_rf(skills_dir.to_s) if Dir.exists?(skills_dir)
    FileUtils.rm_rf(claude_skills_dir.to_s) if Dir.exists?(claude_skills_dir)
  end

  describe ".install" do
    it "writes SKILL.md to the source directory" do
      result = GalaxyLedger::SkillsManager.install
      result.should be_true

      source_file = GalaxyLedger::SKILLS_DIR / "handoff" / "SKILL.md"
      File.exists?(source_file).should be_true

      content = File.read(source_file)
      content.should contain("disable-model-invocation: true")
      content.should contain("name: handoff")
    end

    it "creates symlink in Claude skills directory" do
      GalaxyLedger::SkillsManager.install

      symlink_path = GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff"
      File.symlink?(symlink_path).should be_true

      target = File.readlink(symlink_path.to_s)
      target.should contain("galaxy")
      target.should contain("skills/handoff")
    end

    it "is idempotent (run twice, same result)" do
      GalaxyLedger::SkillsManager.install
      result = GalaxyLedger::SkillsManager.install
      result.should be_true

      # Source file still exists with correct content
      source_file = GalaxyLedger::SKILLS_DIR / "handoff" / "SKILL.md"
      content = File.read(source_file)
      content.should contain("disable-model-invocation: true")

      # Symlink still valid
      symlink_path = GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff"
      File.symlink?(symlink_path).should be_true
    end

    it "skips if target exists and is not a Galaxy symlink" do
      # Create a non-Galaxy file at the symlink path
      Dir.mkdir_p(GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff")
      File.write(GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff" / "SKILL.md", "user content")

      result = GalaxyLedger::SkillsManager.install
      result.should be_true

      # Source was still written (Galaxy's copy)
      source_file = GalaxyLedger::SKILLS_DIR / "handoff" / "SKILL.md"
      File.exists?(source_file).should be_true

      # But the user's directory was NOT replaced with a symlink
      symlink_path = GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff"
      File.symlink?(symlink_path).should be_false

      # User's content preserved
      user_file = GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff" / "SKILL.md"
      File.read(user_file).should eq("user content")
    end

    it "replaces stale Galaxy symlinks" do
      # Create a symlink pointing to a stale galaxy path
      Dir.mkdir_p(GalaxyLedger::CLAUDE_SKILLS_DIR)
      stale_target = GalaxyLedger::SKILLS_DIR.parent / "old-galaxy" / "skills" / "handoff"
      File.symlink(stale_target.to_s, (GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff").to_s)

      result = GalaxyLedger::SkillsManager.install
      result.should be_true

      # Symlink should now point to the correct location
      symlink_path = GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff"
      target = File.readlink(symlink_path.to_s)
      target.should eq((GalaxyLedger::SKILLS_DIR / "handoff").to_s)
    end

    it "leaves another Galaxy tool's skill alone" do
      other_source = GalaxyLedger::SKILLS_DIR.parent.parent / "artifacts" / "skills" / "galaxy:artifact"
      Dir.mkdir_p(other_source)
      Dir.mkdir_p(GalaxyLedger::CLAUDE_SKILLS_DIR)
      other_symlink = GalaxyLedger::CLAUDE_SKILLS_DIR / "galaxy:artifact"
      File.symlink(other_source.to_s, other_symlink.to_s)

      GalaxyLedger::SkillsManager.install
      GalaxyLedger::SkillsManager.uninstall

      File.symlink?(other_symlink).should be_true
      Dir.exists?(other_source).should be_true

      File.delete(other_symlink)
      FileUtils.rm_rf(other_source.to_s)
    end
  end

  describe ".uninstall" do
    it "removes symlink and source directory" do
      GalaxyLedger::SkillsManager.install

      result = GalaxyLedger::SkillsManager.uninstall
      result.should be_true

      # Source directory removed
      Dir.exists?(GalaxyLedger::SKILLS_DIR / "handoff").should be_false

      # Symlink removed
      File.symlink?(GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff").should be_false
    end

    it "is idempotent (run on already-uninstalled, no error)" do
      result = GalaxyLedger::SkillsManager.uninstall
      result.should be_true
    end

    it "does not remove non-Galaxy symlinks" do
      # Create a non-Galaxy symlink
      Dir.mkdir_p(GalaxyLedger::CLAUDE_SKILLS_DIR)
      other = Path.new(Dir.tempdir) / "other-handoff-skill"
      Dir.mkdir_p(other)
      File.symlink(other.to_s, (GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff").to_s)

      GalaxyLedger::SkillsManager.uninstall

      # Non-Galaxy symlink should still exist
      File.symlink?(GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff").should be_true

      # Clean up
      File.delete(GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff")
      FileUtils.rm_rf(other.to_s)
    end
  end

  describe ".status" do
    it "reports not installed when nothing installed" do
      status = GalaxyLedger::SkillsManager.status
      status.installed.should be_false
      status.skills.size.should eq(5)
      status.skills.map(&.name).should contain("handoff")
      status.skills.map(&.name).should contain("spend")
      status.skills.map(&.name).should contain("galaxy:resume")
      status.skills.map(&.name).should contain(
        "galaxy:timeline-marker",
      )
      status.skills.map(&.name).should contain("galaxy:recall")
      status.skills.all?(&.installed).should be_false
    end

    it "reports installed after install" do
      GalaxyLedger::SkillsManager.install

      status = GalaxyLedger::SkillsManager.status
      status.installed.should be_true
      status.skills.first.installed.should be_true
    end

    it "reports not installed when source exists but symlink missing" do
      # Write source only (no symlink)
      source_dir = GalaxyLedger::SKILLS_DIR / "handoff"
      Dir.mkdir_p(source_dir)
      File.write(source_dir / "SKILL.md", "content")

      status = GalaxyLedger::SkillsManager.status
      status.installed.should be_false
      status.skills.first.installed.should be_false
    end

    it "reports not installed when symlink exists but source missing" do
      # Create symlink only (no source)
      Dir.mkdir_p(GalaxyLedger::CLAUDE_SKILLS_DIR)
      source_dir = GalaxyLedger::SKILLS_DIR / "handoff"
      Dir.mkdir_p(source_dir)
      File.symlink(source_dir.to_s, (GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff").to_s)
      # Now remove the source file (but leave dir so symlink target technically exists)
      FileUtils.rm_rf(source_dir.to_s)

      status = GalaxyLedger::SkillsManager.status
      status.installed.should be_false
    end

    it "returns correct paths" do
      status = GalaxyLedger::SkillsManager.status
      skill = status.skills.first

      skill.source_path.should eq(GalaxyLedger::SKILLS_DIR / "handoff")
      skill.symlink_path.should eq(GalaxyLedger::CLAUDE_SKILLS_DIR / "handoff")
    end
  end

  describe "handoff skill content" do
    it "reads the recent conversation as Step 3" do
      content = GalaxyLedger::SkillsManager::HANDOFF_SKILL
      content.should contain("## Step 3 — Read the Recent Conversation")
      content.should contain("    galaxy-timeline conversation --pid PID\n")
      content.should_not contain("galaxy-timeline list")
    end

    it "instructs agent to continue incomplete work" do
      content = GalaxyLedger::SkillsManager::HANDOFF_SKILL
      content.should contain("continue that work immediately")
    end

    it "includes Present the Summary as Step 4" do
      content = GalaxyLedger::SkillsManager::HANDOFF_SKILL
      content.should contain("Step 4")
      content.should contain("Present the Summary")
    end

    it "goes on to Step 3 with no Required Reading, and skips a gone file" do
      content = GalaxyLedger::SkillsManager::HANDOFF_SKILL
      content.should contain(
        "conventions, and constraints you are expected to follow. With\n" \
        "no such section, go on to Step 3.\n\n" \
        "If a listed file is gone when you open it, skip it. Don't look\n" \
        "for it or bring it back.\n\n")
      content.should contain(
        "- Guideline files restored (count + file paths, not full\n" \
        "  rules), and any that were gone\n")
    end
  end

  describe "galaxy:recall skill content" do
    it "searches saved turns, and points at no notes" do
      content = GalaxyLedger::SkillsManager::RECALL_SKILL
      content.should contain("galaxy-timeline list --pid PID")
      content.should contain("galaxy-timeline conversation --pid PID")
      content.should_not contain("galaxy-ledger search")
    end

    # The command as the skill gives it, over a stand-in galaxy-timeline's rows.
    it "finds an older match behind a row cut off mid-write" do
      command = GalaxyLedger::SkillsManager::RECALL_SKILL
        .match(/^```bash\n(galaxy-timeline list --pid PID --reverse .*?)^```$/m).not_nil![1]
        .sub("PID", "1").sub("KEYWORD", "deploy")
      whole = {"user_message" => "How do we deploy it?"}.to_json

      with_transcript_dir do |dir|
        # Newest first, as --reverse gives them.
        File.write(dir / "rows.json", {"events" => [
          {"id" => 2, "occurred_at" => "2026-02-02T10:00:00Z", "duration_identifier" => "turn--cut",
           "detail_data" => whole[0, whole.size - 5]},
          {"id" => 1, "occurred_at" => "2026-02-01T10:00:00Z", "duration_identifier" => "turn--older",
           "detail_data" => whole},
        ]}.to_json)
        File.write(dir / "galaxy-timeline", "#!/bin/dash\ncat '#{dir}/rows.json'\n")
        File.chmod(dir / "galaxy-timeline", 0o755)

        output = IO::Memory.new
        # dash reads no startup file, which could put an installed
        # galaxy-timeline ahead of the stand-in.
        Process.run("/bin/dash", ["-c", command],
          env: {"PATH" => "#{dir}:#{ENV["PATH"]}"},
          output: output, error: Process::Redirect::Inherit)

        output.to_s.lines.should eq(["2026-02-01T10:00:00Z  turn--older  ...How do we deploy it?..."])
      end
    end

    it "says list-files shows only the files touched most recently" do
      content = GalaxyLedger::SkillsManager::RECALL_SKILL
      content.should contain(
        "# The 50 files touched most recently; --limit N shows more\ngalaxy-ledger list-files --pid PID\n")
      content.should_not contain("Every file")
    end

    it "keeps its description short, with both trigger phrases" do
      content = GalaxyLedger::SkillsManager::RECALL_SKILL
      description = content.match(/^description: >-\n(.*?)\n---/m).not_nil![1].gsub(/\s*\n\s*/, " ")
      description.size.should be < 300
      description.should contain("what did we decide about X")
      description.should contain("when did I tell you Y")
    end
  end

  describe "spend skill" do
    it "is only run by the user" do
      GalaxyLedger::SkillsManager::SPEND_SKILL.should contain("disable-model-invocation: true")
    end

    it "requires mandatory verbatim CLI output in a code block" do
      content = GalaxyLedger::SkillsManager::SPEND_SKILL
      content.should contain("MANDATORY")
      content.should contain("code block")
      content.should contain("Do NOT summarize")
    end
  end

  describe "galaxy:resume skill" do
    it "writes SKILL.md to the source directory" do
      GalaxyLedger::SkillsManager.install

      source_file = GalaxyLedger::SKILLS_DIR / "galaxy:resume" / "SKILL.md"
      File.exists?(source_file).should be_true

      content = File.read(source_file)
      content.should contain("name: galaxy:resume")
      content.should contain("disable-model-invocation: true")
    end

    it "creates symlink in Claude skills directory" do
      GalaxyLedger::SkillsManager.install

      symlink_path = GalaxyLedger::CLAUDE_SKILLS_DIR / "galaxy:resume"
      File.symlink?(symlink_path).should be_true

      target = File.readlink(symlink_path.to_s)
      target.should contain("galaxy")
      target.should contain("skills/galaxy:resume")
    end

    it "includes CWD restore as Step 1" do
      content = GalaxyLedger::SkillsManager::RESUME_SKILL
      content.should contain("Step 1")
      content.should contain("Restore Working Directory")
      content.should contain("`cd`")
      content.should contain("Working directory")
    end

    it "includes brief check-in as Step 2" do
      content = GalaxyLedger::SkillsManager::RESUME_SKILL
      content.should contain("Step 2")
      content.should contain("Brief Check-In")
      content.should contain("Do NOT re-read guideline files")
    end

    it "is lighter than full handoff" do
      content = GalaxyLedger::SkillsManager::RESUME_SKILL
      content.should contain("lighter than")
      content.should contain("conversation history is intact")
    end
  end
end
