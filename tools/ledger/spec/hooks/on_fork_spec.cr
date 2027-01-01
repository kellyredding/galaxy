require "../spec_helper"

# A ledger session as it stands just before a fork: launched under one id,
# currently on another.
private def session_before_fork(launch_id : String, parent_sid : String) : Int64
  ledger_id = GalaxyLedger::Database.create_session(launch_id)
  GalaxyLedger::Database.update_session(ledger_id, session_identifier: parent_sid)
  ledger_id
end

private def run_on_fork(
  fork_sid : String,
  transcript : String?,
  extra_env : Hash(String, String) = {} of String => String,
)
  input = {"session_id" => fork_sid, "source" => "fork"}
  input["transcript_path"] = transcript if transcript
  run_binary(
    ["on-fork"],
    stdin: input.to_json,
    extra_env: {"GALAXY_FORK_HANDOFF_WAIT_MS" => "0"}.merge(extra_env),
  )
end

# on-fork as Claude Code's daemon runs a background worker's hooks: from a
# claude whose parent is named as the daemon's host for one session.
private def run_on_fork_as_worker(
  fork_sid : String,
  transcript : String,
  extra_env : Hash(String, String),
  host_name : String = "claude bg-pty-host",
)
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-spec-worker-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  host, worker = dir / host_name, dir / "claude bg-spare"
  File.symlink("/bin/dash", host.to_s)
  File.symlink("/bin/dash", worker.to_s)
  input = dir / "input.json"
  File.write(input, {"session_id" => fork_sid, "source" => "fork", "transcript_path" => transcript}.to_json)
  # The trailing true keeps each shell alive as its child's parent.
  File.write(dir / "worker.sh", "#{Process.quote(BINARY_PATH.to_s)} on-fork < #{Process.quote(input.to_s)} > /dev/null 2>&1\ntrue\n")
  File.write(dir / "host.sh", "#{Process.quote(worker.to_s)} #{Process.quote((dir / "worker.sh").to_s)}\ntrue\n")

  ENV.delete("GALAXY_LEDGER_SKIP_CLI")
  Process.run(host.to_s, [(dir / "host.sh").to_s],
    env: binary_env.merge({"GALAXY_FORK_HANDOFF_WAIT_MS" => "0"}).merge(extra_env))
ensure
  FileUtils.rm_rf(dir.to_s) if dir
end

private def ids
  n = Random.rand(1_000_000)
  {"fork-launch-#{n}", "fork-parent-#{n}", "fork-child-#{n}"}
end

describe "OnFork GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    ENV["GALAXY_SKIP_HOOKS"] = "1"
    result = run_binary(["on-fork"], stdin: {"session_id" => "x"}.to_json)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  ensure
    ENV.delete("GALAXY_SKIP_HOOKS")
  end
end

describe "OnFork's worker left unadopted" do
  it "can't take over the parent's id when its turn ends" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)
    # The parent's pid, which no macOS process can have: the worker's is another.
    GalaxyLedger::Database.update_session(ledger_id, claude_pid: 999_999_i64)
    env = {"CLAUDE_CLI_SESSION_ID" => launch_id}

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: false) do |path|
      run_on_fork(fork_sid, path, env)
    end
    run_binary(["on-stop"],
      stdin: {"session_id" => fork_sid, "last_assistant_message" => "Done."}.to_json, extra_env: env)

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should eq(ledger_id)
    current_identifier_of(ledger_id).should eq(parent_sid)
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(fork_sid).should be_false
  end
end

describe "OnFork adopting a fork that replaced its parent" do
  it "makes the fork the session's current id" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: true) do |path|
      result = run_on_fork(fork_sid, path)
      result[:status].should eq(0)
      JSON.parse(result[:output])["systemMessage"].as_s
        .should contain("follows the background session")
    end

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should eq(ledger_id)
    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(fork_sid)
  end

  it "registers the worker's pid as current" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: true) do |path|
      run_on_fork(fork_sid, path)
    end

    # The spec runner is the hook binary's parent, as Claude Code is.
    worker_pid = Process.pid.to_i64
    GalaxyLedger::Database.resolve_claude_pid(worker_pid).should eq(ledger_id)
    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_claude_pid.should eq(worker_pid)
  end

  it "keeps the ids the session had before" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: true) do |path|
      run_on_fork(fork_sid, path)
    end

    GalaxyLedger::Database.resolve_session_identifier(launch_id).should eq(ledger_id)
    GalaxyLedger::Database.resolve_session_identifier(parent_sid).should eq(ledger_id)
  end

  it "finds the parent through CLAUDE_CLI_SESSION_ID when the transcript cannot" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(
      parent_sid, launch_id, fork_sid,
      handed_off: true, copied_records: false,
    ) do |path|
      run_on_fork(fork_sid, path, {"CLAUDE_CLI_SESSION_ID" => launch_id})
    end

    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(fork_sid)
  end

  it "adopts a nested claude's fork into the nested claude's session, not the one its env var names" do
    launch_id, parent_sid, fork_sid = ids
    root_id = "#{launch_id}-root"
    root = GalaxyLedger::Database.create_session(root_id)
    nested = GalaxyLedger::Database.create_session(launch_id, context: {"inherited_session_id" => root_id}.to_json)
    GalaxyLedger::Database.update_session(nested, session_identifier: parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: true) do |path|
      run_on_fork(fork_sid, path, {"CLAUDE_CLI_SESSION_ID" => root_id})
    end

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should eq(nested)
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(nested)
    GalaxyLedger::Database.get_session_by_id(nested).not_nil!
      .current_session_identifier.should eq(fork_sid)

    GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
    GalaxyLedger::Database.session_pids(root).should be_empty
    GalaxyLedger::Database.get_session_by_id(root).not_nil!
      .current_session_identifier.should eq(root_id)
  end

  it "adopts the root's own fork into the root beside a nested claude filed apart from it" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)
    nested_id = "#{launch_id}-nested"
    nested = GalaxyLedger::Database.create_session(nested_id, context: {"inherited_session_id" => launch_id}.to_json)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: true) do |path|
      run_on_fork(fork_sid, path, {"CLAUDE_CLI_SESSION_ID" => launch_id})
    end

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should eq(ledger_id)
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(ledger_id)
    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(fork_sid)

    GalaxyLedger::Database.session_identifiers(nested).should eq([nested_id])
    GalaxyLedger::Database.get_session_by_id(nested).not_nil!
      .current_session_identifier.should eq(nested_id)
  end

  it "waits for a hand-off record written just after it starts" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: false) do |path|
      parent = (Path[path].parent / "#{parent_sid}.jsonl").to_s
      spawn do
        sleep 300.milliseconds
        File.open(parent, "a") do |f|
          f.puts(%|{"type":"continued-in","sessionId":"#{parent_sid}","continuedInSessionId":"#{fork_sid}"}|)
        end
      end
      run_on_fork(fork_sid, path, {"GALAXY_FORK_HANDOFF_WAIT_MS" => "60000"})
    end

    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(fork_sid)
  end
end

describe "OnFork leaving a parent that kept running" do
  it "neither registers nor adopts the fork" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: false) do |path|
      result = run_on_fork(fork_sid, path)
      result[:status].should eq(0)
      result[:error].should contain("not adopted")
    end

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(parent_sid)
  end

  it "neither registers nor adopts the root's own fork beside a nested claude filed apart from it" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)
    GalaxyLedger::Database.create_session("#{launch_id}-nested", context: {"inherited_session_id" => launch_id}.to_json)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: false) do |path|
      run_on_fork(fork_sid, path, {"CLAUDE_CLI_SESSION_ID" => launch_id})[:error].should contain("not adopted")
    end

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(parent_sid)
  end

  it "registers a nested claude's worker with the nested claude's session, not the one its env var names" do
    launch_id, parent_sid, fork_sid = ids
    root_id = "#{launch_id}-root"
    root = GalaxyLedger::Database.create_session(root_id)
    nested = GalaxyLedger::Database.create_session(launch_id, context: {"inherited_session_id" => root_id}.to_json)
    GalaxyLedger::Database.update_session(nested, session_identifier: parent_sid)

    with_fork_transcripts(parent_sid, launch_id, fork_sid, handed_off: false) do |path|
      run_on_fork(fork_sid, path, {"CLAUDE_CLI_SESSION_ID" => root_id})[:error].should contain("not adopted")
    end

    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(nested)
    GalaxyLedger::Database.get_session_by_id(nested).not_nil!
      .current_session_identifier.should eq(parent_sid)
    GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
    GalaxyLedger::Database.session_pids(root).should be_empty
  end

  it "ignores a hand-off to a different fork" do
    launch_id, parent_sid, fork_sid = ids
    ledger_id = session_before_fork(launch_id, parent_sid)

    with_fork_transcripts(parent_sid, launch_id, "someone-else", handed_off: true) do |other_path|
      # Same directory and parent; this fork is not the one handed to.
      path = (Path[other_path].parent / "#{fork_sid}.jsonl").to_s
      File.write(path, %|{"type":"attachment","sessionId":"#{fork_sid}","session_id":"#{launch_id}"}\n|)
      run_on_fork(fork_sid, path)
    end

    GalaxyLedger::Database.get_session_by_id(ledger_id).not_nil!
      .current_session_identifier.should eq(parent_sid)
  end
end

describe "OnFork resuming a conversation under a new id, as --fork-session does" do
  it "files a fork no worker runs, under an inherited id, as a session of its own" do
    _, _, fork_sid = ids
    root_id = "#{fork_sid}-root"
    root = GalaxyLedger::Database.create_session(root_id, claude_pid: 99993_i64)

    run_on_fork(fork_sid, resumed_fork_transcript(fork_sid), {"CLAUDE_CLI_SESSION_ID" => root_id})[:status].should eq(0)

    forked = GalaxyLedger::Database.resolve_session_identifier(fork_sid).not_nil!
    forked.should_not eq(root)
    GalaxyLedger::Database.session_context_value(forked, "inherited_session_id").should eq(root_id)
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(forked)
    GalaxyLedger::Database.get_session_by_id(forked).not_nil!
      .current_session_identifier.should eq(fork_sid)

    GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
    GalaxyLedger::Database.session_pids(root).should eq([99993_i64])
    GalaxyLedger::Database.get_session_by_id(root).not_nil!
      .current_session_identifier.should eq(root_id)
  end

  it "files it apart from a nested claude's session as well as the env var's" do
    _, nested_id, fork_sid = ids
    root_id = "#{fork_sid}-root"
    root = GalaxyLedger::Database.create_session(root_id)
    nested = GalaxyLedger::Database.create_session(nested_id, context: {"inherited_session_id" => root_id}.to_json)

    run_on_fork(fork_sid, resumed_fork_transcript(fork_sid), {"CLAUDE_CLI_SESSION_ID" => root_id})

    forked = GalaxyLedger::Database.resolve_session_identifier(fork_sid).not_nil!
    [root, nested].should_not contain(forked)
    GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
    GalaxyLedger::Database.session_identifiers(nested).should eq([nested_id])
  end

  it "leaves a fork made by the env var's session's own process alone" do
    _, _, fork_sid = ids
    root_id = "#{fork_sid}-root"
    root = GalaxyLedger::Database.create_session(root_id, claude_pid: Process.pid.to_i64)

    run_on_fork(fork_sid, resumed_fork_transcript(fork_sid), {"CLAUDE_CLI_SESSION_ID" => root_id})

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.list_sessions.size.should eq(1)
    GalaxyLedger::Database.get_session_by_id(root).not_nil!
      .current_session_identifier.should eq(root_id)
  end

  it "leaves a fork a background worker runs alone, though its transcript names no parent" do
    _, _, fork_sid = ids
    root_id = "#{fork_sid}-root"
    GalaxyLedger::Database.create_session(root_id)

    run_on_fork_as_worker(fork_sid, resumed_fork_transcript(fork_sid), {"CLAUDE_CLI_SESSION_ID" => root_id})

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.list_sessions.size.should eq(1)
  end

  it "leaves a fork alone under a daemon's host of another name" do
    _, _, fork_sid = ids
    root_id = "#{fork_sid}-root"
    GalaxyLedger::Database.create_session(root_id)

    run_on_fork_as_worker(fork_sid, resumed_fork_transcript(fork_sid), {"CLAUDE_CLI_SESSION_ID" => root_id}, "claude bg-session-host")

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.list_sessions.size.should eq(1)
  end

  it "leaves a fork alone when the lookup of its process fails" do
    _, other_id, fork_sid = ids
    root_id = "#{fork_sid}-root"
    GalaxyLedger::Database.create_session(root_id)
    GalaxyLedger::Database.create_session(other_id, claude_pid: Process.pid.to_i64)
    unreadable_pid(Process.pid.to_i64)

    run_on_fork(fork_sid, resumed_fork_transcript(fork_sid), {"CLAUDE_CLI_SESSION_ID" => root_id})

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.list_sessions.size.should eq(2)
  end

  it "leaves a fork with no inherited env var alone" do
    _, _, fork_sid = ids

    run_on_fork(fork_sid, resumed_fork_transcript(fork_sid))

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.list_sessions.should be_empty
  end
end

describe "OnFork when nothing resolves" do
  it "outputs valid JSON and creates no session" do
    fork_sid = "fork-orphan-#{Random.rand(1_000_000)}"
    sessions_before = GalaxyLedger::Database.list_sessions.size

    result = run_on_fork(fork_sid, nil)
    result[:status].should eq(0)
    JSON.parse(result[:output])["systemMessage"].as_s.should eq("Forked")

    GalaxyLedger::Database.resolve_session_identifier(fork_sid).should be_nil
    GalaxyLedger::Database.list_sessions.size.should eq(sessions_before)
  end

  it "handles malformed JSON stdin gracefully" do
    result = run_binary(["on-fork"], stdin: "not valid json")
    result[:status].should eq(0)
    JSON.parse(result[:output])["hookSpecificOutput"].should_not be_nil
  end
end

describe "OnFork help" do
  it "describes the fork source" do
    result = run_binary(["on-fork", "--help"])
    result[:output].should contain("SessionStart(fork)")
  end
end
