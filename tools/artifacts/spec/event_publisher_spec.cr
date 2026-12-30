require "./spec_helper"
require "./fake_galaxy"

describe GalaxyArtifacts::EventPublisher do
  describe ".build_envelope" do
    it "builds valid JSON with all required fields" do
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 42_i64,
          session_identifiers: [
            "abc-123", "def-456",
          ],
        )

      parsed = JSON.parse(json)
      parsed["v"].as_i.should eq(1)
      parsed["event"].as_s.should eq(
        "artifact.show",
      )
      parsed["ledger_session_id"].as_i64.should eq(42)
      parsed["session_identifiers"].as_a
        .map(&.as_s).should eq(
        ["abc-123", "def-456"],
      )
      parsed["ts"].as_i64.should be > 0
    end

    it "includes ref when provided" do
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 42_i64,
          session_identifiers: ["abc-123"],
          ref: "3",
        )

      parsed = JSON.parse(json)
      parsed["ref"].as_s.should eq("3")
    end

    it "omits ref when not provided" do
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 42_i64,
          session_identifiers: ["abc-123"],
        )

      parsed = JSON.parse(json)
      parsed["ref"]?.should be_nil
    end

    it "includes detail_data as parsed JSON" do
      dd = %({"artifact_number":3})
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 42_i64,
          session_identifiers: ["abc-123"],
          detail_data: dd,
        )

      parsed = JSON.parse(json)
      detail = parsed["detail_data"]
      detail["artifact_number"].as_i.should eq(3)
    end

    it "omits detail_data when not provided" do
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 42_i64,
          session_identifiers: ["abc-123"],
        )

      parsed = JSON.parse(json)
      parsed["detail_data"]?.should be_nil
    end

    it "handles empty session_identifiers array" do
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 42_i64,
          session_identifiers: [] of String,
        )

      parsed = JSON.parse(json)
      parsed["session_identifiers"].as_a
        .should be_empty
    end

    it "sets ts to current Unix timestamp" do
      before = Time.utc.to_unix
      json = GalaxyArtifacts::EventPublisher
        .build_envelope(
          event: "artifact.show",
          ledger_session_id: 1_i64,
          session_identifiers: [] of String,
        )
      after = Time.utc.to_unix

      ts = JSON.parse(json)["ts"].as_i64
      ts.should be >= before
      ts.should be <= after
    end
  end

  describe ".send_to_socket" do
    it "allows an attempt 2 seconds by default" do
      GalaxyArtifacts::EventPublisher::SEND_DEADLINE.should eq(2.seconds)
    end

    it "is not written for nonexistent socket path" do
      result = GalaxyArtifacts::EventPublisher
        .send_to_socket(
          envelope: %({"v":1,"event":"test"}),
          socket_path: "/tmp/galaxy-test-nonexistent" \
                       "-#{Random.rand(100000)}.sock",
        )
      result.should eq(GalaxyArtifacts::EventPublisher::Delivery::NotWritten)
    end

    it "is not written for a path that is not a socket" do
      temp_file =
        "/tmp/galaxy-test-not-a-socket" \
        "-#{Random.rand(100000)}"
      File.write(temp_file, "not a socket")
      begin
        result = GalaxyArtifacts::EventPublisher
          .send_to_socket(
            envelope: %({"v":1,"event":"test"}),
            socket_path: temp_file,
          )
        result.should eq(GalaxyArtifacts::EventPublisher::Delivery::NotWritten)
      ensure
        File.delete(temp_file) \
          if File.exists?(temp_file)
      end
    end

    it "is confirmed when Galaxy accepts the connection late" do
      FakeGalaxy.serve(accept_after: 500.milliseconds) do |galaxy|
        result = nil
        elapsed = Time.measure do
          result = GalaxyArtifacts::EventPublisher.send_to_socket(
            %({"v":1,"event":"late"}), galaxy.path, 30.seconds)
        end

        result.should eq(GalaxyArtifacts::EventPublisher::Delivery::Confirmed)
        JSON.parse(galaxy.lines.receive)["event"].as_s.should eq("late")
        elapsed.should be >= 450.milliseconds
      end
    end

    it "delivers a 25 KB envelope whole to a Galaxy that reads it late" do
      envelope = {v: 1, event: "big", pad: "x" * 25_000}.to_json
      FakeGalaxy.serve(accept_after: 500.milliseconds) do |galaxy|
        GalaxyArtifacts::EventPublisher.send_to_socket(envelope, galaxy.path, 30.seconds)
          .should eq(GalaxyArtifacts::EventPublisher::Delivery::Confirmed)
        galaxy.lines.receive.should eq(envelope)
      end
    end

    it "is written but unconfirmed when Galaxy never reads or closes" do
      FakeGalaxy.serve(stalled: true) do |galaxy|
        result = nil
        elapsed = Time.measure do
          result = GalaxyArtifacts::EventPublisher.send_to_socket(
            %({"v":1,"event":"stalled"}), galaxy.path, 3.seconds)
        end

        result.should eq(GalaxyArtifacts::EventPublisher::Delivery::WrittenUnconfirmed)
        # Past SEND_DEADLINE, so the deadline passed here is what ended it.
        elapsed.should be >= 2.9.seconds
      end
    end

    it "is not written when an envelope too big for the socket buffer meets a stalled Galaxy" do
      envelope = {v: 1, event: "big", pad: "x" * 1_000_000}.to_json
      FakeGalaxy.serve(stalled: true) do |galaxy|
        GalaxyArtifacts::EventPublisher.send_to_socket(envelope, galaxy.path, 200.milliseconds)
          .should eq(GalaxyArtifacts::EventPublisher::Delivery::NotWritten)
      end
    end

    it "is confirmed when Galaxy closes only after its own read sees the end" do
      FakeGalaxy.serve(close_on_eof: true) do |galaxy|
        # A client that never half-closed would be left unconfirmed.
        GalaxyArtifacts::EventPublisher.send_to_socket(%({"v":1,"event":"nw"}), galaxy.path, 30.seconds)
          .should eq(GalaxyArtifacts::EventPublisher::Delivery::Confirmed)
        JSON.parse(galaxy.lines.receive)["event"].as_s.should eq("nw")
      end
    end
  end

  describe "integration: publish to real socket" do
    it "delivers envelope to a listening socket" do
      socket_path =
        "/tmp/galaxy-test-socket" \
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
        sleep 10.milliseconds

        result = GalaxyArtifacts::EventPublisher
          .send_to_socket(
            envelope: %({"v":1,"event":"artifact.show","ledger_session_id":42}),
            socket_path: socket_path,
            deadline: 30.seconds,
          )
        result.should eq(GalaxyArtifacts::EventPublisher::Delivery::Confirmed)

        line = received.receive
        parsed = JSON.parse(line)
        parsed["v"].as_i.should eq(1)
        parsed["event"].as_s.should eq(
          "artifact.show",
        )
        parsed["ledger_session_id"].as_i64
          .should eq(42)
      ensure
        File.delete(socket_path) \
          if File.exists?(socket_path)
      end
    end

    it "handles server that closes immediately" do
      socket_path =
        "/tmp/galaxy-test-socket" \
        "-#{Random.rand(100000)}.sock"

      server = UNIXServer.new(socket_path)
      spawn do
        client = server.accept
        client.close
        server.close
      end

      begin
        sleep 10.milliseconds

        GalaxyArtifacts::EventPublisher
          .send_to_socket(
            envelope: %({"v":1,"event":"test"}),
            socket_path: socket_path,
          )
      ensure
        File.delete(socket_path) \
          if File.exists?(socket_path)
      end
    end
  end
end
