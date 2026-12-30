require "json"
require "socket"

module GalaxyTimeline
  # Publishes lightweight event notifications over a Unix domain socket
  # to Galaxy.app for real-time UI updates.
  #
  # Events are thin signals — they carry session identity and event name
  # but no enrichment data. The app fetches fresh data after receiving an event.
  #
  # Session identifiers are resolved by delegating to the galaxy-ledger CLI,
  # since the timeline tool does not have direct access to the ledger database.
  #
  # All socket errors are silently rescued. The tool works identically
  # whether or not Galaxy.app is running.
  module EventPublisher
    # Current envelope schema version
    ENVELOPE_VERSION = 1

    # Socket path for Galaxy.app listener
    SOCKET_PATH = GalaxyTimeline::GALAXY_DIR / "galaxy.sock"

    # How long one attempt may take to write the envelope and see Galaxy close.
    SEND_DEADLINE = 2.seconds

    # What became of one attempt to send an envelope.
    enum Delivery
      # Connect failed, or the envelope was not wholly written.
      NotWritten
      # Written, and Galaxy closed after reading it.
      Confirmed
      # Written whole, but Galaxy had not closed by the deadline.
      WrittenUnconfirmed

      def delivered? : Bool
        !not_written?
      end
    end

    # Build a JSON envelope string for the given event.
    # Returns the JSON line (without trailing newline).
    def self.build_envelope(
      event : String,
      ledger_session_id : Int64,
      session_identifiers : Array(String),
      ref : String? = nil,
      detail_data : String? = nil,
      duration_identifier : String? = nil,
    ) : String
      io = IO::Memory.new
      builder = JSON::Builder.new(io)
      builder.document do
        builder.object do
          builder.field("v", ENVELOPE_VERSION)
          builder.field("event", event)
          builder.field("ledger_session_id", ledger_session_id)
          builder.field("session_identifiers") do
            builder.array do
              session_identifiers.each { |sid| builder.scalar(sid) }
            end
          end
          builder.field("ts", Time.utc.to_unix)
          if r = ref
            builder.field("ref", r)
          end
          if di = duration_identifier
            builder.field("duration_identifier", di)
          end
          if dd = detail_data
            builder.field("detail_data",
              JSON.parse(dd))
          end
        end
      end
      io.to_s
    end

    # Publish an event to Galaxy.app via the Unix domain socket.
    #
    # Resolves session_identifiers via the ledger CLI, builds the JSON
    # envelope, and writes it to the socket. All errors are silently
    # rescued — ENOENT (no socket), ECONNREFUSED (app not listening),
    # EPIPE (broken connection), timeout, and any other IO error.
    #
    # Returns true if the envelope was written whole, false otherwise.
    # The return value is informational only — callers should never
    # branch on it.
    def self.publish(
      ledger_session_id : Int64,
      event : String,
      ref : String? = nil,
      detail_data : String? = nil,
      duration_identifier : String? = nil,
    ) : Bool
      identifiers = resolve_session_identifiers(ledger_session_id)

      envelope = build_envelope(
        event: event,
        ledger_session_id: ledger_session_id,
        session_identifiers: identifiers,
        ref: ref,
        detail_data: detail_data,
        duration_identifier: duration_identifier,
      )

      send_to_socket(envelope).delivered?
    rescue
      false
    end

    # Writes the envelope as one line, half-closes, and waits for Galaxy to
    # close in turn, all within one deadline. Separated from publish for
    # testability.
    def self.send_to_socket(
      envelope : String,
      socket_path : String = SOCKET_PATH.to_s,
      deadline : Time::Span = SEND_DEADLINE,
    ) : Delivery
      started = Time.monotonic
      socket = begin
        UNIXSocket.new(socket_path)
      rescue
        return Delivery::NotWritten
      end
      written = false
      begin
        socket.sync = true
        socket.write_timeout = deadline
        socket.write("#{envelope}\n".to_slice)
        written = true
        socket.close_write
        buf = Bytes.new(64)
        loop do
          left = deadline - (Time.monotonic - started)
          return Delivery::WrittenUnconfirmed unless left.positive?
          socket.read_timeout = left
          return Delivery::Confirmed if socket.read(buf) == 0
        end
      rescue
        written ? Delivery::WrittenUnconfirmed : Delivery::NotWritten
      ensure
        socket.close rescue nil
      end
    end

    # Resolve session identifiers by delegating to the galaxy-ledger CLI.
    # Returns empty array if ledger is unavailable or session not found.
    private def self.resolve_session_identifiers(
      ledger_session_id : Int64,
    ) : Array(String)
      output = IO::Memory.new
      status = Process.run(
        LEDGER_BIN.to_s,
        args: [
          "session-identifiers",
          "--json",
          "--ledger-session-id", ledger_session_id.to_s,
        ],
        output: output,
        error: Process::Redirect::Close,
      )
      return [] of String unless status.success?

      json = JSON.parse(output.to_s)
      json["session_identifiers"].as_a.map(&.as_s)
    rescue
      [] of String
    end
  end
end
