require "../spec_helper"

# Ends the turn and runs the display hook as soon as its state file has gone,
# from the record of its end, which Stop starts before removing the file.
private def stop_with_display_in_gap(sid : String, transcript : String)
  shown = File.tempname("display-in-gap", ".shown")
  display_in_gap = <<-SH
    case "$*" in *"--event-type turn:completed "*)
      n=0
      while [ -e "#{GalaxyLedger::Hooks::TurnState.state_path(sid)}" ] && [ $((n += 1)) -le 6000 ]; do sleep 0.01; done
      printf '%s' '{"session_id":"#{sid}"}' | "#{BINARY_PATH}" on-message-display
      : > "#{shown}"
    esac
    SH

  with_recorded_timeline(display_in_gap) do
    run_binary(["on-stop"], stdin: {
      "session_id"             => sid,
      "transcript_path"        => transcript,
      "last_assistant_message" => "Done.",
    }.to_json)

    deadline = Time.monotonic + 1.minute
    until File.exists?(shown)
      raise "the display hook never ran" if Time.monotonic > deadline
      sleep 5.milliseconds
    end
  end
ensure
  File.delete?(shown) if shown
end

# A transcript that is a named pipe nothing is written to: whatever reads it
# waits, and `reading` appears once something has opened it.
private def with_held_transcript(&)
  pipe = File.tempname("stop-transcript", ".pipe")
  reading = "#{pipe}.reading"
  LibC.mkfifo(pipe, 0o600).should eq(0)
  writer = Process.new("/bin/dash", ["-c", %(exec 3>"$0"; : > "$1"; exec sleep 600), pipe, reading])
  begin
    yield pipe, reading
  ensure
    writer.signal(Signal::KILL) rescue nil
    writer.wait
    File.delete?(pipe)
    File.delete?(reading)
  end
end

describe "OnStop GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    test_session_id = "skip-hooks-test-#{Random.rand(10000)}"

    # Ensure session record exists for FK constraints
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)

    # Create test transcript file
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Response"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input, extra_env: {"GALAXY_SKIP_HOOKS" => "1"})
    result[:status].should eq(0)
    result[:output].should be_empty

    # Clean up
    File.delete(transcript_file.path)
    GalaxyLedger::Database.delete_session(test_session_id)
  end
end

describe GalaxyLedger::Hooks::OnStop do
  describe "#run" do
    it "creates instance successfully" do
      handler = GalaxyLedger::Hooks::OnStop.new
      handler.should be_a(GalaxyLedger::Hooks::OnStop)
    end
  end
end

describe "OnStop last exchange capture" do
  test_session_id = "on-stop-test-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    # Ensure session record exists for FK constraints
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "does not capture last exchange synchronously (capture moved to async subprocess)" do
    # Create test transcript file
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Add authentication"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "I'll help you add authentication to the app."}}\n|)
    transcript_file.close

    # Run on-stop with stdin providing session_id and transcript_path
    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    # Clean up
    File.delete(transcript_file.path)
  end

  it "returns early when stop_hook_active is true" do
    # Create test transcript file
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "message": {"role": "user", "content": "Test"}}\n|)
    transcript_file.close

    # Run on-stop with stop_hook_active = true
    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => true,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    # Clean up
    File.delete(transcript_file.path)
  end

  it "handles non-existent transcript gracefully" do
    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => "/nonexistent/path/transcript.jsonl",
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0) # Should not crash

  end

  it "handles empty stdin gracefully" do
    result = run_here(["on-stop"], stdin: "")
    result[:status].should eq(0)
  end

  it "handles malformed JSON stdin gracefully" do
    result = run_here(["on-stop"], stdin: "not valid json {{{")
    result[:status].should eq(0)
  end
end

describe "OnStop JSON output format" do
  test_session_id = "json-output-test-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "outputs valid JSON with decision and systemMessage keys" do
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Add authentication"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "I'll help you add authentication."}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    json = JSON.parse(result[:output])
    json["decision"].as_s.should eq("approve")
    json.as_h.has_key?("systemMessage").should be_true

    File.delete(transcript_file.path)
  end

  it "always outputs decision approve" do
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response"}}\n|)
    transcript_file.close

    # Test with various context percentages — decision should always be "approve"
    [0.0, 50.0, 75.0, 90.0].each do |pct|
      status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": #{pct}}}|)
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      hook_input = {
        "session_id"       => test_session_id,
        "transcript_path"  => transcript_file.path,
        "stop_hook_active" => false,
      }.to_json

      result = run_here(["on-stop"], stdin: hook_input)
      json = JSON.parse(result[:output])
      json["decision"].as_s.should eq("approve")
    end

    File.delete(transcript_file.path)
  end

  it "does not include Exchange captured (capture moved to async subprocess)" do
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Add authentication"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "I'll help you add authentication."}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    # Exchange capture is now done in the async subprocess, not the stop hook
    json["systemMessage"].as_s.should_not contain("Exchange captured")

    File.delete(transcript_file.path)
  end
end

describe "OnStop context indicators" do
  test_session_id = "context-indicator-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "shows no context indicator when context is 0% (no metrics)" do
    # Session exists but no metrics written (context_percentage defaults to 0.0)
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should_not contain("Context")
    msg.should_not contain("⚠️")
    msg.should_not contain("🔥")

    File.delete(transcript_file.path)
  end

  it "shows no context indicator when context is below warning threshold" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 34.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should_not contain("Context")
    msg.should_not contain("⚠️")
    msg.should_not contain("🔥")

    File.delete(transcript_file.path)
  end

  it "shows no context indicator at 69% (just below warning threshold)" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 69.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should_not contain("Context")

    File.delete(transcript_file.path)
  end

  it "shows warning at threshold boundary (70%)" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 70.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("⚠️")
    msg.should contain("Context 70%")
    msg.should contain("consider /clear soon")

    File.delete(transcript_file.path)
  end

  it "shows warning when context is in warning range (75%)" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 75.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("⚠️")
    msg.should contain("Context 75%")
    msg.should contain("consider /clear soon")

    File.delete(transcript_file.path)
  end

  it "shows warning at 84% (just below critical threshold)" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 84.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("⚠️")
    msg.should contain("Context 84%")
    msg.should contain("consider /clear soon")
    msg.should_not contain("auto-compact")

    File.delete(transcript_file.path)
  end

  it "shows critical at threshold boundary (85%)" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 85.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("🔥")
    msg.should contain("Context 85%")

    File.delete(transcript_file.path)
  end

  it "shows critical when context exceeds critical threshold (90%)" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 90.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("🔥")
    msg.should contain("Context 90%")

    File.delete(transcript_file.path)
  end

  it "shows auto-compact message when autoCompactEnabled is true" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 90.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    # Create isolated .claude.json with auto-compact enabled
    claude_json = File.tempfile("claude", ".json")
    claude_json.print({"autoCompactEnabled" => true}.to_json)
    claude_json.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input, extra_env: {
      "GALAXY_CLAUDE_JSON_PATH" => claude_json.path,
    })
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("🔥")
    msg.should contain("will auto-compact soon")
    msg.should_not contain("/clear now")

    File.delete(transcript_file.path)
    File.delete(claude_json.path)
  end

  it "shows /clear message when autoCompactEnabled is false" do
    status = GalaxyLedger::ContextStatus.from_json(%|{"context": {"percentage": 90.0}}|)
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test message here"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Test response here"}}\n|)
    transcript_file.close

    # Create isolated .claude.json with auto-compact disabled
    claude_json = File.tempfile("claude", ".json")
    claude_json.print({"autoCompactEnabled" => false}.to_json)
    claude_json.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input, extra_env: {
      "GALAXY_CLAUDE_JSON_PATH" => claude_json.path,
    })
    json = JSON.parse(result[:output])
    msg = json["systemMessage"].as_s
    msg.should contain("🔥")
    msg.should contain("context nearly full")
    msg.should contain("/clear now")
    msg.should_not contain("auto-compact")

    File.delete(transcript_file.path)
    File.delete(claude_json.path)
  end
end

describe "OnStop last_stop_cwd stamping" do
  test_session_id = "stop-cwd-stamp-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "stamps last_stop_cwd from hook input cwd" do
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Response"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "cwd"              => "/work/user/projects/galaxy-poc",
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    session = GalaxyLedger::Database.get_session(test_session_id).not_nil!
    ctx = JSON.parse(session.context)
    ctx["last_stop_cwd"]?.should_not be_nil
    ctx["last_stop_cwd"].as_s.should eq("/work/user/projects/galaxy-poc")

    File.delete(transcript_file.path)
  end

  it "does not stamp last_stop_cwd when hook input has no cwd" do
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Response"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    session = GalaxyLedger::Database.get_session(test_session_id).not_nil!
    ctx = JSON.parse(session.context)
    ctx["last_stop_cwd"]?.should be_nil

    File.delete(transcript_file.path)
  end

  it "survives concurrent status line updates without being clobbered" do
    # Simulate: session starts with cwd=/projects/my-app
    status1 = GalaxyLedger::ContextStatus.from_json(
      %({"cwd":"/projects/galaxy-poc","context":{"percentage":30.0}})
    )
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

    # Stop hook stamps last_stop_cwd
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(%|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Test"}}\n|)
    transcript_file.print(%|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Response"}}\n|)
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "cwd"              => "/projects/galaxy-poc",
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    # Status line fires AFTER reset → pushes project root
    status2 = GalaxyLedger::ContextStatus.from_json(
      %({"cwd":"/projects/my-app","context":{"percentage":5.0}})
    )
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

    # last_stop_cwd should survive the status line update
    session = GalaxyLedger::Database.get_session(test_session_id).not_nil!
    ctx = JSON.parse(session.context)
    ctx["last_stop_cwd"].as_s.should eq("/projects/galaxy-poc")

    File.delete(transcript_file.path)
  end
end

describe "OnStop timeline recording" do
  test_session_id = "on-stop-timeline-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id,
    )
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "succeeds even when galaxy-timeline is unavailable" do
    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(
      %|{"type":"user","timestamp":"2026-02-01T10:00:00Z",| \
      %|"message":{"role":"user","content":"Test"}}\n|,
    )
    transcript_file.print(
      %|{"type":"assistant","timestamp":"2026-02-01T10:01:00Z",| \
      %|"message":{"role":"assistant","content":"Response"}}\n|,
    )
    transcript_file.close

    hook_input = {
      "session_id"       => test_session_id,
      "transcript_path"  => transcript_file.path,
      "stop_hook_active" => false,
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    json = JSON.parse(result[:output])
    json["decision"].as_s.should eq("approve")

    File.delete(transcript_file.path)
  end
end

describe "OnStop turn state consumption" do
  test_session_id = "stop-turn-test-#{Random.rand(100000)}"
  ledger_session_id = 0_i64

  around_each { |example| with_silent_timeline { example.run } }

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id,
    )
    GalaxyLedger::Hooks::TurnState.delete(test_session_id)
    GalaxyLedger::Hooks::TurnState.delete_pending(test_session_id)
    GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(test_session_id)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    GalaxyLedger::Hooks::TurnState.delete(test_session_id)
    GalaxyLedger::Hooks::TurnState.delete_pending(test_session_id)
    GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(test_session_id)
  end

  # What this hook returns is displayed, which fires MessageDisplay with
  # the turn just closed; the marker is how that hook tells its own
  # sign-off from the agent starting again.
  it "marks the session closed by Stop when it ends a turn" do
    GalaxyLedger::Hooks::TurnState.write(test_session_id, "u", "ending")
    flush_wal

    run_here(["on-stop"], stdin: {
      "session_id"       => test_session_id,
      "stop_hook_active" => false,
    }.to_json)

    GalaxyLedger::Hooks::TurnState.exists?(test_session_id).should be_false
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(test_session_id)
      .should be_true
  end

  it "marks the session closed by Stop when no turn was open" do
    flush_wal

    run_here(["on-stop"], stdin: {
      "session_id"       => test_session_id,
      "stop_hook_active" => false,
    }.to_json)

    GalaxyLedger::Hooks::TurnState.closed_by_stop?(test_session_id)
      .should be_true
  end

  # The queued turn it opens is a turn, so nothing is left to suppress.
  it "leaves no marker once it has opened the queued message's turn" do
    with_queue_transcript([{"enqueue", "the queued prompt"}]) do |t|
      GalaxyLedger::Hooks::TurnState.write(test_session_id, "u", "ending")
      GalaxyLedger::Hooks::TurnState.write_pending(
        test_session_id, "the queued prompt")
      flush_wal

      run_here(["on-stop"], stdin: {
        "session_id"       => test_session_id,
        "transcript_path"  => t,
        "stop_hook_active" => false,
      }.to_json)

      GalaxyLedger::Hooks::TurnState.exists?(test_session_id)
        .should be_true
      GalaxyLedger::Hooks::TurnState.closed_by_stop?(test_session_id)
        .should be_false
    end
  end

  it "deletes turn state file when it exists" do
    GalaxyLedger::Hooks::TurnState.write(
      test_session_id,
      "stop-uuid-123",
      "Tell me about the architecture",
    )
    flush_wal

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(
      %|{"type":"user","timestamp":"2026-02-01T10:00:00Z",| \
      %|"message":{"role":"user","content":"Test"}}\n|,
    )
    transcript_file.close

    hook_input = {
      "session_id"             => test_session_id,
      "transcript_path"        => transcript_file.path,
      "stop_hook_active"       => false,
      "last_assistant_message" => "Here is the architecture...",
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    # State file should be consumed
    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_false

    File.delete(transcript_file.path)
  end

  it "runs cleanly when no state file exists" do
    flush_wal

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(
      %|{"type":"user","timestamp":"2026-02-01T10:00:00Z",| \
      %|"message":{"role":"user","content":"Test"}}\n|,
    )
    transcript_file.close

    hook_input = {
      "session_id"             => test_session_id,
      "transcript_path"        => transcript_file.path,
      "stop_hook_active"       => false,
      "last_assistant_message" => "Agent-initiated response",
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    # Should still produce valid output
    json = JSON.parse(result[:output])
    json["decision"].as_s.should eq("approve")

    File.delete(transcript_file.path)
  end

  # Claude Code dequeues a message queued mid-turn as soon as this turn
  # ends, so the turn it becomes starts here — not when the agent first
  # speaks, which in one measurement was 17 seconds later.
  it "opens the queued message's turn as this one ends" do
    with_queue_transcript([{"enqueue", "the queued prompt"}]) do |t|
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "stop-uuid-ending",
        "the prompt that is ending",
      )
      GalaxyLedger::Hooks::TurnState.write_pending(
        test_session_id,
        "the queued prompt",
      )
      flush_wal

      hook_input = {
        "session_id"             => test_session_id,
        "transcript_path"        => t,
        "stop_hook_active"       => false,
        "last_assistant_message" => "Done with the first one.",
      }.to_json

      result = run_here(["on-stop"], stdin: hook_input)
      result[:status].should eq(0)

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!
      state.user_message.should eq("the queued prompt")
      state.uuid.should_not eq("stop-uuid-ending")
      GalaxyLedger::Hooks::TurnState
        .take_pending(test_session_id).should be_nil
    end
  end

  # The regression this cost a live session to find: Claude Code folds
  # a mid-turn message into the running turn as readily as it queues
  # one for the next, and UserPromptSubmit sets both aside identically.
  # Opening a turn for the folded one leaves the dot pulsing over no
  # work, and its state file then swallows the next real prompt.
  it "opens no turn for a message this turn absorbed" do
    with_queue_transcript([
      {"enqueue", "the absorbed prompt"},
      {"remove", "the absorbed prompt"},
    ]) do |t|
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "stop-uuid-absorbed",
        "the prompt that is ending",
      )
      GalaxyLedger::Hooks::TurnState.write_pending(
        test_session_id,
        "the absorbed prompt",
      )
      flush_wal

      hook_input = {
        "session_id"             => test_session_id,
        "transcript_path"        => t,
        "stop_hook_active"       => false,
        "last_assistant_message" => "Answered both.",
      }.to_json

      run_here(["on-stop"], stdin: hook_input)

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false
      GalaxyLedger::Hooks::TurnState
        .take_pending(test_session_id).should be_nil
    end
  end

  # Galaxy drives the activity dot off these events in the order they
  # arrive. A start that overtook the end before it would be read as
  # the turn ending, leaving the dot dark for the whole queued turn.
  it "records the end before the start it leads to" do
    with_queue_transcript([{"enqueue", "the queued prompt"}]) do |t|
      with_recorded_timeline do |log|
        GalaxyLedger::Hooks::TurnState.write(
          test_session_id,
          "stop-uuid-order",
          "the prompt that is ending",
        )
        GalaxyLedger::Hooks::TurnState.write_pending(
          test_session_id,
          "the queued prompt",
        )
        flush_wal

        hook_input = {
          "session_id"             => test_session_id,
          "transcript_path"        => t,
          "stop_hook_active"       => false,
          "last_assistant_message" => "Done with the first one.",
        }.to_json

        run_here(["on-stop"], stdin: hook_input)

        recorded = File.read(log)
        completed = recorded.index("turn:completed")
        initiated = recorded.index("turn:initiated")
        completed.should_not be_nil
        initiated.should_not be_nil
        completed.not_nil!.should be < initiated.not_nil!
        recorded.should contain("--source galaxy-ledger/stop")
      end
    end
  end

  # Nothing set aside means nothing is waiting to be picked up, and the
  # session goes idle. Opening a turn here would pulse the dot forever.
  it "opens no turn when nothing is set aside" do
    with_queue_transcript([] of Tuple(String, String)) do |t|
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "stop-uuid-plain",
        "an ordinary prompt",
      )
      flush_wal

      hook_input = {
        "session_id"             => test_session_id,
        "transcript_path"        => t,
        "stop_hook_active"       => false,
        "last_assistant_message" => "All done.",
      }.to_json

      run_here(["on-stop"], stdin: hook_input)

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false
    end
  end

  # Two Monitor notifications arrived together and became one turn. The
  # second was set aside as if queued behind the first, and a Stop that
  # opened a turn for it left the dot pulsing over an idle agent.
  it "opens no turn for a notification delivered with the one that ended" do
    with_queue_transcript([
      {"enqueue", "first notification"},
      {"enqueue", "second notification"},
      {"dequeue", ""},
      {"dequeue", ""},
    ]) do |t|
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "stop-uuid-batch",
        "first notification",
      )
      GalaxyLedger::Hooks::TurnState.write_pending(
        test_session_id,
        "second notification",
      )
      flush_wal

      hook_input = {
        "session_id"             => test_session_id,
        "transcript_path"        => t,
        "stop_hook_active"       => false,
        "last_assistant_message" => "Handled both.",
      }.to_json

      run_here(["on-stop"], stdin: hook_input)

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false
      GalaxyLedger::Hooks::TurnState
        .take_pending(test_session_id).should be_nil
    end
  end

  it "opens no turn when the display hook runs as the state file goes" do
    with_queue_transcript([{"enqueue", "taken mid-turn"}, {"remove", "taken mid-turn"}]) do |t|
      GalaxyLedger::Hooks::TurnState.write(test_session_id, "ending-uuid", "the ending prompt")
      GalaxyLedger::Hooks::TurnState.write_pending(test_session_id, "taken mid-turn")
      flush_wal

      stop_with_display_in_gap(test_session_id, t)

      GalaxyLedger::Hooks::TurnState.exists?(test_session_id).should be_false
      GalaxyLedger::Hooks::TurnState.pending?(test_session_id).should be_false
    end
  end

  # The gap above closes too fast to notice a drop made just after the file
  # goes, so this compares when each folder last lost a file.
  it "drops the taken message before the state file goes" do
    with_queue_transcript([{"enqueue", "taken mid-turn"}, {"remove", "taken mid-turn"}]) do |t|
      GalaxyLedger::Hooks::TurnState.write(test_session_id, "ending-uuid", "the ending prompt")
      GalaxyLedger::Hooks::TurnState.write_pending(test_session_id, "taken mid-turn")
      flush_wal

      run_here(["on-stop"], stdin: {"session_id" => test_session_id, "transcript_path" => t}.to_json)

      GalaxyLedger::Hooks::TurnState.exists?(test_session_id).should be_false
      GalaxyLedger::Hooks::TurnState.pending?(test_session_id).should be_false
      dropped = File.info(GalaxyLedger::Hooks::TurnState.pending_dir).modification_time
      ended = File.info(GalaxyLedger::Hooks::TurnState.dir).modification_time
      dropped.should be < ended
    end
  end

  # Its own prompt hook runs on delivery, just after Stop ends.
  it "leaves another waiting message to open its own turn" do
    with_queue_transcript([
      {"enqueue", "taken mid-turn"},
      {"enqueue", "still waiting"},
      {"remove", "taken mid-turn"},
    ]) do |t|
      GalaxyLedger::Hooks::TurnState.write(test_session_id, "ending-uuid", "the ending prompt")
      GalaxyLedger::Hooks::TurnState.write_pending(test_session_id, "taken mid-turn")
      flush_wal

      stop_with_display_in_gap(test_session_id, t)
      run_here(["on-user-prompt-submit"], stdin: {
        "session_id" => test_session_id,
        "prompt"     => "still waiting",
      }.to_json)

      GalaxyLedger::Hooks::TurnState.read(test_session_id).not_nil!
        .user_message.should eq("still waiting")
    end
  end

  it "still opens the second of two messages with the same words" do
    with_queue_transcript([
      {"enqueue", "carry on"},
      {"remove", "carry on"},
      {"enqueue", "carry on"},
    ]) do |t|
      GalaxyLedger::Hooks::TurnState.write(test_session_id, "ending-uuid", "the ending prompt")
      GalaxyLedger::Hooks::TurnState.write_pending(test_session_id, "carry on")
      flush_wal

      stop_with_display_in_gap(test_session_id, t)

      GalaxyLedger::Hooks::TurnState.read(test_session_id).not_nil!
        .user_message.should eq("carry on")
    end
  end

  it "loses nothing when killed while judging the set-aside message" do
    GalaxyLedger::Hooks::TurnState.write(test_session_id, "ending-uuid", "the ending prompt")
    GalaxyLedger::Hooks::TurnState.write_pending(test_session_id, "still waiting")
    flush_wal

    ENV.delete("GALAXY_LEDGER_SKIP_CLI") # as run_binary does, so this runs alone
    with_held_transcript do |pipe, reading|
      stop = Process.new(BINARY_PATH.to_s, ["on-stop"], env: binary_env,
        input: IO::Memory.new({"session_id" => test_session_id, "transcript_path" => pipe}.to_json),
        output: Process::Redirect::Close, error: Process::Redirect::Close)
      begin
        deadline = Time.monotonic + 1.minute
        until File.exists?(reading) || stop.terminated? || Time.monotonic > deadline
          sleep 5.milliseconds
        end
        File.exists?(reading).should be_true
      ensure
        stop.signal(Signal::KILL) rescue nil
        stop.wait
      end

      GalaxyLedger::Hooks::TurnState.read(test_session_id).not_nil!
        .uuid.should eq("ending-uuid")
      GalaxyLedger::Hooks::TurnState.peek_pending(test_session_id)
        .should eq("still waiting")
    end
  end

  it "still ends the turn when the set-aside message can't be dropped" do
    with_queue_transcript([{"enqueue", "taken mid-turn"}, {"remove", "taken mid-turn"}]) do |t|
      GalaxyLedger::Hooks::TurnState.write(test_session_id, "ending-uuid", "the ending prompt")
      GalaxyLedger::Hooks::TurnState.write_pending(test_session_id, "taken mid-turn")
      flush_wal

      File.chmod(GalaxyLedger::Hooks::TurnState.pending_dir, 0o500)
      begin
        run_here(["on-stop"], stdin: {"session_id" => test_session_id, "transcript_path" => t}.to_json)

        GalaxyLedger::Hooks::TurnState.exists?(test_session_id).should be_false
        GalaxyLedger::Hooks::TurnState.pending?(test_session_id).should be_true
      ensure
        File.chmod(GalaxyLedger::Hooks::TurnState.pending_dir, 0o755)
      end
    end
  end

  it "skips turn recording for mismatched session_id" do
    # Write a state file for a different session
    GalaxyLedger::Hooks::TurnState.write(
      "other-session-id",
      "other-uuid",
      "other message",
    )
    flush_wal

    transcript_file = File.tempfile("transcript", ".jsonl")
    transcript_file.print(
      %|{"type":"user","timestamp":"2026-02-01T10:00:00Z",| \
      %|"message":{"role":"user","content":"Test"}}\n|,
    )
    transcript_file.close

    hook_input = {
      "session_id"             => test_session_id,
      "transcript_path"        => transcript_file.path,
      "stop_hook_active"       => false,
      "last_assistant_message" => "Response",
    }.to_json

    result = run_here(["on-stop"], stdin: hook_input)
    result[:status].should eq(0)

    # The other session's state file should still exist
    # (not consumed by this session's Stop)
    GalaxyLedger::Hooks::TurnState.exists?(
      "other-session-id",
    ).should be_true

    File.delete(transcript_file.path)
    GalaxyLedger::Hooks::TurnState.delete("other-session-id")
  end
end

describe "OnStop turns name what they took in" do
  test_session_id = "stop-follow-ups-#{Random.rand(100000)}"
  ledger_session_id = 0_i64

  before_each do
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Hooks::TurnState.delete(test_session_id)
    GalaxyLedger::Hooks::TurnState.delete_pending(test_session_id)
    flush_wal
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    GalaxyLedger::Hooks::TurnState.delete(test_session_id)
    GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(test_session_id)
  end

  enqueue = ->(at : Int32, content : String?) do
    queue_record("enqueue", at, content, session: test_session_id)
  end

  stop = ->(transcript : String) do
    run_here(["on-stop"], stdin: {
      "session_id"             => test_session_id,
      "transcript_path"        => transcript,
      "last_assistant_message" => "Done.",
    }.to_json)
  end

  # An earlier turn, then this one: one message folded in, one still waiting.
  lines = ->(opening : String) do
    [
      enqueue.call(0, "the last turn's"),
      delivered_record("the last turn's", 0, 1),
      reply_record(2),
      turn_end_record(3, "stop_hook_summary"),
      turn_end_record(3),
      typed_record(opening, 4),
      reply_record(5),
      enqueue.call(6, nil),
      enqueue.call(7, "still waiting"),
      folded_record("taken mid-turn", 6, 8),
      reply_record(9),
    ]
  end

  it "lists them on turn:completed" do
    GalaxyLedger::Hooks::TurnState.write(test_session_id, "u", "the prompt")

    with_transcript(lines.call("the prompt")) do |t|
      with_recorded_timeline do |log|
        stop.call(t)

        detail = wait_for_record(log, "turn:completed", "--ledger-session-id #{ledger_session_id} ")
        detail.as_h.keys.sort
          .should eq(["assistant_response", "follow_up_messages", "user_message"])
        detail["follow_up_messages"].as_a.map(&.["content"].as_s)
          .should eq(["taken mid-turn"])
      end
    end
  end

  it "doesn't list the queued prompt that started the turn" do
    GalaxyLedger::Hooks::TurnState.write(test_session_id, "u", "queued prompt")

    with_transcript([
      enqueue.call(0, "queued prompt"),
      delivered_record("queued prompt", 0, 1),
      reply_record(2),
    ]) do |t|
      with_recorded_timeline do |log|
        stop.call(t)

        wait_for_record(log, "turn:completed", "--ledger-session-id #{ledger_session_id} ")["follow_up_messages"]
          .as_a.should be_empty
      end
    end
  end

  it "lists them on turn:continued, a turn nobody sent" do
    with_transcript(lines.call("<task-notification>done</task-notification>")) do |t|
      with_recorded_timeline do |log|
        stop.call(t)

        detail = wait_for_record(log, "turn:continued", "--ledger-session-id #{ledger_session_id} ")
        detail.as_h.keys.sort
          .should eq(["assistant_response", "follow_up_messages"])
        follow_up = detail["follow_up_messages"].as_a.first
        follow_up.as_h.keys.should eq(["content", "timestamp"])
        follow_up["content"].should eq("taken mid-turn")
        follow_up["timestamp"].should eq(transcript_stamp(6))
        detail["follow_up_messages"].as_a.size.should eq(1)
      end
    end
  end

  it "gives turn:continued an empty list when it took nothing in" do
    with_transcript([reply_record(0)]) do |t|
      with_recorded_timeline do |log|
        stop.call(t)

        wait_for_record(log, "turn:continued", "--ledger-session-id #{ledger_session_id} ")["follow_up_messages"]
          .as_a.should be_empty
      end
    end
  end
end

# Runs the program and returns once everything it started has ended too, which
# a hook doesn't wait for: each inherits the write end of this pipe.
private def run_binary_to_the_last_child(args : Array(String), stdin : String)
  reader, writer = IO.pipe
  writer.close_on_exec = false
  begin
    result = run_binary(args, stdin: stdin)
    writer.close
    reader.gets_to_end
    result
  ensure
    writer.close
    reader.close
  end
end

describe "OnStop usage reading" do
  it "counts the turn's tokens from transcript_path" do
    with_transcript_dir do |dir|
      sid = "stop-usage-#{Random.rand(100000)}"
      lid = GalaxyLedger::Database.create_session(sid)
      flush_wal
      path = (dir / "#{sid}.jsonl").to_s
      File.write(path, usage_record("req-1", Time.local - 1.minute, [1, 2, 3, 4], session: sid) + "\n")

      result = run_binary_to_the_last_child(["on-stop"], {"session_id" => sid, "transcript_path" => path}.to_json)

      result[:status].should eq(0)
      transcript_tokens(lid).should eq([1, 2, 3, 4])
    end
  end

  it "counts nothing when transcript_path is absent" do
    sid = "stop-usage-none-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal

    run_binary_to_the_last_child(["on-stop"], {"session_id" => sid}.to_json)[:status].should eq(0)
    transcript_tokens(lid).should eq([0, 0, 0, 0])
  end
end

describe "OnStop after a SessionStart hook that never finished" do
  it "records the next prompt and its end under the new id" do
    lid, old_sid, new_sid = session_behind_a_clear
    env = {"CLAUDE_CLI_SESSION_ID" => old_sid}

    with_recorded_timeline do |log|
      # As a program: taking the new id rests on the parent it reads.
      run_binary(["on-user-prompt-submit"],
        stdin: {"session_id" => new_sid, "prompt" => "after the clear"}.to_json, extra_env: env)
      current_identifier_of(lid).should eq(new_sid)
      GalaxyLedger::Hooks::TurnState.exists?(new_sid).should be_true

      run_here(["on-stop"],
        stdin: {"session_id" => new_sid, "last_assistant_message" => "Done."}.to_json, extra_env: env)
      GalaxyLedger::Hooks::TurnState.exists?(new_sid).should be_false

      on_session = "--ledger-session-id #{lid} "
      wait_for_record(log, "turn:initiated", on_session)["user_message"].should eq("after the clear")
      wait_for_record(log, "turn:completed", on_session)["user_message"].should eq("after the clear")
    end
  end

  it "ends the turn on-message-display opened when no prompt hook ran" do
    lid, old_sid, new_sid = session_behind_a_clear
    env = {"CLAUDE_CLI_SESSION_ID" => old_sid}

    with_recorded_timeline do |log|
      run_here(["on-message-display"], stdin: {"session_id" => new_sid}.to_json, extra_env: env)
      GalaxyLedger::Hooks::TurnState.exists?(new_sid).should be_true
      current_identifier_of(lid).should eq(old_sid)

      # As a program: taking the new id rests on the parent it reads.
      run_binary(["on-stop"],
        stdin: {"session_id" => new_sid, "last_assistant_message" => "Done."}.to_json, extra_env: env)
      current_identifier_of(lid).should eq(new_sid)
      GalaxyLedger::Hooks::TurnState.exists?(new_sid).should be_false

      on_session = "--ledger-session-id #{lid} "
      wait_for_record(log, "turn:initiated", on_session)
      wait_for_record(log, "turn:completed", on_session)
    end
  end

  it "leaves the new id current for a late stop from before the clear" do
    lid, old_sid, new_sid = session_behind_a_clear
    GalaxyLedger::Database.update_session(lid, session_identifier: new_sid)
    GalaxyLedger::Hooks::TurnState.write(old_sid, "u", "before the clear")
    flush_wal

    run_here(["on-stop"], stdin: {"session_id" => old_sid, "last_assistant_message" => "Late."}.to_json)

    current_identifier_of(lid).should eq(new_sid)
    GalaxyLedger::Hooks::TurnState.exists?(old_sid).should be_true
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(old_sid).should be_false
  end

  it "keeps out a claude -p one-shot, which has a pid of its own" do
    n = Random.rand(1_000_000)
    sid, one_shot = "one-shot-owner-#{n}", "one-shot-#{n}"
    # No macOS pid goes this high, so the hook's parent is some other process.
    lid = GalaxyLedger::Database.create_session(sid, claude_pid: 999_999_i64)
    flush_wal
    env = {"CLAUDE_CLI_SESSION_ID" => sid}

    run_here(["on-user-prompt-submit"],
      stdin: {"session_id" => one_shot, "prompt" => "a one-shot's prompt"}.to_json, extra_env: env)
    run_here(["on-stop"],
      stdin: {"session_id" => one_shot, "last_assistant_message" => "Done."}.to_json, extra_env: env)

    GalaxyLedger::Database.resolve_session_identifier(one_shot).should eq(lid)
    current_identifier_of(lid).should eq(sid)
    GalaxyLedger::Hooks::TurnState.exists?(one_shot).should be_false
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(one_shot).should be_false
  end

  it "keeps a session filed apart off the one its env var names" do
    n = Random.rand(1_000_000)
    outer_sid, inner_sid, inner_new = "outer-#{n}", "apart-#{n}", "apart-cleared-#{n}"
    outer = GalaxyLedger::Database.create_session(outer_sid, claude_pid: 999_999_i64)
    inner = GalaxyLedger::Database.create_session(inner_sid,
      claude_pid: Process.pid.to_i64, context: {"inherited_session_id" => outer_sid}.to_json)
    flush_wal
    env = {"CLAUDE_CLI_SESSION_ID" => outer_sid}

    with_recorded_timeline do |log|
      run_here(["on-user-prompt-submit"],
        stdin: {"session_id" => inner_new, "prompt" => "the nested prompt"}.to_json, extra_env: env)
      run_here(["on-stop"],
        stdin: {"session_id" => inner_new, "last_assistant_message" => "Done."}.to_json, extra_env: env)

      current_identifier_of(inner).should eq(inner_new)
      wait_for_record(log, "turn:initiated", "--ledger-session-id #{inner} ")
      wait_for_record(log, "turn:completed", "--ledger-session-id #{inner} ")
      File.read(log).should_not contain("--ledger-session-id #{outer} ")
    end

    current_identifier_of(outer).should eq(outer_sid)
  end
end

describe "OnStop CLI help" do
  it "shows help with -h flag" do
    result = run_here(["on-stop", "-h"])
    result[:status].should eq(0)

    result[:output].should contain("on-stop")
    result[:output].should contain("Stop")
    result[:output].should contain("USAGE")
  end

  it "shows help with --help flag" do
    result = run_here(["on-stop", "--help"])
    result[:status].should eq(0)
    result[:output].should contain("on-stop")
  end
end

describe "OnStop hands turn:completed's text to the timeline" do
  it_hands_over_whole do
    sid = "stop-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    text = long_text
    GalaxyLedger::Hooks::TurnState.write(sid, "u", text)

    Handover.new(
      hook: "on-stop",
      stdin: {"session_id" => sid, "last_assistant_message" => text}.to_json,
      check: ->(args : Array(String), received : String, _output : String) : Nil do
        args.should eq(["record", "--ledger-session-id", lid.to_s, "--event-type", "turn:completed",
                        "--source", "galaxy-ledger", "--duration-identifier", "turn--u", "--detail-data-stdin"])
        should_be_detail(received, {"user_message" => text, "follow_up_messages" => [] of String, "assistant_response" => text})
      end,
      went_on: ->(output : String) : Nil do
        JSON.parse(output)["decision"].as_s.should eq("approve")
        GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
      end,
    )
  end
end

describe "OnStop hands turn:continued's text to the timeline" do
  it_hands_over_whole do
    sid = "stop-continued-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    text = long_text

    Handover.new(
      hook: "on-stop",
      stdin: {"session_id" => sid, "last_assistant_message" => text}.to_json,
      check: ->(args : Array(String), received : String, _output : String) : Nil do
        args.should eq(["record", "--ledger-session-id", lid.to_s, "--event-type", "turn:continued",
                        "--source", "galaxy-ledger", "--detail-data-stdin"])
        should_be_detail(received, {"follow_up_messages" => [] of String, "assistant_response" => text})
      end,
      went_on: ->(output : String) : Nil do
        JSON.parse(output)["decision"].as_s.should eq("approve")
      end,
    )
  end
end

# A queued turn starts only once the one before it is recorded.
describe "OnStop with a message queued behind the turn" do
  {"turn:completed" => true, "turn:continued" => false}.each do |ended, opened_by_prompt|
    it "waits for #{ended} to be recorded before it opens the next turn" do
      sid = "stop-waits-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      flush_wal
      GalaxyLedger::Hooks::TurnState.write(sid, "u", "ending") if opened_by_prompt
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "the queued prompt")

      with_transcript_dir do |dir|
        # The ended turn's record is held until the hook waits on it, so a hook
        # that goes on without waiting records the next turn first.
        timeline = <<-SH
        #!/bin/dash
        case "$*" in *"--event-type #{ended} "*)
          while [ ! -e "#{dir}/waited-for-$$" ]; do [ -d "#{dir}" ] || exit 0; sleep 0.01; done
        esac
        echo "$*" >> "#{dir}/recorded"
        SH

        with_stand_in(SPEC_TIMELINE_NOOP, timeline) do
          with_queue_transcript([{"enqueue", "the queued prompt"}]) do |t|
            Process.on_wait = ->(pid : Int64) { File.touch((dir / "waited-for-#{pid}").to_s) }
            run_here(["on-stop"],
              stdin: {"session_id" => sid, "transcript_path" => t, "last_assistant_message" => "Done."}.to_json)
          ensure
            Process.on_wait = nil
          end
        end

        File.read_lines(dir / "recorded").map { |line| line[/--event-type (\S+)/, 1] }
          .should eq([ended, "turn:initiated"])
      end
    end
  end
end

# This checkout's timeline program, built into this tool's build folder so that
# nothing else writes over it.
private def real_timeline : String
  program = BINARY_PATH.parent / "spec-timeline" / "galaxy-timeline"
  raise "galaxy-timeline not found at #{program}. Run 'make spec-timeline' first." unless File.exists?(program)
  program.to_s
end

describe "OnStop with the real timeline" do
  it "stores a turn with a long prompt and a long reply whole" do
    timeline = real_timeline
    sid = "stop-real-timeline-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    prompt = "prompt #{long_text}end"
    reply = "reply #{long_text}end"

    with_transcript_dir do |dir|
      database = dir / "timeline.db"
      env = {
        "GALAXY_TIMELINE_BIN"           => timeline,
        "GALAXY_TIMELINE_DATABASE_PATH" => database.to_s,
        "GALAXY_LEDGER_BIN"             => BINARY_PATH.to_s,
        "HOME"                          => dir.to_s,
      }
      run_binary(["on-user-prompt-submit"], stdin: {"session_id" => sid, "prompt" => prompt}.to_json, extra_env: env)
      run_binary(["on-stop"], stdin: {"session_id" => sid, "last_assistant_message" => reply}.to_json, extra_env: env)

      stored = {} of String => String
      deadline = Time.monotonic + 1.minute
      while stored.size < 2
        raise "only #{stored.keys} came to the timeline" if Time.monotonic > deadline
        sleep 50.milliseconds
        next unless File.exists?(database)
        begin
          DB.open("sqlite3://#{database}?busy_timeout=5000") do |db|
            db.query_each("SELECT event_type, detail_data FROM events WHERE ledger_session_id = ?", lid) do |row|
              event_type = row.read(String)
              stored[event_type] = row.read(String?) || ""
            end
          end
        rescue SQLite3::Exception
          # The timeline is still making its tables.
        end
      end

      should_be_detail(stored["turn:initiated"], {"user_message" => prompt})
      should_be_detail(stored["turn:completed"], {"user_message" => prompt, "follow_up_messages" => [] of String, "assistant_response" => reply})
    end
  end
end
