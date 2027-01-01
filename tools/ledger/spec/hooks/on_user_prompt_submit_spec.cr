require "../spec_helper"

describe "OnUserPromptSubmit GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    ENV["GALAXY_SKIP_HOOKS"] = "1"

    session_id = "skip-hooks-test-#{rand(100000)}"

    input = {
      "session_id"      => session_id,
      "prompt"          => "Always use trailing commas in multiline structures",
      "hook_event_name" => "UserPromptSubmit",
    }.to_json

    result = run_here(["on-user-prompt-submit"], stdin: input)
    result[:status].should eq(0)
  ensure
    ENV.delete("GALAXY_SKIP_HOOKS")
  end
end

describe GalaxyLedger::Hooks::OnUserPromptSubmit do
  describe "#run" do
    # These tests verify the hook runs without error

    it "runs without error for valid prompts" do
      session_id = "user-prompt-test-#{rand(100000)}"

      input = {
        "session_id"      => session_id,
        "prompt"          => "Always use trailing commas in multiline structures",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(["on-user-prompt-submit"], stdin: input)
      result[:status].should eq(0)
    end

    it "skips empty prompts" do
      session_id = "user-prompt-test-#{rand(100000)}"

      input = {
        "session_id"      => session_id,
        "prompt"          => "",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(["on-user-prompt-submit"], stdin: input)
      result[:status].should eq(0)
    end

    it "skips whitespace-only prompts" do
      session_id = "user-prompt-test-#{rand(100000)}"

      input = {
        "session_id"      => session_id,
        "prompt"          => "   \n\t  ",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(["on-user-prompt-submit"], stdin: input)
      result[:status].should eq(0)
    end

    it "runs for short prompts" do
      session_id = "user-prompt-test-#{rand(100000)}"

      short_prompts = [
        "yes", "ok", "continue", "go ahead", "sure",
      ]
      short_prompts.each do |prompt|
        input = {
          "session_id"      => session_id,
          "prompt"          => prompt,
          "hook_event_name" => "UserPromptSubmit",
        }.to_json

        result = run_here(
          ["on-user-prompt-submit"],
          stdin: input,
        )
        result[:status].should eq(0)
      end
    end

    it "accepts prompts with exactly 10 characters" do
      session_id = "user-prompt-test-#{rand(100000)}"

      input = {
        "session_id"      => session_id,
        "prompt"          => "1234567890", # Exactly 10 chars
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(["on-user-prompt-submit"], stdin: input)
      result[:status].should eq(0)
    end

    describe "with missing or invalid input" do
      it "handles empty input gracefully" do
        result = run_here(
          ["on-user-prompt-submit"],
          stdin: "",
        )
        result[:status].should eq(0)
      end

      it "handles invalid JSON gracefully" do
        result = run_here(
          ["on-user-prompt-submit"],
          stdin: "not json",
        )
        result[:status].should eq(0)
      end

      it "handles missing session_id gracefully" do
        input = {
          "prompt" => "Some user message",
        }.to_json

        result = run_here(
          ["on-user-prompt-submit"],
          stdin: input,
        )
        result[:status].should eq(0)
      end

      it "handles missing prompt gracefully" do
        session_id = "user-prompt-test-#{rand(100000)}"

        input = {
          "session_id" => session_id,
        }.to_json

        result = run_here(
          ["on-user-prompt-submit"],
          stdin: input,
        )
        result[:status].should eq(0)
      end
    end
  end

  describe "turn state file management" do
    test_session_id = "turn-test-#{Random.rand(100000)}"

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
    end

    it "writes turn state file for matching session" do
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      input = {
        "session_id"      => test_session_id,
        "prompt"          => "Tell me about the codebase architecture",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_binary(
        ["on-user-prompt-submit"],
        stdin: input,
      )
      result[:status].should eq(0)

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should_not be_nil
      state = state.not_nil!
      state.user_message.should eq(
        "Tell me about the codebase architecture",
      )
      state.uuid.should_not be_empty
    end

    it "writes turn state file for short prompts" do
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      input = {
        "session_id"      => test_session_id,
        "prompt"          => "yes",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(
        ["on-user-prompt-submit"],
        stdin: input,
      )
      result[:status].should eq(0)

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should_not be_nil
      state = state.not_nil!
      state.user_message.should eq("yes")
      state.uuid.should_not be_empty
    end

    it "writes turn state for task-notification prompts" do
      # Task-notifications now flow through the normal turn-
      # tracking path so the timeline view shows duration bars
      # for agent-response turns. Source is tagged distinctly
      # so the timeline can distinguish them from user-authored
      # turns.
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      input = {
        "session_id"      => test_session_id,
        "prompt"          => "<task-notification>\n<task-id>abc123</task-id>\n<status>completed</status>\n</task-notification>",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(
        ["on-user-prompt-submit"],
        stdin: input,
      )
      result[:status].should eq(0)

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should_not be_nil
      state = state.not_nil!
      state.user_message.should start_with(
        "<task-notification>",
      )
      state.uuid.should_not be_empty
    end

    it "skips turn state for task-notification when active" do
      # When a turn is already in progress (e.g., a fast
      # background agent completes mid-user-turn), the
      # task-notification must NOT overwrite the in-flight
      # TurnState — that would orphan the original turn's
      # initiated_at and break follow-up attribution.
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      # Simulate an active user turn by pre-writing TurnState
      original_uuid = "original-turn-uuid"
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id, original_uuid, "user said hello"
      )

      input = {
        "session_id"      => test_session_id,
        "prompt"          => "<task-notification>\n<task-id>abc</task-id>\n</task-notification>",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(
        ["on-user-prompt-submit"],
        stdin: input,
      )
      result[:status].should eq(0)

      # Original TurnState must be preserved
      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should_not be_nil
      state.not_nil!.uuid.should eq(original_uuid)
      state.not_nil!.user_message.should eq("user said hello")
    end

    it "skips turn state for mismatched session_id" do
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      # Use a different session_id in the hook input
      # than the one registered in the ledger
      input = {
        "session_id"      => "different-session-id",
        "prompt"          => "This should not create a state file",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json

      result = run_here(
        ["on-user-prompt-submit"],
        stdin: input,
      )
      result[:status].should eq(0)

      GalaxyLedger::Hooks::TurnState.exists?(
        "different-session-id",
      ).should be_false
    end

    it "preserves original turn state on follow-up prompts" do
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      # First prompt creates state
      input1 = {
        "session_id"      => test_session_id,
        "prompt"          => "First message starts the turn",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json
      run_here(
        ["on-user-prompt-submit"],
        stdin: input1,
      )

      first_state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!
      first_uuid = first_state.uuid

      # Follow-up while turn is in progress — should
      # NOT overwrite state (TurnState file exists)
      input2 = {
        "session_id"      => test_session_id,
        "prompt"          => "Also check the tests please",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json
      run_here(
        ["on-user-prompt-submit"],
        stdin: input2,
      )

      # State should still have the original turn's
      # UUID and user message
      preserved = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!

      preserved.uuid.should eq(first_uuid)
      preserved.user_message.should eq(
        "First message starts the turn",
      )
    end

    it "creates new turn state after previous turn ends" do
      ledger_id = GalaxyLedger::Database.create_session(
        test_session_id,
      )
      flush_wal

      # First turn
      input1 = {
        "session_id"      => test_session_id,
        "prompt"          => "First turn message here",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json
      run_here(
        ["on-user-prompt-submit"],
        stdin: input1,
      )

      first_state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!
      first_uuid = first_state.uuid

      # Simulate on_stop clearing the state file
      GalaxyLedger::Hooks::TurnState.delete(
        test_session_id,
      )

      # Second turn — should create fresh state
      input2 = {
        "session_id"      => test_session_id,
        "prompt"          => "Second turn after idle",
        "hook_event_name" => "UserPromptSubmit",
      }.to_json
      run_here(
        ["on-user-prompt-submit"],
        stdin: input2,
      )

      second_state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!

      second_state.uuid.should_not eq(first_uuid)
      second_state.user_message.should eq(
        "Second turn after idle",
      )
    end
  end

  describe "CLI help" do
    it "shows help with -h flag" do
      result = run_here(["on-user-prompt-submit", "-h"])
      result[:status].should eq(0)

      result[:output].should contain("on-user-prompt-submit")
      result[:output].should contain("UserPromptSubmit")
      result[:output].should contain("USAGE")
      result[:output].should contain("prompt")
      result[:output].should contain("BEHAVIOR")
    end

    it "shows help with --help flag" do
      result = run_here(
        ["on-user-prompt-submit", "--help"],
      )
      result[:status].should eq(0)
      result[:output].should contain("on-user-prompt-submit")
    end
  end
end

describe "OnUserPromptSubmit late from before a clear" do
  it "leaves the new id current and opens no turn for the old one" do
    lid, old_sid, new_sid = session_behind_a_clear
    GalaxyLedger::Database.update_session(lid, session_identifier: new_sid)
    flush_wal

    run_binary(["on-user-prompt-submit"],
      stdin: {"session_id" => old_sid, "prompt" => "sent before the clear"}.to_json)

    current_identifier_of(lid).should eq(new_sid)
    GalaxyLedger::Hooks::TurnState.exists?(old_sid).should be_false
    GalaxyLedger::Hooks::TurnState.pending?(old_sid).should be_false
  end
end

describe "OnUserPromptSubmit hands the prompt to the timeline" do
  it_hands_over_whole do
    sid = "prompt-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    text = long_text

    Handover.new(
      hook: "on-user-prompt-submit",
      stdin: {"session_id" => sid, "prompt" => text}.to_json,
      check: ->(args : Array(String), received : String, _output : String) : Nil do
        uuid = GalaxyLedger::Hooks::TurnState.read(sid).not_nil!.uuid
        args.should eq(["record", "--ledger-session-id", lid.to_s, "--event-type", "turn:initiated",
                        "--source", "galaxy-ledger", "--duration-identifier", "turn--#{uuid}", "--detail-data-stdin"])
        should_be_detail(received, {"user_message" => text})
      end,
      went_on: ->(_output : String) : Nil do
        (GalaxyLedger::Hooks::TurnState.read(sid).not_nil!.user_message == text).should be_true
      end,
    )
  end
end
