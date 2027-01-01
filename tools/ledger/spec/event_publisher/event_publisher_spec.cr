require "../spec_helper"
require "./fake_galaxy"

# Each line sent to the socket so far: a listener takes connections in the order
# they were made, so a line of our own comes after all of them.
private def sent_before_now(socket_path : String, received : Channel(String)) : Array(String)
  UNIXSocket.open(socket_path, &.puts("no more"))
  sent = [] of String
  while (line = received.receive) != "no more"
    sent << line
  end
  sent
end

describe GalaxyLedger::EventPublisher do
  describe ".build_envelope" do
    it "builds valid JSON with all required fields" do
      json = GalaxyLedger::EventPublisher.build_envelope(
        event: "session.metrics",
        ledger_session_id: 42_i64,
        session_identifiers: ["abc-123", "def-456"],
      )

      parsed = JSON.parse(json)
      parsed["v"].as_i.should eq(1)
      parsed["event"].as_s.should eq("session.metrics")
      parsed["ledger_session_id"].as_i64.should eq(42)
      parsed["session_identifiers"].as_a.map(&.as_s).should eq(["abc-123", "def-456"])
      parsed["ts"].as_i64.should be > 0
    end

    it "includes ref when provided" do
      json = GalaxyLedger::EventPublisher.build_envelope(
        event: "snapshot.created",
        ledger_session_id: 42_i64,
        session_identifiers: ["abc-123"],
        ref: "3",
      )

      parsed = JSON.parse(json)
      parsed["ref"].as_s.should eq("3")
    end

    it "omits ref when not provided" do
      json = GalaxyLedger::EventPublisher.build_envelope(
        event: "session.metrics",
        ledger_session_id: 42_i64,
        session_identifiers: ["abc-123"],
      )

      parsed = JSON.parse(json)
      parsed["ref"]?.should be_nil
    end

    it "handles empty session_identifiers array" do
      json = GalaxyLedger::EventPublisher.build_envelope(
        event: "session.metrics",
        ledger_session_id: 42_i64,
        session_identifiers: [] of String,
      )

      parsed = JSON.parse(json)
      parsed["session_identifiers"].as_a.should be_empty
    end

    it "sets ts to current Unix timestamp" do
      before = Time.utc.to_unix
      json = GalaxyLedger::EventPublisher.build_envelope(
        event: "session.metrics",
        ledger_session_id: 1_i64,
        session_identifiers: [] of String,
      )
      after = Time.utc.to_unix

      ts = JSON.parse(json)["ts"].as_i64
      ts.should be >= before
      ts.should be <= after
    end
  end

  describe ".publish" do
    it "queries session_identifiers from database and publishes" do
      ledger_session_id = GalaxyLedger::Database.create_session("test-session-1")
      GalaxyLedger::Database.register_session_identifier(ledger_session_id, "extra-id-1")

      # publish returns false because no socket is listening, but it should
      # not raise — silent failure is the contract
      result = GalaxyLedger::EventPublisher.publish(
        ledger_session_id: ledger_session_id,
        event: "session.metrics",
      )
      result.should be_false
    end

    it "returns false when no socket is listening (ENOENT)" do
      ledger_session_id = GalaxyLedger::Database.create_session("test-session-2")

      result = GalaxyLedger::EventPublisher.publish(
        ledger_session_id: ledger_session_id,
        event: "session.metrics",
      )
      result.should be_false
    end

    it "includes ref in the published event" do
      ledger_session_id = GalaxyLedger::Database.create_session("test-session-3")

      # Silent failure — just confirming it doesn't raise
      result = GalaxyLedger::EventPublisher.publish(
        ledger_session_id: ledger_session_id,
        event: "snapshot.created",
        ref: "5",
      )
      result.should be_false
    end
  end

  describe ".publish_reliably" do
    it "returns at once, recording nothing, when no app has a socket" do
      ledger_session_id = GalaxyLedger::Database.create_session("reliable-1")
      log_path = "/tmp/galaxy-test-failures-#{Random.rand(100000)}.log"

      elapsed = Time.measure do
        GalaxyLedger::EventPublisher.publish_reliably(
          ledger_session_id: ledger_session_id,
          event: "session:ready",
          ref: "clear",
          socket_path: "/tmp/galaxy-test-absent-#{Random.rand(100000)}.sock",
          backoff: [1.minute],
          failure_log_path: log_path,
        ).should be_false
      end

      elapsed.should be < 1.minute
      File.exists?(log_path).should be_false
    end

    it "retries a socket that refuses, then records the failure" do
      ledger_session_id = GalaxyLedger::Database.create_session("reliable-2")
      socket_path = "/tmp/galaxy-test-stale-#{Random.rand(100000)}.sock"
      log_path = "/tmp/galaxy-test-failures-#{Random.rand(100000)}.log"
      UNIXServer.new(socket_path).close(delete: false)

      begin
        GalaxyLedger::EventPublisher.publish_reliably(
          ledger_session_id: ledger_session_id,
          event: "session:ready",
          ref: "clear",
          socket_path: socket_path,
          backoff: [1.millisecond, 1.millisecond],
          failure_log_path: log_path,
        ).should be_false

        line = File.read(log_path)
        line.should contain("session:ready ref=clear")
        line.should contain("ledger_session_id=#{ledger_session_id}")
        line.should contain("after 3 attempts")
      ensure
        File.delete?(socket_path)
        File.delete?(log_path)
      end
    end

    it "sends again when the first connect is refused, and delivers on the second" do
      ledger_session_id = GalaxyLedger::Database.create_session("reliable-3")
      socket_path = "/tmp/galaxy-test-late-#{Random.rand(100000)}.sock"
      log_path = "/tmp/galaxy-test-failures-#{Random.rand(100000)}.log"
      UNIXServer.new(socket_path).close(delete: false)
      received = Channel(String).new(8)
      server = nil.as(UNIXServer?)

      # Runs only once this fiber gives way, which is the pause after the
      # refused connect.
      spawn do
        File.delete(socket_path)
        listening = server = UNIXServer.new(socket_path)
        while client = listening.accept?
          received.send(client.gets || "")
          client.close
        end
      end

      begin
        elapsed = Time.measure do
          GalaxyLedger::EventPublisher.publish_reliably(
            ledger_session_id: ledger_session_id,
            event: "session:ready",
            ref: "clear",
            socket_path: socket_path,
            backoff: [100.milliseconds, 1.minute],
            failure_log_path: log_path,
            deadline: 30.seconds,
          ).should be_true
        end

        sent = sent_before_now(socket_path, received)
        sent.size.should eq(1)
        parsed = JSON.parse(sent.first)
        parsed["event"].as_s.should eq("session:ready")
        parsed["ref"].as_s.should eq("clear")
        elapsed.should be >= 100.milliseconds
        # A third attempt would first wait out the second, longer pause.
        elapsed.should be < 1.minute
        File.exists?(log_path).should be_false
      ensure
        server.try(&.close)
        File.delete?(socket_path)
      end
    end

    it "never sends again an envelope it wrote whole, though Galaxy never closed in time" do
      ledger_session_id = GalaxyLedger::Database.create_session("reliable-5")
      log_path = "/tmp/galaxy-test-failures-#{Random.rand(100000)}.log"

      # It closes within SEND_DEADLINE, so an attempt that outlasted the
      # deadline given here would be confirmed and log nothing.
      FakeGalaxy.serve(close_after: GalaxyLedger::EventPublisher::SEND_DEADLINE / 2) do |galaxy|
        GalaxyLedger::EventPublisher.publish_reliably(
          ledger_session_id: ledger_session_id,
          event: "session:ready",
          ref: "clear",
          socket_path: galaxy.path,
          backoff: [10.milliseconds, 10.milliseconds, 10.milliseconds],
          failure_log_path: log_path,
          deadline: 50.milliseconds,
        ).should be_true

        sent = sent_before_now(galaxy.path, galaxy.lines)
        sent.size.should eq(1)
        JSON.parse(sent.first)["ref"].as_s.should eq("clear")
        log = File.read(log_path)
        log.should contain("session:ready ref=clear ledger_session_id=#{ledger_session_id}")
        log.should contain("written, unconfirmed on attempt 1")
      ensure
        File.delete?(log_path)
      end
    end

    it "starts the failure log over once it outgrows its cap" do
      ledger_session_id = GalaxyLedger::Database.create_session("reliable-4")
      socket_path = "/tmp/galaxy-test-stale-#{Random.rand(100000)}.sock"
      log_path = "/tmp/galaxy-test-failures-#{Random.rand(100000)}.log"
      UNIXServer.new(socket_path).close(delete: false)
      File.write(
        log_path,
        "x" * (GalaxyLedger::EventPublisher::FAILURE_LOG_MAX_BYTES + 1),
      )

      begin
        GalaxyLedger::EventPublisher.publish_reliably(
          ledger_session_id: ledger_session_id,
          event: "session:ready",
          socket_path: socket_path,
          backoff: [] of Time::Span,
          failure_log_path: log_path,
        )

        File.read(log_path).lines.size.should eq(1)
      ensure
        File.delete?(socket_path)
        File.delete?(log_path)
      end
    end
  end

  describe ".send_to_socket" do
    it "allows an attempt 2 seconds by default" do
      GalaxyLedger::EventPublisher::SEND_DEADLINE.should eq(2.seconds)
    end

    it "is not written for nonexistent socket path (ENOENT)" do
      result = GalaxyLedger::EventPublisher.send_to_socket(
        envelope: %({"v":1,"event":"test"}),
        socket_path: "/tmp/galaxy-test-nonexistent-#{Random.rand(100000)}.sock",
      )
      result.should eq(GalaxyLedger::EventPublisher::Delivery::NotWritten)
    end

    it "is not written for a path that is not a socket" do
      temp_file = "/tmp/galaxy-test-not-a-socket-#{Random.rand(100000)}"
      File.write(temp_file, "not a socket")
      begin
        result = GalaxyLedger::EventPublisher.send_to_socket(
          envelope: %({"v":1,"event":"test"}),
          socket_path: temp_file,
        )
        result.should eq(GalaxyLedger::EventPublisher::Delivery::NotWritten)
      ensure
        File.delete(temp_file) if File.exists?(temp_file)
      end
    end

    it "is confirmed when Galaxy accepts the connection late" do
      # Past SEND_DEADLINE, which only the longer deadline given here outlasts.
      late = GalaxyLedger::EventPublisher::SEND_DEADLINE + 200.milliseconds
      FakeGalaxy.serve(accept_after: late) do |galaxy|
        GalaxyLedger::EventPublisher.send_to_socket(%({"v":1,"event":"late"}), galaxy.path, 30.seconds)
          .should eq(GalaxyLedger::EventPublisher::Delivery::Confirmed)
        JSON.parse(galaxy.lines.receive)["event"].as_s.should eq("late")
      end
    end

    it "delivers a 25 KB envelope whole to a Galaxy that reads it late" do
      envelope = {v: 1, event: "big", pad: "x" * 25_000}.to_json
      accept = Channel(Nil).new
      FakeGalaxy.serve(accept_when: accept) do |galaxy|
        sent = Channel(GalaxyLedger::EventPublisher::Delivery).new(1)
        spawn { sent.send(GalaxyLedger::EventPublisher.send_to_socket(envelope, galaxy.path, 30.seconds)) }
        # It runs until the socket's buffer is full, and has to wait there.
        Fiber.yield
        select
        when early = sent.receive
          fail "the send ended as #{early} before Galaxy read any of it"
        else
          accept.send(nil)
        end

        sent.receive.should eq(GalaxyLedger::EventPublisher::Delivery::Confirmed)
        galaxy.lines.receive.should eq(envelope)
      end
    end

    it "is written but unconfirmed when Galaxy never reads or closes" do
      FakeGalaxy.serve(stalled: true) do |galaxy|
        GalaxyLedger::EventPublisher.send_to_socket(%({"v":1,"event":"stalled"}), galaxy.path, 50.milliseconds)
          .should eq(GalaxyLedger::EventPublisher::Delivery::WrittenUnconfirmed)
      end
    end

    it "is not written when an envelope too big for the socket buffer meets a stalled Galaxy" do
      envelope = {v: 1, event: "big", pad: "x" * 1_000_000}.to_json
      FakeGalaxy.serve(stalled: true) do |galaxy|
        GalaxyLedger::EventPublisher.send_to_socket(envelope, galaxy.path, 200.milliseconds)
          .should eq(GalaxyLedger::EventPublisher::Delivery::NotWritten)
      end
    end

    it "is confirmed when Galaxy closes only after its own read sees the end" do
      FakeGalaxy.serve(close_on_eof: true) do |galaxy|
        # A client that never half-closed would be left unconfirmed.
        GalaxyLedger::EventPublisher.send_to_socket(%({"v":1,"event":"nw"}), galaxy.path, 30.seconds)
          .should eq(GalaxyLedger::EventPublisher::Delivery::Confirmed)
        JSON.parse(galaxy.lines.receive)["event"].as_s.should eq("nw")
      end
    end
  end

  describe "integration: publish to real socket" do
    it "delivers event envelope to a listening socket server" do
      socket_path = "/tmp/galaxy-test-socket-#{Random.rand(100000)}.sock"
      received = Channel(String).new(1)

      # Start a simple Unix socket server
      server = UNIXServer.new(socket_path)
      spawn do
        client = server.accept
        line = client.gets
        received.send(line || "")
        client.close
        server.close
      end

      begin
        result = GalaxyLedger::EventPublisher.send_to_socket(
          envelope: %({"v":1,"event":"session.metrics","ledger_session_id":42}),
          socket_path: socket_path,
          deadline: 30.seconds,
        )
        result.should eq(GalaxyLedger::EventPublisher::Delivery::Confirmed)

        # Read what the server received
        line = received.receive
        parsed = JSON.parse(line)
        parsed["v"].as_i.should eq(1)
        parsed["event"].as_s.should eq("session.metrics")
        parsed["ledger_session_id"].as_i64.should eq(42)
      ensure
        File.delete(socket_path) if File.exists?(socket_path)
      end
    end

    it "publishes full event with session_identifiers from database" do
      socket_path = "/tmp/galaxy-test-socket-#{Random.rand(100000)}.sock"
      received = Channel(String).new(1)

      # Create a session with multiple identifiers
      ledger_session_id = GalaxyLedger::Database.create_session("primary-id")
      GalaxyLedger::Database.register_session_identifier(ledger_session_id, "resumed-id")

      # Start socket server
      server = UNIXServer.new(socket_path)
      spawn do
        client = server.accept
        line = client.gets
        received.send(line || "")
        client.close
        server.close
      end

      begin
        # Publish using the real publish method but with overridden socket path
        identifiers = GalaxyLedger::Database.session_identifiers(ledger_session_id)
        envelope = GalaxyLedger::EventPublisher.build_envelope(
          event: "session.metrics",
          ledger_session_id: ledger_session_id,
          session_identifiers: identifiers,
          ref: nil,
        )
        result = GalaxyLedger::EventPublisher.send_to_socket(
          envelope: envelope,
          socket_path: socket_path,
          deadline: 30.seconds,
        )
        result.should eq(GalaxyLedger::EventPublisher::Delivery::Confirmed)

        line = received.receive
        parsed = JSON.parse(line)
        parsed["event"].as_s.should eq("session.metrics")
        parsed["ledger_session_id"].as_i64.should eq(ledger_session_id)

        ids = parsed["session_identifiers"].as_a.map(&.as_s)
        ids.should contain("primary-id")
        ids.should contain("resumed-id")
      ensure
        File.delete(socket_path) if File.exists?(socket_path)
      end
    end

    it "handles server that closes connection immediately (EPIPE)" do
      socket_path = "/tmp/galaxy-test-socket-#{Random.rand(100000)}.sock"

      server = UNIXServer.new(socket_path)
      spawn do
        client = server.accept
        client.close # Close immediately — simulate broken pipe
        server.close
      end

      begin
        # Should not raise, should return true or false gracefully
        # (may succeed if write completes before close propagates)
        GalaxyLedger::EventPublisher.send_to_socket(
          envelope: %({"v":1,"event":"test"}),
          socket_path: socket_path,
        )
      ensure
        File.delete(socket_path) if File.exists?(socket_path)
      end
    end
  end
end
