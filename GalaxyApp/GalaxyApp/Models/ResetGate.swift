import Foundation
import Galactic

/// Holds a `/clear` or `/compact` until Claude Code has redrawn the screen
/// blanked for it: typed blind it can be lost, or land in a dialog's text box.
struct ResetGate {
    static let failedEventType = "session:reset-failed"

    enum Verdict: Equatable {
        case type
        case lookAgain
        /// Never drawn in a locked session: the reset is dropped.
        case release
        /// Never drawn where a person may type: held until they run it.
        case hold
        /// The process it was meant for has gone.
        case abandon
    }

    let command: String
    private let launch: Int
    /// Looks rather than seconds, so a blocked main thread or a sleeping Mac
    /// uses none of them up.
    private var looksLeft: Int

    /// nil for every command but a context reset, which alone waits.
    init?(_ command: String, harness: AgentHarness, launch: Int) {
        let name = command.trimmingCharacters(in: .whitespaces)
        guard harness.acceptanceBypassingCommands.contains(name) else { return nil }
        self.command = name
        self.launch = launch
        looksLeft = Int((harness.inputReadinessTimeout / harness.readinessPollInterval).rounded())
    }

    mutating func look(
        running: Bool, launch: Int, drawn: Bool, driven: DrivenState?
    ) -> Verdict {
        guard running, launch == self.launch else { return .abandon }
        if drawn { return .type }
        looksLeft -= 1
        if looksLeft > 0 { return .lookAgain }
        return driven?.locked == true ? .release : .hold
    }

    func failureDetail(_ verdict: Verdict) -> [String: Any] {
        [
            "command": command,
            "reason": "nothing_drawn",
            "inbox": verdict == .release ? "released" : "held",
        ]
    }
}

/// A reset given up on and held until it is run in the terminal.
struct HeldReset {
    let command: String
    let since: Date?

    /// The inbox's line, until that wait is over or replaced.
    func line(resetSentAt: Date?) -> String? {
        guard resetSentAt != nil, resetSentAt == since else { return nil }
        return "\(command) hasn't run: Claude Code wasn't at its prompt, so nothing was "
            + "typed; run \(command) in the terminal and what's queued goes in after it"
    }
}
