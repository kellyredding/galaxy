require "json"
require "random/secure"
require "socket"

module Galaxy
  # One request envelope out on galaxy.sock, one reply line back. Same envelope
  # shape every Galaxy tool sends, so the app decodes it with the decoder it
  # already has; a driver is not a ledger session, hence id 0 and no
  # identifiers.
  #
  # Each request carries "ack": true and a deadline (accept_by_ms). Galaxy
  # writes {"ack":true} as soon as it reads one in time, then the reply, and
  # refuses one read too late with error_type "expired"; so a request it never
  # acknowledged never ran, and is sent again. A Galaxy without this ignores
  # the fields and answers with the reply as its first line.
  module SocketClient
    ENVELOPE_VERSION = 1

    # `usual`, unless the environment gives a limit in seconds: for specs, whose
    # fake Galaxy a busy machine can hold past it. Unset in ordinary use.
    def self.limit(usual : Time::Span) : Time::Span
      ENV["GALAXY_SOCKET_LIMIT_SECONDS"]?.try(&.to_i?).try(&.seconds) || usual
    end

    record Timing,
      accept_within : Time::Span = SocketClient.limit(5.seconds),
      ack_grace : Time::Span = 750.milliseconds,
      attempts : Int32 = 3,
      retry_gap : Time::Span = 1.second,
      reply_wait : Time::Span = 60.seconds

    # Set once a Galaxy has answered without acknowledging: it never will,
    # so a request it doesn't answer may still run and is never sent again.
    @@unacknowledging = false

    def self.socket_path : String
      ENV.fetch("GALAXY_SOCKET_PATH", (GALAXY_DIR / "galaxy.sock").to_s)
    end

    def self.watch_socket_path : String
      ENV.fetch("GALAXY_WATCH_SOCKET_PATH", (GALAXY_DIR / "galaxy-watch.sock").to_s)
    end

    def self.build_envelope(
      event : String,
      detail : Hash(String, JSON::Any),
      request_id : String? = nil,
      accept_by_ms : Int64? = nil,
    ) : String
      JSON.build do |json|
        json.object do
          json.field "v", ENVELOPE_VERSION
          json.field "event", event
          json.field "ledger_session_id", 0
          json.field "session_identifiers", [] of String
          json.field "ts", Time.utc.to_unix
          if request_id && accept_by_ms
            json.field "ack", true
            json.field "accept_by_ms", accept_by_ms
            json.field "request_id", request_id
          end
          json.field "detail_data", detail
        end
      end
    end

    # Nothing is listening, or nothing would take the connection.
    class NotRunning < Exception
      def initialize
        super("Galaxy isn't running, or is too busy to take connections; nothing was done")
      end
    end

    # Galaxy never took the request, after every attempt: nothing was done.
    class NotTaken < Exception
      EXIT_CODE = 7

      # "not_taken", or "expired" when Galaxy read it after its deadline.
      getter error_type : String
      getter attempts : Int32

      def initialize(event : String, @error_type : String, @attempts : Int32, timing : Timing)
        super("Galaxy didn't take #{event} within #{SocketClient.seconds(timing.accept_within)} " \
              "(it's busy or stalled); nothing was done, so it's safe to run the same command again")
      end

      def exit_code : Int32
        EXIT_CODE
      end
    end

    # Galaxy took the request and didn't answer in time: it will still be
    # carried out. `unacknowledging` for a Galaxy too old to say it took it.
    class NotAnswered < Exception
      EXIT_CODE = 8

      ADVICE = {
        "session.send"    => %(Don't send it under a new id: run the same file again and it answers "duplicate": true.),
        "session.rename"  => "Running it again is harmless.",
        "session.lock"    => "Check galaxy session status before acting on the lock.",
        "session.release" => "Check galaxy session status before acting on the lock.",
        "session.create"  => "Check galaxy session list --owner before making another.",
      }

      getter? unacknowledging : Bool

      def initialize(event : String, @unacknowledging : Bool, timing : Timing)
        waited = SocketClient.seconds(timing.reply_wait)
        super(if unacknowledging
          "Galaxy hasn't answered #{event} after #{waited}. Galaxy may still carry it out; restart it to update"
        else
          ["Galaxy took #{event} but hasn't answered after #{waited}; " \
           "it will still be carried out when Galaxy catches up.",
           ADVICE[event]?].compact.join("\n")
        end)
      end

      def error_type : String
        "not_answered"
      end

      def exit_code : Int32
        EXIT_CODE
      end
    end

    # Galaxy closed without a usable reply: a build whose socket does not
    # know the request.
    class NoReply < Exception
    end

    def self.seconds(span : Time::Span) : String
      s = span.total_seconds
      s == s.to_i ? "#{s.to_i}s" : "#{s.round(2)}s"
    end

    def self.request(
      event : String,
      detail : Hash(String, JSON::Any),
      timing : Timing = Timing.new,
      path : String = socket_path,
    ) : JSON::Any
      request_id = Random::Secure.hex(8)
      refusal = "not_taken"
      timing.attempts.times do |i|
        sleep timing.retry_gap if i > 0
        case outcome = attempt(event, detail, request_id, timing, path)
        in JSON::Any then return outcome
        in String    then refusal = outcome
        end
      end
      raise NotTaken.new(event, refusal, timing.attempts, timing)
    end

    def self.brief_timing : Timing
      Timing.new(attempts: 1, reply_wait: limit(5.seconds))
    end

    # As request, tried once with the old five-second wait, and nil whenever
    # Galaxy did not answer, for callers that carry on without it.
    def self.request?(
      event : String,
      detail : Hash(String, JSON::Any),
      path : String = socket_path,
    ) : JSON::Any?
      request(event, detail, brief_timing, path)
    rescue NotRunning | NotTaken | NotAnswered | NoReply
      nil
    end

    # One connection: the reply, or "not_taken" / "expired" for a request
    # Galaxy did not take.
    private def self.attempt(
      event : String,
      detail : Hash(String, JSON::Any),
      request_id : String,
      timing : Timing,
      path : String,
    ) : JSON::Any | String
      accept_by = Time.monotonic + timing.accept_within
      accept_by_ms = Time.utc.to_unix_ms + timing.accept_within.total_milliseconds.to_i64
      socket = begin
        UNIXSocket.new(path)
      rescue Socket::Error | IO::Error
        raise NotRunning.new
      end
      begin
        socket.sync = true
        socket.write_timeout = time_left(accept_by)
        begin
          socket.puts(build_envelope(event, detail, request_id, accept_by_ms))
        rescue IO::Error
          # Never written whole, so Galaxy never decoded it.
          return "not_taken"
        end

        unacknowledging = @@unacknowledging
        socket.read_timeout = unacknowledging ? timing.reply_wait : time_left(accept_by + timing.ack_grace)
        line = next_line(socket)
        if line.nil?
          raise NotAnswered.new(event, true, timing) if unacknowledging
          return "not_taken"
        end
        reply = parse(line)
        if acknowledgement?(reply)
          socket.read_timeout = timing.reply_wait
          line = next_line(socket) || raise NotAnswered.new(event, false, timing)
          reply = parse(line)
        elsif !expired?(reply)
          @@unacknowledging = true
        end
        expired?(reply) ? "expired" : reply
      rescue ex : IO::Error | JSON::ParseException
        raise NoReply.new(ex.message)
      ensure
        socket.close rescue nil
      end
    end

    # The next line, or nil once the read timeout passes and one last read
    # without waiting finds nothing.
    private def self.next_line(socket : UNIXSocket) : String?
      socket.gets(chomp: true) || raise NoReply.new("no reply")
    rescue IO::TimeoutError
      socket.read_timeout = 1.millisecond
      begin
        socket.gets(chomp: true) || raise NoReply.new("no reply")
      rescue IO::TimeoutError
        nil
      end
    end

    private def self.parse(line : String) : JSON::Any
      raise NoReply.new("no reply") if line.empty?
      reply = JSON.parse(line)
      raise NoReply.new("reply is not an object") unless reply.as_h?
      reply
    end

    private def self.acknowledgement?(reply : JSON::Any) : Bool
      reply["ack"]?.try(&.as_bool?) == true && !reply.as_h.has_key?("ok")
    end

    private def self.expired?(reply : JSON::Any) : Bool
      reply["error_type"]?.try(&.as_s?) == "expired"
    end

    private def self.time_left(deadline : Time::Span) : Time::Span
      {deadline - Time.monotonic, 1.millisecond}.max
    end

    # For specs: forget that a Galaxy answered without acknowledging.
    def self.reset_unacknowledging : Nil
      @@unacknowledging = false
    end
  end
end
