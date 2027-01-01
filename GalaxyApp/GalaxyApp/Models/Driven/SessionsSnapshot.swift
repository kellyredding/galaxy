import Foundation
import os

/// An open session as `status`, `list` and `whoami` read it, copied on the
/// main thread so those requests are answered without it.
struct LiveSessionFacts {
    let id: UUID
    let name: String
    let driven: DrivenState?
    let directory: String
    let persona: String?
    let ledgerSessionId: Int64?
    let claudeSessionId: String
    let contextPercentage: Double?
    let running: Bool
    let inTurn: Bool
    let runningAgents: Int
    let waitingAgents: Int
    /// Aged when a request is answered, not when copied.
    let waitingOn: [WaitingTask]
    let inboxDepth: Int
    let ledgerCwd: String?
    /// The ledger's, because `StatusLineService` stops while the window is covered.
    let ledgerGitBranch: String?
    let turnStartedAt: Date?
}

/// A dismissed session as `status` and `list --dismissed` read it.
struct DismissedSessionFacts {
    let id: UUID
    let givenName: String?
    let suggestedName: String?
    let sessionRef: String
    let driven: DrivenState?
    let directory: String
    let persona: String?
    let ledgerSessionId: Int64?
    let claudeSessionId: String
    let contextPercentage: Double?
    let inboxDepth: Int?
}

/// What Galaxy's sessions looked like the last time the main thread copied
/// them: open sessions in sidebar order, dismissed ones newest first, and the
/// sidebar's rows.
struct SessionsSnapshot {
    var live: [LiveSessionFacts]
    var dismissed: [DismissedSessionFacts]
    var sidebar: [SidebarEntry]

    static let empty = SessionsSnapshot(live: [], dismissed: [], sidebar: [])

    func open(_ id: String) -> LiveSessionFacts? {
        live.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }
    }

    func dismissedSession(_ id: String) -> DismissedSessionFacts? {
        dismissed.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }
    }
}

/// The latest snapshot, replaced only on the main thread and read from any.
final class SessionsSnapshotStore: @unchecked Sendable {
    static let shared = SessionsSnapshotStore()

    private struct State {
        var snapshot = SessionsSnapshot.empty
        var generation: UInt64 = 0
        /// Sessions leaving the sidebar, with the generation current when
        /// they began to: a snapshot that old or older still lists them open.
        var closing: [UUID: UInt64] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var current: SessionsSnapshot {
        state.withLock { $0.snapshot }
    }

    func publish(_ snapshot: SessionsSnapshot) {
        dispatchPrecondition(condition: .onQueue(.main))
        state.withLock { state in
            state.snapshot = snapshot
            state.generation += 1
            let generation = state.generation
            state.closing = state.closing.filter { $0.value >= generation }
        }
    }

    /// Called on the main thread as a session starts to leave the sidebar,
    /// before the snapshot can show it gone. A watcher's subscribe check
    /// otherwise finds it open after its last line was already sent.
    func noteClosing(_ id: UUID) {
        dispatchPrecondition(condition: .onQueue(.main))
        state.withLock { $0.closing[id] = $0.generation }
    }

    func isOpen(_ id: UUID) -> Bool {
        state.withLock { state in
            state.closing[id] == nil && state.snapshot.live.contains { $0.id == id }
        }
    }

    /// Whether the copy shows a turn running, or nil when it doesn't list the
    /// session open.
    func inTurn(_ id: UUID) -> Bool? {
        state.withLock { state in
            state.snapshot.live.first { $0.id == id }?.inTurn
        }
    }

    func isDismissed(_ id: UUID) -> Bool {
        state.withLock { state in
            state.closing[id] != nil || state.snapshot.dismissed.contains { $0.id == id }
        }
    }
}
