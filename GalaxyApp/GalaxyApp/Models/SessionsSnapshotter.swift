import Foundation

/// Copies the sessions into `SessionsSnapshotStore` on the main thread: four
/// times a second, and before every reply to a request that ran there, so an
/// agent always reads its own change back.
final class SessionsSnapshotter {
    static let shared = SessionsSnapshotter()

    static let interval: TimeInterval = 0.25

    private var timer: Timer?

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        rebuild()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.rebuild()
        }
        // `.common`, so it keeps copying while a menu or a drag runs the loop.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        timer?.invalidate()
        timer = nil
    }

    @discardableResult
    func rebuild() -> SessionsSnapshot {
        dispatchPrecondition(condition: .onQueue(.main))
        let snapshot = MainActor.assumeIsolated {
            let manager = SessionManager.shared
            return SessionsSnapshot(
                live: manager.sessions.map { LiveSessionFacts($0) },
                dismissed: manager.closedSessions.map { DismissedSessionFacts($0.session) },
                sidebar: manager.sidebarEntries())
        }
        SessionsSnapshotStore.shared.publish(snapshot)
        return snapshot
    }
}

extension LiveSessionFacts {
    @MainActor
    init(_ session: Session) {
        self.init(
            id: session.id,
            name: session.sidebarTitle,
            driven: session.driven,
            directory: session.workingDirectory,
            persona: session.personaName,
            ledgerSessionId: session.ledgerSessionId,
            claudeSessionId: session.claudeSessionId,
            contextPercentage: session.ledgerContextPercentage,
            running: session.isRunning && !session.hasExited,
            inTurn: session.isInTurn,
            runningAgents: session.runningAgentCount,
            waitingAgents: session.waitingAgentCount,
            waitingOn: session.waitingOn,
            inboxDepth: session.inbox.entries.count,
            ledgerCwd: session.ledgerCwd,
            ledgerGitBranch: session.ledgerGitBranch,
            turnStartedAt: session.turnStartTime)
    }
}

extension DismissedSessionFacts {
    init(_ state: PersistedSession) {
        self.init(
            id: state.id,
            givenName: state.givenName,
            suggestedName: state.ledgerSuggestedName,
            sessionRef: state.sessionRef,
            driven: state.driven,
            directory: state.workingDirectory,
            persona: state.personaName,
            ledgerSessionId: state.ledgerSessionId,
            claudeSessionId: state.claudeSessionId,
            contextPercentage: state.ledgerContextPercentage,
            inboxDepth: state.inboxDepth)
    }
}
