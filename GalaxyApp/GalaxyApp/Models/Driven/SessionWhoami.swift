import Foundation

/// `session.whoami`: which open session a caller runs inside, given the ledger
/// sessions it could be in, nearest first. Answers with one session at most:
/// a caller learns only its own, and nothing else Galaxy holds.
enum SessionWhoami {
    /// The ledger session ids a request carries, as JSON numbers.
    static func ledgerSessionIds(from raw: Any?) -> [Int64] {
        (raw as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.int64Value }
    }

    /// The first of `ledgerSessionIds` that one of `sessions` holds, in the
    /// caller's order, since the nearest Claude Code is the one it runs in.
    static func match(
        _ ledgerSessionIds: [Int64],
        in sessions: [(id: UUID, ledgerSessionId: Int64?)]
    ) -> UUID? {
        for wanted in ledgerSessionIds {
            if let hit = sessions.first(where: { $0.ledgerSessionId == wanted }) {
                return hit.id
            }
        }
        return nil
    }
}
