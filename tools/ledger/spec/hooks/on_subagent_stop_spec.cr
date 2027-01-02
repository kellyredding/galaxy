require "../spec_helper"

describe "OnSubagentStop GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    GalaxyLedger::Database.create_session(
      "skip-stop-#{Random.rand(10000)}", claude_pid: Process.pid.to_i64)
    new_id = "skip-stop-new-#{Random.rand(10000)}"

    hook_input = {
      "session_id"             => new_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(["on-subagent-stop"], stdin: hook_input, extra_env: {"GALAXY_SKIP_HOOKS" => "1"})
    result[:status].should eq(0)
    result[:output].strip.should eq("")
    # Resolving the session, which comes first, would file the new id on it.
    GalaxyLedger::Database.resolve_session_identifier(new_id).should be_nil
  end
end

describe GalaxyLedger::Hooks::OnSubagentStop do
  describe "#run" do
    it "creates instance successfully" do
      handler = GalaxyLedger::Hooks::OnSubagentStop.new
      handler.should be_a(
        GalaxyLedger::Hooks::OnSubagentStop,
      )
    end
  end

  describe "AGENTS_BIN" do
    it "references the AGENTS_BIN constant" do
      GalaxyLedger::Hooks::OnSubagentStop::AGENTS_BIN
        .should eq(GalaxyLedger::AGENTS_BIN.to_s)
    end
  end
end

describe "OnSubagentStop skill filtering" do
  it "skips when agent_type is empty string" do
    test_session_id =
      "stop-skill-empty-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )

    hook_input = {
      "session_id"             => test_session_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end

  it "skips when agent_type is missing" do
    test_session_id =
      "stop-skill-nil-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )

    hook_input = {
      "session_id"             => test_session_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end
end

describe "OnSubagentStop agent_id filtering" do
  it "skips when agent_id is missing" do
    test_session_id =
      "stop-no-aid-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )

    hook_input = {
      "session_id"             => test_session_id,
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end
end

describe "OnSubagentStop session resolution" do
  it "resolves session by stdin session_id" do
    test_session_id =
      "stop-resolve-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )
    flush_wal

    hook_input = {
      "session_id"             => test_session_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
  end

  it "resolves session by env var" do
    test_session_id =
      "stop-env-#{Random.rand(10000)}"
    env_id =
      "stop-env-durable-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(
      test_session_id,
    )
    GalaxyLedger::Database
      .register_session_identifier(ledger_id, env_id)
    flush_wal

    hook_input = {
      "session_id"             => "stop-env-new-#{Random.rand(10000)}",
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)
  end

  it "exits cleanly when session cannot be resolved" do
    hook_input = {
      "session_id"             => "nonexistent-#{Random.rand(10000)}",
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end
end

describe "OnSubagentStop dispatch" do
  it "dispatches to galaxy-agents stop (fire-and-forget)" do
    test_session_id =
      "stop-dispatch-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )
    flush_wal

    hook_input = {
      "session_id"             => test_session_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "The search found 20 results across the codebase.",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    # Should succeed — the no-op binary exits 0
    result[:status].should eq(0)
  end

  it "dispatches without last_message when absent" do
    test_session_id =
      "stop-no-msg-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )
    flush_wal

    hook_input = {
      "session_id"            => test_session_id,
      "agent_id"              => "a1234567890abcdef",
      "agent_type"            => "Explore",
      "agent_transcript_path" => "/tmp/agent.jsonl",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
  end

  it "dispatches without transcript path when absent" do
    test_session_id =
      "stop-no-tp-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )
    flush_wal

    hook_input = {
      "session_id"             => test_session_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_here(
      ["on-subagent-stop"], stdin: hook_input)
    result[:status].should eq(0)
  end

  it "succeeds even when galaxy-agents binary is unavailable" do
    test_session_id =
      "stop-no-bin-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id,
      claude_pid: Process.pid.to_i64,
    )
    flush_wal

    hook_input = {
      "session_id"             => test_session_id,
      "agent_id"               => "a1234567890abcdef",
      "agent_type"             => "Explore",
      "agent_transcript_path"  => "/tmp/agent.jsonl",
      "last_assistant_message" => "Done",
    }.to_json

    result = run_binary(
      ["on-subagent-stop"],
      stdin: hook_input,
      extra_env: {
        "GALAXY_AGENTS_BIN" => "/nonexistent/galaxy-agents",
      },
    )
    # Best-effort: should not crash
    result[:status].should eq(0)
  end
end

describe "OnSubagentStop hands the last message to galaxy-agents" do
  it_hands_over_whole do
    sid = "subagent-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    text = long_text

    Handover.new(
      hook: "on-subagent-stop",
      program: "GALAXY_AGENTS_BIN",
      stdin: {"session_id" => sid, "agent_id" => "a1", "agent_type" => "Explore", "last_assistant_message" => text}.to_json,
      check: ->(args : Array(String), received : String, _output : String) : Nil do
        args.should eq(["stop", "--ledger-session-id", lid.to_s, "--agent-id", "a1", "--last-message-stdin"])
        received.bytesize.should eq(text.bytesize)
        (received == text).should be_true
      end,
      went_on: ->(output : String) : Nil do
        output.should be_empty
      end,
    )
  end

  it "runs galaxy-agents with everything closed when there's no message" do
    sid = "subagent-no-message-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal

    with_transcript_dir do |dir|
      agents = dir / "agents"
      write_stand_in(agents, <<-SH)
      /usr/bin/stat -f '%HT %Hr,%Lr' > "#{dir}/in"
      /usr/bin/stat -f '%HT %Hr,%Lr' <&1 > "#{dir}/out"
      /usr/bin/stat -f '%HT %Hr,%Lr' <&2 > "#{dir}/err"
      echo "$*" | cat - "#{dir}/in" "#{dir}/out" "#{dir}/err" > "#{dir}/seen.part"
      mv "#{dir}/seen.part" "#{dir}/seen"
      SH

      run_binary(["on-subagent-stop"],
        stdin: {"session_id" => sid, "agent_id" => "a1", "agent_type" => "Explore"}.to_json,
        extra_env: {"GALAXY_AGENTS_BIN" => agents.to_s})

      deadline = Time.monotonic + 1.minute
      until File.exists?(dir / "seen")
        raise "galaxy-agents never ran" if Time.monotonic > deadline
        sleep 20.milliseconds
      end
      File.read_lines(dir / "seen")
        .should eq(["stop --ledger-session-id #{lid} --agent-id a1"] + [null_device] * 3)
    end
  end
end

describe "OnSubagentStop graceful input handling" do
  it "handles empty stdin gracefully" do
    result = run_here(
      ["on-subagent-stop"], stdin: "")
    result[:status].should eq(0)
  end

  it "handles malformed JSON stdin gracefully" do
    result = run_here(
      ["on-subagent-stop"],
      stdin: "not valid json {{{",
    )
    result[:status].should eq(0)
  end
end

describe "OnSubagentStop usage reading" do
  it "counts the agent's transcript onto its parent session" do
    with_transcript_dir do |dir|
      sid = "subagent-usage-#{Random.rand(100000)}"
      lid = GalaxyLedger::Database.create_session(sid)
      flush_wal
      Dir.mkdir_p(dir / sid / "subagents")
      path = (dir / sid / "subagents" / "agent-a1.jsonl").to_s
      File.write(path, usage_record("req-1", Time.local - 1.minute, [5, 6, 7, 8], session: sid) + "\n")

      hook_input = {
        "session_id"            => sid,
        "agent_id"              => "a1",
        "agent_type"            => "general-purpose",
        "agent_transcript_path" => path,
      }.to_json
      run_binary(["on-subagent-stop"], stdin: hook_input)[:status].should eq(0)

      wait_for_transcript_tokens(lid).should eq([5, 6, 7, 8])
    end
  end
end

describe "OnSubagentStop help" do
  it "shows help with --help flag" do
    result = run_here(
      ["on-subagent-stop", "--help"],
    )
    result[:status].should eq(0)
    result[:output].should contain("SubagentStop")
    result[:output].should contain("agent_id")
  end

  it "shows help with -h flag" do
    result = run_here(
      ["on-subagent-stop", "-h"],
    )
    result[:status].should eq(0)
    result[:output].should contain("SubagentStop")
  end
end
