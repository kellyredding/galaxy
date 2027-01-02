require "./spec_helper"

private alias ClaudeVersion = GalaxyLedger::ClaudeVersion

private FOLDER = SPEC_CLAUDE_CONFIG_DIR / "claudes"

# A `claude` of its own in the folder `name`, running `script`.
private def stand_in(name : String, script : String) : String
  path = FOLDER / name / "claude"
  Dir.mkdir_p(path.parent)
  write_stand_in(path, "#{script}\n")
  path.to_s
end

private def saying(version : String) : String
  stand_in(version, "echo '#{version} (Claude Code)'")
end

# A `claude` to be found and never started: a file of its own, as `installed`
# takes links to one file for one claude.
private def unstarted(name : String, mode : Int32 = 0o755) : String
  path = FOLDER / name / "claude"
  Dir.mkdir_p(path.parent)
  File.write(path, "")
  File.chmod(path, mode)
  path.to_s
end

private def without_named_claude(&)
  named = ENV.delete("GALAXY_CLAUDE_BIN")
  yield
ensure
  ENV["GALAXY_CLAUDE_BIN"] = named
end

describe GalaxyLedger::ClaudeVersion do
  after_each { FileUtils.rm_rf(FOLDER.to_s) }

  describe ".hook_args?" do
    it "is for 2.1.139 and later, compared as numbers" do
      ["2.1.139 (Claude Code)\n", "2.1.140", "2.1.1000", "2.2.0", "10.0.0"].each do |answer|
        {answer, ClaudeVersion.hook_args?(answer)}.should eq({answer, true})
      end
    end

    it "is not for a version that's too old" do
      ["2.1.138 (Claude Code)\n", "2.1.99", "2.0.200", "1.9.999", "2.1.139-beta.1"].each do |answer|
        {answer, ClaudeVersion.hook_args?(answer)}.should eq({answer, false})
      end
    end

    it "is not for an answer it can't read" do
      [
        nil, "", "\n", "Claude Code", "2.1", "v2.1.200", "2.1.200.build4", "2.1.99999999999999999999",
        "claude: updating\n2.1.200 (Claude Code)",
      ].each do |answer|
        {answer, ClaudeVersion.hook_args?(answer)}.should eq({answer, false})
      end
    end
  end

  describe ".takes_hook_args?" do
    it "is false when there is no Claude Code" do
      ClaudeVersion.takes_hook_args?([] of String).should be_false
      ClaudeVersion.takes_hook_args?([(FOLDER / "missing").to_s]).should be_false
    end

    it "asks every one found, and one that's too old is enough to say no" do
      recent, old = saying("2.1.139"), saying("2.1.138")

      ClaudeVersion.takes_hook_args?([recent]).should be_true
      ClaudeVersion.takes_hook_args?([recent, old]).should be_false
      ClaudeVersion.takes_hook_args?([old, recent]).should be_false
    end

    it "is false for one that answers and goes, leaving a child that holds its output" do
      pids = FOLDER / "pids"
      # A minute, in case it is stopped before it can write the child's pid.
      left = stand_in("left", "echo 2.1.200\n/bin/sleep 60 &\necho $! >> '#{pids}'")

      # The limit has to pass after it has gone, however slow the laptop.
      limit = 250.milliseconds
      until File.exists?(pids)
        ClaudeVersion.takes_hook_args?([left], limit: limit).should be_false
        limit *= 2
      end
    ensure
      File.each_line(pids) { |pid| Process.signal(Signal::KILL, pid.to_i64) } if pids && File.exists?(pids)
    end
  end

  describe ".answer" do
    it "asks for the version, and nothing else" do
      ClaudeVersion.answer(stand_in("echo", "echo \"$# $*\"")).should eq("1 --version\n")
    end

    it "is nil for one that fails, whatever it printed" do
      ClaudeVersion.answer(stand_in("fails", "echo 2.1.200; exit 1")).should be_nil
    end

    it "stops one that never answers" do
      # `exec`, so the process it stops is the one that's waiting.
      stuck = stand_in("stuck", "exec /bin/sleep 600")
      ClaudeVersion.answer(stuck, limit: 200.milliseconds).should be_nil
    end
  end

  describe ".installed" do
    it "gives each one once, in the order of the folders, skipping what can't be run" do
      first, second = unstarted("2.1.200"), unstarted("2.1.100")
      linked = FOLDER / "linked"
      Dir.mkdir_p(linked)
      File.symlink(first, linked / "claude")
      Dir.mkdir_p(FOLDER / "a-folder" / "claude")
      unstarted("not-executable", mode: 0o644)
      folders = ["2.1.200", "linked", "a-folder", "not-executable", "missing", "2.1.100"]

      without_named_claude do
        ClaudeVersion.installed(folders.map { |name| (FOLDER / name).to_s }).should eq([first, second])
      end
    end

    it "takes nothing from a folder PATH gives by a relative name" do
      unstarted("2.1.200")

      without_named_claude do
        Dir.cd(FOLDER / "2.1.200") { ClaudeVersion.installed(["", "."]).should be_empty }
      end
    end

    it "looks on PATH" do
      found = unstarted("2.1.200")
      path = ENV["PATH"]
      ENV["PATH"] = "#{path}:#{File.dirname(found)}"

      without_named_claude { ClaudeVersion.installed.should contain(found) }
    ensure
      ENV["PATH"] = path
    end
  end
end
