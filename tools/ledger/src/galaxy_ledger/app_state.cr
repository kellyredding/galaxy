require "json"

module GalaxyLedger
  # Reads what Galaxy.app has written about its own sessions.
  #
  # The app is the only thing that knows whether a queue can drain. Its inbox
  # lives in memory and a refused send reaches no terminal, so neither half of
  # "a stranded queue" is visible from the ledger database — and a check built
  # where the readiness event is *emitted* reads healthy while the app is
  # dropping it, which is the failure this exists to catch. So the answer has
  # to come from the app's own writing.
  module AppState
    # Where Galaxy.app persists session state.
    STATE_PATH = Path.home / "Library" / "Application Support" /
                 "Galaxy" / "sessions.json"

    # Beyond this, a reading is old enough to say so rather than report it
    # as current. The app writes on a debounce measured in seconds, so a
    # minute means nothing has been persisted through a whole cycle.
    STALE_AFTER = 60.seconds

    # The block reason a person can truthfully resolve.
    #
    # Mirrors `Session.SubmitBlock.neverReady.rawValue`. Every other value is
    # either transient or owes an ordered command, and releasing one of those
    # by hand overtakes it.
    RECOVERABLE_REASON = "never-reported-ready"

    # Mirrors `Session.SubmitBlock.awaitingReset.rawValue`: resolvable by hand
    # only where the app says the reset's readiness can be looked for, and then
    # only once the app finds the reset in the timeline.
    AWAITING_RESET_REASON = "awaiting-reset"

    # Mirrors `Session.SubmitBlock.awaitingOpening.rawValue`: ready, but the
    # launch's opening turn has not ended. Releasing it by hand is how a
    # person says the opening is not coming.
    AWAITING_OPENING_REASON = "awaiting-opening"

    # Mirrors `Session.SubmitBlock.resumeUnstarted.rawValue`: a driven session
    # whose resume started no turn. Releasable by hand only once unlocked.
    RESUME_UNSTARTED_REASON = "resume-started-no-turn"

    # One session, as the app last described it.
    record Session,
      ledger_session_id : Int64?,
      session_ref : String?,
      claude_session_id : String?,
      inbox_depth : Int32,
      block_reason : String?,
      lost_ready_recoverable : Bool = false,
      locked : Bool = false do
      # Holding messages it cannot send.
      def stranded? : Bool
        inbox_depth > 0 && !block_reason.nil?
      end

      def recoverable? : Bool
        block_reason == RECOVERABLE_REASON || block_reason == AWAITING_OPENING_REASON ||
          (block_reason == RESUME_UNSTARTED_REASON && !locked) ||
          awaiting_lost_ready?
      end

      # Blocked on a reset whose readiness signal may have been lost, which the
      # app releases only after checking the timeline.
      def awaiting_lost_ready? : Bool
        block_reason == AWAITING_RESET_REASON && lost_ready_recoverable
      end

      def label : String
        ref = session_ref || claude_session_id || "?"
        id = ledger_session_id
        id ? "#{ref} (#{id})" : ref
      end
    end

    # A whole reading, with the two facts that decide whether to trust it.
    record Reading,
      sessions : Array(Session),
      age : Time::Span,
      app_running : Bool do
      def stale? : Bool
        age > STALE_AFTER
      end

      def stranded : Array(Session)
        sessions.select(&.stranded?)
      end
    end

    # Whether the app is up.
    #
    # Checked because a closed app and a stranded queue produce an identical
    # file, and calling the second one when it is the first sends a reader
    # looking for a bug that is not there.
    def self.app_running? : Bool
      File.exists?(EventPublisher::SOCKET_PATH.to_s)
    end

    # Read the app's state, or nil when there is nothing readable there.
    def self.read(path : String = STATE_PATH.to_s) : Reading?
      return nil unless File.exists?(path)

      raw = File.read(path)
      age = Time.utc - File.info(path).modification_time
      parsed = JSON.parse(raw)

      sessions = [] of Session
      parsed["sidebarItems"]?.try &.as_a?.try &.each do |item|
        node = item["session"]?
        next unless node
        sessions << Session.new(
          ledger_session_id: node["ledgerSessionId"]?.try &.as_i64?,
          session_ref: node["sessionRef"]?.try &.as_s?,
          claude_session_id: node["claudeSessionId"]?.try &.as_s?,
          inbox_depth: node["inboxDepth"]?.try(&.as_i?) || 0,
          block_reason: node["submitBlockReason"]?.try &.as_s?,
          lost_ready_recoverable: node["lostReadyRecoverable"]?.try(&.as_bool?) || false,
          locked: node["driven"]?.try(&.as_h?).try(&.["locked"]?).try(&.as_bool?) || false,
        )
      end

      Reading.new(sessions: sessions, age: age, app_running: app_running?)
    rescue JSON::ParseException
      nil
    end

    # Find one session by whichever identifier the caller has.
    def self.find(
      reading : Reading,
      ledger_session_id : Int64?,
      claude_session_id : String? = nil,
    ) : Session?
      reading.sessions.find do |s|
        (!ledger_session_id.nil? &&
          s.ledger_session_id == ledger_session_id) ||
          (!claude_session_id.nil? &&
            s.claude_session_id == claude_session_id)
      end
    end
  end
end
