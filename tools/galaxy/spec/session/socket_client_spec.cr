require "../spec_helper"
require "socket"

# A stand-in for Galaxy's socket: runs the script on each connection it
# accepts, keeping the request line it read first.
private class FakeGalaxy
  getter path : String
  getter lines = [] of String
  getter connections = 0

  def initialize(accept : Bool = true, @read : Bool = true, &@script : UNIXSocket ->)
    @path = "/tmp/gxs-#{Random.rand(1_000_000)}.sock"
    @server = UNIXServer.new(@path)
    spawn serve if accept
  end

  def envelopes : Array(JSON::Any)
    lines.map { |l| JSON.parse(l) }
  end

  def close
    @server.close rescue nil
  end

  private def serve
    while client = @server.accept?
      @connections += 1
      spawn handle(client)
    end
  end

  private def handle(client : UNIXSocket)
    if @read
      line = client.gets
      @lines << line if line
    end
    @script.call(client) rescue nil
    client.close rescue nil
  end
end

private def detail : Hash(String, JSON::Any)
  {"id" => JSON::Any.new("abc")}
end

private FAST = Galaxy::SocketClient::Timing.new(
  accept_within: 200.milliseconds,
  ack_grace: 50.milliseconds,
  retry_gap: 50.milliseconds,
  reply_wait: 300.milliseconds,
)

# For a Galaxy that does take the request, however slowly the machine runs it.
private TAKES = Galaxy::SocketClient::Timing.new(
  accept_within: 30.seconds,
  retry_gap: 50.milliseconds,
  reply_wait: 300.milliseconds,
)

private ACK = %({"ack":true})

describe Galaxy::SocketClient do
  before_each { Galaxy::SocketClient.reset_unacknowledging }

  it "waits exactly as long as it always has when no limit is set, as in ordinary use" do
    ENV["GALAXY_SOCKET_LIMIT_SECONDS"]?.should be_nil

    usual = Galaxy::SocketClient::Timing.new
    {usual.accept_within, usual.ack_grace, usual.attempts, usual.retry_gap, usual.reply_wait}
      .should eq({5.seconds, 750.milliseconds, 3, 1.second, 60.seconds})

    brief = Galaxy::SocketClient.brief_timing
    {brief.accept_within, brief.ack_grace, brief.attempts, brief.retry_gap, brief.reply_wait}
      .should eq({5.seconds, 750.milliseconds, 1, 1.second, 5.seconds})
  end

  it "takes a longer limit to be accepted within, and for a session.status to be answered" do
    ENV["GALAXY_SOCKET_LIMIT_SECONDS"] = "60"

    usual = Galaxy::SocketClient::Timing.new
    {usual.accept_within, usual.ack_grace, usual.attempts, usual.retry_gap, usual.reply_wait}
      .should eq({60.seconds, 750.milliseconds, 3, 1.second, 60.seconds})

    brief = Galaxy::SocketClient.brief_timing
    {brief.accept_within, brief.attempts, brief.reply_wait}.should eq({60.seconds, 1, 60.seconds})
  ensure
    ENV.delete("GALAXY_SOCKET_LIMIT_SECONDS")
  end

  it "asks request? once, with that limit" do
    ENV["GALAXY_SOCKET_LIMIT_SECONDS"] = "60"
    galaxy = FakeGalaxy.new { |c| c.puts %({"ok":false,"error":"too late","error_type":"expired"}) }
    before = Time.utc.to_unix_ms

    Galaxy::SocketClient.request?("session.status", detail, path: galaxy.path).should be_nil

    galaxy.connections.should eq(1)
    galaxy.envelopes.first["accept_by_ms"].as_i64.should be >= before + 60_000
  ensure
    ENV.delete("GALAXY_SOCKET_LIMIT_SECONDS")
    galaxy.try(&.close)
  end

  it "returns the reply that follows Galaxy's acknowledgement" do
    galaxy = FakeGalaxy.new { |c| c.puts ACK; c.puts %({"ok":true,"id":"abc"}) }
    Galaxy::SocketClient.request("session.status", detail, TAKES, galaxy.path)["id"].as_s.should eq("abc")
  ensure
    galaxy.try(&.close)
  end

  it "asks for an acknowledgement, with a deadline and an id for the request" do
    galaxy = FakeGalaxy.new { |c| c.puts ACK; c.puts %({"ok":true}) }
    before = Time.utc.to_unix_ms
    Galaxy::SocketClient.request("session.send", detail, path: galaxy.path)
    after = Time.utc.to_unix_ms
    envelope = galaxy.envelopes.first
    envelope["ack"].as_bool.should be_true
    accept_by = envelope["accept_by_ms"].as_i64
    accept_by.should be >= before + 5_000
    accept_by.should be <= after + 5_000
    envelope["request_id"].as_s.should match(/\A[0-9a-f]{16}\z/)
    envelope["event"].as_s.should eq("session.send")
    envelope["detail_data"]["id"].as_s.should eq("abc")
  ensure
    galaxy.try(&.close)
  end

  it "uses the first line as the reply when Galaxy never acknowledges (an older Galaxy)" do
    galaxy = FakeGalaxy.new { |c| c.puts %({"ok":true,"id":"abc"}) }
    Galaxy::SocketClient.request("session.status", detail, TAKES, galaxy.path)["id"].as_s.should eq("abc")
    galaxy.connections.should eq(1)
  ensure
    galaxy.try(&.close)
  end

  it "tries three times when Galaxy doesn't take it, then says nothing was done" do
    galaxy = FakeGalaxy.new { |_c| sleep 1.minute }
    error = expect_raises(Galaxy::SocketClient::NotTaken) do
      Galaxy::SocketClient.request("session.send", detail, FAST, galaxy.path)
    end
    galaxy.connections.should eq(3)
    galaxy.envelopes.map(&.["request_id"].as_s).uniq.size.should eq(1)
    error.attempts.should eq(3)
    error.error_type.should eq("not_taken")
    error.exit_code.should eq(7)
    error.message.should eq("Galaxy didn't take session.send within 0.2s (it's busy or stalled); " \
                            "nothing was done, so it's safe to run the same command again")
  ensure
    galaxy.try(&.close)
  end

  it "treats a Galaxy that never accepts the connection as not taking it" do
    galaxy = FakeGalaxy.new(accept: false) { }
    error = expect_raises(Galaxy::SocketClient::NotTaken) do
      Galaxy::SocketClient.request("session.lock", detail, FAST, galaxy.path)
    end
    error.attempts.should eq(3)
  ensure
    galaxy.try(&.close)
  end

  it "tries again when Galaxy refuses the request as read after its deadline" do
    galaxy = FakeGalaxy.new { |c| c.puts %({"ok":false,"error":"too late","error_type":"expired"}) }
    error = expect_raises(Galaxy::SocketClient::NotTaken) do
      Galaxy::SocketClient.request("session.rename", detail, TAKES, galaxy.path)
    end
    galaxy.connections.should eq(3)
    error.error_type.should eq("expired")
  ensure
    galaxy.try(&.close)
  end

  it "says a send too big to write never reached Galaxy, not that it timed out" do
    galaxy = FakeGalaxy.new(read: false) { |_c| sleep 1.minute }
    big = {"input" => JSON::Any.new("x" * 20_000)}
    error = expect_raises(Galaxy::SocketClient::NotTaken) do
      Galaxy::SocketClient.request("session.send", big, FAST, galaxy.path)
    end
    error.error_type.should eq("not_taken")
    error.message.to_s.should_not contain("not responding")

    # The case above is the write timing out, not a missing acknowledgement.
    socket = UNIXSocket.new(galaxy.path)
    socket.write_timeout = 200.milliseconds
    expect_raises(IO::TimeoutError) { socket.puts("x" * 20_000) }
  ensure
    socket.try(&.close)
    galaxy.try(&.close)
  end

  it "waits for the reply once Galaxy has taken the request, and never sends it again" do
    galaxy = FakeGalaxy.new { |c| c.puts ACK; sleep 1.minute }
    started = Time.monotonic
    error = expect_raises(Galaxy::SocketClient::NotAnswered) do
      Galaxy::SocketClient.request("session.send", detail, TAKES, galaxy.path)
    end
    (Time.monotonic - started).should be >= 300.milliseconds
    galaxy.connections.should eq(1)
    error.error_type.should eq("not_answered")
    error.exit_code.should eq(8)
    advice = %(Don't send it under a new id: run the same file again and it answers "duplicate": true.)
    error.message.should eq(
      "Galaxy took session.send but hasn't answered after 0.3s; " \
      "it will still be carried out when Galaxy catches up.\n#{advice}")
  ensure
    galaxy.try(&.close)
  end

  it "advises by request, and says nothing more for one with no advice" do
    Galaxy::SocketClient::NotAnswered.new("session.rename", false, FAST).message.to_s
      .should end_with("\nRunning it again is harmless.")
    Galaxy::SocketClient::NotAnswered.new("session.release", false, FAST).message.to_s
      .should contain("Check galaxy session status")
    Galaxy::SocketClient::NotAnswered.new("session.create", false, FAST).message.to_s
      .should contain("Check galaxy session list --owner")
    Galaxy::SocketClient::NotAnswered.new("session.stop", false, FAST).message.to_s
      .should_not contain("\n")
  end

  it "never sends again to a Galaxy that has answered without acknowledging, and says to restart it" do
    old = FakeGalaxy.new { |c| c.puts %({"ok":true}) }
    Galaxy::SocketClient.request("session.status", detail, TAKES, old.path)
    stalled = FakeGalaxy.new { |_c| sleep 1.minute }
    error = expect_raises(Galaxy::SocketClient::NotAnswered) do
      Galaxy::SocketClient.request("session.send", detail, FAST, stalled.path)
    end
    stalled.connections.should eq(1)
    error.unacknowledging?.should be_true
    error.message.should eq("Galaxy hasn't answered session.send after 0.3s. " \
                            "Galaxy may still carry it out; restart it to update")
  ensure
    old.try(&.close)
    stalled.try(&.close)
  end

  it "tells nothing listening apart from a missing answer" do
    error = expect_raises(Galaxy::SocketClient::NotRunning) do
      Galaxy::SocketClient.request("session.status", detail, FAST, "/tmp/gxs-missing-#{Random.rand(1_000_000)}.sock")
    end
    error.message.should eq("Galaxy isn't running, or is too busy to take connections; nothing was done")

    silent = FakeGalaxy.new { }
    expect_raises(Galaxy::SocketClient::NoReply) do
      Galaxy::SocketClient.request("session.status", detail, TAKES, silent.path)
    end
  ensure
    silent.try(&.close)
  end

  it "answers nil from request? whenever Galaxy did not answer" do
    Galaxy::SocketClient.request?("session.status", detail, path: "/tmp/gxs-missing-#{Random.rand(1_000_000)}.sock").should be_nil
  end
end

describe "Galaxy::SessionCLI.request" do
  before_each { Galaxy::SocketClient.reset_unacknowledging }

  it "exits 7 when Galaxy never took the request" do
    galaxy = FakeGalaxy.new { |_c| sleep 1.minute }
    error = expect_raises(Galaxy::SessionCLI::Failure) do
      Galaxy::SessionCLI.request("session.send", detail, FAST, galaxy.path)
    end
    error.exit_code.should eq(Galaxy::SessionCLI::EXIT_NOT_TAKEN)
    error.exit_code.should eq(7)
    error.message.to_s.should start_with("Galaxy didn't take session.send within 0.2s")
  ensure
    galaxy.try(&.close)
  end

  it "exits 8 when Galaxy took the request and didn't answer" do
    galaxy = FakeGalaxy.new { |c| c.puts ACK; sleep 1.minute }
    error = expect_raises(Galaxy::SessionCLI::Failure) do
      Galaxy::SessionCLI.request("session.lock", detail, TAKES, galaxy.path)
    end
    error.exit_code.should eq(Galaxy::SessionCLI::EXIT_NOT_ANSWERED)
    error.exit_code.should eq(8)
    error.message.to_s.should start_with("Galaxy took session.lock but hasn't answered after 0.3s")
  ensure
    galaxy.try(&.close)
  end

  it "exits 1 with the reply's error when Galaxy refuses" do
    galaxy = FakeGalaxy.new { |c| c.puts ACK; c.puts %({"ok":false,"error":"token does not match"}) }
    error = expect_raises(Galaxy::SessionCLI::Failure, "token does not match") do
      Galaxy::SessionCLI.request("session.lock", detail, TAKES, galaxy.path)
    end
    error.exit_code.should eq(1)
  ensure
    galaxy.try(&.close)
  end
end
