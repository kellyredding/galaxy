require "../spec_helper"

describe "OnStopFailure GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    session_id = "skip-hooks-test-#{Random.rand(100000)}"
    GalaxyLedger::Database.create_session(session_id)
    GalaxyLedger::Hooks::TurnState.write(session_id, "u", "failing")

    input = {
      "session_id"             => session_id,
      "transcript_path"        => "/tmp/fake.jsonl",
      "hook_event_name"        => "StopFailure",
      "last_assistant_message" => "Error occurred",
    }.to_json

    result = run_here(
      ["on-stop-failure"],
      stdin: input,
      extra_env: {"GALAXY_SKIP_HOOKS" => "1"},
    )
    result[:status].should eq(0)
    # Without the skip, the open turn would be failed and taken away.
    GalaxyLedger::Hooks::TurnState.exists?(session_id).should be_true
  ensure
    GalaxyLedger::Hooks::TurnState.delete(session_id) if session_id
  end
end

describe GalaxyLedger::Hooks::OnStopFailure do
  describe "#run" do
    it "creates instance successfully" do
      handler = GalaxyLedger::Hooks::OnStopFailure.new
      handler.should be_a(
        GalaxyLedger::Hooks::OnStopFailure,
      )
    end
  end
end

describe "OnStopFailure turn state consumption" do
  test_session_id = "stop-failure-test-#{Random.rand(100000)}"

  before_each do
    GalaxyLedger::Database.delete_session(
      test_session_id,
    )
    GalaxyLedger::Hooks::TurnState.delete(
      test_session_id,
    )
  end

  after_each do
    GalaxyLedger::Database.delete_session(
      test_session_id,
    )
    GalaxyLedger::Hooks::TurnState.delete(
      test_session_id,
    )
    GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(test_session_id)
  end

  # A turn that began when the transcripts here do, so their errors are its own.
  open_turn = ->(message : String) do
    File.write(GalaxyLedger::Hooks::TurnState.state_path(test_session_id), {
      "uuid"         => "u",
      "user_message" => message,
      "initiated_at" => transcript_stamp(0),
    }.to_json)
  end

  # The failure is displayed like any Stop hook's output, and that display
  # fires MessageDisplay with no turn open.
  it "marks the session closed by Stop, whether or not a turn was open" do
    GalaxyLedger::Database.create_session(test_session_id)
    flush_wal
    input = {"session_id"      => test_session_id,
             "hook_event_name" => "StopFailure"}.to_json

    run_here(["on-stop-failure"], stdin: input)
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(test_session_id)
      .should be_true

    GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(test_session_id)
    GalaxyLedger::Hooks::TurnState.write(test_session_id, "u", "failing")
    run_here(["on-stop-failure"], stdin: input)
    GalaxyLedger::Hooks::TurnState.exists?(test_session_id).should be_false
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(test_session_id)
      .should be_true
  end

  it "deletes turn state file when it exists" do
    # Create session and state file
    ledger_id = GalaxyLedger::Database.create_session(
      test_session_id,
    )
    flush_wal

    GalaxyLedger::Hooks::TurnState.write(
      test_session_id,
      "fail-uuid-123",
      "This will fail",
    )

    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_true

    input = {
      "session_id"             => test_session_id,
      "transcript_path"        => "/tmp/fake.jsonl",
      "hook_event_name"        => "StopFailure",
      "last_assistant_message" => "API error",
    }.to_json

    result = run_here(
      ["on-stop-failure"],
      stdin: input,
    )
    result[:status].should eq(0)

    # State file should be consumed (deleted)
    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_false
  end

  # The API error is already the transcript's last record, and must not be
  # read as the end of an earlier turn.
  it "lists on turn:failed what the failed turn took in" do
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    open_turn.call("the prompt")
    flush_wal

    with_transcript([
      turn_end_record(0),
      typed_record("the prompt", 1),
      reply_record(2),
      queue_record("enqueue", 3, session: test_session_id),
      queue_record("enqueue", 4, "still waiting", session: test_session_id),
      folded_record("sent mid-turn", 3, 5),
      reply_record(6, api_error: true),
    ]) do |t|
      with_recorded_timeline do |log|
        run_here(["on-stop-failure"], stdin: {
          "session_id"      => test_session_id,
          "transcript_path" => t,
        }.to_json)

        detail = wait_for_record(log, "turn:failed", "--ledger-session-id #{ledger_id} ")
        detail.as_h.keys.sort
          .should eq(["error", "follow_up_messages", "user_message"])
        detail["follow_up_messages"].as_a.map(&.["content"].as_s)
          .should eq(["sent mid-turn"])
      end
    end
  end

  # Claude Code writes past the API error before this hook reads the file.
  it "lists only the failed turn's when the next turn is already written" do
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    open_turn.call("the prompt")
    flush_wal

    with_transcript([
      typed_record("the prompt", 0),
      queue_record("enqueue", 1, "sent mid-turn", session: test_session_id),
      folded_record("sent mid-turn", 1, 2),
      queue_record("enqueue", 3, "the next prompt", session: test_session_id),
      reply_record(4, api_error: true),
      turn_end_record(5),
      delivered_record("the next prompt", 3, 6),
    ]) do |t|
      with_recorded_timeline do |log|
        run_here(["on-stop-failure"], stdin: {
          "session_id"      => test_session_id,
          "transcript_path" => t,
        }.to_json)

        wait_for_record(log, "turn:failed", "--ledger-session-id #{ledger_id} ")["follow_up_messages"]
          .as_a.map(&.["content"].as_s).should eq(["sent mid-turn"])
      end
    end
  end

  it "doesn't list the queued prompt that started the failed turn" do
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    open_turn.call("queued prompt")
    flush_wal

    with_transcript([
      queue_record("enqueue", 0, "queued prompt", session: test_session_id),
      delivered_record("queued prompt", 0, 1),
      reply_record(2, api_error: true),
    ]) do |t|
      with_recorded_timeline do |log|
        run_here(["on-stop-failure"], stdin: {
          "session_id"      => test_session_id,
          "transcript_path" => t,
        }.to_json)

        wait_for_record(log, "turn:failed", "--ledger-session-id #{ledger_id} ")["follow_up_messages"]
          .as_a.should be_empty
      end
    end
  end

  it "runs cleanly when no state file exists" do
    ledger_id = GalaxyLedger::Database.create_session(
      test_session_id,
    )
    flush_wal

    input = {
      "session_id"             => test_session_id,
      "transcript_path"        => "/tmp/fake.jsonl",
      "hook_event_name"        => "StopFailure",
      "last_assistant_message" => "Error",
    }.to_json

    result = run_here(
      ["on-stop-failure"],
      stdin: input,
    )
    result[:status].should eq(0)
  end

  it "handles empty input gracefully" do
    result = run_here(
      ["on-stop-failure"],
      stdin: "",
    )
    result[:status].should eq(0)
  end

  it "handles invalid JSON gracefully" do
    result = run_here(
      ["on-stop-failure"],
      stdin: "not json",
    )
    result[:status].should eq(0)
  end

  describe "CLI help" do
    it "shows help with -h flag" do
      result = run_here(["on-stop-failure", "-h"])
      result[:status].should eq(0)

      result[:output].should contain("on-stop-failure")
      result[:output].should contain("StopFailure")
      result[:output].should contain("turn:failed")
    end

    it "shows help with --help flag" do
      result = run_here(["on-stop-failure", "--help"])
      result[:status].should eq(0)
      result[:output].should contain("on-stop-failure")
    end
  end
end

describe "OnStopFailure after a SessionStart hook that never finished" do
  it "fails the turn under the new id" do
    lid, _, new_sid = session_behind_a_clear
    GalaxyLedger::Hooks::TurnState.write(new_sid, "u", "failing")

    with_recorded_timeline do |log|
      run_binary(["on-stop-failure"], stdin: {"session_id" => new_sid}.to_json)

      current_identifier_of(lid).should eq(new_sid)
      GalaxyLedger::Hooks::TurnState.exists?(new_sid).should be_false
      wait_for_record(log, "turn:failed", "--ledger-session-id #{lid} ")
    end
  end
end

describe "OnStopFailure hands the failed turn to the timeline" do
  it_hands_over_whole do
    sid = "stop-failure-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    text = long_text
    GalaxyLedger::Hooks::TurnState.write(sid, "u", text)

    Handover.new(
      hook: "on-stop-failure",
      stdin: {"session_id" => sid}.to_json,
      check: ->(args : Array(String), received : String, _output : String) : Nil do
        args.should eq(["record", "--ledger-session-id", lid.to_s, "--event-type", "turn:failed",
                        "--source", "galaxy-ledger", "--duration-identifier", "turn--u", "--detail-data-stdin"])
        should_be_detail(received, {"user_message" => text, "follow_up_messages" => [] of String, "error" => true})
      end,
      went_on: ->(_output : String) : Nil do
        GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
      end,
    )
  end
end
