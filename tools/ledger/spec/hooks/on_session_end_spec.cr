require "../spec_helper"

describe "OnSessionEnd GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    test_session_id = "skip-hooks-end-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id, claude_pid: Process.pid.to_i64)
    new_id = "skip-hooks-end-new-#{Random.rand(10000)}"

    hook_input = {
      "session_id" => new_id,
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(["on-session-end"], stdin: hook_input, extra_env: {"GALAXY_SKIP_HOOKS" => "1"})
    result[:status].should eq(0)
    result[:output].strip.should eq("")
    # Resolving the session, which comes first, would file the new id on it.
    GalaxyLedger::Database.resolve_session_identifier(new_id).should be_nil
  end
end

describe GalaxyLedger::Hooks::OnSessionEnd do
  describe "#run" do
    it "creates instance successfully" do
      handler = GalaxyLedger::Hooks::OnSessionEnd.new
      handler.should be_a(
        GalaxyLedger::Hooks::OnSessionEnd,
      )
    end
  end

  describe "CONTEXT_RESET_REASONS" do
    it "includes clear" do
      GalaxyLedger::Hooks::OnSessionEnd::CONTEXT_RESET_REASONS
        .should contain("clear")
    end

    it "does not include compact" do
      GalaxyLedger::Hooks::OnSessionEnd::CONTEXT_RESET_REASONS
        .should_not contain("compact")
    end
  end
end

describe "OnSessionEnd session resolution" do
  it "resolves session by stdin session_id" do
    test_session_id = "end-resolve-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
  end

  it "resolves session by env var" do
    test_session_id = "end-env-#{Random.rand(10000)}"
    env_id = "end-env-durable-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(
      test_session_id,
    )
    GalaxyLedger::Database.register_session_identifier(
      ledger_id, env_id,
    )

    hook_input = {
      "session_id" => "end-env-new-#{Random.rand(10000)}",
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)
  end

  # A conversation forked to a background worker leaves its first process
  # behind under the old id; that process exiting does not end the session.
  it "leaves the session alone when the ending id is not its current one" do
    left_behind = "end-left-behind-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(left_behind)
    GalaxyLedger::Database.update_session(
      ledger_id, session_identifier: "end-forked-#{Random.rand(10000)}")
    GalaxyLedger::Hooks::TurnState.write(left_behind, "uuid-left", "message")

    # So that closing the turn, were it tried, would take its file.
    result = with_silent_timeline do
      run_here(["on-session-end"], stdin: {
        "session_id" => left_behind,
        "cwd"        => "/tmp",
      }.to_json)
    end
    result[:status].should eq(0)

    # Returned before closing anything out.
    GalaxyLedger::Hooks::TurnState.exists?(left_behind).should be_true
  ensure
    GalaxyLedger::Hooks::TurnState.delete(left_behind) if left_behind
  end

  it "exits cleanly when session cannot be resolved" do
    hook_input = {
      "session_id" => "nonexistent-#{Random.rand(10000)}",
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end
end

describe "OnSessionEnd after a SessionStart hook that never finished" do
  it "records the exit of a conversation no hook made current" do
    lid, _, new_sid = session_behind_a_clear
    GalaxyLedger::Hooks::TurnState.write(new_sid, "u", "left open")

    with_recorded_timeline do |log|
      run_binary(["on-session-end"],
        stdin: {"session_id" => new_sid, "reason" => "prompt_input_exit"}.to_json,
        extra_env: {"PATH" => ENV["PATH"]})

      current_identifier_of(lid).should eq(new_sid)
      GalaxyLedger::Hooks::TurnState.exists?(new_sid).should be_false

      # Recorded with no input, so there is no detail for wait_for_record.
      deadline = Time.monotonic + 1.minute
      until File.read(log).lines.any? { |line| record_of?(line, "session:ended", "--ledger-session-id #{lid} ") }
        raise "no session:ended record came" if Time.monotonic > deadline
        sleep 20.milliseconds
      end
      File.read(log).should match(/--event-type session:ended .*"git_branch":"[^"]+"/)
    end
  end

  it "leaves the session alone for a late exit from before the clear" do
    lid, old_sid, new_sid = session_behind_a_clear
    GalaxyLedger::Database.update_session(lid, session_identifier: new_sid)
    GalaxyLedger::Hooks::TurnState.write(old_sid, "u", "before the clear")
    flush_wal

    run_binary(["on-session-end"], stdin: {"session_id" => old_sid}.to_json)

    current_identifier_of(lid).should eq(new_sid)
    GalaxyLedger::Hooks::TurnState.exists?(old_sid).should be_true
  end
end

describe "OnSessionEnd context reset guard" do
  it "skips when reason is clear" do
    test_session_id = "end-clear-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
      "reason"     => "clear",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end

  it "does not skip when reason is absent" do
    test_session_id = "end-noreason-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
    # No assertion on output — just verifying it
    # proceeds past the guard (doesn't early-return)
  end

  it "does not skip when reason is an unknown value" do
    test_session_id = "end-other-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
      "reason"     => "logout",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
  end
end

describe "OnSessionEnd graceful input handling" do
  it "handles empty stdin gracefully" do
    result = run_here(["on-session-end"], stdin: "")
    result[:status].should eq(0)
  end

  it "handles malformed JSON stdin gracefully" do
    result = run_here(
      ["on-session-end"], stdin: "not valid json {{{")
    result[:status].should eq(0)
  end
end

describe "OnSessionEnd timeline recording" do
  it "succeeds even when galaxy-timeline is unavailable" do
    test_session_id = "end-timeline-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
  end
end

describe "OnSessionEnd orphan turn cleanup" do
  around_each { |example| with_silent_timeline { example.run } }

  it "deletes orphaned turn state file during session end" do
    test_session_id = "end-orphan-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    # Create an orphaned turn state file
    GalaxyLedger::Hooks::TurnState.write(
      test_session_id,
      "orphan-uuid-end",
      "orphan message from session end",
    )

    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_true

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)

    # The orphaned turn state file should be cleaned up
    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_false
  end

  # A session ending right after a Stop leaves only the marker.
  it "clears the closed-by-Stop marker" do
    test_session_id = "end-marker-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)
    GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(test_session_id)

    run_here(["on-session-end"], stdin: {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
    }.to_json)

    GalaxyLedger::Hooks::TurnState.closed_by_stop?(test_session_id)
      .should be_false
  end

  it "succeeds when no orphaned turn state exists" do
    test_session_id = "end-no-orphan-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_false

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)
  end

  it "does not clean orphan when reason is clear" do
    test_session_id = "end-orphan-clear-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    # Create an orphaned turn state file
    GalaxyLedger::Hooks::TurnState.write(
      test_session_id,
      "orphan-uuid-clear-skip",
      "should not be cleaned",
    )

    hook_input = {
      "session_id" => test_session_id,
      "cwd"        => "/tmp",
      "reason"     => "clear",
    }.to_json

    result = run_here(
      ["on-session-end"], stdin: hook_input)
    result[:status].should eq(0)

    # Session end with reason=clear returns early (context
    # reset guard), so orphan cleanup should NOT happen —
    # on_clear handles it instead.
    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_true
  ensure
    if sid = test_session_id
      GalaxyLedger::Hooks::TurnState.delete(sid)
    end
  end
end

describe "OnSessionEnd usage reading" do
  it "reads the transcript at exit" do
    with_transcript_dir do |dir|
      sid = "end-usage-#{Random.rand(100000)}"
      lid = GalaxyLedger::Database.create_session(sid)
      flush_wal
      path = (dir / "#{sid}.jsonl").to_s
      File.write(path, usage_record("req-1", Time.local - 1.minute, [1, 1, 2, 2], session: sid) + "\n")

      hook_input = {"session_id" => sid, "transcript_path" => path, "reason" => "exit"}.to_json
      run_binary(["on-session-end"], stdin: hook_input)[:status].should eq(0)

      wait_for_transcript_tokens(lid).should eq([1, 1, 2, 2])
    end
  end

  it "still reads it when the reason is clear" do
    with_transcript_dir do |dir|
      sid = "end-usage-clear-#{Random.rand(100000)}"
      lid = GalaxyLedger::Database.create_session(sid)
      flush_wal
      path = (dir / "#{sid}.jsonl").to_s
      File.write(path, usage_record("req-1", Time.local - 1.minute, [3, 3, 4, 4], session: sid) + "\n")

      hook_input = {"session_id" => sid, "transcript_path" => path, "reason" => "clear"}.to_json
      run_binary(["on-session-end"], stdin: hook_input)[:status].should eq(0)

      wait_for_transcript_tokens(lid).should eq([3, 3, 4, 4])
    end
  end
end

describe "OnSessionEnd help" do
  it "shows help with --help flag" do
    result = run_here(["on-session-end", "--help"])
    result[:status].should eq(0)
    result[:output].should contain("SessionEnd")
    result[:output].should contain("session:ended")
  end

  it "shows help with -h flag" do
    result = run_here(["on-session-end", "-h"])
    result[:status].should eq(0)
    result[:output].should contain("SessionEnd")
  end
end
