import Foundation

/// Which turn a session is running, by the id its timeline events carry.
struct RunningTurn {
    private(set) var id: String?

    /// A newer start names the turn, even over one still running. One with no
    /// id of its own leaves a running turn's id as it was.
    mutating func started(_ newID: String?, whileRunning: Bool) {
        id = whileRunning ? newID ?? id : newID
    }

    /// Whether an end belongs to another turn and leaves this one running. Only
    /// an abandonment is held to the id: any other end still frees a session
    /// whose start was lost.
    func outlives(_ endEvent: String, of endedID: String?) -> Bool {
        guard endEvent.hasSuffix("turn:abandoned"), let id, let endedID else {
            return false
        }
        return endedID != id
    }
}
