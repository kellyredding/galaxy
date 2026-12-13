import Foundation

/// The input ids each driven session has accepted, with their content hashes,
/// so a resend is recognised. Learned from a session's recorded inputs the
/// first time it is sent to after launch, and kept current from there.
struct DrivenInputAcceptance {
    private var accepted: [UUID: [String: String]] = [:]
    private var learned: Set<UUID> = []

    func hasLearned(_ session: UUID) -> Bool {
        learned.contains(session)
    }

    /// Adds what the session's timeline recorded, keeping anything accepted
    /// since, and marks it learned.
    mutating func learn(_ recorded: [(id: String, hash: String)], for session: UUID) {
        for input in recorded where accepted[session]?[input.id] == nil {
            accepted[session, default: [:]][input.id] = input.hash
        }
        learned.insert(session)
    }

    /// Decides a send, recording it when accepted.
    mutating func admit(_ send: DrivenSend, to session: UUID) -> DrivenSend.Decision {
        let decision = send.decision(given: accepted[session] ?? [:])
        if decision == .accept {
            accepted[session, default: [:]][send.inputID] = send.contentHash
        }
        return decision
    }

    /// Frees an id whose input was never recorded, so it may be sent again.
    mutating func release(_ inputID: String, of session: UUID) {
        accepted[session]?[inputID] = nil
    }
}
