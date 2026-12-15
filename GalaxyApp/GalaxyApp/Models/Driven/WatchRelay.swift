import Foundation

/// The order an event for one of Galaxy's sessions goes out to its
/// subscribers in: Galaxy acts on it first, then brings the copy `status`
/// reads up to date on the session's turn, then publishes. A driver reads
/// status the moment it hears a turn end, and a copy up to a quarter second
/// old still showed the turn running.
enum WatchRelay {
    static func relay(
        to sessionID: UUID,
        snapshots: SessionsSnapshotStore,
        apply: () -> Void,
        inTurn: () -> Bool?,
        copy: () -> Void,
        publish: () -> Void
    ) {
        apply()
        if snapshots.inTurn(sessionID) != inTurn() { copy() }
        publish()
    }
}
