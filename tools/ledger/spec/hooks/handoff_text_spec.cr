require "../spec_helper"

private alias HandoffText = GalaxyLedger::Hooks::HandoffText

private def handoff_session : Int64
  GalaxyLedger::Database.create_session("handoff-text-#{Random.rand(1_000_000)}")
end

private def artifacts(count : Int32, title = "Report") : Array(JSON::Any)
  (1..count).map do |n|
    JSON.parse({number: n, artifact_type: "markdown", title: "#{title} #{n}", file_size: 10}.to_json)
  end
end

private def handoff(session : Int64, artifacts = [] of JSON::Any, driven = false) : String
  HandoffText.new(
    claude_pid: 99_i64,
    cwd: "#{Path.home}/projects/my-app",
    git_branch: "main",
    files: GalaxyLedger::Database.session_files(session),
    artifacts: artifacts,
    driven: driven,
  ).to_s
end

private def prose(*path : String) : String
  File.read(Path[__DIR__].parent.parent.join(*path)).gsub(/\s+/, " ")
end

private def guideline(session : Int64, name : String)
  GalaxyLedger::Database.upsert_session_file(
    session, "/work/user/agent-guidelines/#{name}.md", :read, file_type: "guideline")
end

private def agents_guideline(session : Int64, name : String)
  GalaxyLedger::Database.upsert_session_file(
    session, "/work/user/agent-guidelines/#{name}.md", :read,
    file_type: "guideline", by_session: false,
  )
end

# Yields a folder holding kept/agent-guidelines, and agent-guidelines linked
# to it.
private def with_guide_folders(&)
  root = File.tempname("galaxy-guides", "")
  Dir.mkdir_p(File.join(root, "kept", "agent-guidelines"))
  File.symlink(File.join(root, "kept", "agent-guidelines"), File.join(root, "agent-guidelines"))
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

private def open_guide(session : Int64, path : String, second = 0)
  GalaxyLedger::Database.upsert_session_file(session, path, :read, file_type: "guideline")
  GalaxyLedger::Database.open do |db|
    db.exec(
      "UPDATE ledger_session_files SET last_seen_at = ? " \
      "WHERE ledger_session_id = ? AND file_path = ?",
      "2026-01-01 00:00:0#{second}", session, path)
  end
end

private def required_guides(session : Int64) : Array(String)
  required = handoff(session).split("### Recent Conversation").first
  required.scan(/- `([^`]+)`/).map(&.[1])
end

describe GalaxyLedger::Hooks::HandoffText do
  it "lists once a guide opened through a linked folder and by its real path, by the path used last" do
    with_guide_folders do |root|
      linked = File.join(root, "agent-guidelines", "style.md")
      real = File.join(root, "kept", "agent-guidelines", "style.md")
      File.write(real, "")

      [{linked, real}, {real, linked}].each do |earlier, later|
        session = handoff_session
        open_guide(session, earlier, second: 1)
        open_guide(session, later, second: 2)

        required_guides(session).should eq([later])
      end
    end
  end

  it "lists both of two different guides with the same file name, sorted by path" do
    with_guide_folders do |root|
      Dir.mkdir_p(File.join(root, "other", "agent-guidelines"))
      first = File.join(root, "kept", "agent-guidelines", "style.md")
      second = File.join(root, "other", "agent-guidelines", "style.md")
      File.write(first, "")
      File.write(second, "")
      session = handoff_session
      open_guide(session, first, second: 1)
      open_guide(session, second, second: 2)

      required_guides(session).should eq([first, second])
    end
  end

  it "still lists a guide that no longer exists, by each path it was opened by" do
    with_guide_folders do |root|
      linked = File.join(root, "agent-guidelines", "style.md")
      real = File.join(root, "kept", "agent-guidelines", "style.md")
      File.write(real, "")
      session = handoff_session
      open_guide(session, linked)
      open_guide(session, real)
      File.delete(real)

      required_guides(session).should eq([linked, real])
    end
  end

  it "still lists a guide that is a broken link" do
    with_guide_folders do |root|
      broken = File.join(root, "agent-guidelines", "style.md")
      File.symlink(File.join(root, "gone.md"), broken)
      session = handoff_session
      open_guide(session, broken)

      required_guides(session).should eq([broken])
    end
  end

  it "still lists a guide in a folder it has no permission to look into" do
    with_guide_folders do |root|
      folder = File.join(root, "kept", "agent-guidelines")
      linked = File.join(root, "agent-guidelines", "style.md")
      real = File.join(folder, "style.md")
      File.write(real, "")
      session = handoff_session
      open_guide(session, linked)
      open_guide(session, real)

      File.chmod(folder, 0o000)
      begin
        required_guides(session).should eq([linked, real])
      ensure
        File.chmod(folder, 0o755)
      end
    end
  end

  it "leaves the ledger and the manifest with both paths to a guide it lists once" do
    with_guide_folders do |root|
      linked = File.join(root, "agent-guidelines", "style.md")
      real = File.join(root, "kept", "agent-guidelines", "style.md")
      File.write(real, "")
      session = handoff_session
      open_guide(session, linked, second: 1)
      open_guide(session, real, second: 2)

      text = handoff(session)

      text.should contain("### Session File Manifest (0 edited or written, 2 read)")
      text.should contain("**Read:**\n- `#{real}`\n- `#{linked}`\n")
      GalaxyLedger::Database.session_files(session).map(&.file_path).should eq([real, linked])
    end
  end

  it "puts Required Reading, then the conversation command, ahead of everything else" do
    session = handoff_session
    guideline(session, "style")
    GalaxyLedger::Database.upsert_session_file(session, "/work/user/app.cr", :edit)

    text = handoff(session, artifacts(2))

    places = [
      "## Session Context Handoff", "**Ledger PID**: `99`", "### Required Reading",
      "galaxy-timeline conversation --pid 99",
      "### Session Artifacts (2 saved)", "### Session File Manifest (1 edited or written, 1 read)",
      "### Before Your Next Response",
    ].map { |part| text.index!(part) }
    places.should eq(places.sort)
  end

  it "offers artifact capture and lists artifacts when not driven" do
    session = handoff_session
    GalaxyLedger::Database.upsert_session_file(session, "/work/user/app.cr", :edit)

    text = handoff(session, artifacts(2))

    text.should contain("### Session Artifacts (2 saved)")
    text.should contain("### Artifact Capture")
    text.should contain("galaxy-artifacts save --pid 99")
  end

  it "leaves out artifacts and artifact capture when driven, keeping the rest" do
    session = handoff_session
    guideline(session, "style")
    GalaxyLedger::Database.upsert_session_file(session, "/work/user/app.cr", :edit)

    text = handoff(session, artifacts(2), driven: true)

    text.should_not contain("Artifact")
    text.should_not contain("galaxy-artifacts")
    text.should contain("### Required Reading")
    text.should contain("galaxy-timeline conversation --pid 99")
    text.should contain("### Session File Manifest (1 edited or written, 1 read)")
    text.should contain("invoke the `galaxy:recall` skill.")
  end

  it "has no notes section" do
    text = handoff(handoff_session)

    text.should_not contain("Key Decisions")
    text.should_not contain("Recent Learnings")
  end

  it "shows the newest of each list, its total, and how to see the rest" do
    session = handoff_session
    25.times { |i| GalaxyLedger::Database.upsert_session_file(session, "/work/user/plans/#{i}.md", :read, file_type: "implementation_plan") }

    text = handoff(session, artifacts(25))

    text.should contain("- #25 Report 25 (markdown)\n")
    text.should contain("- #16 Report 16 (markdown)\n")
    text.should_not contain("#15 Report 15")
    text.should contain("15 more: `galaxy-artifacts list --pid 99`")
    text.should contain("### Implementation Plans (25)")
    text.should contain("15 more: `galaxy-ledger list-files --pid 99` (`--limit N` past 50)\n")
  end

  it "says the manifest's command shows only the files touched most recently" do
    session = handoff_session
    GalaxyLedger::Database.upsert_session_file(session, "/work/user/app.cr", :edit)

    text = handoff(session)

    text.should contain("\nThe 50 touched most recently: `galaxy-ledger list-files --pid 99` (`--limit N` shows more)\n")
    text.should_not contain("All of them")
  end

  it "reads as written, from the first line to the last" do
    session = handoff_session
    guideline(session, "style")
    GalaxyLedger::Database.upsert_session_file(
      session, "/work/user/plans/next.md", :edit, file_type: "implementation_plan")

    handoff(session, artifacts(2)).should eq(<<-'TEXT')
      ## Session Context Handoff

      **Ledger PID**: `99`
      **Working directory**: `~/projects/my-app`
      **Git branch**: `main`

      Your context was just reset. The user will carry on as if it never
      happened, and expects you to have full awareness of what was said,
      decided and done in this session.

      ### Required Reading

      You MUST re-read every file below using the Read tool before
      responding. Summaries and memory are not substitutes for reading
      the source files — they contain rules, conventions, and constraints
      you are expected to follow exactly.

      - `/work/user/agent-guidelines/style.md`

      ### Recent Conversation

      You MUST run this before responding. It prints the latest messages
      to this session, word for word, and your last replies in full:

          galaxy-timeline conversation --pid 99

      ### Implementation Plans (1)

      - `/work/user/plans/next.md`

      ### Session Artifacts (2 saved)

      - #2 Report 2 (markdown)
      - #1 Report 1 (markdown)
      Read one: `galaxy-artifacts view --pid 99 NUMBER`

      ### Session File Manifest (1 edited or written, 1 read)

      **Edited/Written:**
      - `/work/user/plans/next.md`
      **Read:**
      - `/work/user/agent-guidelines/style.md`
      The 50 touched most recently: `galaxy-ledger list-files --pid 99` (`--limit N` shows more)

      ### Before Your Next Response

      1. **Re-read all guideline files** in Required Reading above — this is not optional
      2. **Read the recent conversation** with the command above
      3. **Check recent code changes**: `git diff` and `git log --oneline -20`

      For anything else from this session, invoke the `galaxy:recall` skill.

      ### Artifact Capture

      Files the Write tool makes are captured automatically. A document made
      with Bash needs saving. Do this silently:

          galaxy-artifacts save --pid 99 --title "Title" --source-path /path/to/file --description "Brief context"
      TEXT
  end

  it "stays within what Claude Code shows, whatever the session held" do
    session = handoff_session
    names = (1..30).map { |i| "guideline-with-a-long-name-#{i}" }
    names.each { |name| guideline(session, name) }
    600.times do |i|
      GalaxyLedger::Database.upsert_session_file(
        session, "/private/tmp/a-very-long-scratch-folder-name/" + "x" * 80 + "/file-#{i}.cr", i.even? ? :edit : :read)
    end

    text = handoff(session, artifacts(1300, "A title that goes on " + "😀" * 200))

    text.to_utf16.size.should be <= 10_000
    names.each { |name| text.includes?("- `/work/user/agent-guidelines/#{name}.md`\n").should be_true }
    text.should contain("galaxy-timeline conversation --pid 99")
    text.should contain("### Session Artifacts (1300 saved)")
    text.should contain("(300 edited or written, ")
  end

  it "keeps a guide only agents opened out of Required Reading, not out of the manifest" do
    session = handoff_session
    guideline(session, "own")
    agents_guideline(session, "theirs")

    text = handoff(session)
    required, rest = text.split("### Recent Conversation")

    required.should contain("- `/work/user/agent-guidelines/own.md`\n")
    required.should_not contain("theirs.md")
    rest.should contain("### Session File Manifest (0 edited or written, 2 read)")
    rest.should contain("- `/work/user/agent-guidelines/theirs.md`\n")
  end

  it "requires a guide both an agent and the session opened" do
    session = handoff_session
    agents_guideline(session, "shared")
    guideline(session, "shared")

    required = handoff(session).split("### Recent Conversation").first

    required.should contain("### Required Reading")
    required.should contain("- `/work/user/agent-guidelines/shared.md`\n")
  end

  it "asks for no rereading when only agents opened guides" do
    session = handoff_session
    agents_guideline(session, "theirs")

    text = handoff(session)

    text.should_not contain("### Required Reading")
    text.should_not contain("Re-read all guideline files")
    text.should contain("### Before Your Next Response\n\n1. **Read the recent conversation**")
    text.should contain("\n2. **Check recent code changes**")
  end

  it "is described by the README as rereading the guides the session opened itself" do
    prose("README.md").should contain(
      "points at the guides the session itself opened")
  end

  it "is described for drivers as rereading the session's own guides from the set folders" do
    doc = prose("..", "..", "docs", "driven-sessions.md")

    doc.should contain("guideline files the session opened itself")
    doc.should contain("never those only its agents opened")
    doc.should contain("`guidelines.folders`")
    doc.should_not contain("paths containing `/agent-guidelines/`")
  end

  it "keeps every guideline even when they alone are too long" do
    session = handoff_session
    200.times { |i| guideline(session, "g" * 60 + i.to_s) }

    text = handoff(session)

    200.times { |i| text.includes?("g" * 60 + "#{i}.md").should be_true }
  end
end
