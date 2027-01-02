require "./spec_helper"

describe GalaxyFiles::SocketClient do
  describe ".build_envelope" do
    it "carries the identity every Galaxy event carries, and the request" do
      json = GalaxyFiles::SocketClient.build_envelope(
        event: "file_set.open",
        ledger_session_id: 42_i64,
        session_identifiers: ["claude-one"],
        detail: {"name" => JSON::Any.new("auth")},
      )

      parsed = JSON.parse(json)
      parsed["v"].as_i.should eq(1)
      parsed["event"].as_s.should eq("file_set.open")
      parsed["ledger_session_id"].as_i64.should eq(42)
      parsed["session_identifiers"].as_a.map(&.as_s).should eq(["claude-one"])
      parsed["ts"].as_i64.should be > 0
      parsed["detail_data"]["name"].as_s.should eq("auth")
    end
  end

  describe ".request" do
    # A command run inside the spec process asks whatever this names.
    it "defaults to the specs' own socket, never the app's" do
      GalaxyFiles::SOCKET_PATH.to_s.should eq(SPEC_SOCKET)
    end

    it "waits exactly as long as it always has when no limit is set, as in ordinary use" do
      ENV["GALAXY_SOCKET_LIMIT_SECONDS"]?.should be_nil
      GalaxyFiles::SocketClient.read_limit.should eq(5.seconds)
    end

    it "waits for the reply as long as the limit the environment gives" do
      path = File.join(Dir.tempdir, "gf-late-#{Random.rand(1_000_000)}.sock")
      server = UNIXServer.new(path)
      spawn do
        conn = server.accept
        conn.gets
        sleep 50.milliseconds
        conn.puts(%({"ok":true}))
        conn.close
      rescue IO::Error
        # The asker has given up and closed.
      end
      ENV["GALAXY_SOCKET_LIMIT_SECONDS"] = "60"
      GalaxyFiles::SocketClient.read_limit.should eq(60.seconds)
      # No time at all: the read gives up before the late reply, on any machine.
      ENV["GALAXY_SOCKET_LIMIT_SECONDS"] = "0"

      GalaxyFiles::SocketClient.request(%({"v":1}), socket_path: path).should be_nil
    ensure
      ENV.delete("GALAXY_SOCKET_LIMIT_SECONDS")
      server.try(&.close)
      File.delete?(path) if path
    end

    it "returns the reply line" do
      with_reply_server(%({"ok":true})) do |sock, channel|
        reply = GalaxyFiles::SocketClient.request(%({"v":1}), socket_path: sock)
        reply.should eq(%({"ok":true}))
        channel.receive.should eq(%({"v":1}))
      end
    end

    it "returns nil when nothing is listening" do
      GalaxyFiles::SocketClient.request(
        %({"v":1}),
        socket_path: File.join(Dir.tempdir, "gf-absent-#{Random.rand(1_000_000)}.sock"),
      ).should be_nil
    end
  end
end
