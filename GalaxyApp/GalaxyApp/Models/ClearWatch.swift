import Foundation

/// Watches a typed `/clear` for the reset it should record. One that Claude
/// Code never runs would otherwise be waited on for good.
struct ClearWatch: Equatable {
    /// Counted from the submit.
    static let patience: TimeInterval = 30

    /// Never `/compact`, which can properly take longer.
    static func watches(_ command: String) -> Bool {
        command.trimmingCharacters(in: .whitespaces) == "/clear"
    }

    enum Verdict: Equatable {
        /// A real turn is running, and the `/clear` is queued behind it.
        case waitForTurn
        case lookAgain
        case markReady
        /// Never ran, and the lock means nobody has typed there.
        case release
        /// Never ran, and a person may have typed there.
        case hold

        /// Ctrl+U, to empty a leftover `/clear` off the input line.
        var keys: [UInt8] { self == .release ? [0x15] : [] }

        var failureDetail: [String: Any]? {
            guard self == .release || self == .hold else { return nil }
            return [
                "command": "/clear",
                "reason": "no_reset_recorded",
                "inbox": self == .release ? "released" : "held",
            ]
        }
    }

    static let failedEventType = "session:reset-failed"

    static let heldReason =
        "the /clear never ran; running /clear in the terminal releases what's queued"

    /// A turn the socket reported. Kept apart from `isInTurn`, which the turn
    /// opened for the `/clear` itself already holds.
    var realTurnRunning = false
    private(set) var sentAt: Date?
    private var ticket = 0
    private var unrunSentAt: Date?

    /// Start the wait, or start it again. The ticket names this one wait.
    mutating func start(sentAt: Date?) -> Int {
        self.sentAt = sentAt
        ticket += 1
        return ticket
    }

    /// Whether a real turn just ended over a `/clear` still awaited.
    mutating func turnEnded(resetSentAt: Date?) -> Bool {
        defer { realTurnRunning = false }
        return realTurnRunning && sentAt != nil && sentAt == resetSentAt
    }

    /// False once a newer wait or reset has started, or nothing is awaited.
    func isCurrent(_ ticket: Int, resetSentAt: Date?) -> Bool {
        ticket == self.ticket && sentAt != nil && sentAt == resetSentAt
    }

    /// Locked ever since the `/clear` went out, so nobody can have typed since.
    /// A lock with no date isn't known to be that old.
    func lockedThroughout(_ driven: DrivenState?) -> Bool {
        guard let driven, driven.locked, let lockedAt = driven.lastLockedAt, let sentAt
        else { return false }
        return lockedAt <= sentAt
    }

    /// - Parameters:
    ///   - resetRecorded: nil when the timeline couldn't be asked.
    ///   - typing: a command is going out, which Ctrl+U would wipe.
    func verdict(resetRecorded: Bool?, locked: Bool, typing: Bool) -> Verdict {
        if realTurnRunning { return .waitForTurn }
        guard let resetRecorded else { return .lookAgain }
        if resetRecorded { return .markReady }
        guard locked else { return .hold }
        return typing ? .lookAgain : .release
    }

    mutating func conclude(_ verdict: Verdict) {
        if verdict == .hold { unrunSentAt = sentAt }
        sentAt = nil
    }

    /// Whether the reset still awaited is a `/clear` that never ran.
    func isHeld(_ resetSentAt: Date?) -> Bool {
        unrunSentAt != nil && unrunSentAt == resetSentAt
    }
}
