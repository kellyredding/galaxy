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

private def guideline(session : Int64, name : String)
  GalaxyLedger::Database.upsert_session_file(
    session, "/work/user/agent-guidelines/#{name}.md", :read, file_type: "guideline")
end

describe GalaxyLedger::Hooks::HandoffText do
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
    text.should contain("15 more: `galaxy-ledger list-files --pid 99`")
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

  it "keeps every guideline even when they alone are too long" do
    session = handoff_session
    200.times { |i| guideline(session, "g" * 60 + i.to_s) }

    text = handoff(session)

    200.times { |i| text.includes?("g" * 60 + "#{i}.md").should be_true }
  end
end
