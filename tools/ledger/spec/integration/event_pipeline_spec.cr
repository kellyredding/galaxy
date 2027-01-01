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

# The hook's galaxy-timeline runs detached, so its line lands after the hook
# exits: waits for one holding `event`, up to a guard against a hang.
private def await_timeline(log_path : Path, event : String, guard = 1.minute) : Array(String)
  deadline = Time.monotonic + guard
  loop do
    lines = File.read_lines(log_path)
    return lines if lines.any?(&.includes?(event))
    raise "no #{event} came to the timeline log within #{guard}" if Time.monotonic > deadline
    sleep 10.milliseconds
  end
end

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

describe "Event pipeline: hooks use timeline, not direct socket" do
  describe "on-startup" do
    it "records session:started via timeline" do
      session_id = "evpipe-startup-#{Random.rand(100000)}"
      hook_input = {"session_id" => session_id}.to_json

      with_recorded_timeline do |log_path|
        result = run_binary(["on-startup"], stdin: hook_input)
        result[:status].should eq(0)

        lines = await_timeline(log_path, "session:started")
        matching = lines.select(&.includes?("session:started"))
        matching.size.should be >= 1
        matching.first.should contain("--event-type")
        matching.first.should contain("--source")
      end
    end

    it "does not publish session.startup directly to the socket" do
      session_id = "evpipe-startup-nosock-#{Random.rand(100000)}"
      hook_input = {"session_id" => session_id}.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-startup"], stdin: hook_input)
        result[:status].should eq(0)
      end

      direct_startup = events.select do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session.startup"
        rescue
          false
        end
      end
      direct_startup.should be_empty
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end

    it "publishes session:ready with ref=startup to direct socket" do
      session_id = "evpipe-startup-ready-#{Random.rand(100000)}"
      hook_input = {"session_id" => session_id}.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-startup"], stdin: hook_input)
        result[:status].should eq(0)
      end

      ready_events = events.compact_map do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session:ready" ? parsed : nil
        rescue
          nil
        end
      end
      ready_events.size.should eq(1)
      ready_events.first["ref"].as_s.should eq("startup")
      ready_events.first["ledger_session_id"].as_i64.should be > 0
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end
  end

  describe "on-resume" do
    it "records session:resumed via timeline" do
      session_id = "evpipe-resume-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(session_id)
      flush_wal

      hook_input = {"session_id" => session_id}.to_json

      with_recorded_timeline do |log_path|
        result = run_binary(["on-resume"], stdin: hook_input, extra_env: {"PATH" => ENV["PATH"]})
        result[:status].should eq(0)

        lines = await_timeline(log_path, "session:resumed")
        matching = lines.select(&.includes?("session:resumed"))
        matching.size.should be >= 1
        matching.first.should contain("--event-type")
        matching.first.should contain("--source")
        matching.first.should match(/"git_branch":"[^"]+"/)
      end
    end

    it "does not publish session.resume directly to the socket" do
      session_id = "evpipe-resume-nosock-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(session_id)
      flush_wal

      hook_input = {"session_id" => session_id}.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-resume"], stdin: hook_input)
        result[:status].should eq(0)
      end

      direct_resume = events.select do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session.resume"
        rescue
          false
        end
      end
      direct_resume.should be_empty
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end

    it "publishes session:ready with ref=resume to direct socket" do
      session_id = "evpipe-resume-ready-#{Random.rand(100000)}"
      ledger_id = GalaxyLedger::Database.create_session(session_id)
      flush_wal

      hook_input = {"session_id" => session_id}.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-resume"], stdin: hook_input)
        result[:status].should eq(0)
      end

      ready_events = events.compact_map do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session:ready" ? parsed : nil
        rescue
          nil
        end
      end
      ready_events.size.should eq(1)
      ready_events.first["ref"].as_s.should eq("resume")
      ready_events.first["ledger_session_id"]
        .as_i64.should eq(ledger_id)
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end

    it "does not publish session:ready when session cannot be resolved" do
      # No DB record for this identifier. on_resume's
      # resolve_for_resume returns nil → output_empty → no
      # EventPublisher.publish call.
      session_id = "evpipe-resume-noresolve-#{Random.rand(100000)}"
      hook_input = {"session_id" => session_id}.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-resume"], stdin: hook_input)
        result[:status].should eq(0)
      end

      ready_events = events.select do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session:ready"
        rescue
          false
        end
      end
      ready_events.should be_empty
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end
  end

  describe "on-clear" do
    it "records context:cleared via timeline" do
      session_id = "evpipe-clear-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(
        session_id, claude_pid: Process.pid.to_i64)
      flush_wal

      hook_input = {
        "session_id" => session_id,
        "source"     => "clear",
      }.to_json

      with_recorded_timeline do |log_path|
        result = run_binary(["on-clear"], stdin: hook_input, extra_env: {"PATH" => ENV["PATH"]})
        result[:status].should eq(0)

        lines = await_timeline(log_path, "context:cleared")
        matching = lines.select(&.includes?("context:cleared"))
        matching.size.should be >= 1
        matching.first.should contain("--event-type")
        matching.first.should match(/"git_branch":"[^"]+"/)
      end
    end

    it "does not publish session.clear directly to the socket" do
      session_id = "evpipe-clear-nosock-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(
        session_id, claude_pid: Process.pid.to_i64)
      flush_wal

      hook_input = {
        "session_id" => session_id,
        "source"     => "clear",
      }.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-clear"], stdin: hook_input)
        result[:status].should eq(0)
      end

      direct_clear = events.select do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session.clear"
        rescue
          false
        end
      end
      direct_clear.should be_empty
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end
  end

  describe "on-compact" do
    it "records context:compacted via timeline" do
      session_id = "evpipe-compact-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(
        session_id, claude_pid: Process.pid.to_i64)
      flush_wal

      hook_input = {
        "session_id" => session_id,
        "source"     => "compact",
      }.to_json

      with_recorded_timeline do |log_path|
        result = run_binary(["on-compact"], stdin: hook_input, extra_env: {"PATH" => ENV["PATH"]})
        result[:status].should eq(0)

        lines = await_timeline(log_path, "context:compacted")
        matching = lines.select(&.includes?("context:compacted"))
        matching.size.should be >= 1
        matching.first.should contain("--event-type")
        matching.first.should match(/"git_branch":"[^"]+"/)
      end
    end

    it "does not publish session.compact directly to the socket" do
      session_id = "evpipe-compact-nosock-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(
        session_id, claude_pid: Process.pid.to_i64)
      flush_wal

      hook_input = {
        "session_id" => session_id,
        "source"     => "compact",
      }.to_json
      socket_path = SPEC_GALAXY_DIR / "galaxy.sock"

      events = capture_socket_events(socket_path) do
        result = run_binary(["on-compact"], stdin: hook_input)
        result[:status].should eq(0)
      end

      direct_compact = events.select do |e|
        begin
          parsed = JSON.parse(e)
          parsed["event"].as_s == "session.compact"
        rescue
          false
        end
      end
      direct_compact.should be_empty
    ensure
      path = SPEC_GALAXY_DIR / "galaxy.sock"
      File.delete(path) if File.exists?(path)
    end
  end
end
