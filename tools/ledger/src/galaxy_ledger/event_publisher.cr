require "json"
require "socket"

module GalaxyLedger
  # Publishes lightweight event notifications over a Unix domain socket
  # to Galaxy.app for real-time UI updates.
  #
  # Events are thin signals — they carry session identity and event name
  # but no enrichment data. The app fetches fresh data via
  # `galaxy-ledger sessions --json` after receiving an event.
  #
  # All socket errors are silently rescued. The tool works identically
  # whether or not Galaxy.app is running.
  module EventPublisher
    # Current envelope schema version
    ENVELOPE_VERSION = 1

    # Socket path for Galaxy.app listener
    SOCKET_PATH = GalaxyLedger::GALAXY_DIR / "galaxy.sock"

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

    # Pauses between attempts in `publish_reliably`. Kept well under a second:
    # the callers are hooks the agent waits on, and the case that exhausts it,
    # a socket file left by an app that died, is one no wait would fix.
    RETRY_BACKOFF = [50.milliseconds, 150.milliseconds, 400.milliseconds]

    # Where an undelivered `publish_reliably` event is recorded. Its own file
    # rather than the app's log, which the app holds open and rotates.
    FAILURE_LOG_PATH = GalaxyLedger::GALAXY_DIR / "publish-failures.log"

    # Past this the failure log starts over rather than growing without bound.
    FAILURE_LOG_MAX_BYTES = 256 * 1024

    # Build a JSON envelope string for the given event.
    # Returns the JSON line (without trailing newline).
    def self.build_envelope(
      event : String,
      ledger_session_id : Int64,
      session_identifiers : Array(String),
      ref : String? = nil,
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
        end
      end
      io.to_s
    end

    # Publish an event to Galaxy.app via the Unix domain socket.
    #
    # Queries session_identifiers from the database, builds the JSON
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
    ) : Bool
      identifiers = Database.session_identifiers(ledger_session_id)

      envelope = build_envelope(
        event: event,
        ledger_session_id: ledger_session_id,
        session_identifiers: identifiers,
        ref: ref,
      )

      send_to_socket(envelope).delivered?
    rescue
      false
    end

    # Publish a signal whose loss strands a session: retried while it could
    # not be written, and recorded when it was not confirmed.
    #
    # For `session:ready`, which Galaxy waits on before sending anything into
    # a session after a context reset. A second copy of one Galaxy read late
    # would mark the session ready again mid-clear, so a written envelope is
    # never sent again. Never raises.
    def self.publish_reliably(
      ledger_session_id : Int64,
      event : String,
      ref : String? = nil,
      socket_path : String = SOCKET_PATH.to_s,
      backoff : Array(Time::Span) = RETRY_BACKOFF,
      failure_log_path : String = FAILURE_LOG_PATH.to_s,
      deadline : Time::Span = SEND_DEADLINE,
    ) : Bool
      envelope = build_envelope(
        event: event,
        ledger_session_id: ledger_session_id,
        session_identifiers: Database.session_identifiers(ledger_session_id),
        ref: ref,
      )

      # No socket file means no app, which is the normal state outside
      # Galaxy and not a failure worth retrying or recording.
      return false unless File.exists?(socket_path)

      attempts = 1
      outcome = send_to_socket(envelope, socket_path, deadline)
      backoff.each do |pause|
        break unless outcome.not_written?
        sleep pause
        attempts += 1
        outcome = send_to_socket(envelope, socket_path, deadline)
      end

      label = "#{event}#{ref ? " ref=#{ref}" : ""} ledger_session_id=#{ledger_session_id}"
      case outcome
      in .confirmed?
        true
      in .written_unconfirmed?
        record_failure(failure_log_path, "#{label} written, unconfirmed on attempt #{attempts}")
        true
      in .not_written?
        record_failure(failure_log_path, "#{label} not delivered after #{attempts} attempts")
        false
      end
    rescue
      false
    end

    private def self.record_failure(path : String, message : String) : Nil
      mode = File.exists?(path) && File.size(path) > FAILURE_LOG_MAX_BYTES ? "w" : "a"
      stamp = Time.local.to_s("%Y-%m-%d %H:%M:%S")
      File.open(path, mode) { |f| f.puts("[#{stamp}] #{message}") }
    rescue
      # Recording the failure must not become a second one.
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
  end
end
