require "../spec_helper"

# Runs each hook in turn as a child of one shell, the way one claude runs its
# hooks, so all of them see the same parent pid. Returns that pid.
private def run_hooks_as_one_claude(
  env_id : String,
  hooks : Array(Tuple(String, Hash(String, String))),
  extra_env : Hash(String, String) = {} of String => String,
) : Int64
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-spec-hooks-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  commands = hooks.map_with_index do |(hook, input), i|
    path = dir / "#{i}.json"
    File.write(path, input.to_json)
    "#{Process.quote(BINARY_PATH.to_s)} #{hook} < #{Process.quote(path.to_s)} > /dev/null 2>&1"
  end

  ENV.delete("GALAXY_LEDGER_SKIP_CLI")
  process = Process.new(
    "/bin/bash",
    args: ["-c", commands.join("; ") + "; true"],
    env: binary_env.merge({"CLAUDE_CLI_SESSION_ID" => env_id}).merge(extra_env),
    output: Process::Redirect::Close,
    error: Process::Redirect::Close,
  )
  pid = process.pid.to_i64
  process.wait
  pid
ensure
  FileUtils.rm_rf(dir.to_s) if dir
end

# The ledger session of every event the recorded timeline was asked to record.
private def recorded_sessions(log : Path) : Array(Tuple(Int64, String))
  File.read(log).lines.compact_map do |line|
    next unless line.starts_with?("record ")
    id = line.match(/--ledger-session-id (\d+)/).try(&.[1].to_i64)
    type = line.match(/--event-type (\S+)/).try(&.[1])
    {id, type} if id && type
  end
end

# The detail each recorded event of a session and type was given on stdin.
private def recorded_details(log : Path, ledger_session_id : Int64, type : String) : Array(String)
  lines = File.read(log).lines
  lines.each_index.compact_map do |i|
    line = lines[i]
    next unless line.starts_with?("record ") &&
                line.includes?("--ledger-session-id #{ledger_session_id} ") &&
                line.includes?("--event-type #{type} ")
    lines[i + 1]?
  end.to_a
end

# Swap the no-op agents binary for one that logs each call's arguments, and
# yield the log path; restored afterwards, as with_recorded_timeline does.
private def with_recorded_agents(&)
  log = Path.new(Dir.tempdir) / "galaxy-ledger-agents-#{Random.rand(100000)}.log"
  File.write(log, "")
  File.write(SPEC_AGENTS_NOOP, "#!/bin/sh\ncat > /dev/null\necho \"$*\" >> #{Process.quote(log.to_s)}\n")
  File.chmod(SPEC_AGENTS_NOOP, 0o755)

  begin
    yield log
  ensure
    File.write(SPEC_AGENTS_NOOP, "#!/bin/sh\nexit 0\n")
    File.chmod(SPEC_AGENTS_NOOP, 0o755)
    File.delete(log) if File.exists?(log)
  end
end

# The agents calls logged once one starts with each expected prefix: hooks
# start the agents binary without waiting for it.
private def wait_for_agents(log : Path, expected : Array(String)) : Array(String)
  deadline = Time.monotonic + 1.minute
  loop do
    calls = File.read(log).lines
    missing = expected.reject { |prefix| calls.any?(&.starts_with?(prefix)) }
    return calls if missing.empty?
    raise "these agents calls never came: #{missing}" if Time.monotonic > deadline
    sleep 50.milliseconds
  end
end

# The recorded events once the session's hold every type expected, as often
# as it is listed: the hooks record theirs without waiting.
private def wait_for_recorded(log : Path, ledger_session_id : Int64, expected : Array(String)) : Array(Tuple(Int64, String))
  deadline = Time.monotonic + 1.minute
  loop do
    events = recorded_sessions(log)
    types = events.select { |(id, _)| id == ledger_session_id }.map(&.[1])
    return events if expected.tally.all? { |type, n| types.count(type) >= n }
    if Time.monotonic > deadline
      raise "session #{ledger_session_id} never recorded all of #{expected.tally}, only #{types.tally}"
    end
    sleep 50.milliseconds
  end
end

# A nested claude's whole life: a turn, a /clear (SessionEnd then
# SessionStart), another turn, and its exit.
private def nested_lifecycle(nested_id : String, cleared_id : String) : Array(Tuple(String, Hash(String, String)))
  [
    {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
    {"on-user-prompt-submit", {"session_id" => nested_id, "prompt" => "the nested claude's first turn"}},
    {"on-stop", {"session_id" => nested_id}},
    {"on-session-end", {"session_id" => nested_id, "reason" => "clear"}},
    {"on-clear", {"session_id" => cleared_id, "source" => "clear"}},
    {"on-user-prompt-submit", {"session_id" => cleared_id, "prompt" => "the nested claude's second turn"}},
    {"on-stop", {"session_id" => cleared_id}},
    {"on-session-end", {"session_id" => cleared_id, "reason" => "other"}},
  ]
end

describe "CLAUDE_CLI_SESSION_ID env var resolution" do
  describe "on-startup" do
    it "creates session and registers env var mapping" do
      hook_id = "env-startup-#{rand(100000)}"
      env_id = "env-durable-#{rand(100000)}"

      hook_input = {"session_id" => hook_id}.to_json

      result = run_binary(
        ["on-startup"],
        stdin: hook_input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Session should exist with hook_id as current_session_identifier
      session = GalaxyLedger::Database.get_session(hook_id)
      session.should_not be_nil
      session.not_nil!.current_session_identifier.should eq(hook_id)

      # Both hook_id and env_id should resolve to the new session
      ledger_id_from_hook = GalaxyLedger::Database.resolve_session_identifier(hook_id)
      ledger_id_from_hook.should_not be_nil
      GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id_from_hook)
    end

    it "works normally without CLAUDE_CLI_SESSION_ID env var" do
      hook_id = "env-noenv-#{rand(100000)}"
      hook_input = {"session_id" => hook_id}.to_json

      result = run_binary(["on-startup"], stdin: hook_input)
      result[:status].should eq(0)

      session = GalaxyLedger::Database.get_session(hook_id)
      session.should_not be_nil
    end
  end

  describe "on-clear" do
    it "resolves via env var when PID does not match (resume scenario)" do
      # Create original session with env var mapping
      original_hook_id = "env-clear-orig-#{rand(100000)}"
      env_id = "env-clear-durable-#{rand(100000)}"
      original_ledger_id = GalaxyLedger::Database.create_session(original_hook_id)
      GalaxyLedger::Database.register_session_identifier(original_ledger_id, env_id)

      # Add some data so the handoff context is non-empty
      GalaxyLedger::Database.upsert_session_file(
        original_ledger_id, "/work/user/guidelines/style.md", :read,
        file_type: "guideline",
      )

      # Simulate on-clear with new hook session_id but same env var
      new_hook_id = "env-clear-cleared-#{rand(100000)}"
      hook_input = {
        "session_id" => new_hook_id,
        "source"     => "clear",
      }.to_json

      result = run_binary(
        ["on-clear"],
        stdin: hook_input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Should have resolved to original session (handoff data present)
      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("style.md")

      # New hook_id should map to original session
      GalaxyLedger::Database.resolve_session_identifier(new_hook_id).should eq(original_ledger_id)
    end
  end

  describe "on-compact" do
    it "resolves via env var and restores context" do
      # Create original session with env var mapping
      original_hook_id = "env-compact-orig-#{rand(100000)}"
      env_id = "env-compact-durable-#{rand(100000)}"
      original_ledger_id = GalaxyLedger::Database.create_session(original_hook_id)
      GalaxyLedger::Database.register_session_identifier(original_ledger_id, env_id)

      GalaxyLedger::Database.upsert_session_file(original_ledger_id, "/work/user/crystal-cli.cr", :edit)

      new_hook_id = "env-compact-new-#{rand(100000)}"
      hook_input = {
        "session_id" => new_hook_id,
        "source"     => "compact",
      }.to_json

      result = run_binary(
        ["on-compact"],
        stdin: hook_input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("crystal-cli.cr")

      GalaxyLedger::Database.resolve_session_identifier(new_hook_id).should eq(original_ledger_id)
    end
  end

  describe "on-resume" do
    it "resolves via env var and injects awareness context" do
      # Create original session with env var
      original_hook_id = "env-resume-orig-#{rand(100000)}"
      env_id = "env-resume-durable-#{rand(100000)}"
      original_ledger_id = GalaxyLedger::Database.create_session(original_hook_id)
      GalaxyLedger::Database.register_session_identifier(original_ledger_id, env_id)

      GalaxyLedger::Database.upsert_session_file(original_ledger_id, "/work/user/wal.cr", :read)

      # Resume: new hook session_id, same env var
      new_hook_id = "env-resume-new-#{rand(100000)}"
      hook_input = {"session_id" => new_hook_id}.to_json

      result = run_binary(
        ["on-resume"],
        stdin: hook_input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      msg = output["systemMessage"].as_s
      msg.should contain("Resumed")

      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("## Galaxy Ledger")
      ctx.should contain("galaxy-ledger list-files --pid")
      msg.should contain("1 session file")

      # New hook_id should map to original session
      GalaxyLedger::Database.resolve_session_identifier(new_hook_id).should eq(original_ledger_id)
    end
  end

  describe "on-post-tool-use" do
    it "resolves via env var and tracks file" do
      # Create session with env var mapping
      hook_id = "env-ptu-orig-#{rand(100000)}"
      env_id = "env-ptu-durable-#{rand(100000)}"
      ledger_id = GalaxyLedger::Database.create_session(hook_id)
      GalaxyLedger::Database.register_session_identifier(ledger_id, env_id)

      # Call on-post-tool-use with a different hook session_id but same env var
      new_hook_id = "env-ptu-new-#{rand(100000)}"
      input = {
        "session_id"    => new_hook_id,
        "tool_name"     => "Read",
        "tool_input"    => {"file_path" => "/path/to/file.rb"},
        "tool_response" => "file contents",
      }.to_json

      result = run_binary(
        ["on-post-tool-use"],
        stdin: input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # File should be tracked under the original session
      files = GalaxyLedger::Database.session_files(ledger_id)
      files.size.should eq(1)
      files.first.file_path.should eq("/path/to/file.rb")
    end
  end

  describe "on-stop" do
    it "resolves via env var" do
      # Create session with env var mapping
      hook_id = "env-stop-orig-#{rand(100000)}"
      env_id = "env-stop-durable-#{rand(100000)}"
      ledger_id = GalaxyLedger::Database.create_session(hook_id)
      GalaxyLedger::Database.register_session_identifier(ledger_id, env_id)

      # Create transcript file
      transcript_file = File.tempfile("transcript", ".jsonl")
      transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Add auth"}}\n|)
      transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Done adding auth."}}\n|)
      transcript_file.close

      new_hook_id = "env-stop-new-#{rand(100000)}"
      hook_input = {
        "session_id"       => new_hook_id,
        "transcript_path"  => transcript_file.path,
        "stop_hook_active" => false,
      }.to_json

      result = run_binary(
        ["on-stop"],
        stdin: hook_input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      session = GalaxyLedger::Database.get_session_by_id(ledger_id)
      session.should_not be_nil

      File.delete(transcript_file.path)
    end
  end

  describe "on-user-prompt-submit" do
    it "resolves via env var and stores initial message" do
      # Create session with env var mapping
      hook_id = "env-ups-orig-#{rand(100000)}"
      env_id = "env-ups-durable-#{rand(100000)}"
      ledger_id = GalaxyLedger::Database.create_session(hook_id)
      GalaxyLedger::Database.register_session_identifier(ledger_id, env_id)

      new_hook_id = "env-ups-new-#{rand(100000)}"
      input = {
        "session_id" => new_hook_id,
        "prompt"     => "Please implement the authentication feature with JWT tokens",
      }.to_json

      result = run_binary(
        ["on-user-prompt-submit"],
        stdin: input,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Initial message should be stored on the original session
      session = GalaxyLedger::Database.get_session_by_id(ledger_id)
      context = JSON.parse(session.not_nil!.context)
      context["initial_message"]?.should_not be_nil
    end
  end

  describe "full resume lifecycle" do
    it "maintains session continuity: startup → /clear → resume → /clear" do
      env_id = "env-lifecycle-#{rand(100000)}"

      # Step 1: Initial on-startup (creates session)
      hook_id_1 = "env-lc-h1-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => hook_id_1}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      ledger_id = GalaxyLedger::Database.resolve_session_identifier(hook_id_1).not_nil!

      # Add some data to the session
      GalaxyLedger::Database.upsert_session_file(ledger_id, "/work/user/continuity.cr", :read)

      # Step 2: /clear → on-clear (new hook session_id, same process)
      hook_id_2 = "env-lc-h2-#{rand(100000)}"
      result = run_binary(
        ["on-clear"],
        stdin: {"session_id" => hook_id_2, "source" => "clear"}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Should still be the same session with the file
      output = JSON.parse(result[:output])
      msg = output["systemMessage"].as_s
      msg.should contain("1 session file")

      # Step 3: Resume → on-resume (new hook session_id, same env var)
      hook_id_3 = "env-lc-h3-#{rand(100000)}"
      result = run_binary(
        ["on-resume"],
        stdin: {"session_id" => hook_id_3}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Should resolve to same session
      output = JSON.parse(result[:output])
      msg = output["systemMessage"].as_s
      msg.should contain("Resumed")
      msg.should contain("1 session file")

      # Step 4: /clear after resume → on-clear (another new hook session_id)
      hook_id_4 = "env-lc-h4-#{rand(100000)}"
      result = run_binary(
        ["on-clear"],
        stdin: {"session_id" => hook_id_4, "source" => "clear"}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Still the same session
      GalaxyLedger::Database.resolve_session_identifier(hook_id_4).should eq(ledger_id)

      # hook_id_2 through hook_id_4 and the env var should point to the same session
      GalaxyLedger::Database.resolve_session_identifier(hook_id_2).should eq(ledger_id)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_3).should eq(ledger_id)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_4).should eq(ledger_id)
      GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id)
    end
  end

  describe "resume with env var (claude-persona)" do
    it "startup before resume does not create orphan" do
      env_id = "env-resume-noorphan-#{rand(100000)}"

      # Step 1: on-startup (first time, env var not registered yet → creates)
      hook_id_1 = "env-resume-noorphan-h1-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => hook_id_1}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      ledger_id = GalaxyLedger::Database.resolve_session_identifier(hook_id_1).not_nil!

      # Step 2: Exit and resume — should on-startup fire again under an id of
      # its own, it is filed apart, as an inherited env var would be
      hook_id_2 = "env-resume-noorphan-h2-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => hook_id_2}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_2).should_not eq(ledger_id)

      # Step 3: on-resume fires, and merges that fresh session back in
      hook_id_3 = "env-resume-noorphan-h3-#{rand(100000)}"
      result = run_binary(
        ["on-resume"],
        stdin: {"session_id" => hook_id_3}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)

      # Still 1 session, all hook_ids registered
      GalaxyLedger::Database.list_sessions.size.should eq(1)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_1).should eq(ledger_id)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_2).should eq(ledger_id)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_3).should eq(ledger_id)
      GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id)
    end
  end

  describe "resume without env var (no persona)" do
    it "on-resume resolves via stdin to original session" do
      # Step 1: Create original session via on-startup subprocess
      uuid_a = "env-nopersona-a-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => uuid_a}.to_json,
      )
      result[:status].should eq(0)
      original_ledger_id = GalaxyLedger::Database.resolve_session_identifier(uuid_a).not_nil!

      # Add data to verify resolution
      GalaxyLedger::Database.upsert_session_file(original_ledger_id, "/work/user/original.cr", :read)

      # Step 2: Simulate resume — on-startup fires first with new UUID-B
      uuid_b = "env-nopersona-b-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => uuid_b}.to_json,
      )
      result[:status].should eq(0)

      # Orphan should exist now (on-startup creates without env var)
      orphan_id = GalaxyLedger::Database.resolve_session_identifier(uuid_b)
      orphan_id.should_not be_nil
      orphan_id.should_not eq(original_ledger_id)

      # Step 3: on-resume fires with original UUID-A
      result = run_binary(
        ["on-resume"],
        stdin: {"session_id" => uuid_a}.to_json,
      )
      result[:status].should eq(0)

      # UUID-A should still resolve to original session
      GalaxyLedger::Database.resolve_session_identifier(uuid_a).should eq(original_ledger_id)

      # Original session should still exist
      GalaxyLedger::Database.get_session_by_id(original_ledger_id).should_not be_nil

      # on-resume should have resolved and shown the data
      output = JSON.parse(result[:output])
      msg = output["systemMessage"].as_s
      msg.should contain("Resumed")
      msg.should contain("1 session file")
    end
  end

  describe "resume lifecycle with env var" do
    it "startup → resume → clear → resume all resolve to same session" do
      env_id = "env-lc2-#{rand(100000)}"

      # Step 1: on-startup with env var (creates session first time)
      hook_id_1 = "env-lc2-h1-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => hook_id_1}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      ledger_id = GalaxyLedger::Database.resolve_session_identifier(hook_id_1).not_nil!

      # Step 2: /clear
      hook_id_2 = "env-lc2-h2-#{rand(100000)}"
      result = run_binary(
        ["on-clear"],
        stdin: {"session_id" => hook_id_2, "source" => "clear"}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_2).should eq(ledger_id)

      # Step 3: Exit and resume (new process)
      #   a. on-startup, should it fire under an id of its own, is filed apart
      hook_id_3 = "env-lc2-h3-#{rand(100000)}"
      result = run_binary(
        ["on-startup"],
        stdin: {"session_id" => hook_id_3}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_3).should_not eq(ledger_id)

      #   b. on-resume fires, and merges that fresh session back in
      hook_id_4 = "env-lc2-h4-#{rand(100000)}"
      result = run_binary(
        ["on-resume"],
        stdin: {"session_id" => hook_id_4}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_4).should eq(ledger_id)

      # Step 4: /clear after resume
      hook_id_5 = "env-lc2-h5-#{rand(100000)}"
      result = run_binary(
        ["on-clear"],
        stdin: {"session_id" => hook_id_5, "source" => "clear"}.to_json,
        extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
      )
      result[:status].should eq(0)
      GalaxyLedger::Database.resolve_session_identifier(hook_id_5).should eq(ledger_id)

      # Assert: single session throughout
      GalaxyLedger::Database.list_sessions.size.should eq(1)

      # All hook IDs and env var point to same session
      [hook_id_1, hook_id_2, hook_id_3, hook_id_4, hook_id_5, env_id].each do |id|
        GalaxyLedger::Database.resolve_session_identifier(id).should eq(ledger_id)
      end
    end
  end

  describe "inherited by a claude running inside the session" do
    it "keeps the nested claude's start, turns, clear and exit in a session of its own" do
      root_id = "env-inherit-root-#{rand(100000)}"
      nested_id = "env-inherit-nested-#{rand(100000)}"
      cleared_id = "env-inherit-cleared-#{rand(100000)}"

      # The root mid-turn, its claude alive, so the nested claude's sweep
      # would close that turn if the root stopped looking current.
      with_fake_claude do |root_pid|
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: root_pid)
        GalaxyLedger::Hooks::TurnState.write(root_id, "root-turn", "the root's own turn")
        flush_wal_for(root_id)

        with_recorded_timeline do |log|
          nested_pid = run_hooks_as_one_claude(root_id, nested_lifecycle(nested_id, cleared_id))

          nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
          nested.should_not eq(root)
          GalaxyLedger::Database.resolve_session_identifier(cleared_id).should eq(nested)
          GalaxyLedger::Database.resolve_claude_pid(nested_pid).should eq(nested)
          GalaxyLedger::Database.get_session_by_id(nested).not_nil!
            .current_session_identifier.should eq(cleared_id)

          events = wait_for_recorded(log, nested, [
            "session:started", "context:cleared", "session:ended",
            "turn:initiated", "turn:initiated", "turn:completed", "turn:completed",
          ])
          # Filtered, as a hook left running by an earlier spec may record too.
          events.select { |(id, _)| id == root }.should be_empty
          types = events.select { |(id, _)| id == nested }.map(&.[1])
          ["session:started", "context:cleared", "session:ended"].each { |type| types.should contain(type) }
          types.count("turn:initiated").should eq(2)
          types.count("turn:completed").should eq(2)
        end

        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([root_pid])
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(root_id)
        GalaxyLedger::Hooks::TurnState.read(root_id).not_nil!.uuid.should eq("root-turn")
        GalaxyLedger::Hooks::TurnState.exists?(nested_id).should be_false
        GalaxyLedger::Hooks::TurnState.exists?(cleared_id).should be_false
      end
    ensure
      GalaxyLedger::Hooks::TurnState.delete(root_id) if root_id
    end

    it "still resolves the root's own startup, turns, clear, compact, resume and exit to the root" do
      root_id = "env-inherit-own-#{rand(100000)}"
      nested_id = "env-inherit-own-nested-#{rand(100000)}"
      cleared_id = "env-inherit-own-cleared-#{rand(100000)}"
      compacted_id = "env-inherit-own-compacted-#{rand(100000)}"

      with_recorded_timeline do |log|
        # The root's claude is this process: run_binary's hooks are its children.
        run_binary(
          ["on-startup"],
          stdin: {"session_id" => root_id, "source" => "startup"}.to_json,
          extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
        )
        root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!

        run_hooks_as_one_claude(root_id, [
          {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
          {"on-user-prompt-submit", {"session_id" => nested_id, "prompt" => "the nested claude's turn"}},
        ])
        nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
        nested.should_not eq(root)

        root_env = {"CLAUDE_CLI_SESSION_ID" => root_id}
        run_binary(["on-user-prompt-submit"], stdin: {"session_id" => root_id, "prompt" => "the root's turn"}.to_json, extra_env: root_env)
        GalaxyLedger::Hooks::TurnState.exists?(root_id).should be_true
        run_binary(["on-stop"], stdin: {"session_id" => root_id}.to_json, extra_env: root_env)
        GalaxyLedger::Hooks::TurnState.exists?(root_id).should be_false

        run_binary(["on-clear"], stdin: {"session_id" => cleared_id, "source" => "clear"}.to_json, extra_env: root_env)
        GalaxyLedger::Database.resolve_session_identifier(cleared_id).should eq(root)
        run_binary(["on-compact"], stdin: {"session_id" => compacted_id, "source" => "compact"}.to_json, extra_env: root_env)
        GalaxyLedger::Database.resolve_session_identifier(compacted_id).should eq(root)

        # Galaxy relaunches the root with --resume, a new process.
        resumed_pid = run_hooks_as_one_claude(compacted_id, [
          {"on-resume", {"session_id" => compacted_id, "source" => "resume"}},
          {"on-user-prompt-submit", {"session_id" => compacted_id, "prompt" => "the root's resumed turn"}},
          {"on-stop", {"session_id" => compacted_id}},
          {"on-session-end", {"session_id" => compacted_id, "reason" => "other"}},
        ])
        GalaxyLedger::Database.resolve_claude_pid(resumed_pid).should eq(root)

        wait_for_recorded(log, nested, ["session:started", "turn:initiated"])
        events = wait_for_recorded(log, root, [
          "session:started", "context:cleared", "context:compacted", "session:resumed", "session:ended",
          "turn:initiated", "turn:initiated", "turn:completed", "turn:completed",
        ])
        root_types = events.select { |(id, _)| id == root }.map(&.[1])
        ["session:started", "context:cleared", "context:compacted", "session:resumed", "session:ended"].each do |type|
          root_types.should contain(type)
        end
        root_types.count("turn:initiated").should eq(2)
        root_types.count("turn:completed").should eq(2)
        root_types.should_not contain("turn:abandoned")
        nested_types = events.select { |(id, _)| id == nested }.map(&.[1])
        nested_types.should contain("session:started")
        nested_types.should contain("turn:initiated")
      end

      GalaxyLedger::Database.list_sessions.size.should eq(2)
      root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!
      GalaxyLedger::Database.get_session_by_id(root).not_nil!
        .current_session_identifier.should eq(compacted_id)
      GalaxyLedger::Database.session_identifiers(root).sort.should eq([root_id, cleared_id, compacted_id].sort)
    end

    it "still moves the root to its new id on /clear when its pid can't be read, beside a nested claude" do
      root_id = "env-inherit-pidfail-root-#{rand(100000)}"
      nested_id = "env-inherit-pidfail-nested-#{rand(100000)}"
      cleared_id = "env-inherit-pidfail-cleared-#{rand(100000)}"

      with_recorded_timeline do |log|
        # The root's claude is this process: run_binary's hooks are its children.
        run_binary(
          ["on-startup"],
          stdin: {"session_id" => root_id, "source" => "startup"}.to_json,
          extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
        )
        root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!
        run_hooks_as_one_claude(root_id, [
          {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
          {"on-session-end", {"session_id" => nested_id, "reason" => "other"}},
        ])
        nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
        nested.should_not eq(root)

        unreadable_pid(Process.pid.to_i64)
        flush_wal
        run_binary(
          ["on-clear"],
          stdin: {"session_id" => cleared_id, "source" => "clear"}.to_json,
          extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
        )

        GalaxyLedger::Database.resolve_session_identifier(cleared_id).should eq(root)
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(cleared_id)
        events = wait_for_recorded(log, root, ["session:started", "context:cleared"])
        events.select { |(id, _)| id == root }.map(&.[1]).should contain("context:cleared")
      end
    end

    it "keeps a nested claude's resume of its own conversation in its own session" do
      root_id = "env-inherit-resume-root-#{rand(100000)}"
      nested_id = "env-inherit-resume-nested-#{rand(100000)}"

      with_fake_claude do |root_pid|
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: root_pid)
        flush_wal_for(root_id)

        with_recorded_timeline do |log|
          # A worker's claude -p, then its claude -p --resume of that conversation.
          run_hooks_as_one_claude(root_id, [
            {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
            {"on-user-prompt-submit", {"session_id" => nested_id, "prompt" => "the nested claude's first run"}},
            {"on-stop", {"session_id" => nested_id}},
            {"on-session-end", {"session_id" => nested_id, "reason" => "other"}},
          ])
          nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
          nested.should_not eq(root)

          resumed_pid = run_hooks_as_one_claude(root_id, [
            {"on-resume", {"session_id" => nested_id, "source" => "resume"}},
            {"on-user-prompt-submit", {"session_id" => nested_id, "prompt" => "the nested claude's resumed run"}},
            {"on-stop", {"session_id" => nested_id}},
            {"on-session-end", {"session_id" => nested_id, "reason" => "other"}},
          ])

          GalaxyLedger::Database.resolve_session_identifier(nested_id).should eq(nested)
          GalaxyLedger::Database.resolve_claude_pid(resumed_pid).should eq(nested)
          GalaxyLedger::Database.get_session_by_id(nested).not_nil!
            .current_session_identifier.should eq(nested_id)

          events = wait_for_recorded(log, nested, [
            "session:started", "session:resumed", "session:ended", "session:ended",
            "turn:initiated", "turn:initiated", "turn:completed", "turn:completed",
          ])
          events.select { |(id, _)| id == root }.should be_empty
          types = events.select { |(id, _)| id == nested }.map(&.[1])
          types.should contain("session:resumed")
          types.count("turn:initiated").should eq(2)
          types.count("turn:completed").should eq(2)
        end

        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([root_pid])
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(root_id)
      end
    end

    it "still resumes the root into the root, with the startup it fired first, beside a nested claude" do
      root_id = "env-inherit-root-resume-#{rand(100000)}"
      nested_id = "env-inherit-root-resume-nested-#{rand(100000)}"
      startup_id = "env-inherit-root-resume-startup-#{rand(100000)}"

      with_recorded_timeline do |log|
        run_binary(
          ["on-startup"],
          stdin: {"session_id" => root_id, "source" => "startup"}.to_json,
          extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
        )
        root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!

        run_hooks_as_one_claude(root_id, [
          {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
        ])
        nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
        nested.should_not eq(root)

        # Galaxy relaunches the root with --resume; should startup fire first,
        # under an id of its own, it is filed apart until the resume.
        resumed_pid = run_hooks_as_one_claude(root_id, [
          {"on-startup", {"session_id" => startup_id, "source" => "startup"}},
          {"on-resume", {"session_id" => root_id, "source" => "resume"}},
          {"on-user-prompt-submit", {"session_id" => root_id, "prompt" => "the root's resumed turn"}},
          {"on-stop", {"session_id" => root_id}},
        ])

        GalaxyLedger::Database.resolve_claude_pid(resumed_pid).should eq(root)
        GalaxyLedger::Database.resolve_session_identifier(startup_id).should eq(root)
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(root_id)

        wait_for_recorded(log, nested, ["session:started"])
        events = wait_for_recorded(log, root, ["session:resumed", "turn:initiated", "turn:completed"])
        events.select { |(id, _)| id == nested }.map(&.[1]).should eq(["session:started"])
      end

      GalaxyLedger::Database.list_sessions.size.should eq(2)
      nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
      GalaxyLedger::Database.session_identifiers(nested).should eq([nested_id])
      GalaxyLedger::Database.get_session_by_id(nested).not_nil!
        .current_session_identifier.should eq(nested_id)
    end

    it "still gives the root its subagents, message display, turn text and a galaxy CLI lookup, beside a nested claude" do
      root_id = "env-inherit-root-extras-#{rand(100000)}"
      nested_id = "env-inherit-root-extras-nested-#{rand(100000)}"

      with_recorded_timeline do |log|
        with_recorded_agents do |agents_log|
          run_binary(
            ["on-startup"],
            stdin: {"session_id" => root_id, "source" => "startup"}.to_json,
            extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
          )
          root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!

          run_hooks_as_one_claude(root_id, [
            {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
            {"on-user-prompt-submit", {"session_id" => nested_id, "prompt" => "the nested claude's turn"}},
            {"on-subagent-start", {"session_id" => nested_id, "agent_id" => "nested-agent", "agent_type" => "general-purpose"}},
          ])
          nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
          nested.should_not eq(root)

          root_env = {"CLAUDE_CLI_SESSION_ID" => root_id}
          # The agent speaks with no turn open, so the message's display opens one.
          run_binary(["on-message-display"], stdin: {"session_id" => root_id}.to_json, extra_env: root_env)
          GalaxyLedger::Hooks::TurnState.exists?(root_id).should be_true
          run_binary(["on-stop"], stdin: {"session_id" => root_id, "last_assistant_message" => "the root's shown reply"}.to_json, extra_env: root_env)

          run_binary(["on-user-prompt-submit"], stdin: {"session_id" => root_id, "prompt" => "the root's own prompt"}.to_json, extra_env: root_env)
          agent = {"session_id" => root_id, "agent_id" => "root-agent", "agent_type" => "general-purpose"}
          run_binary(["on-subagent-start"], stdin: agent.to_json, extra_env: root_env)
          run_binary(["on-subagent-stop"], stdin: agent.merge({"last_assistant_message" => "the agent's report"}).to_json, extra_env: root_env)
          run_binary(["on-stop"], stdin: {"session_id" => root_id, "last_assistant_message" => "the root's answer"}.to_json, extra_env: root_env)

          # What `galaxy session whoami` asks, from a Bash tool under the root's claude.
          run_binary(["resolve-session", "--pid", Process.pid.to_s])[:output].strip.should eq(root.to_s)
          run_binary(["resolve-session", "--session", root_id])[:output].strip.should eq(root.to_s)

          wait_for_recorded(log, nested, ["session:started", "turn:initiated"])
          events = wait_for_recorded(log, root, [
            "session:started", "turn:initiated", "turn:initiated", "turn:completed", "turn:completed",
          ])
          root_types = events.select { |(id, _)| id == root }.map(&.[1])
          root_types.count("turn:initiated").should eq(2)
          root_types.count("turn:completed").should eq(2)
          root_types.should_not contain("turn:abandoned")
          File.read(log).should contain("--ledger-session-id #{root} --event-type turn:initiated --source galaxy-ledger/message-display")
          texts = recorded_details(log, root, "turn:completed")
          texts.any?(&.includes?("the root's shown reply")).should be_true
          texts.any? { |text| text.includes?("the root's own prompt") && text.includes?("the root's answer") }.should be_true

          calls = wait_for_agents(agents_log, [
            "start --ledger-session-id #{root} --agent-id root-agent",
            "stop --ledger-session-id #{root} --agent-id root-agent",
            "start --ledger-session-id #{nested} --agent-id nested-agent",
          ])
          calls.select(&.includes?("root-agent")).all?(&.includes?("--ledger-session-id #{root} ")).should be_true
          calls.select(&.includes?("nested-agent")).all?(&.includes?("--ledger-session-id #{nested} ")).should be_true
        end
      end

      root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!
      GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
      GalaxyLedger::Database.session_pids(root).should eq([Process.pid.to_i64])
    ensure
      GalaxyLedger::Hooks::TurnState.delete(root_id) if root_id
    end

    it "still adopts the root's own background fork, and keeps its parallel one with the root, beside a nested claude" do
      root_id = "env-inherit-root-forks-#{rand(100000)}"
      nested_id = "env-inherit-root-forks-nested-#{rand(100000)}"
      parallel_id = "env-inherit-root-forks-parallel-#{rand(100000)}"
      handoff_id = "env-inherit-root-forks-handoff-#{rand(100000)}"
      no_wait = {"GALAXY_FORK_HANDOFF_WAIT_MS" => "0"}

      with_recorded_timeline do |log|
        run_binary(
          ["on-startup"],
          stdin: {"session_id" => root_id, "source" => "startup"}.to_json,
          extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
        )
        root = GalaxyLedger::Database.resolve_session_identifier(root_id).not_nil!
        run_hooks_as_one_claude(root_id, [{"on-startup", {"session_id" => nested_id, "source" => "startup"}}])
        nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
        root_env = {"CLAUDE_CLI_SESSION_ID" => root_id}

        # A worker that runs beside the root, which keeps its turns.
        with_fork_transcripts(root_id, root_id, parallel_id, handed_off: false) do |path|
          worker_pid = run_hooks_as_one_claude(root_id, [
            {"on-fork", {"session_id" => parallel_id, "source" => "fork", "transcript_path" => path}},
            {"on-user-prompt-submit", {"session_id" => parallel_id, "prompt" => "the parallel worker's turn"}},
            {"on-stop", {"session_id" => parallel_id}},
          ], no_wait)
          GalaxyLedger::Database.resolve_claude_pid(worker_pid).should eq(root)
          GalaxyLedger::Database.resolve_session_identifier(parallel_id).should eq(root)
        end
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(root_id)
        run_binary(["on-user-prompt-submit"], stdin: {"session_id" => root_id, "prompt" => "the root's turn beside it"}.to_json, extra_env: root_env)
        run_binary(["on-stop"], stdin: {"session_id" => root_id}.to_json, extra_env: root_env)

        # A worker the root's conversation is handed to.
        with_fork_transcripts(root_id, root_id, handoff_id, handed_off: true) do |path|
          handoff_pid = run_hooks_as_one_claude(root_id, [
            {"on-fork", {"session_id" => handoff_id, "source" => "fork", "transcript_path" => path}},
            {"on-user-prompt-submit", {"session_id" => handoff_id, "prompt" => "the handed-off turn"}},
            {"on-stop", {"session_id" => handoff_id}},
          ], no_wait)
          GalaxyLedger::Database.resolve_claude_pid(handoff_pid).should eq(root)
        end
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(handoff_id)

        wait_for_recorded(log, nested, ["session:started"])
        events = wait_for_recorded(log, root, [
          "session:started", "session:forked", "turn:initiated", "turn:initiated", "turn:completed", "turn:completed",
        ])
        root_types = events.select { |(id, _)| id == root }.map(&.[1])
        root_types.should contain("session:forked")
        root_types.count("turn:initiated").should eq(2)
        root_types.count("turn:completed").should eq(2)
        events.select { |(id, _)| id == nested }.map(&.[1]).should eq(["session:started"])
      end

      nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
      GalaxyLedger::Database.session_identifiers(nested).should eq([nested_id])
    end

    it "keeps a nested claude's parallel background fork with the nested claude" do
      root_id = "env-inherit-worker-root-#{rand(100000)}"
      nested_id = "env-inherit-worker-nested-#{rand(100000)}"
      worker_id = "env-inherit-worker-fork-#{rand(100000)}"

      with_fake_claude do |root_pid|
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: root_pid)
        flush_wal_for(root_id)

        with_recorded_timeline do |log|
          run_hooks_as_one_claude(root_id, [{"on-startup", {"session_id" => nested_id, "source" => "startup"}}])
          nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!
          nested.should_not eq(root)

          with_fork_transcripts(nested_id, nested_id, worker_id, handed_off: false) do |path|
            worker_pid = run_hooks_as_one_claude(root_id, [
              {"on-fork", {"session_id" => worker_id, "source" => "fork", "transcript_path" => path}},
              {"on-user-prompt-submit", {"session_id" => worker_id, "prompt" => "the worker's turn"}},
              {"on-subagent-start", {"session_id" => worker_id, "agent_id" => "worker-agent", "agent_type" => "general-purpose"}},
              {"on-stop", {"session_id" => worker_id}},
              {"on-session-end", {"session_id" => worker_id, "reason" => "other"}},
            ], {"GALAXY_FORK_HANDOFF_WAIT_MS" => "0"})

            GalaxyLedger::Database.resolve_claude_pid(worker_pid).should eq(nested)
            GalaxyLedger::Database.resolve_session_identifier(worker_id).should eq(nested)
          end
          GalaxyLedger::Database.get_session_by_id(nested).not_nil!
            .current_session_identifier.should eq(nested_id)

          events = wait_for_recorded(log, nested, ["session:started"])
          events.select { |(id, _)| id == root }.should be_empty
        end

        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([root_pid])
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(root_id)
      end
    end

    it "keeps a nested claude's resume under a new id, as --fork-session makes, in a session of its own" do
      root_id = "env-inherit-forked-root-#{rand(100000)}"
      nested_id = "env-inherit-forked-nested-#{rand(100000)}"
      fork_id = "env-inherit-forked-fork-#{rand(100000)}"

      with_fake_claude do |root_pid|
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: root_pid)
        flush_wal_for(root_id)

        with_recorded_timeline do |log|
          run_hooks_as_one_claude(root_id, [
            {"on-startup", {"session_id" => nested_id, "source" => "startup"}},
            {"on-session-end", {"session_id" => nested_id, "reason" => "other"}},
          ])
          nested = GalaxyLedger::Database.resolve_session_identifier(nested_id).not_nil!

          fork_pid = run_hooks_as_one_claude(root_id, [
            {"on-fork", {"session_id" => fork_id, "source" => "fork", "transcript_path" => resumed_fork_transcript(fork_id)}},
            {"on-message-display", {"session_id" => fork_id}},
            {"on-stop", {"session_id" => fork_id, "last_assistant_message" => "the fork's reply"}},
            {"on-user-prompt-submit", {"session_id" => fork_id, "prompt" => "the fork's turn"}},
            {"on-stop", {"session_id" => fork_id}},
            {"on-session-end", {"session_id" => fork_id, "reason" => "other"}},
          ], {"GALAXY_FORK_HANDOFF_WAIT_MS" => "0"})

          forked = GalaxyLedger::Database.resolve_session_identifier(fork_id).not_nil!
          [root, nested].should_not contain(forked)
          GalaxyLedger::Database.resolve_claude_pid(fork_pid).should eq(forked)

          events = wait_for_recorded(log, forked, [
            "session:started", "turn:initiated", "turn:initiated", "turn:completed", "turn:completed", "session:ended",
          ])
          events.select { |(id, _)| id == root }.should be_empty
          types = events.select { |(id, _)| id == forked }.map(&.[1])
          ["session:started", "session:ended"].each { |type| types.should contain(type) }
          types.count("turn:initiated").should eq(2)
          GalaxyLedger::Database.session_identifiers(nested).should eq([nested_id])
        end

        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([root_pid])
        GalaxyLedger::Database.get_session_by_id(root).not_nil!
          .current_session_identifier.should eq(root_id)
      end
    end
  end
end
