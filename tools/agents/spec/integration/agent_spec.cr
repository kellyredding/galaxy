require "../spec_helper"

# Install an artifacts stub script that logs its invocation
# args to a file, one call per line. Returns the log path.
# Mirrors the timeline logging-stub pattern in
# tools/ledger/spec/integration/event_pipeline_spec.cr so
# subprocess arg assertions stay consistent across specs.
private def build_artifacts_logging_stub : Path
  log_path = SPEC_GALAXY_DIR / "artifacts_invocations.log"
  stub = stand_in("artifacts-logging-stub", <<-SH)
  #!/bin/dash
  printf '%s\\n' "$*" >> "#{log_path}"
  exit 0
  SH
  File.symlink(stub, SPEC_ARTIFACTS_BIN.to_s)

  log_path
end

# Read each invocation of the artifacts stub as a separate
# line. Empty lines rejected for robustness.
private def read_artifacts_log(
  log_path : Path,
) : Array(String)
  return [] of String unless File.exists?(log_path)
  File.read_lines(log_path).reject(&.empty?)
end

# Uninstall the stub so later tests start no artifacts
# program.
private def remove_artifacts_stub
  File.delete?(SPEC_ARTIFACTS_BIN)
end

# Install a timeline stub that logs its invocation args to
# a file, one call per line. Returns the log path. Mirrors
# `build_artifacts_logging_stub` above; together they let
# specs assert which timeline / artifact subprocess calls
# the CLI made (or didn't make).
private def build_timeline_logging_stub : Path
  log_path = SPEC_GALAXY_DIR / "timeline_invocations.log"
  stub = stand_in("timeline-logging-stub", <<-SH)
  #!/bin/dash
  printf '%s\\n' "$*" >> "#{log_path}"
  exit 0
  SH
  File.symlink(stub, SPEC_TIMELINE_BIN.to_s)

  log_path
end

private def read_timeline_log(
  log_path : Path,
) : Array(String)
  return [] of String unless File.exists?(log_path)
  File.read_lines(log_path).reject(&.empty?)
end

# Wait until the stub log holds at least `count` lines for
# `agent_id`, or the deadline passes. The CLI publishes
# through a detached process, so how long a record takes to
# land is not bounded by how long the CLI itself ran — a
# fixed sleep either flakes or reads the log before anything
# has been written. Only that agent's lines count: an earlier
# example's detached record can land in the same log late.
private def wait_for_timeline_calls(
  log_path : Path,
  agent_id : String,
  count : Int32,
  timeout : Time::Span = 1.minute,
) : Array(String)
  deadline = Time.monotonic + timeout
  loop do
    calls = read_timeline_log(log_path)
    return calls if calls.count(&.includes?("agent--#{agent_id}")) >= count
    break if Time.monotonic > deadline
    sleep 25.milliseconds
  end
  read_timeline_log(log_path)
end

# The first line after the first `skip` of a stub log that the block accepts,
# waiting for it as `wait_for_timeline_calls` does; nil once the deadline
# passes.
private def wait_for_log_line(
  log_path : Path,
  skip : Int32 = 0,
  timeout : Time::Span = 1.minute,
  & : String -> Bool
) : String?
  deadline = Time.monotonic + timeout
  loop do
    found = read_timeline_log(log_path).skip(skip).find { |line| yield line }
    return found if found || Time.monotonic > deadline
    sleep 25.milliseconds
  end
end

# Starts `marker` and waits for its record: one spawned before it has then
# landed too, all but surely, so a record that never came is seen not to.
private def wait_past_detached(log_path : Path, marker : String) : Nil
  run_binary(["start", "--ledger-session-id", "1", "--agent-id", marker, "--agent-type", "Explore"])
  wait_for_log_line(log_path) do |line|
    line.includes?("agent:started") && line.includes?("agent--#{marker}")
  end.should_not be_nil
end

# Count stub invocations for one agent and event type.
# Totals rather than a before/after window: the ordering of
# detached publishes is not guaranteed, so a positional
# snapshot can attribute an earlier record to a later call.
private def count_calls(
  calls : Array(String),
  agent_id : String,
  event_type : String,
) : Int32
  calls.count do |line|
    line.includes?("--event-type #{event_type}") &&
      line.includes?("agent--#{agent_id}")
  end
end

# Where `write_transcript` puts an agent's transcript.
private def waiting_agent_path(agent_id : String) : String
  (SPEC_CLAUDE_CONFIG_DIR / "projects" / "-Users-someone-projects" /
    "11111111-2222-3333-4444-555555555555" / "subagents" /
    "agent-#{agent_id}.jsonl").to_s
end

private def agent_status(agent_id : String, lsid : String = "1") : String
  detail = run_binary([
    "show", "--ledger-session-id", lsid, "--agent-id", agent_id, "--json",
  ])
  JSON.parse(detail[:output])["status"].as_s
end

# Uninstall the stub so later tests start no timeline
# program.
private def remove_timeline_stub
  File.delete?(SPEC_TIMELINE_BIN)
end

# Every column of a row, with what differs from one write to the next taken out.
private def row_columns(ledger_session_id : Int64, agent_id : String) : Hash(String, String)
  columns = {} of String => String
  GalaxyAgents::Database.open do |db|
    db.query("SELECT * FROM agents WHERE ledger_session_id = ? AND agent_id = ?",
      ledger_session_id, agent_id) do |rs|
      rs.each do
        rs.column_names.each { |name| columns[name] = rs.read.inspect }
      end
    end
  end
  columns.should_not be_empty

  columns.delete("id")
  columns.delete("ledger_session_id")
  ["started_at", "completed_at", "created_at", "updated_at"].each do |name|
    columns[name] = columns[name].sub(/\A"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d"\z/, "a time")
  end
  columns["duration_ms"] = columns["duration_ms"].sub(/\A\d+(_i64)?\z/, "a duration")
  columns
end

describe "CLI agent commands", tags: "integration" do
  # Other examples, here and in reconcile_spec.cr, set rows up with these.
  describe "the rows `seed_start`, `seed_stop` and `seed_wait` write" do
    it "are the ones `start` and `stop` write" do
      session = SPEC_GALAXY_DIR / "seed-parity"
      Dir.mkdir_p(session / "subagents")
      File.write(session / "subagents" / "agent-described.meta.json",
        %({"agentType":"Explore","description":"Find refs"}))
      prompt = {"type" => "user", "message" => {"role" => "user", "content" => "Watch CI"}}.to_json
      transcript = (session / "subagents" / "agent-transcript.jsonl").to_s
      File.write(transcript, prompt + "\n")
      pausing = (session / "subagents" / "agent-pausing.jsonl").to_s
      File.write(pausing, prompt + "\n" + launch_record("ci") + "\n")

      start = ->(agent_id : String, extra : Array(String)) do
        run_binary(["start", "--ledger-session-id", "1", "--agent-id", agent_id] + extra)[:status]
          .should eq(0)
      end
      stop = ->(agent_id : String, extra : Array(String)) do
        args = ["stop", "--ledger-session-id", "1", "--agent-id", agent_id, "--last-message-stdin"]
        run_binary(args + extra, stdin: "Done")[:status].should eq(0)
      end
      same = ->(agent_id : String) do
        row_columns(2_i64, agent_id).should eq(row_columns(1_i64, agent_id))
      end

      start.call("described", ["--agent-type", "Explore", "--parent-transcript-path", "#{session}.jsonl"])
      seed_start("described", 2_i64, description: "Find refs", parent_transcript_path: "#{session}.jsonl")
      same.call("described")

      stop.call("described", [] of String)
      seed_stop("described", 2_i64, last_message: "Done")
      same.call("described")

      start.call("quoted", ["--agent-type", "general-purpose"])
      seed_start("quoted", 2_i64, "general-purpose")
      stop.call("quoted", ["--agent-transcript-path", transcript])
      seed_stop("quoted", 2_i64, last_message: "Done", transcript_path: transcript)
      same.call("quoted")

      start.call("pausing", ["--agent-type", "fork"])
      seed_start("pausing", 2_i64, "fork")
      stop.call("pausing", ["--agent-transcript-path", pausing])
      seed_wait("pausing", 2_i64, "Done", pausing)
      same.call("pausing")
      row_columns(1_i64, "pausing")["status"].should eq(%("waiting"))
    end
  end

  describe "start" do
    it "starts an agent" do
      result = run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "test123",
        "--agent-type", "Explore",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Agent test123 started")
    end

    it "reads description from .meta.json" do
      # Create a fake parent transcript and meta file
      # derive_meta_path strips .jsonl, so
      # transcript.jsonl -> transcript/subagents/
      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-meta-#{Random.rand(100000)}"
      Dir.mkdir_p(
        tmp / "transcript" / "subagents",
      )
      File.write(
        tmp / "transcript.jsonl",
        "{}\n",
      )
      File.write(
        tmp / "transcript" / "subagents" /
        "agent-m1.meta.json",
        %({"agentType":"Explore","description":"Find timeline refs"}),
      )

      result = run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "m1",
        "--agent-type", "Explore",
        "--parent-transcript-path",
        (tmp / "transcript.jsonl").to_s,
      ])

      result[:status].should eq(0)
      result[:output].should contain("Agent m1 started")

      # Verify description stored
      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "m1",
        "--json",
      ])
      show[:status].should eq(0)
      parsed = JSON.parse(show[:output])
      parsed["description"].as_s.should eq(
        "Find timeline refs",
      )

      FileUtils.rm_rf(tmp.to_s)
    end

    it "errors when agent-id missing" do
      result = run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-type", "Explore",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("--agent-id")
    end

    it "errors when agent-type missing" do
      result = run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "test123",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("--agent-type")
    end

    it "errors when session missing" do
      result = run_binary([
        "start",
        "--agent-id", "test123",
        "--agent-type", "Explore",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--ledger-session-id",
      )
    end

    it "updates description on duplicate start" do
      seed_start("dup2")

      # Create meta file for second start
      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-dup-#{Random.rand(100000)}"
      Dir.mkdir_p(tmp / "transcript" / "subagents")
      File.write(
        tmp / "transcript.jsonl", "{}\n",
      )
      File.write(
        tmp / "transcript" / "subagents" /
        "agent-dup2.meta.json",
        %({"agentType":"Explore","description":"Updated desc"}),
      )

      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "dup2",
        "--agent-type", "Explore",
        "--parent-transcript-path",
        (tmp / "transcript.jsonl").to_s,
      ])

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "dup2",
        "--json",
      ])
      parsed = JSON.parse(show[:output])
      parsed["description"].as_s.should eq(
        "Updated desc",
      )
      parsed["status"].as_s.should eq("running")

      # Verify only one agent listed
      list = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--json",
      ])
      agents = JSON.parse(list[:output])["agents"]
        .as_a
      dup_agents = agents.select do |a|
        a["agent_id"].as_s == "dup2"
      end
      dup_agents.size.should eq(1)

      FileUtils.rm_rf(tmp.to_s)
    end

    it "publishes no timeline event when already running" do
      log_path = build_timeline_logging_stub
      seed_start("sd1")

      result = run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd1",
        "--agent-type", "Explore",
      ])

      result[:status].should eq(0)
      result[:output].should contain(
        "was already running",
      )

      wait_past_detached(log_path, "marker-sd1")

      count_calls(read_timeline_log(log_path), "sd1", "agent:started").should eq(0)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_timeline_stub
    end

    it "still publishes timeline event on a fresh start" do
      log_path = build_timeline_logging_stub

      pre_start = read_timeline_log(log_path).size

      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd2",
        "--agent-type", "Explore",
      ])

      wait_for_log_line(log_path, skip: pre_start) do |line|
        line.includes?("agent:started") && line.includes?("agent--sd2")
      end.should_not be_nil
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_timeline_stub
    end

    it "publishes the stop that follows a resume" do
      log_path = build_timeline_logging_stub

      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd4",
        "--agent-type", "Explore",
      ])
      run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "sd4",
          "--last-message-stdin",
        ],
        stdin: "First run done",
      )

      # Resume: the row must return to running, or the stop
      # below reads as a repeat of an already-terminal stop
      # and publishes nothing — leaving the agent started
      # once more than it was ever stopped, which is what
      # strands it in the running set of anything counting.
      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd4",
        "--agent-type", "Explore",
      ])
      run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "sd4",
          "--last-message-stdin",
        ],
        stdin: "Second run done",
      )

      calls = wait_for_timeline_calls(log_path, "sd4", 4)
      count_calls(calls, "sd4", "agent:started").should eq(2)
      count_calls(calls, "sd4", "agent:stopped").should eq(2)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_timeline_stub
    end

    it "suppresses a third start after a resume" do
      log_path = build_timeline_logging_stub

      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd5",
        "--agent-type", "Explore",
      ])
      run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "sd5",
          "--last-message-stdin",
        ],
        stdin: "Done",
      )
      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd5",
        "--agent-type", "Explore",
      ])

      result = run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd5",
        "--agent-type", "Explore",
      ])
      result[:output].should contain(
        "was already running",
      )

      calls = wait_for_timeline_calls(log_path, "sd5", 3)
      count_calls(calls, "sd5", "agent:started").should eq(2)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_timeline_stub
    end

    it "keeps the description when a resume reads none" do
      seed_start("sd3", description: "First desc")

      # A resumed agent re-runs start, and the sidecar is
      # frequently unreadable the second time around.
      run_binary([
        "start",
        "--ledger-session-id", "1",
        "--agent-id", "sd3",
        "--agent-type", "Explore",
        "--parent-transcript-path",
        "/nowhere/transcript.jsonl",
      ])

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "sd3",
        "--json",
      ])
      parsed = JSON.parse(show[:output])
      parsed["description"].as_s.should eq("First desc")
    end
  end

  describe "duration formatting" do
    it "renders whole minutes without a fraction" do
      seed_start("dur1")
      GalaxyAgents::Database.stop_agent(
        1_i64, "dur1",
        status: "stopped",
        duration_ms: 331_875_i64,
      )

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
      ])

      result[:output].should contain("5m31.9s")
      result[:output].should_not contain("5.53125")
    end
  end

  describe "stop" do
    it "stops a running agent with success" do
      seed_start("s1")

      result = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "s1",
          "--last-message-stdin",
        ],
        stdin: "Found 15 files",
      )

      result[:status].should eq(0)
      result[:output].should contain("Agent s1 stopped")
    end

    it "marks as failed with empty stdin" do
      seed_start("f1")

      result = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "f1",
          "--last-message-stdin",
        ],
        stdin: "",
      )

      result[:status].should eq(0)
      result[:output].should contain("Agent f1 failed")
    end

    it "extracts prompt from transcript" do
      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-stop-#{Random.rand(100000)}"
      Dir.mkdir_p(tmp)
      transcript = tmp / "agent-t1.jsonl"
      File.write(transcript, %({"type":"user","message":{"role":"user","content":"Search for timeline files"}}\n{"type":"assistant","message":{"role":"assistant","content":"Found 10 files"}}\n))

      seed_start("t1")

      result = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "t1",
          "--agent-transcript-path",
          transcript.to_s,
          "--last-message-stdin",
        ],
        stdin: "Found 10 files",
      )

      result[:status].should eq(0)

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "t1",
        "--json",
      ])
      parsed = JSON.parse(show[:output])
      parsed["prompt"].as_s.should eq(
        "Search for timeline files",
      )

      FileUtils.rm_rf(tmp.to_s)
    end

    it "errors when agent not found" do
      result = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "nonexistent",
          "--last-message-stdin",
        ],
        stdin: "msg",
      )

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "enriches fields on idempotent stop" do
      seed_start("ids2")

      # First stop with last_message only
      seed_stop("ids2", last_message: "First msg")

      # Create transcript for second stop
      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-idstop-" \
            "#{Random.rand(100000)}"
      Dir.mkdir_p(tmp)
      transcript = tmp / "agent-ids2.jsonl"
      File.write(
        transcript,
        %({"type":"user","message":{"role":"user","content":"Second prompt"}}\n),
      )

      # Second stop with transcript (adds prompt)
      second = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "ids2",
          "--agent-transcript-path",
          transcript.to_s,
          "--last-message-stdin",
        ],
        stdin: "Second msg",
      )
      second[:status].should eq(0)

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "ids2",
        "--json",
      ])
      parsed = JSON.parse(show[:output])
      # Status unchanged from first stop
      parsed["status"].as_s.should eq("stopped")
      # Second call's non-blank fields updated
      parsed["last_message"].as_s.should eq(
        "Second msg",
      )
      parsed["prompt"].as_s.should eq(
        "Second prompt",
      )

      FileUtils.rm_rf(tmp.to_s)
    end

    it "preserves existing values on blank stop" do
      seed_start("ids3")

      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-idblank-" \
            "#{Random.rand(100000)}"
      Dir.mkdir_p(tmp)
      transcript = tmp / "agent-ids3.jsonl"
      File.write(
        transcript,
        %({"type":"user","message":{"role":"user","content":"Original prompt"}}\n),
      )

      # First stop with prompt + last_message
      seed_stop("ids3", last_message: "Original msg", transcript_path: transcript.to_s)

      # Second stop with empty stdin (blank)
      run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "ids3",
          "--last-message-stdin",
        ],
        stdin: "",
      )

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "ids3",
        "--json",
      ])
      parsed = JSON.parse(show[:output])
      # Original values preserved
      parsed["prompt"].as_s.should eq(
        "Original prompt",
      )
      parsed["last_message"].as_s.should eq(
        "Original msg",
      )

      FileUtils.rm_rf(tmp.to_s)
    end

    it "saves transcript artifact with --skip-event" do
      log_path = build_artifacts_logging_stub
      File.delete(log_path) if File.exists?(log_path)

      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-skipevt-#{Random.rand(100000)}"
      Dir.mkdir_p(tmp)
      transcript = tmp / "agent-skipevt.jsonl"
      File.write(
        transcript,
        %({"type":"assistant",) +
        %("message":{"role":"assistant",) +
        %("content":"ok"}}\n),
      )

      seed_start("skipevt")

      result = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "skipevt",
          "--agent-transcript-path",
          transcript.to_s,
          "--last-message-stdin",
        ],
        stdin: "ok",
      )

      result[:status].should eq(0)

      # The save for OUR transcript specifically: earlier tests in this
      # describe block fire the same detached save, which can land after the
      # logging stub is installed.
      save_call = wait_for_log_line(log_path) do |line|
        line.includes?("save") &&
          line.includes?(transcript.to_s)
      end

      save_call.should_not be_nil
      call = save_call.not_nil!
      call.should contain("--skip-event")
      call.should contain("--artifact-type")
      call.should contain("jsonl")

      FileUtils.rm_rf(tmp.to_s)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_artifacts_stub
    end

    it "saves no transcript artifact when GALAXY_DRIVEN=1, and still stops the agent" do
      log_path = build_artifacts_logging_stub
      File.delete(log_path) if File.exists?(log_path)

      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-driven-#{Random.rand(100000)}"
      Dir.mkdir_p(tmp)
      driven_transcript = tmp / "agent-driven.jsonl"
      plain_transcript = tmp / "agent-plain.jsonl"
      [driven_transcript, plain_transcript].each do |path|
        File.write(path, %({"type":"assistant","message":{"role":"assistant","content":"ok"}}\n))
      end

      {"driven" => driven_transcript, "plain" => plain_transcript}.each do |agent_id, transcript|
        seed_start(agent_id)
        result = run_binary(
          [
            "stop", "--ledger-session-id", "1",
            "--agent-id", agent_id,
            "--agent-transcript-path", transcript.to_s,
            "--last-message-stdin",
          ],
          stdin: "ok",
          extra_env: agent_id == "driven" ? {"GALAXY_DRIVEN" => "1"} : {} of String => String,
        )
        result[:status].should eq(0)
      end

      # The save is detached, so the plain agent's landing in the log shows
      # the driven agent's would have by now.
      plain_save = wait_for_log_line(log_path) do |line|
        line.includes?("save") && line.includes?(plain_transcript.to_s)
      end
      plain_save.should_not be_nil

      read_artifacts_log(log_path).none?(&.includes?(driven_transcript.to_s)).should be_true
      agent_status("driven").should eq("stopped")

      FileUtils.rm_rf(tmp.to_s)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_artifacts_stub
    end

    it "still saves the transcript artifact when GALAXY_DRIVEN is not 1" do
      log_path = build_artifacts_logging_stub
      File.delete(log_path) if File.exists?(log_path)

      tmp = Path.new(Dir.tempdir) /
            "galaxy-agents-undriven-#{Random.rand(100000)}"
      Dir.mkdir_p(tmp)
      transcript = tmp / "agent-undriven.jsonl"
      File.write(transcript, %({"type":"assistant","message":{"role":"assistant","content":"ok"}}\n))

      ["0", ""].each_with_index do |value, index|
        agent_id = "undriven#{index}"
        seed_start(agent_id)
        run_binary(
          [
            "stop", "--ledger-session-id", "1",
            "--agent-id", agent_id,
            "--agent-transcript-path", transcript.to_s,
            "--last-message-stdin",
          ],
          stdin: "ok",
          extra_env: {"GALAXY_DRIVEN" => value},
        )
      end

      deadline = Time.monotonic + 1.minute
      while read_artifacts_log(log_path).count(&.includes?(transcript.to_s)) < 2 && Time.monotonic < deadline
        sleep 25.milliseconds
      end
      read_artifacts_log(log_path).count(&.includes?(transcript.to_s)).should eq(2)

      FileUtils.rm_rf(tmp.to_s)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_artifacts_stub
    end

    it "preserves abandoned status on a later stop" do
      seed_start("sa1")
      run_binary([
        "abandon",
        "--ledger-session-id", "1",
        "--agent-id", "sa1",
      ])

      result = run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "sa1",
          "--last-message-stdin",
        ],
        stdin: "Done!",
      )

      result[:status].should eq(0)
      result[:output].should contain(
        "was already abandoned",
      )

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "sa1",
        "--json",
      ])
      sa1 = JSON.parse(show[:output])
      sa1["status"].as_s.should eq("abandoned")
      # The idempotent stop path still captures the
      # final response so the detail view can show it.
      sa1["last_message"].as_s.should eq("Done!")
    end

    it(
      "skips lifecycle timeline event when " \
      "stop arrives after abandon",
    ) do
      log_path = build_timeline_logging_stub

      seed_start("sa2")
      run_binary([
        "abandon",
        "--ledger-session-id", "1",
        "--agent-id", "sa2",
      ])

      # Snapshot the log just before the stop call, once the abandon's own
      # record has landed, so we can isolate which records came from stop.
      wait_for_log_line(log_path) do |line|
        line.includes?("agent:abandoned") && line.includes?("agent--sa2")
      end.should_not be_nil
      pre_stop = read_timeline_log(log_path).size

      run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "sa2",
          "--last-message-stdin",
        ],
        stdin: "Late finish",
      )

      wait_past_detached(log_path, "marker-sa2")
      post_stop = read_timeline_log(log_path)
      stop_calls = post_stop.skip(pre_stop)

      count_calls(stop_calls, "sa2", "agent:stopped").should eq(0)
      count_calls(stop_calls, "sa2", "agent:failed").should eq(0)
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_timeline_stub
    end

    it "still publishes timeline event on normal stop" do
      log_path = build_timeline_logging_stub

      seed_start("sa3")

      pre_stop = read_timeline_log(log_path).size

      run_binary(
        [
          "stop",
          "--ledger-session-id", "1",
          "--agent-id", "sa3",
          "--last-message-stdin",
        ],
        stdin: "Finished cleanly",
      )

      wait_for_log_line(log_path, skip: pre_stop) do |line|
        line.includes?("agent:stopped") && line.includes?("agent--sa3")
      end.should_not be_nil
    ensure
      File.delete(log_path) if log_path &&
                               File.exists?(log_path)
      remove_timeline_stub
    end

    # A turn that ends to wait on the agent's own background work, then the
    # wake its notification brings — the shape measured on a real helper.
    describe "with background work outstanding" do
      before_each do
        FileUtils.rm_rf((SPEC_CLAUDE_CONFIG_DIR / "projects").to_s)
      end

      it "waits, resumes, and finishes as one life" do
        log_path = build_timeline_logging_stub
        start_args = [
          "start", "--ledger-session-id", "1",
          "--agent-id", "w1", "--agent-type", "fork",
        ]
        stop_args = [
          "stop", "--ledger-session-id", "1", "--agent-id", "w1",
          "--agent-transcript-path", waiting_agent_path("w1"),
          "--last-message-stdin",
        ]

        run_binary(start_args)
        write_transcript("w1", [launch_record("ci")])
        paused = run_binary(stop_args, stdin: "CI is still running")
        paused[:output].should contain("waiting on 1 background task")
        agent_status("w1").should eq("waiting")
        run_binary(["running", "--ledger-session-id", "1"])[:output]
          .should contain(%("count":1))

        File.write(waiting_agent_path("w1"), notification_record("ci") + "\n", mode: "a")
        run_binary(start_args)
        agent_status("w1").should eq("running")

        done = run_binary(stop_args, stdin: "All 19 PRs green")
        done[:output].should contain("Agent w1 stopped")
        agent_status("w1").should eq("stopped")

        calls = wait_for_timeline_calls(log_path, "w1", 2)
        count_calls(calls, "w1", "agent:started").should eq(1)
        count_calls(calls, "w1", "agent:stopped").should eq(1)
      ensure
        File.delete(log_path) if log_path && File.exists?(log_path)
        remove_timeline_stub
      end

      it "stops normally when the parent already heard back" do
        seed_start("w2")
        write_transcript("w2", [launch_record("ci")])
        write_parent_transcript([notification_record("ci")])

        result = run_binary([
          "stop", "--ledger-session-id", "1", "--agent-id", "w2",
          "--agent-transcript-path", waiting_agent_path("w2"),
          "--last-message-stdin",
        ], stdin: "done")
        result[:output].should contain("Agent w2 stopped")
      end

      it "is abandoned with its session" do
        seed_start("w3")
        write_transcript("w3", [launch_record("ci")])
        seed_wait("w3", 1_i64, "waiting", waiting_agent_path("w3"))

        run_binary(["abandon", "--ledger-session-id", "1"])[:output]
          .should contain("Abandoned 1 agents")
        agent_status("w3").should eq("abandoned")
      end
    end

    it "closes the row in its own session when the id also runs elsewhere" do
      [1_i64, 2_i64].each { |lsid| seed_start("dup", lsid) }

      run_binary([
        "stop", "--ledger-session-id", "2", "--agent-id", "dup",
        "--last-message-stdin",
      ], stdin: "done")

      agent_status("dup", "2").should eq("stopped")
      agent_status("dup", "1").should eq("running")
    end
  end

  describe "abandon" do
    it "abandons all running agents" do
      seed_start("ab1")
      seed_start("ab2", agent_type: "general-purpose")

      result = run_binary([
        "abandon",
        "--ledger-session-id", "1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Abandoned 2 agents")
    end

    it "reports 0 when no running agents" do
      result = run_binary([
        "abandon",
        "--ledger-session-id", "1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Abandoned 0 agents")
    end

    it "abandons a single agent by id" do
      seed_start("ab1")
      seed_start("ab2", agent_type: "general-purpose")

      result = run_binary([
        "abandon",
        "--ledger-session-id", "1",
        "--agent-id", "ab1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Abandoned agent ab1")

      # ab2 is still running
      list = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--json",
      ])
      parsed = JSON.parse(list[:output])
      statuses = parsed["agents"].as_a.map do |a|
        {a["agent_id"].as_s, a["status"].as_s}
      end
      statuses.should contain({"ab1", "abandoned"})
      statuses.should contain({"ab2", "running"})
    end

    it "exits 0 with no-op message for already terminal" do
      seed_start("ab1")
      run_binary([
        "abandon",
        "--ledger-session-id", "1",
        "--agent-id", "ab1",
      ])

      result = run_binary([
        "abandon",
        "--ledger-session-id", "1",
        "--agent-id", "ab1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("not running")
    end

    it "exits 0 with no-op message for missing agent" do
      result = run_binary([
        "abandon",
        "--ledger-session-id", "1",
        "--agent-id", "never-existed",
      ])

      result[:status].should eq(0)
      result[:output].should contain("not running")
    end
  end

  describe "list" do
    it "lists agents in human-readable format" do
      seed_start("l1")
      seed_start("l2", agent_type: "general-purpose")

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("2 total")
      result[:output].should contain("l1")
      result[:output].should contain("l2")
    end

    it "lists in JSON format" do
      seed_start("j1")

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--json",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      agents = parsed["agents"].as_a
      agents.size.should eq(1)
      agents[0]["agent_id"].as_s.should eq("j1")
      agents[0]["status"].as_s.should eq("running")
    end

    # Galaxy refreshes this list on every agent lifecycle event, and each
    # decode kept every prompt and reply alive in the app. `show` carries
    # them for the one agent being read.
    it "leaves each agent's prompt and last message out of the JSON" do
      seed_start("t1")
      seed_stop("t1", last_message: "A long final report.")

      list = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--json",
      ])
      listed = JSON.parse(list[:output])["agents"].as_a[0].as_h
      listed.has_key?("prompt").should be_false
      listed.has_key?("last_message").should be_false
      listed.has_key?("transcript_path").should be_true

      show = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "t1",
        "--json",
      ])
      JSON.parse(show[:output])["last_message"].as_s
        .should eq("A long final report.")
    end

    it "shows empty message when no agents" do
      result = run_binary([
        "list",
        "--ledger-session-id", "1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("No agents")
    end

    it "returns empty JSON array" do
      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--json",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["agents"].as_a.size.should eq(0)
    end

    it "lists no agents when there is no database yet" do
      remove_database

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--json",
      ])

      result[:status].should eq(0)
      JSON.parse(result[:output])["agents"].as_a.should be_empty
    end

    it "reports a database it can't read, and lists nothing" do
      with_unreadable_database do
        base = ["list", "--ledger-session-id", "1"]
        [base, base + ["--json"]].each do |args|
          result = run_binary(args)

          result[:status].should eq(1)
          result[:output].should be_empty
          result[:error].should contain("Error: could not read agents")
        end
      end
    end
  end

  # Only `list` and `reconcile` report a failed read: the app takes its
  # counts from them.
  describe "other commands on a database that can't be read" do
    it "answer as they would with no agents" do
      with_unreadable_database do
        id = ["--ledger-session-id", "1"]
        agent = id + ["--agent-id", "u1"]

        running = run_binary(["running"] + id)
        running[:status].should eq(0)
        JSON.parse(running[:output])["count"].as_i.should eq(0)

        stats = run_binary(["stats"] + id)
        stats[:status].should eq(0)
        JSON.parse(stats[:output])["total"].as_i.should eq(0)

        start = run_binary(["start"] + agent + ["--agent-type", "Explore"])
        start[:status].should eq(0)

        abandon = run_binary(["abandon"] + id)
        abandon[:status].should eq(0)
        abandon[:output].should contain("Abandoned 0 agents")

        ["stop", "show"].each do |command|
          result = run_binary([command] + agent)
          result[:status].should eq(1)
          result[:error].should contain("not found")
        end
      end
    end
  end

  describe "show" do
    it "shows full agent detail in JSON" do
      seed_start("sh1")

      result = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "sh1",
        "--json",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["agent_id"].as_s.should eq("sh1")
      parsed["agent_type"].as_s.should eq("Explore")
      parsed["status"].as_s.should eq("running")
    end

    it "shows human-readable detail" do
      seed_start("sh2")

      result = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "sh2",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Agent: sh2")
      result[:output].should contain("Explore")
      result[:output].should contain("running")
    end

    it "errors when agent not found" do
      result = run_binary([
        "show",
        "--ledger-session-id", "1",
        "--agent-id", "nonexistent",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end
  end

  describe "running" do
    it "returns running count as JSON" do
      seed_start("r1")
      seed_start("r2")

      result = run_binary([
        "running",
        "--ledger-session-id", "1",
        "--json",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["count"].as_i.should eq(2)
    end

    it "returns 0 when none running" do
      result = run_binary([
        "running",
        "--ledger-session-id", "1",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["count"].as_i.should eq(0)
    end
  end

  describe "help and version" do
    it "shows help" do
      result = run_binary(["help"])
      result[:status].should eq(0)
      result[:output].should contain("galaxy-agents")
      result[:output].should contain("COMMANDS")
    end

    it "shows version" do
      result = run_binary(["version"])
      result[:status].should eq(0)
      result[:output].should contain("galaxy-agents")
    end

    it "shows subcommand help" do
      result = run_binary(["help", "start"])
      result[:status].should eq(0)
      result[:output].should contain("--agent-id")
    end

    it "errors on unknown command" do
      result = run_binary(["nonexistent"])
      result[:status].should_not eq(0)
      result[:error].should contain("Unknown command")
    end
  end
end
