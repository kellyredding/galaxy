require "../spec_helper"

# Runs a hook with `claude` replaced by a script that only says it ran, and
# returns what it was asked to extract.
private def extractions(hook : String, input) : Array(String)
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-fake-claude-#{Random.rand(1_000_000)}"
  Dir.mkdir_p(dir)
  log = dir / "log"
  File.write(dir / "claude", <<-SH)
  #!/bin/sh
  case "$*" in
    *"from a user message"*) echo message >> "#{log}" ;;
    *"assistant response"*) echo reply >> "#{log}" ;;
  esac
  SH
  File.chmod(dir / "claude", 0o755)

  run_binary([hook], stdin: input.to_json, extra_env: {"PATH" => "#{dir}:#{ENV["PATH"]}"})[:status].should eq(0)
  30.times do
    break if File.exists?(log)
    sleep 100.milliseconds
  end
  File.exists?(log) ? File.read_lines(log) : [] of String
ensure
  FileUtils.rm_rf(dir.to_s) if dir
end

private def configure(enabled : Bool?)
  json = JSON.parse(GalaxyLedger::Config.default.to_json).as_h
  extraction = {"on_stop" => JSON::Any.new(true), "on_guideline_read" => JSON::Any.new(true)}
  extraction["enabled"] = JSON::Any.new(enabled) unless enabled.nil?
  json["extraction"] = JSON::Any.new(extraction)
  json["suggested_name"] = JSON.parse(%({"enabled":false}))
  File.write(SPEC_CONFIG_DIR / "config.json", json.to_json)
end

private def with_transcript(&)
  file = File.tempfile("transcript", ".jsonl") do |io|
    io.puts %|{"type": "user", "timestamp": "2026-02-01T10:00:00Z", "message": {"role": "user", "content": "Fix the header"}}|
    io.puts %|{"type": "assistant", "timestamp": "2026-02-01T10:01:00Z", "message": {"role": "assistant", "content": "Fixed it."}}|
  end
  yield file.path
ensure
  file.try(&.delete)
end

describe "extraction.enabled" do
  session_id = ""

  before_each do
    session_id = "notes-#{Random.rand(1_000_000)}"
    GalaxyLedger::Database.create_session(session_id, claude_pid: Process.pid.to_i64)
    flush_wal
  end

  {nil, false}.each do |setting|
    it "starts no background run when #{setting.nil? ? "unset" : "off"}" do
      configure(setting)
      extractions("on-user-prompt-submit", {session_id: session_id, prompt: "Always use blue"}).should be_empty
      with_transcript do |path|
        extractions("on-stop", {session_id: session_id, transcript_path: path}).should be_empty
      end
    end
  end

  it "starts a run after a message and after a reply when on" do
    configure(true)
    extractions("on-user-prompt-submit", {session_id: session_id, prompt: "Always use blue"}).should eq(["message"])
    with_transcript do |path|
      extractions("on-stop", {session_id: session_id, transcript_path: path}).should eq(["reply"])
    end
  end

  it "still saves the first message and starts the turn when off" do
    configure(false)
    run_binary(["on-user-prompt-submit"], stdin: {session_id: session_id, prompt: "Please fix the header"}.to_json)

    session = GalaxyLedger::Database.get_session(session_id).not_nil!
    JSON.parse(session.context)["initial_message"].as_s.should eq("Please fix the header")
    GalaxyLedger::Hooks::TurnState.exists?(session_id).should be_true
  ensure
    GalaxyLedger::Hooks::TurnState.delete(session_id)
  end

  it "refreshes the session in Galaxy.app after a reply when off" do
    configure(false)
    socket = SPEC_GALAXY_DIR / "galaxy.sock"
    File.delete?(socket)
    server = UNIXServer.new(socket.to_s)
    received = Channel(String).new(5)
    spawn do
      while client = server.accept?
        client.gets.try { |line| received.send(line) }
        client.close
      end
    end

    begin
      with_transcript do |path|
        run_binary(["on-stop"], stdin: {session_id: session_id, transcript_path: path}.to_json)
      end
      select
      when line = received.receive
        JSON.parse(line)["event"].should eq("session.metrics")
      when timeout(5.seconds)
        fail "no refresh was sent"
      end
    ensure
      server.close
      File.delete?(socket)
    end
  end
end
