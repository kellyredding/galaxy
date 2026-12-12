import Foundation

/// Whether a launch opens with a turn that must end before anything else is
/// typed in: a persona's opening message, or Galaxy's own `/galaxy:resume`.
///
/// MEASURED (Claude Code 2.1.330): `session:ready` arrived 214–237 ms before a
/// persona's opening turn began, every time, so readiness alone cannot tell a
/// quiet start from one about to open. Only the launch knows which it is.
struct OpeningWait: Equatable {
    enum Expectation: Equatable {
        /// The persona lookup has not answered yet.
        case unknown
        case expected
        case none
    }

    private(set) var expectation: Expectation
    private(set) var firstTurnEnded = false
    /// The timeline row of the turn end that finished the opening, when the
    /// launch had one and the end carried a row.
    private(set) var openingEventID: Int64?
    private(set) var releasedByHand = false
    /// Who released the lock that lifted a resume hold.
    private(set) var releasedBy: DrivenState.Releaser?
    /// A resume's `/galaxy:resume` was not taken, so Claude Code may be showing
    /// a prompt of its own. Held until a turn starts or the lock is released.
    private(set) var resumeUnstarted = false

    /// Plain `claude`, a persona with no opening message, or a resume that
    /// sends nothing.
    static let quiet = OpeningWait(expectation: .none)
    /// A fresh persona launch whose opening is still being looked up.
    static let pendingLookup = OpeningWait(expectation: .unknown)

    var isAwaiting: Bool {
        switch expectation {
        case .unknown: return true
        case .expected: return !firstTurnEnded
        case .none: return false
        }
    }

    mutating func resolve(expectsOpening: Bool) {
        guard expectation == .unknown else { return }
        expectation = expectsOpening ? .expected : .none
        if !expectsOpening { openingEventID = nil }
    }

    /// A resume that sends `/galaxy:resume` opens with that turn.
    mutating func expectTurn() {
        expectation = .expected
        firstTurnEnded = false
        openingEventID = nil
        resumeUnstarted = false
    }

    mutating func resumeNotTaken() {
        guard expectation == .expected, !firstTurnEnded else { return }
        resumeUnstarted = true
    }

    /// The opening wait carries on, so the turn's end still names it.
    mutating func turnStarted() {
        resumeUnstarted = false
    }

    /// Whether a `/galaxy:resume` that wasn't accepted holds the inbox rather
    /// than releasing it. Only a driven session still locked to its driver is
    /// held: nobody there can answer whatever prompt swallowed the resume.
    static func holdsResume(
        accepted: Bool, turnRunning: Bool, driven: Bool, locked: Bool, running: Bool
    ) -> Bool {
        !accepted && !turnRunning && driven && locked && running
    }

    /// Only the first turn to end after launch counts. If it ends before the
    /// lookup answers, the answer decides whether it was the opening.
    mutating func turnEnded(eventID: Int64?) {
        guard !firstTurnEnded else { return }
        firstTurnEnded = true
        openingEventID = expectation == .none ? nil : eventID
    }

    /// Mark Session Ready: a person decided the opening is not coming.
    mutating func release() {
        guard isAwaiting else { return }
        expectation = .none
        openingEventID = nil
        releasedByHand = true
        resumeUnstarted = false
    }

    /// The lock came off a held resume: whoever has the session now can answer
    /// what swallowed it, so the wait ends without a turn.
    mutating func releaseOnUnlock(by releaser: DrivenState.Releaser) {
        guard resumeUnstarted else { return }
        expectation = .none
        openingEventID = nil
        releasedBy = releaser
        resumeUnstarted = false
    }

    /// From `claude-persona show <persona> --json`: whether a fresh launch
    /// submits an opening message, or nil when the reply can't be read.
    static func expectsOpening(personaJSON: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: personaJSON) as? [String: Any],
            object["name"] is String,
            object.keys.contains("initial_message")
        else { return nil }
        return object["initial_message"] is String
    }

    /// `session:input-ready`: recorded for driven sessions the first time
    /// after each launch that the session can take a prompt.
    static let inputReadyEventType = "session:input-ready"

    var inputReadyDetail: [String: Any] {
        var detail: [String: Any] = ["opening_event_id": openingEventID.map { $0 as Any } ?? NSNull()]
        if releasedByHand { detail["released_by_hand"] = true }
        if let releasedBy { detail["released_by"] = releasedBy.rawValue }
        return detail
    }

    /// `session:input-held`: recorded for a driven session, in place of
    /// input-ready, when its resume started no turn and the inbox is held.
    static let inputHeldEventType = "session:input-held"

    /// - Parameter outcome: what became of `/galaxy:resume`, `unconfirmed` or
    ///   `abandoned`.
    func inputHeldDetail(outcome: String) -> [String: Any] {
        ["reason": "resume_started_no_turn", "submit_outcome": outcome]
    }
}
