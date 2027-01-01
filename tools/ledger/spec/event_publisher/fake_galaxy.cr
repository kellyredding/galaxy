require "socket"

# Stands in for Galaxy's listener on a scratch socket, accepting late or only
# once told, never reading, reading at once but closing late, or closing only
# once its own read sees the client's end.
class FakeGalaxy
  getter path : String
  getter lines = Channel(String).new(16)

  def self.serve(
    accept_after : Time::Span = Time::Span.zero,
    accept_when : Channel(Nil)? = nil,
    stalled : Bool = false,
    close_after : Time::Span = Time::Span.zero,
    close_on_eof : Bool = false,
    &
  )
    galaxy = new(accept_after, accept_when, stalled, close_after, close_on_eof)
    begin
      yield galaxy
    ensure
      galaxy.close
    end
  end

  def initialize(
    @accept_after : Time::Span,
    @accept_when : Channel(Nil)?,
    @stalled : Bool,
    @close_after : Time::Span,
    @close_on_eof : Bool,
  )
    @path = "/tmp/galaxy-test-fake-#{Process.pid}-#{Random.rand(1_000_000)}.sock"
    @server = UNIXServer.new(@path)
    @held = [] of UNIXSocket
    spawn { run }
  end

  def close : Nil
    @held.each { |client| client.close rescue nil }
    @server.close rescue nil
    File.delete?(@path)
  end

  private def run
    sleep @accept_after if @accept_after.positive?
    @accept_when.try(&.receive)
    while client = @server.accept?
      @held << client
      spawn handle(client)
    end
  end

  private def handle(client : UNIXSocket)
    return if @stalled
    @lines.send(client.gets || "")
    sleep @close_after if @close_after.positive?
    if @close_on_eof
      buf = Bytes.new(64)
      while client.read(buf) > 0
      end
    end
    client.close
  rescue
  end
end
