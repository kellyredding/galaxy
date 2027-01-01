require "./spec_helper"
require "./fake_galaxy"

describe GalaxyTimeline::EventPublisher do
  describe ".build_envelope" do
    it "builds valid JSON with all required fields" do
      json = GalaxyTimeline::EventPublisher.build_envelope(
        event: "timeline.turn:completed",
        ledger_session_id: 42_i64,
        session_identifiers: ["abc-123", "def-456"],
      )

      parsed = JSON.parse(json)
      parsed["v"].as_i.should eq(1)
      parsed["event"].as_s.should eq(
        "timeline.turn:completed",
      )
      parsed["ledger_session_id"].as_i64.should eq(42)
      parsed["session_identifiers"].as_a
        .map(&.as_s).should eq(
        ["abc-123", "def-456"],
      )
      parsed["ts"].as_i64.should be > 0
    end

    it "includes ref when provided" do
      json = GalaxyTimeline::EventPublisher.build_envelope(
        event: "timeline.artifact:created",
        ledger_session_id: 42_i64,
        session_identifiers: ["abc-123"],
        ref: "7",
      )

      parsed = JSON.parse(json)
      parsed["ref"].as_s.should eq("7")
    end

    it "omits ref when not provided" do
      json = GalaxyTimeline::EventPublisher.build_envelope(
        event: "timeline.turn:completed",
        ledger_session_id: 42_i64,
        session_identifiers: ["abc-123"],
      )

      parsed = JSON.parse(json)
      parsed["ref"]?.should be_nil
    end

    it "includes detail_data as parsed JSON" do
      dd = %({"snapshot_number":3,"title":"Test"})
      json = GalaxyTimeline::EventPublisher
        .build_envelope(
          event: "timeline.snapshot:created",
          ledger_session_id: 42_i64,
          session_identifiers: ["abc-123"],
          detail_data: dd,
        )

      parsed = JSON.parse(json)
      detail = parsed["detail_data"]
      detail["snapshot_number"].as_i.should eq(3)
      detail["title"].as_s.should eq("Test")
    end

    it "omits detail_data when not provided" do
      json = GalaxyTimeline::EventPublisher
        .build_envelope(
          event: "timeline.turn:completed",
          ledger_session_id: 42_i64,
          session_identifiers: ["abc-123"],
        )

      parsed = JSON.parse(json)
      parsed["detail_data"]?.should be_nil
    end

    it "handles empty session_identifiers array" do
      json = GalaxyTimeline::EventPublisher.build_envelope(
        event: "timeline.turn:failed",
        ledger_session_id: 42_i64,
        session_identifiers: [] of String,
      )

      parsed = JSON.parse(json)
      parsed["session_identifiers"].as_a.should be_empty
    end

    it "sets ts to current Unix timestamp" do
      before = Time.utc.to_unix
      json = GalaxyTimeline::EventPublisher.build_envelope(
        event: "timeline.turn:completed",
        ledger_session_id: 1_i64,
        session_identifiers: [] of String,
      )
      after = Time.utc.to_unix

      ts = JSON.parse(json)["ts"].as_i64
      ts.should be >= before
      ts.should be <= after
    end
  end

  describe "a turn event's socket message", tags: "integration" do
    # What `record` sends Galaxy for one event.
    published = ->(event_type : String) do
      FakeGalaxy.serve do |galaxy|
        Dir.mkdir_p(SPEC_GALAXY_DIR)
        socket = (SPEC_GALAXY_DIR / "galaxy.sock").to_s
        File.delete?(socket)
        File.symlink(galaxy.path, socket)
        begin
          run_here([
            "record", "--ledger-session-id", "42",
            "--event-type", event_type, "--source", "spec",
            "--duration-identifier", "turn--abc",
          ])[:status].should eq(0)
          JSON.parse(galaxy.lines.receive)
        ensure
          File.delete?(socket)
        end
      end
    end

    it "carries the turn's id" do
      ["turn:initiated", "turn:completed", "turn:abandoned"].each do |type|
        published.call(type)["duration_identifier"]?.try(&.as_s)
          .should eq("turn--abc")
      end
    end

    it "leaves every other event's message as it was" do
      published.call("agent:started").as_h.keys
        .should eq(["v", "event", "ledger_session_id", "session_identifiers", "ts", "ref"])
    end

    it "omits the field from a turn event with no id" do
      envelope = GalaxyTimeline::EventPublisher.build_envelope(
        event: "timeline.turn:continued",
        ledger_session_id: 42_i64,
        session_identifiers: [] of String,
      )

      JSON.parse(envelope)["duration_identifier"]?.should be_nil
    end
  end

  describe ".send_to_socket" do
    it "allows an attempt 2 seconds by default" do
      GalaxyTimeline::EventPublisher::SEND_DEADLINE.should eq(2.seconds)
    end

    it "is not written for nonexistent socket path" do
      result = GalaxyTimeline::EventPublisher
        .send_to_socket(
          envelope: %({"v":1,"event":"test"}),
          socket_path: "/tmp/galaxy-test-nonexistent" \
                       "-#{Random.rand(100000)}.sock",
        )
      result.should eq(GalaxyTimeline::EventPublisher::Delivery::NotWritten)
    end

    it "is not written for a path that is not a socket" do
      temp_file = "/tmp/galaxy-test-not-a-socket" \
                  "-#{Random.rand(100000)}"
      File.write(temp_file, "not a socket")
      begin
        result = GalaxyTimeline::EventPublisher
          .send_to_socket(
            envelope: %({"v":1,"event":"test"}),
            socket_path: temp_file,
          )
        result.should eq(GalaxyTimeline::EventPublisher::Delivery::NotWritten)
      ensure
        File.delete(temp_file) if File.exists?(temp_file)
      end
    end

    it "is confirmed when Galaxy accepts the connection late" do
      # Past SEND_DEADLINE, which only the longer deadline given here outlasts.
      late = GalaxyTimeline::EventPublisher::SEND_DEADLINE + 200.milliseconds
      FakeGalaxy.serve(accept_after: late) do |galaxy|
        GalaxyTimeline::EventPublisher.send_to_socket(%({"v":1,"event":"late"}), galaxy.path, 30.seconds)
          .should eq(GalaxyTimeline::EventPublisher::Delivery::Confirmed)
        JSON.parse(galaxy.lines.receive)["event"].as_s.should eq("late")
      end
    end

    it "delivers a 25 KB envelope whole to a Galaxy that reads it late" do
      envelope = {v: 1, event: "big", pad: "x" * 25_000}.to_json
      accept = Channel(Nil).new
      FakeGalaxy.serve(accept_when: accept) do |galaxy|
        sent = Channel(GalaxyTimeline::EventPublisher::Delivery).new(1)
        spawn { sent.send(GalaxyTimeline::EventPublisher.send_to_socket(envelope, galaxy.path, 30.seconds)) }
        # It runs until the socket's buffer is full, and has to wait there.
        Fiber.yield
        select
        when early = sent.receive
          fail "the send ended as #{early} before Galaxy read any of it"
        else
          accept.send(nil)
        end

        sent.receive.should eq(GalaxyTimeline::EventPublisher::Delivery::Confirmed)
        galaxy.lines.receive.should eq(envelope)
      end
    end

    it "is written but unconfirmed when Galaxy never reads or closes" do
      FakeGalaxy.serve(stalled: true) do |galaxy|
        GalaxyTimeline::EventPublisher.send_to_socket(%({"v":1,"event":"stalled"}), galaxy.path, 50.milliseconds)
          .should eq(GalaxyTimeline::EventPublisher::Delivery::WrittenUnconfirmed)
      end
    end

    it "is not written when an envelope too big for the socket buffer meets a stalled Galaxy" do
      envelope = {v: 1, event: "big", pad: "x" * 1_000_000}.to_json
      FakeGalaxy.serve(stalled: true) do |galaxy|
        GalaxyTimeline::EventPublisher.send_to_socket(envelope, galaxy.path, 200.milliseconds)
          .should eq(GalaxyTimeline::EventPublisher::Delivery::NotWritten)
      end
    end

    it "is confirmed when Galaxy closes only after its own read sees the end" do
      FakeGalaxy.serve(close_on_eof: true) do |galaxy|
        # A client that never half-closed would be left unconfirmed.
        GalaxyTimeline::EventPublisher.send_to_socket(%({"v":1,"event":"nw"}), galaxy.path, 30.seconds)
          .should eq(GalaxyTimeline::EventPublisher::Delivery::Confirmed)
        JSON.parse(galaxy.lines.receive)["event"].as_s.should eq("nw")
      end
    end
  end

  describe "integration: publish to real socket" do
    it "delivers envelope to a listening socket server" do
      socket_path = "/tmp/galaxy-test-socket" \
                    "-#{Random.rand(100000)}.sock"
      received = Channel(String).new(1)

      server = UNIXServer.new(socket_path)
      spawn do
        client = server.accept
        line = client.gets
        received.send(line || "")
        client.close
        server.close
      end

      begin
        result = GalaxyTimeline::EventPublisher
          .send_to_socket(
            envelope: %({"v":1,"event":"timeline.turn:completed","ledger_session_id":42}),
            socket_path: socket_path,
            deadline: 30.seconds,
          )
        result.should eq(GalaxyTimeline::EventPublisher::Delivery::Confirmed)

        line = received.receive
        parsed = JSON.parse(line)
        parsed["v"].as_i.should eq(1)
        parsed["event"].as_s.should eq(
          "timeline.turn:completed",
        )
        parsed["ledger_session_id"].as_i64.should eq(42)
      ensure
        File.delete(socket_path) \
          if File.exists?(socket_path)
      end
    end

    it "handles server that closes immediately" do
      socket_path = "/tmp/galaxy-test-socket" \
                    "-#{Random.rand(100000)}.sock"

      server = UNIXServer.new(socket_path)
      spawn do
        client = server.accept
        client.close
        server.close
      end

      begin
        GalaxyTimeline::EventPublisher.send_to_socket(
          envelope: %({"v":1,"event":"test"}),
          socket_path: socket_path,
        )
      ensure
        File.delete(socket_path) \
          if File.exists?(socket_path)
      end
    end
  end

  describe "event type propagation" do
    it "publishes event name matching the recorded type" do
      # Record an event via Database — this simulates
      # what handle_record does before calling publish
      id = GalaxyTimeline::Database.record_event(
        1_i64,
        event_type: "turn:completed",
        source: "galaxy-ledger",
      )
      id.should be > 0

      # Verify the event name that would be published
      # follows the timeline.{event_type} pattern
      event_name = "timeline.turn:completed"
      envelope = GalaxyTimeline::EventPublisher
        .build_envelope(
          event: event_name,
          ledger_session_id: 1_i64,
          session_identifiers: ["test-session"],
          ref: id.to_s,
        )

      parsed = JSON.parse(envelope)
      parsed["event"].as_s.should eq(
        "timeline.turn:completed",
      )
      parsed["ref"].as_s.should eq(id.to_s)
    end

    it "propagates different event types correctly" do
      types = [
        "turn:completed",
        "turn:failed",
        "turn:interrupted",
        "turn:continued",
        "artifact:created",
        "snapshot:reviewed",
      ]

      types.each do |event_type|
        envelope = GalaxyTimeline::EventPublisher
          .build_envelope(
            event: "timeline.#{event_type}",
            ledger_session_id: 1_i64,
            session_identifiers: [] of String,
          )

        parsed = JSON.parse(envelope)
        parsed["event"].as_s.should eq(
          "timeline.#{event_type}",
        )
      end
    end
  end
end
