import Foundation

/// The requests that only read: answered from a `SessionsSnapshot`, on
/// whichever thread asks, so a stalled main thread can't hold them.
enum DrivenReads {
    static let events: Set<String> = [
        "session.status", "session.list", "session.whoami", "sidebar.layout",
    ]

    /// Nil for a request that isn't a read.
    static func answer(
        event: String, detail: [String: Any], in snapshot: SessionsSnapshot, now: Date
    ) -> DrivenReply? {
        switch event {
        case "session.status":
            return status(id: detail["id"] as? String ?? "", in: snapshot, now: now)
        case "session.whoami":
            return whoami(ledgerSessionIds: detail["ledger_session_ids"], in: snapshot, now: now)
        case "session.list":
            return list(
                owner: detail["owner"] as? String,
                includeDismissed: detail["include_dismissed"] as? Bool ?? false,
                in: snapshot, now: now)
        case "sidebar.layout":
            return .success(SidebarPlanner.layout(snapshot.sidebar, as: detail["as"] as? String))
        default:
            return nil
        }
    }

    static func status(id: String, in snapshot: SessionsSnapshot, now: Date) -> DrivenReply {
        if let facts = snapshot.open(id) {
            guard facts.driven != nil else {
                return .failure(.init(message: "session is not drivable"))
            }
            return .success(["session": DrivenSessionReport.live(facts, now: now)])
        }
        if let facts = snapshot.dismissedSession(id) {
            guard facts.driven != nil else {
                return .failure(.init(message: "session is not drivable"))
            }
            return .success(["session": DrivenSessionReport.dismissed(facts, now: now)])
        }
        return .failure(.init(message: "no such session: \(id)"))
    }

    /// The open session, driven or not, that a caller runs inside, from the
    /// ledger sessions it found above itself. Never a listing.
    static func whoami(ledgerSessionIds raw: Any?, in snapshot: SessionsSnapshot, now: Date) -> DrivenReply {
        let wanted = SessionWhoami.ledgerSessionIds(from: raw)
        guard !wanted.isEmpty else {
            return .failure(.init(message: "whoami needs the caller's ledger sessions"))
        }
        let open = snapshot.live.map { (id: $0.id, ledgerSessionId: $0.ledgerSessionId) }
        guard let id = SessionWhoami.match(wanted, in: open),
            let facts = snapshot.open(id.uuidString)
        else {
            return .failure(.init(message: "not running inside one of Galaxy's open sessions"))
        }
        return .success(["session": DrivenSessionReport.live(facts, now: now)])
    }

    static func list(
        owner: String?, includeDismissed: Bool, in snapshot: SessionsSnapshot, now: Date
    ) -> DrivenReply {
        var reports = snapshot.live
            .filter { facts in
                guard let driven = facts.driven else { return false }
                return owner.map { $0 == driven.owner } ?? true
            }
            .map { DrivenSessionReport.live($0, now: now) }

        if includeDismissed {
            reports += snapshot.dismissed
                .filter { facts in
                    guard let driven = facts.driven else { return false }
                    return owner.map { $0 == driven.owner } ?? true
                }
                .map { DrivenSessionReport.dismissed($0, now: now) }
        }
        return .success(["sessions": reports])
    }
}
