require "../spec_helper"

PRUNE_FAKE_GALAXY = SPEC_GALAXY_DIR / "bin" / "galaxy"
PRUNE_FAKE_LIST   = SPEC_GALAXY_DIR / "fake-session-list.json"

# One artifact on disk and in the index, the way `save` lays it out.
private def prune_seed(
  ledger_session_id : Int64,
  filename : String,
  content : String = "content",
  title : String? = nil,
  description : String? = nil,
) : String
  dir = SPEC_DATA_DIR / "artifacts" / ledger_session_id.to_s
  Dir.mkdir_p(dir)
  number = GalaxyArtifacts::Database.reserve_next_number(ledger_session_id) || 0
  path = (dir / "#{number.to_s.rjust(3, '0')}_#{filename}").to_s
  File.write(path, content)
  GalaxyArtifacts::Database.save_artifact(
    ledger_session_id,
    title: title || filename,
    artifact_type: "text",
    mime_type: "text/plain",
    original_filename: filename,
    stored_path: path,
    source_path: nil,
    file_size: content.bytesize.to_i64,
    content_hash: "hash-#{path}",
    description: description,
  )
  path
end

private def prune_seed_transcript(ledger_session_id : Int64, agent : String) : String
  prune_seed(
    ledger_session_id,
    "agent-#{agent}.jsonl",
    content: %({"agentId":"#{agent}"}\n),
    title: "Agent: Explore (#{agent})",
    description: "Agent transcript",
  )
end

private def prune_count(ledger_session_id : Int64) : Int32
  GalaxyArtifacts::Database.session_artifact_count(ledger_session_id)
end

private def prune_json(args : Array(String), program = false) : JSON::Any
  flush_wal
  line = ["prune"] + args + ["--json"]
  result = program ? run_binary(line) : run_here(line)
  result[:status].should eq(0)
  JSON.parse(result[:output])
end

# Puts a stand-in where the tool looks for `galaxy`, by a link, so each script
# is written once.
private def prune_install_galaxy(name : String, script : String)
  File.symlink(stand_in(name, script), PRUNE_FAKE_GALAXY.to_s)
end

private def prune_fake_galaxy(list : String)
  File.write(PRUNE_FAKE_LIST, list)
  prune_install_galaxy("galaxy-lists-sessions", "#!/bin/dash\ncat '#{PRUNE_FAKE_LIST}'\n")
end

describe "CLI prune command", tags: "integration" do
  before_each do
    journal = GalaxyArtifacts::Prune.journal_path
    File.delete(journal) if File.exists?(journal)
    File.delete(PRUNE_FAKE_GALAXY) if File.exists?(PRUNE_FAKE_GALAXY)
  end

  it "requires a selection" do
    result = run_binary(["prune"])

    result[:status].should_not eq(0)
    result[:error].should contain("--ledger-session-id or --driven")
  end

  it "deletes nothing on a dry run and reports counts and sizes" do
    a = prune_seed(7_i64, "a.txt", "12345")
    b = prune_seed(7_i64, "b.txt", "123")

    parsed = prune_json(["--ledger-session-id", "7"])

    parsed["dry_run"].as_bool.should be_true
    session = parsed["sessions"][0]
    session["ledger_session_id"].as_i64.should eq(7)
    session["artifact_count"].as_i.should eq(2)
    session["total_bytes"].as_i64.should eq(8)
    session["removed_count"].as_i.should eq(0)
    parsed["totals"]["artifact_count"].as_i.should eq(2)
    parsed["totals"]["total_bytes"].as_i64.should eq(8)

    prune_count(7_i64).should eq(2)
    File.exists?(a).should be_true
    File.exists?(b).should be_true
  end

  it "says it is a dry run in its text output" do
    prune_seed(7_i64, "a.txt")
    flush_wal

    result = run_here(["prune", "--ledger-session-id", "7"])

    result[:status].should eq(0)
    result[:output].should contain("Dry run: nothing was deleted")
    result[:output].should contain("Total: 1 session(s), 1 artifacts")
    prune_count(7_i64).should eq(1)
  end

  it "removes only the selected sessions' rows and files and the empty folder" do
    a = prune_seed(7_i64, "a.txt", "12345")
    b = prune_seed(7_i64, "b.txt", "123")
    kept = prune_seed(8_i64, "kept.txt")

    parsed = prune_json(["--ledger-session-id", "7", "--delete"], program: true)

    parsed["dry_run"].as_bool.should be_false
    session = parsed["sessions"][0]
    session["removed_count"].as_i.should eq(2)
    session["removed_bytes"].as_i64.should eq(8)
    session["folder_removed"].as_bool.should be_true

    prune_count(7_i64).should eq(0)
    File.exists?(a).should be_false
    File.exists?(b).should be_false
    Dir.exists?(SPEC_DATA_DIR / "artifacts" / "7").should be_false

    prune_count(8_i64).should eq(1)
    File.exists?(kept).should be_true
    File.exists?(GalaxyArtifacts::Prune.journal_path).should be_false
  end

  it "leaves a file the index does not know, and reports it" do
    prune_seed(7_i64, "a.txt")
    stray = (SPEC_DATA_DIR / "artifacts" / "7" / "stray.txt").to_s
    File.write(stray, "not indexed")

    dry = prune_json(["--ledger-session-id", "7"])
    dry["sessions"][0]["unindexed_files"][0]["path"].as_s.should eq(stray)

    parsed = prune_json(["--ledger-session-id", "7", "--delete"])

    session = parsed["sessions"][0]
    session["removed_count"].as_i.should eq(1)
    session["folder_removed"].as_bool.should be_false
    session["unindexed_files"].as_a.size.should eq(1)
    session["unindexed_files"][0]["path"].as_s.should eq(stray)
    session["unindexed_files"][0]["size"].as_i64.should eq(11)
    File.exists?(stray).should be_true
  end

  it "counts a file another session's row names as indexed" do
    own = prune_seed(7_i64, "own.txt")
    other = (SPEC_DATA_DIR / "artifacts" / "7" / "900_other.txt").to_s
    File.write(other, "other")
    GalaxyArtifacts::Database.save_artifact(
      9_i64, title: "Other", artifact_type: "text",
      mime_type: "text/plain", original_filename: "other.txt",
      stored_path: other, source_path: nil, file_size: 5_i64,
      content_hash: "other",
    )

    parsed = prune_json(["--ledger-session-id", "7", "--delete"])

    parsed["sessions"][0]["unindexed_files"].as_a.should be_empty
    File.exists?(own).should be_false
    File.exists?(other).should be_true
    prune_count(9_i64).should eq(1)
  end

  it "limits to agent transcripts with --kind agent-transcripts" do
    transcript = prune_seed_transcript(7_i64, "a1")
    report = prune_seed(7_i64, "report.md")
    lookalike = prune_seed(7_i64, "notes.md", title: "Agent: notes")

    dry = prune_json([
      "--ledger-session-id", "7", "--kind", "agent-transcripts",
    ])
    dry["kind"].as_s.should eq("agent-transcripts")
    dry["sessions"][0]["artifact_count"].as_i.should eq(1)

    prune_json([
      "--ledger-session-id", "7", "--kind", "agent-transcripts", "--delete",
    ])

    File.exists?(transcript).should be_false
    File.exists?(report).should be_true
    File.exists?(lookalike).should be_true
    prune_count(7_i64).should eq(2)
  end

  it "refuses an unknown --kind" do
    result = run_binary([
      "prune", "--ledger-session-id", "7", "--kind", "everything",
    ])

    result[:status].should_not eq(0)
    result[:error].should contain("--kind")
  end

  it "selects driven sessions from Galaxy.app's list" do
    driven = prune_seed(11_i64, "driven.txt")
    own = prune_seed(12_i64, "own.txt")
    prune_fake_galaxy({
      sessions: [
        {owner: "a-plus-lead:abc", name: "Worker", ledger_session_id: 11, dismissed: true},
        {owner: "a-plus-lead:abc", name: "Never started", ledger_session_id: nil, dismissed: true},
        {owner: nil, name: "Not driven", ledger_session_id: 12, dismissed: false},
      ],
    }.to_json)

    dry = prune_json(["--driven"])
    dry["sessions"].as_a.size.should eq(1)
    session = dry["sessions"][0]
    session["ledger_session_id"].as_i64.should eq(11)
    session["name"].as_s.should eq("Worker")
    session["owner"].as_s.should eq("a-plus-lead:abc")
    session["dismissed"].as_bool.should be_true
    dry["driven_without_ledger_id"].as_i.should eq(1)

    prune_json(["--driven", "--delete"])

    File.exists?(driven).should be_false
    prune_count(11_i64).should eq(0)
    File.exists?(own).should be_true
    prune_count(12_i64).should eq(1)
  end

  it "deletes nothing when the driven list cannot be had" do
    path = prune_seed(11_i64, "driven.txt")
    prune_install_galaxy("galaxy-not-running", "#!/bin/dash\necho 'Galaxy is not running' >&2\nexit 1\n")
    flush_wal

    result = run_binary([
      "prune", "--ledger-session-id", "11", "--driven", "--delete",
    ])

    result[:status].should_not eq(0)
    result[:error].should contain("Galaxy is not running")
    File.exists?(path).should be_true
    prune_count(11_i64).should eq(1)
  end

  it "finishes cleanly when rerun after an interrupted delete" do
    done = prune_seed(7_i64, "done.txt")
    half = prune_seed(7_i64, "half.txt")
    rest = prune_seed(7_i64, "rest.txt")
    elsewhere = prune_seed(8_i64, "elsewhere.txt")

    # The interrupted run had removed one artifact whole and another's row,
    # and had journaled a third artifact in a session not selected now.
    GalaxyArtifacts::Database.delete_artifact_by_number(7_i64, 1)
    GalaxyArtifacts::Database.open do |db|
      db.exec(
        "DELETE FROM artifacts WHERE ledger_session_id = 7 AND number = 2",
      )
    end
    File.write(
      GalaxyArtifacts::Prune.journal_path,
      [done, half, elsewhere].join("\n") + "\n",
    )

    dry = prune_json(["--ledger-session-id", "7"])
    dry["interrupted_files"].as_a.map(&.as_s).should eq([half])
    dry["sessions"][0]["unindexed_files"].as_a.should be_empty
    File.exists?(half).should be_true

    parsed = prune_json(["--ledger-session-id", "7", "--delete"])

    parsed["interrupted_files"].as_a.map(&.as_s).should eq([half])
    parsed["sessions"][0]["removed_count"].as_i.should eq(1)
    parsed["sessions"][0]["folder_removed"].as_bool.should be_true
    File.exists?(half).should be_false
    File.exists?(rest).should be_false
    prune_count(7_i64).should eq(0)

    File.exists?(elsewhere).should be_true
    prune_count(8_i64).should eq(1)
    File.exists?(GalaxyArtifacts::Prune.journal_path).should be_false

    again = prune_json(["--ledger-session-id", "7", "--delete"])
    again["sessions"][0]["artifact_count"].as_i.should eq(0)
    again["interrupted_files"].as_a.should be_empty
  end
end
