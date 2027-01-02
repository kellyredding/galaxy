require "../spec_helper"

# Verifies that session lifecycle hooks publish events
# through the correct channel:
#
# - timeline.* events (session:started, session:resumed,
#   context:cleared, context:compacted) flow exclusively
#   through the timeline pipeline. They MUST NOT appear as
#   direct socket events.
# - session:ready is the one direct-socket event the
#   SessionStart hooks emit. It signals to Galaxy.app that
#   the on_resume / on_startup hook has completed and the
#   prompt is imminent. ref disambiguates resume vs startup.
#
# Uses with_recorded_timeline to log the timeline calls,
# and a UNIXServer on the socket path to capture any
# direct publishes.

private SOCKET_PATH = SPEC_GALAXY_DIR / "galaxy.sock"

# Start a socket server and collect every event sent by the block's hook and by
# whatever that started.
private def capture_socket_events(
  socket_path : Path,
  &
) : Array(String)
  received = Channel(String).new(16)
  server = UNIXServer.new(socket_path.to_s)

  # Accept connections in the background until we close
  # the server.
  spawn do
    loop do
      begin
        client = server.accept
        if line = client.gets
          received.send(line)
        end
        client.close
      rescue IO::Error
        break
      end
    end
  end

  to_the_last_child { yield }

  # Connections are taken in the order they were made, so a line of our own,
  # read back, comes after every one of theirs.
  UNIXSocket.open(socket_path.to_s, &.puts("no more"))
  events = [] of String
  while (line = received.receive) != "no more"
    events << line
  end
  events
ensure
  server.try(&.close) rescue nil
  File.delete?(socket_path.to_s)
end

# What one run of a hook, as a program, sent each way.
private record HookRun,
  status : Int32,
  recorded : Array(String),
  published : Array(JSON::Any)

private def run_watched(
  hook : String,
  input : Hash(String, String),
  extra_env : Hash(String, String) = {} of String => String,
) : HookRun
  with_recorded_timeline do |log|
    status = -1
    sent = capture_socket_events(SOCKET_PATH) do
      status = run_binary([hook], stdin: input.to_json, extra_env: extra_env)[:status]
    end
    # All the hook started has ended, so its record is there or never will be.
    published = sent.compact_map { |line| JSON.parse(line) rescue nil }
    HookRun.new(status, File.read_lines(log), published)
  end
end

# A session a hook can resolve by its id and by the pid these specs give it.
private def session_for_hook(session_id : String) : Int64
  ledger_id = GalaxyLedger::Database.create_session(session_id, claude_pid: Process.pid.to_i64)
  flush_wal
  ledger_id
end

private def events_named(run : HookRun, name : String) : Array(JSON::Any)
  run.published.select { |event| event["event"]?.try(&.as_s?) == name }
end

# One example for each run of a hook: the parallel runner may give each example
# a process of its own, so facts in examples apart would each start the hook.
describe "Event pipeline: hooks use timeline, not direct socket" do
  describe "on-startup" do
    it "records session:started, and publishes session:ready with ref=startup but no session.startup" do
      run = run_watched("on-startup", {"session_id" => "evpipe-startup-#{Random.rand(100000)}"})
      run.status.should eq(0)

      matching = run.recorded.select(&.includes?("session:started"))
      matching.size.should be >= 1
      matching.first.should contain("--event-type")
      matching.first.should contain("--source")

      events_named(run, "session.startup").should be_empty

      ready = events_named(run, "session:ready")
      ready.size.should eq(1)
      ready.first["ref"].as_s.should eq("startup")
      ready.first["ledger_session_id"].as_i64.should be > 0
    end
  end

  describe "on-resume" do
    it "records session:resumed, and publishes session:ready with ref=resume but no session.resume" do
      session_id = "evpipe-resume-#{Random.rand(100000)}"
      ledger_id = GalaxyLedger::Database.create_session(session_id)
      flush_wal

      run = run_watched("on-resume", {"session_id" => session_id}, extra_env: {"PATH" => ENV["PATH"]})
      run.status.should eq(0)

      matching = run.recorded.select(&.includes?("session:resumed"))
      matching.size.should be >= 1
      matching.first.should contain("--event-type")
      matching.first.should contain("--source")
      matching.first.should match(/"git_branch":"[^"]+"/)

      events_named(run, "session.resume").should be_empty

      ready = events_named(run, "session:ready")
      ready.size.should eq(1)
      ready.first["ref"].as_s.should eq("resume")
      ready.first["ledger_session_id"].as_i64.should eq(ledger_id)
    end

    it "does not publish session:ready when session cannot be resolved" do
      # No DB record for this identifier. on_resume's
      # resolve_for_resume returns nil → output_empty → no
      # EventPublisher.publish call.
      session_id = "evpipe-resume-noresolve-#{Random.rand(100000)}"
      hook_input = {"session_id" => session_id}.to_json

      events = capture_socket_events(SOCKET_PATH) do
        result = run_here(["on-resume"], stdin: hook_input)
        result[:output].should contain("Resumed")
      end

      events.select(&.includes?("session:ready")).should be_empty
    end
  end

  describe "on-clear" do
    it "records context:cleared, and publishes no session.clear" do
      session_id = "evpipe-clear-#{Random.rand(100000)}"
      session_for_hook(session_id)

      run = run_watched("on-clear", {"session_id" => session_id, "source" => "clear"},
        extra_env: {"PATH" => ENV["PATH"]})
      run.status.should eq(0)

      matching = run.recorded.select(&.includes?("context:cleared"))
      matching.size.should be >= 1
      matching.first.should contain("--event-type")
      matching.first.should match(/"git_branch":"[^"]+"/)

      events_named(run, "session.clear").should be_empty
    end
  end

  describe "on-compact" do
    it "records context:compacted, and publishes no session.compact" do
      session_id = "evpipe-compact-#{Random.rand(100000)}"
      session_for_hook(session_id)

      run = run_watched("on-compact", {"session_id" => session_id, "source" => "compact"},
        extra_env: {"PATH" => ENV["PATH"]})
      run.status.should eq(0)

      matching = run.recorded.select(&.includes?("context:compacted"))
      matching.size.should be >= 1
      matching.first.should contain("--event-type")
      matching.first.should match(/"git_branch":"[^"]+"/)

      events_named(run, "session.compact").should be_empty
    end
  end
end
