import Foundation
import AppKit
import SwiftUI
import Combine
import Galactic

enum ListNavAction {
    case up, down, activate
}

class SessionManager: ObservableObject {
    // Singleton instance for access from AppDelegate
    static let shared = SessionManager()

    /// Source of truth for sidebar order. Sessions and markers are
    /// interleaved in a single ordered list. Reordering, persistence
    /// and drag-to-reorder all operate against this array.
    ///
    /// Most existing call sites read `sessions` (computed below) and
    /// don't need to change. Mutations must go through dedicated
    /// helpers (`appendSession`, `removeSessionItem`, `swapItems`,
    /// `createMarker`, `removeMarker`, `applySidebar`) so persistence stays
    /// in sync.
    @Published var sidebarItems: [SidebarItem] = []

    /// Read-only ordered list of sessions, derived from
    /// `sidebarItems`. Existing call sites that read `sessions[i]`,
    /// `sessions.first(where:)`, `sessions.firstIndex(where:)`,
    /// `sessions.count`, `sessions.isEmpty`, `sessions.filter`, etc.
    /// continue to work unchanged. Direct writes to `sessions`
    /// (`sessions.append(...)`, `sessions = ...`) are no longer
    /// possible — the compiler catches any holdouts.
    var sessions: [Session] {
        sidebarItems.compactMap { $0.session }
    }

    /// Read-only ordered list of markers, derived from
    /// `sidebarItems`. Mostly used by tests and persistence; views
    /// iterate `sidebarItems` directly so order is preserved.
    var markers: [SessionMarker] {
        sidebarItems.compactMap { $0.marker }
    }

    @Published var activeSessionId: UUID? {
        didSet {
            guard activeSessionId != oldValue else { return }

            // Suppress focus reporting (mode 1004) on every pane
            // involved in this switch — both panes of the outgoing
            // session and both panes of the incoming session.
            // Without this, makeFirstResponder triggers
            // becomeFirstResponder/resignFirstResponder which send
            // focus in/out escape sequences to the PTY — Claude
            // Code responds to those, producing output that
            // triggers false busy/idle state transitions (pulsing
            // status dot, unread indicators, notifications); shell
            // prompts that highlight on focus (powerlevel10k, etc.)
            // also redraw spuriously.
            if let oldId = oldValue,
               let oldSession = sessions.first(where: { $0.id == oldId })
            {
                suppressFocusEventsAcrossPanes(for: oldSession)
            }
            if let newId = activeSessionId,
               let newSession = sessions.first(where: { $0.id == newId })
            {
                suppressFocusEventsAcrossPanes(for: newSession)
            }
        }
    }

    /// Set `suppressFocusEvents = true` on every backend in the
    /// session — the session pane's backend plus any open Shell
    /// pane's backend. Each backend's flag self-clears at its
    /// next responder transition, so this is a one-shot quench
    /// across the focus changes the session switch is about to
    /// trigger.
    private func suppressFocusEventsAcrossPanes(for session: Session) {
        session.backend?.suppressFocusEvents = true
        session.shellPane?.suppressFocusEvents = true
    }

    // Track whether the main window is focused (for bell indicator logic)
    @Published var isWindowFocused: Bool = true

    // Active tab in the views area — driven by the active session.
    // Not persisted — always starts on Terminal at launch.
    @Published var activeTab: SessionTab = .terminal

    // Active subtab within Ledger view — driven by the active session.
    // Not persisted — always starts on Last Activity at launch.
    @Published var activeLedgerSubTab: LedgerSubTab = .identifiers

    /// Set by EventCoordinator when artifact annotation/review events
    /// arrive. ArtifactsView observes this to refresh review button
    /// visibility. Carries the artifact number rather than a row id,
    /// because the reader identifies its open artifact by number and
    /// the has-pending query takes one too.
    @Published var pendingArtifactReviewCheck: Int32? = nil

    /// Set by EventCoordinator on agent lifecycle events.
    /// AgentsView observes this to refresh its data.
    /// Tuple of (sessionId, timestamp) for targeted refresh.
    @Published var agentRefreshTrigger:
        (UUID, Date)? = nil

    /// List navigation action bridged from menu shortcuts.
    /// Set by MenuActions, consumed by the active list view's onChange handler.
    @Published var listNavAction: ListNavAction? = nil

    /// Whether the artifact reader is open (used by views that need to know).
    @Published var isArtifactReaderOpen: Bool = false

    /// Cmd+F activation counter. Incremented by `activateFind()`
    /// when MainMenu fires the Find menu item. The Combine path
    /// in `TerminalHostView` observes this via `$findActivationCounter`
    /// — that host is per-active-pane (only one instance exists
    /// in the view tree at a time), so broadcast is fine there.
    /// SwiftUI surfaces such as the artifact reader register a slot
    /// on `SessionManager` instead, and `activateFind()` dispatches
    /// directly via the slot matching `activeTab`: those views are
    /// instantiated per-session, so observing the counter fans one
    /// Cmd+F out to every session.
    @Published var findActivationCounter: Int = 0

    /// The counter above as terminal hosts consume it.
    ///
    /// A counter is how this app carries the gesture, and a count is not what a
    /// host wants to know — it wants to be told once, each time. Mapping here
    /// rather than at the hosts keeps the quirk of the transport with the thing
    /// that has it, including the replay a published property performs for
    /// every new subscriber, which a host reading it raw would mistake for a
    /// keypress at mount.
    var findActivations: FindActivations {
        $findActivationCounter
            .dropFirst()
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// Activation slots populated by the active SwiftUI surface
    /// in its appear/onChange handlers. `activateFind()` calls
    /// the slot whose tab matches `activeTab`. Slots are plain
    /// (non-`@Published`) properties — they're pure dispatch
    /// targets, not state observed by views.
    var artifactsFindHandler: (() -> Void)?

    /// Fire the Cmd+F dispatcher. Bumps the Combine counter for
    /// the terminal scrollback path (single subscriber, no
    /// fan-out concern) and routes directly to the active SwiftUI
    /// surface's slot. Slots may be nil if no reader is open on
    /// that tab — silently no-ops, matching the prior behavior
    /// where the per-view gate would early-return.
    func activateFind() {
        switch activeTab {
        case .artifacts:
            artifactsFindHandler?()
        // A publisher rather than a slot, because the Files pane is mounted once
        // per session and a single slot would be held by whichever mounted last.
        case .files:
            MainActor.assumeIsolated {
                GalaxyFilesModel.shared.activateFind()
            }
        case .terminal:
            // The terminal-tab Cmd+F path goes through Combine in
            // TerminalHostView for historical reasons (it's the
            // only AppKit-side surface). Bumping the counter only
            // when the terminal tab is actually active prevents
            // a stale scrollback overlay from grabbing Cmd+F when
            // the user is on Artifacts — which would
            // bind the find-bar panel to the wrong WebView and
            // make the user think highlights are broken.
            findActivationCounter &+= 1
        // Exhaustive rather than defaulted, because the gate that enables the
        // menu item — `MainMenu.canActivateFind` — already is. The two
        // disagreeing is the failure: a view added to the gate and not here
        // lights up ⌘F and answers it with nothing.
        case .timeline, .agents, .ledger:
            break
        }
    }


    /// Artifact number to auto-open/show when switching to artifacts tab.
    /// Set by EventCoordinator on artifact.show, cleared by ArtifactsView after opening.
    @Published var pendingArtifactShow: Int32? = nil

    /// Per-session queued artifact "show" intents for
    /// events that arrived while that session wasn't active.
    /// Drained by `switchTo(sessionId:)` after the view state
    /// is restored — the session's `lastActiveTab` is also
    /// overridden to the appropriate tab on queue so the
    /// existing tab-restore path lands the user on the right
    /// tab automatically. Kept private because callers go
    /// through `queueArtifactShow`.
    ///
    /// **In-memory only — not persisted.** If Galaxy.app
    /// restarts (or crashes) between the event arriving and
    /// the user switching back to the queued session, the
    /// intent is lost — and the tab override is lost too
    /// (Session's `lastActiveTab` is per-runtime state, not
    /// in `toPersistedState`). Explicit trade-off against
    /// adding disk I/O and persistence-schema complexity for
    /// a transient UI cue that only matters in the narrow
    /// window between a CLI `show` firing and the user
    /// switching back.
    private var pendingArtifactBySession:
        [UUID: Int32] = [:]

    /// Called when a session is removed from the session list.
    /// Used by EventCoordinator to clean up cached ledger_session_id mappings.
    var onSessionClosed: ((UUID) -> Void)?

    // Track if active session can be resumed (for menu updates)
    @Published var activeSessionCanResume: Bool = false

    /// Archived closed sessions available for restoration.
    /// Most recently closed at index 0. Persisted to sessions.json.
    @Published var closedSessions: [PersistedClosedSession] = []

    /// Watches the auto-clear threshold, so moving the line re-arms the latch
    /// that remembers crossing the old one.
    private var autoClearThresholdCancellable: AnyCancellable?

    /// Pending idle notification timers per session. Scheduled when a session
    /// goes idle and passes the minimum busy duration filter. Canceled if the
    /// session goes busy again before the timer fires (minimum idle duration).
    private var pendingIdleNotificationTimers: [UUID: Timer] = [:]

    /// Per-session Combine subscription to `session.$backend`.
    /// Fires `wireSessionCallbacks` every time the backend
    /// transitions to non-nil (session start, resume). Torn down
    /// when the session is removed.
    private var backendSubs: [UUID: AnyCancellable] = [:]

    /// Maximum number of closed sessions to retain in the archive.
    private static let closedSessionRetentionLimit = 500

    // Path to claude binary - detected at init
    let claudePath: String

    // Path to claude-persona binary - detected at init, nil if not installed
    let claudePersonaPath: String?

    private lazy var sessionGuard = ClaudeSessionGuard(claudePath: claudePath)

    /// Sessions between a Resume and their process starting, while a process
    /// still holding the conversation is looked for and stopped.
    private var resumingSessionIds: Set<UUID> = []

    var activeSession: Session? {
        sessions.first { $0.id == activeSessionId }
    }

    /// Update the activeSessionCanResume flag based on current state
    private func updateActiveSessionCanResume() {
        let canResume = activeSession?.hasExited ?? false
        if activeSessionCanResume != canResume {
            activeSessionCanResume = canResume
        }
    }

    init() {
        // Detect binary paths
        self.claudePath = SessionManager.findBinaryPath(
            name: "claude",
            searchPaths: [
                "\(NSHomeDirectory())/.local/bin/claude",
                "/usr/local/bin/claude",
                "/opt/homebrew/bin/claude",
            ],
            fallback: "\(NSHomeDirectory())/.local/bin/claude"
        )
        self.claudePersonaPath = SessionManager.findBinaryPath(name: "claude-persona")

        // Restore persisted sidebar items (sessions + markers,
        // interleaved in their saved order — all sessions arrive
        // as stopped).
        if let persisted = SessionPersistence.shared.load() {
            var restored: [SidebarItem] = []
            for persistedItem in persisted.sidebarItems {
                switch persistedItem {
                case .session(let state):
                    let session = Session(restoring: state)
                    restored.append(.session(session))
                    // Observe backend lifecycle even for stopped
                    // sessions — when the user resumes one,
                    // ensureBackend() fires the subscription and
                    // callbacks wire automatically. Restored
                    // sessions start with backend == nil, so the
                    // immediate sink fire is a no-op.
                    observeBackendLifecycle(for: session)
                case .marker(let state):
                    restored.append(.marker(
                        SessionMarker(restoring: state)
                    ))
                }
            }
            sidebarItems = restored
            if let activeId = persisted.activeSessionId {
                activeSessionId = activeId
            }
            // Restore closed session archive
            closedSessions = persisted.closedSessions
            GalaxyLog.session(
                "Restored \(sidebarItems.count) item(s)"
                + " (\(sessions.count) session(s), \(markers.count) marker(s))"
                + " and \(closedSessions.count) closed session(s) from disk"
            )
        }

        observeAutoClearThreshold()
    }

    /// Re-arm every session's auto-clear latch when the threshold moves.
    ///
    /// The latch records a crossing of a *particular* line. Move the line and
    /// the crossing it remembers is about a line that no longer exists, so a
    /// new threshold deserves a new crossing.
    ///
    /// This is felt on the way down. Raising the threshold above the current
    /// reading already re-arms by the ordinary rule — the reading is under the
    /// new line. Lowering it does not, so a reader who drops the threshold
    /// because they want clearing to happen sooner would get nothing at all,
    /// for as long as the reading stayed above a line it had already crossed.
    ///
    /// `dropFirst` because the first value is what the setting already was,
    /// and `removeDuplicates` because every unrelated setting republishes the
    /// whole struct.
    private func observeAutoClearThreshold() {
        autoClearThresholdCancellable = SettingsManager.shared.$settings
            .map(\.autoClearThreshold)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] threshold in
                guard let self else { return }
                for session in self.sessions {
                    session.autoClearArmed = true
                }
                GalaxyLog.submit(
                    "auto-clear threshold now \(threshold)"
                        + " — re-armed \(self.sessions.count) session(s)"
                )
            }
    }

    /// Find a binary by checking common paths, then falling back to `which`.
    /// Returns the resolved path, or `fallback` if provided and nothing found, or nil.
    private static func findBinaryPath(
        name: String,
        searchPaths: [String]? = nil,
        fallback: String? = nil
    ) -> String? {
        // Check explicit search paths first
        let paths = searchPaths ?? [
            "\(NSHomeDirectory())/.local/bin/\(name)",
            "/usr/local/bin/\(name)",
        ]

        for path in paths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }

        // Fallback: which command. Bounded so a wedged lookup can't
        // hang app launch; a non-zero exit / timeout throws and falls
        // through to the fallback.
        if let data = try? ProcessRunner.runSync(
            executableURL: URL(fileURLWithPath: "/usr/bin/which"),
            arguments: [name],
            timeout: 5
        ),
            let output = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !output.isEmpty {
            return output
        }

        return fallback
    }

    // Non-optional overload for claude (always returns a path)
    private static func findBinaryPath(
        name: String,
        searchPaths: [String],
        fallback: String
    ) -> String {
        return findBinaryPath(name: name, searchPaths: searchPaths, fallback: fallback as String?) ?? fallback
    }

    @discardableResult
    func createSession(
        workingDirectory: String? = nil,
        personaName: String? = nil,
        givenName: String? = nil,
        isVibe: Bool = false,
        resumeSessionId: String? = nil,
        driven: DrivenState? = nil,
        activate: Bool = true
    ) -> Session {
        let directory = workingDirectory ?? NSHomeDirectory()
        let sessionId = SessionIDGenerator.generate()

        // Parse resume UUID if provided
        let resumeUUID: UUID? = resumeSessionId.flatMap { UUID(uuidString: $0) }

        let session = Session(
            workingDirectory: directory,
            sessionRef: sessionId,
            personaName: personaName,
            isVibe: isVibe || driven != nil,
            resumeSessionId: resumeUUID,
            driven: driven
        )

        // Set optional user-assigned name (Galaxy-only, not passed to Claude)
        session.givenName = givenName

        // Determine the executable path: claude-persona for persona sessions, claude for vanilla
        let executablePath: String
        if personaName != nil, let cpPath = claudePersonaPath {
            executablePath = cpPath
        } else {
            executablePath = claudePath
        }

        // Observe the session's backend lifecycle. Fires
        // immediately with the current (just-created-in-init)
        // backend, which triggers wireSessionCallbacks → sets up
        // the bell, process-exit, and session-level turn
        // callbacks. The same subscription handles future
        // recreations on resume.
        observeBackendLifecycle(for: session)

        // Determine if this is a resume (resumeSessionId provided means URL had resume param)
        let isResume = resumeSessionId != nil

        // Start the process
        session.startProcess(executablePath: executablePath, resume: isResume)

        sidebarItems.append(.session(session))
        if activate {
            saveViewState()
            activeSessionId = session.id
            activeTab = .terminal
            activeLedgerSubTab = .identifiers
        }
        SessionPersistence.shared.markDirty()

        return session
    }

    func handleSessionExited(sessionId: UUID) {
        GalaxyLog.session("handleSessionExited called for \(sessionId.uuidString)")

        // Update menu state and persist
        DispatchQueue.main.async {
            self.updateActiveSessionCanResume()
            SessionPersistence.shared.markDirty()

            // Session Exited Unexpectedly notification
            if SettingsManager.shared.settings
                .notifySessionExitedUnexpectedly
            {
                if let session = self.sessions.first(
                    where: { $0.id == sessionId }
                ),
                   !session.userInitiatedStop,
                   let exitCode = session.exitCode,
                   exitCode != 0
                {
                    NotificationService.shared
                        .notifySessionExitedUnexpectedly(
                            sessionId: sessionId,
                            displayName: session.displayName,
                            exitCode: exitCode,
                            isDriven: session.isDriven
                        )
                }
            }

            // Queued behind processDidExit's own main-queue block, which marks
            // the session not running, so a driver acting on this is not refused.
            if let session = self.sessions.first(where: { $0.id == sessionId }),
               session.isDriven, !session.isRunning
            {
                let detail = DrivenExit.detail(
                    exitCode: session.exitCode,
                    initiatedBy: session.stopInitiatedBy
                )
                session.whenLedgerSessionKnown { ledgerSessionId in
                    TimelineService.record(
                        ledgerSessionId: ledgerSessionId,
                        eventType: DrivenExit.eventType,
                        source: "galaxy-app/driven",
                        detailData: detail
                    )
                }
            }
        }

        GalaxyLog.session("Session marked as exited, keeping in sidebar")
    }

    // MARK: - Stop Warning Reasons

    /// Reasons a session might need confirmation before stopping.
    /// Priority order: unsavedScrollback > inTurn > liveAgents.
    enum StopWarningReason {
        case unsavedScrollback
        /// Messages queued for this session that have not gone yet.
        ///
        /// Ranked above `inTurn`, and the ordering is the whole point: an
        /// interrupted turn can be asked again, and a queued message cannot —
        /// its composing surface was destroyed before it was handed over, and
        /// the queue is in memory only. Of the reasons here it is the one
        /// naming something unrecoverable.
        case undeliveredInbox(count: Int)
        case inTurn
        /// Waiting agents count too: stopping kills the tasks they wait on.
        case liveAgents(LiveAgents)

        var message: String {
            switch self {
            case .unsavedScrollback:
                return "Stop session with unsaved "
                    + "scrollback notes?"
            case .undeliveredInbox:
                return "Stop session with messages "
                    + "waiting to send?"
            case .inTurn:
                return "Stop session while Claude "
                    + "is responding?"
            case .liveAgents(let agents):
                return agents.stopMessage
            }
        }

        var detail: String {
            switch self {
            case .unsavedScrollback:
                return "Unsaved notes will be lost "
                    + "when the session stops."
            case .undeliveredInbox(let count):
                return "\(count) message(s) in this "
                    + "session's inbox have not been "
                    + "delivered yet."
            case .inTurn:
                return "Claude's current response "
                    + "will be interrupted."
            case .liveAgents(let agents):
                return agents.stopDetail
            }
        }
    }

    /// Check if a session needs confirmation before stopping.
    /// Calls back with the highest-priority reason, or nil
    /// if safe to stop without confirmation.
    func stopWarningReason(
        for session: Session,
        completion: @escaping (StopWarningReason?) -> Void
    ) {
        guard !session.hasExited else {
            completion(nil)
            return
        }

        let inTurn = session.isInTurn
        let agents = session.liveAgents
        let queued = session.inbox.entries.count

        // Stop-session only consults the SESSION pane's
        // scrollback. Shell-pane notes are explicitly
        // out of scope here — the shell process survives
        // session stop, so its notes aren't lost.
        session.paneRegistry.checkUnsavedWork(
            kinds: [.session]
        ) { panesWithWork in
            if !panesWithWork.isEmpty {
                completion(.unsavedScrollback)
            } else if queued > 0 {
                completion(
                    .undeliveredInbox(count: queued)
                )
            } else if inTurn {
                completion(.inTurn)
            } else if agents.live > 0 {
                completion(.liveAgents(agents))
            } else {
                completion(nil)
            }
        }
    }

    /// Check all sessions — live AND stopped — for quit
    /// warnings. Differs from `stopWarningReason` in two
    /// ways: it also covers stopped sessions (their
    /// shell pane may still be open with notes that quit
    /// would destroy), and live sessions consult both
    /// their session-pane and shell-pane scrollback
    /// (quit kills both).
    func quitWarnings(
        completion: @escaping (
            [(Session, StopWarningReason)]
        ) -> Void
    ) {
        guard !sessions.isEmpty else {
            // Deliberately asynchronous even though the answer
            // is already known. `applicationShouldTerminate`
            // returns `.terminateLater` and then replies from
            // this completion; answering inline would reply
            // before that return, out of the order AppKit
            // documents. Every other path out of here lands on
            // `group.notify`, which is async regardless.
            DispatchQueue.main.async { completion([]) }
            return
        }

        let group = DispatchGroup()
        var warnings: [(Session, StopWarningReason)] = []
        let lock = NSLock()

        for session in sessions {
            // Stopped sessions: only the shell pane can
            // still hold unsaved notes (session pane is
            // gone). Live sessions: both panes apply.
            let kinds: Set<TerminalPaneKind> =
                session.hasExited
                    ? [.shell]
                    : [.session, .shell]

            group.enter()
            session.paneRegistry.checkUnsavedWork(
                kinds: kinds
            ) { panesWithWork in
                if !panesWithWork.isEmpty {
                    lock.lock()
                    warnings.append(
                        (session, .unsavedScrollback)
                    )
                    lock.unlock()
                    group.leave()
                    return
                }
                // No scrollback work — for live sessions,
                // also surface in-turn / running-agent
                // warnings (those don't apply to stopped
                // sessions, which have no process left to
                // be busy or run agents).
                // Ahead of the `hasExited` check, unlike every reason
                // below it: a stopped session still holds its queue, and
                // quitting is what destroys it.
                if !session.inbox.isEmpty {
                    lock.lock()
                    warnings.append(
                        (
                            session,
                            .undeliveredInbox(
                                count: session.inbox.entries.count
                            )
                        )
                    )
                    lock.unlock()
                    group.leave()
                    return
                }
                if !session.hasExited {
                    if session.isInTurn {
                        lock.lock()
                        warnings.append(
                            (session, .inTurn)
                        )
                        lock.unlock()
                    } else if session.runningAgentCount > 0 {
                        lock.lock()
                        warnings.append(
                            (session, .liveAgents(session.liveAgents))
                        )
                        lock.unlock()
                    }
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            completion(warnings)
        }
    }

    func confirmAndStopSession(sessionId: UUID) {
        guard let session = sessions.first(
            where: { $0.id == sessionId }
        ) else { return }

        let proceed: () -> Void = { [weak self] in
            self?.stopSession(sessionId: sessionId)
        }

        stopWarningReason(for: session) { reason in
            guard let reason = reason else {
                proceed()
                return
            }
            guard let window = SheetAlert.hostWindow()
            else { return }
            SheetAlert.confirm(
                in: window,
                message: reason.message,
                detail: reason.detail,
                confirm: "Stop",
                onConfirm: proceed
            )
        }
    }

    /// Confirm-then-close the shell pane for a session.
    /// Mirrors `confirmAndStopSession`'s shape: queries the
    /// session's shell-pane scrollback for unsaved work and
    /// gates the close on a confirmation sheet so notes
    /// aren't silently lost when the user hits Cmd+W in
    /// scrollback mode. Shell-pane close has no in-turn /
    /// running-agents analog (those apply to Claude only),
    /// so the only reason that fires here is unsaved
    /// scrollback work.
    func confirmAndCloseShellPane(
        session: Session,
        onConfirm: @escaping () -> Void
    ) {
        session.paneRegistry.checkUnsavedWork(
            kinds: [.shell]
        ) { panesWithWork in
            guard !panesWithWork.isEmpty else {
                onConfirm()
                return
            }
            guard let window = SheetAlert.hostWindow()
            else { return }
            SheetAlert.confirm(
                in: window,
                message: "Close shell pane with "
                    + "unsaved scrollback notes?",
                detail: "Unsaved notes will be lost "
                    + "when the shell pane closes.",
                confirm: "Close",
                onConfirm: onConfirm
            )
        }
    }

    /// `initiatedBy` is `"user"` from the UI and `"driver"` from the session's
    /// owner, recorded on a driven session so its driver can tell the two apart.
    func stopSession(sessionId: UUID, initiatedBy: String = "user") {
        guard let session = sessions.first(where: { $0.id == sessionId }) else {
            GalaxyLog.session("Cannot stop - session not found")
            return
        }

        guard !session.hasExited else {
            GalaxyLog.session("Cannot stop - session already stopped")
            return
        }

        GalaxyLog.session("Stopping session \(session.sessionRef)")

        if session.isDriven, let ledgerSessionId = session.ledgerSessionId {
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: "session:stopped",
                source: "galaxy-app/driven",
                detailData: ["initiated_by": initiatedBy]
            )
        }

        // Mark as user-initiated so handleSessionExited doesn't fire
        // the "exited unexpectedly" notification for intentional stops.
        session.userInitiatedStop = true
        session.stopInitiatedBy = initiatedBy

        // Terminate the process using our tracked PID (sends SIGTERM)
        session.terminateProcess()

        // Switch to terminal so the user sees the stopped state,
        // but only if this is the currently selected session.
        if sessionId == activeSessionId {
            activeTab = .terminal
        }
    }

    func resumeSession(sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else {
            GalaxyLog.session("Cannot resume - session not found")
            return
        }

        guard session.hasExited else {
            GalaxyLog.session("Cannot resume - session is still running")
            return
        }

        // Check if working directory still exists
        if !FileManager.default.fileExists(atPath: session.workingDirectory) {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Cannot Resume Session"
                alert.informativeText = """
                    The working directory for this session no longer \
                    exists:

                    \(session.workingDirectory)

                    You can close this session or copy the resume \
                    command to restart it manually.
                    """
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
            return
        }

        guard !resumingSessionIds.contains(sessionId) else { return }
        resumingSessionIds.insert(sessionId)

        Task { @MainActor in
            defer { self.resumingSessionIds.remove(sessionId) }
            guard case .proceed = await self.releaseConversation(for: session, holders: .ask)
            else { return }
            guard self.sessions.contains(where: { $0.id == sessionId }),
                  session.hasExited
            else { return }
            self.performResume(session)
        }
    }

    /// A driven session's resume, asked for by its owner rather than by
    /// someone at the window: it never shows a dialog and never takes focus.
    /// Answers once it has decided: a conversation still held elsewhere is
    /// refused with the holder's pid unless `stopHolder` says to stop it.
    /// Stopping the holder and resuming follow, and a failure there reaches
    /// the session's watchers as `session.resume:failed`.
    @MainActor
    func resumeDriven(_ session: Session, stopHolder: Bool) async -> DrivenReply {
        guard session.hasExited else {
            return .failure(.init(message: "session is already running"))
        }
        guard FileManager.default.fileExists(atPath: session.workingDirectory) else {
            return .failure(
                .init(message: "working directory no longer exists: \(session.workingDirectory)"))
        }
        guard !resumingSessionIds.contains(session.id) else {
            return .failure(.init(message: "session is already resuming"))
        }
        resumingSessionIds.insert(session.id)

        let holders = await conversationHolders(for: session)
        if let holder = holders.first, !stopHolder {
            resumingSessionIds.remove(session.id)
            return .failure(
                .init(
                    message: "held by pid \(holder.pid)"
                        + " (\(holder.isBackground ? "background" : "interactive"))",
                    holderPid: holder.pid))
        }

        let sessionId = session.id
        Task { @MainActor in
            defer { self.resumingSessionIds.remove(sessionId) }
            if case .failed(let reason) = await self.stopHolders(holders, of: session, policy: .stop) {
                DrivenWatch.publish("session.resume:failed", sessionID: sessionId, detail: ["error": reason])
                return
            }
            guard self.sessions.contains(where: { $0.id == sessionId }), session.hasExited else {
                DrivenWatch.publish(
                    "session.resume:failed", sessionID: sessionId,
                    detail: ["error": "session is no longer resumable"])
                return
            }
            self.performResume(session, activate: false)
        }
        return .success(["id": sessionId.uuidString, "accepted": true])
    }

    private func performResume(_ session: Session, activate: Bool = true) {
        // Check if Claude has this session saved on disk
        let canResume = claudeSessionExists(sessionId: session.claudeSessionId, workingDirectory: session.workingDirectory)

        if canResume {
            GalaxyLog.session("Resuming session \(session.sessionRef) (found in Claude storage)")
        } else {
            GalaxyLog.session(
                "Session \(session.sessionRef) not found in Claude storage, starting fresh"
            )
        }

        // Save outgoing session's view state and switch to terminal
        // so the user sees the resumed session. Restore the incoming
        // session's ledger subtab so it's correct if they visit ledger.
        if activate {
            saveViewState()
            activeTab = .terminal
            activeLedgerSubTab = session.lastActiveLedgerSubTab
        }

        // Create the terminal backend BEFORE resetting hasExited.
        // Setting hasExited = false triggers SwiftUI to swap
        // StoppedSessionView → FocusableTerminalView, which
        // needs session.backend to exist.
        session.ensureBackend()

        // Reset session state
        session.hasExited = false
        session.exitCode = nil
        session.isRunning = false
        session.userInitiatedStop = false
        session.stopInitiatedBy = nil

        // Disable focus reporting (mode 1004) before the view transition.
        // Claude Code enables mode 1004 so the terminal sends ESC[I on focus-in.
        // During resume, the view swap triggers a focus event before the new
        // process is ready to parse it, leaking a stray "I" into the input.
        // The new Claude process will re-enable mode 1004 when it initializes.
        session.backend?.feed(text: "\u{1b}[?1004l")

        // Clear the visible screen before resuming so Claude redraws cleanly.
        // ESC[2J = clear screen, ESC[H = cursor home.
        // Note: ESC[3J (clear scrollback) is intentionally omitted to preserve
        // scroll history across resumes.
        session.backend?.feed(text: "\u{1b}[2J\u{1b}[H")

        // Callbacks are re-wired automatically by the subscription
        // set up in observeBackendLifecycle when this session was
        // originally registered: ensureBackend() above assigned a
        // fresh backend to session.backend, which fired the
        // subscription, which called wireSessionCallbacks on the
        // new backend.

        // Determine executable path: claude-persona for persona sessions, claude for vanilla
        let executablePath: String
        if session.personaName != nil, let cpPath = claudePersonaPath {
            executablePath = cpPath
        } else {
            executablePath = claudePath
        }

        // Start process: --resume if session exists in Claude storage, --session-id if not
        session.startProcess(executablePath: executablePath, resume: canResume)

        // Trigger /galaxy:resume directly off resumeSession()
        // rather than off the timeline.session:resumed socket
        // event. The event-driven path was racy on Galaxy app
        // restart: the event could arrive before the Session
        // model was updated by resumeSession(), causing the
        // EventCoordinator's `isRunning && !hasExited` guard
        // to bail out silently. Firing from inside resumeSession()
        // — after startProcess() — guarantees the model is in a
        // valid state by the time we subscribe.
        //
        // The `session:ready` socket event from the on_resume
        // hook signals that Claude has finished its hook
        // lifecycle — not that it can be typed at. Measured, the
        // gap between the two is the conversation replay, and it
        // scales with the size of the session being restored:
        // ~50ms when this path was written, ~750ms once the
        // session had grown, which is when resume stopped
        // working entirely. Nothing observable from outside the
        // process closes that gap. Protocol flags, bytes
        // received, screen content, output silence and the
        // readiness hook itself were each measured and each
        // reported ready against a prompt that did not exist.
        //
        // So verify rather than predict: the prompt reaching
        // Claude's transcript, or on_user_prompt_submit flipping
        // isInTurn, happens only when Claude actually took it,
        // which no amount of replay latency can fake.
        if canResume {
            session.expectResumeTurn()
            session.awaitResumeReady { [weak session] in
                session?.sendCommand("/galaxy:resume") { outcome in
                    if case .accepted = outcome { return }
                    session?.resumeNotTaken(outcome)
                }
                // The restored screen can come back garbled (a
                // resize artifact on the freshly recreated backend),
                // and only Claude repainting clears it. There's no
                // deterministic "Claude repainted" signal, and the
                // /galaxy:resume turn can run ~20s — too long to wait
                // on — so reflow on a short fixed delay after the
                // command goes out. Tuned timing: raise the delay if
                // the garble sometimes outlives it.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.25
                ) { [weak session] in
                    session?.reflowTerminalBuffer()
                }
            }
        }

        // Make this the active session
        if activate {
            activeSessionId = session.id
        }
        SessionPersistence.shared.markDirty()

        // Update menu state (session is now running, not resumable)
        updateActiveSessionCanResume()
    }

    /// What to do about a process still holding the conversation.
    enum HolderPolicy {
        /// Ask the person, and explain a failed stop in an alert.
        case ask
        /// Stop it without asking; a failure is reported, not shown.
        case stop
    }

    enum ReleaseOutcome {
        case proceed
        case cancelled
        case failed(String)
    }

    /// Move the session onto the newest transcript its conversation continued
    /// into, and stop any Claude Code process still holding it: resumed while
    /// held, Claude Code continues the conversation in yet another transcript.
    @MainActor
    private func releaseConversation(
        for session: Session, holders policy: HolderPolicy
    ) async -> ReleaseOutcome {
        let holders = await conversationHolders(for: session)
        guard !holders.isEmpty else { return .proceed }
        if policy == .ask, !confirmStopHolders(session, holders: holders) {
            return .cancelled
        }
        return await stopHolders(holders, of: session, policy: policy)
    }

    /// The live processes holding any transcript of the session's
    /// conversation, after moving the session onto its newest transcript.
    /// Empty when the listing fails: a failed listing never blocks a resume.
    @MainActor
    private func conversationHolders(for session: Session) async -> [ClaudeSessionHolder] {
        let sessionId = session.claudeSessionId
        let directory = transcriptDirectory(for: session.workingDirectory)
        let chain = await Task.detached {
            ClaudeConversationChain.resolve(sessionId: sessionId, in: directory)
        }.value
        if let newest = chain.last, newest != session.claudeSessionId {
            GalaxyLog.events(
                "Following \(session.sessionRef)'s conversation: "
                + "\(session.claudeSessionId) → \(newest)"
            )
            session.claudeSessionId = newest
            SessionPersistence.shared.markDirty()
        }

        switch await sessionGuard.holders(of: chain) {
        case .none:
            return []
        case .unknown(let reason):
            GalaxyLog.events(
                "Could not list Claude Code sessions before resuming "
                + "\(session.sessionRef): \(reason)"
            )
            return []
        case .found(let found):
            return found
        }
    }

    @MainActor
    private func stopHolders(
        _ holders: [ClaudeSessionHolder], of session: Session, policy: HolderPolicy
    ) async -> ReleaseOutcome {
        for holder in holders {
            do {
                try await sessionGuard.stop(holder)
                GalaxyLog.events(
                    "Stopped \(Self.describe(holder)) to resume \(session.sessionRef)"
                )
            } catch {
                GalaxyLog.events(
                    "Could not stop \(Self.describe(holder)) for "
                    + "\(session.sessionRef): \(error.localizedDescription)"
                )
                guard policy == .ask else {
                    return .failed(
                        "could not stop \(Self.describe(holder)): \(error.localizedDescription)")
                }
                let alert = NSAlert()
                alert.messageText = "Cannot Resume Session"
                alert.informativeText = """
                    This session's conversation is still held by \
                    \(Self.describe(holder)), which could not be stopped:

                    \(error.localizedDescription)
                    """
                    + (holder.id.map {
                        "\n\nRun `claude attach \($0)` in a terminal to open it."
                    } ?? "")
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
                return .failed(error.localizedDescription)
            }
        }
        return .proceed
    }

    private func confirmStopHolders(_ session: Session, holders: [ClaudeSessionHolder]) -> Bool {
        let busy = holders.contains(where: \.isBusy)
        let alert = NSAlert()
        alert.messageText = busy
            ? "Session Is Still Working Elsewhere"
            : "Session Is Still Open Elsewhere"
        let listed = holders.map { "• \(Self.describe($0))" }.joined(separator: "\n")
        alert.informativeText = """
            \(session.displayName)'s conversation is still held by:

            \(listed)

            Resuming it while held would continue it in a new transcript. \
            Stop and Resume ends \(holders.count == 1 ? "that process" : "those processes")\
            \(busy ? " and interrupts the turn in progress" : "").
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Stop and Resume")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func describe(_ holder: ClaudeSessionHolder) -> String {
        let state = holder.isBusy ? ", mid-turn" : ""
        if holder.isBackground {
            return "a Claude Code background session (\(holder.id ?? holder.sessionId), "
                + "pid \(holder.pid)\(state))"
        }
        return "a Claude Code session (pid \(holder.pid)\(state))"
    }

    /// Clear the active session and auto-handoff when Claude settles.
    ///
    /// Reaching for the reset directly, unlike auto-clear, which queues one:
    /// this is a reader asking for a reset while looking at the session, so
    /// there is nothing to order it behind.
    func clearActiveSession() {
        guard let session = activeSession, session.isRunning, !session.hasExited else { return }
        guard !refuseWhileLocked(session, action: "clear") else { return }
        session.sendCommand("/clear")
    }

    /// A lock leaves a person Esc and Stop, and nothing else that writes into
    /// the conversation. Beeps rather than staying silent, since the menu item
    /// itself stays enabled.
    private func refuseWhileLocked(_ session: Session, action: String) -> Bool {
        guard let reason = session.inputLockReason else { return false }
        GalaxyLog.submit("refused \(action) of \(session.sessionRef): \(reason)")
        NSSound.beep()
        return true
    }

    /// Compact the active session and auto-handoff when Claude settles.
    ///
    /// The scrollback trim, the unverified send and the post-reset handoff all
    /// belong to the reset itself and are applied where it is written, so this
    /// and every other route to a reset — the menu, auto-clear, a queued one —
    /// get the same treatment without each restating it.
    func compactActiveSession() {
        guard let session = activeSession, session.isRunning, !session.hasExited else { return }
        guard !refuseWhileLocked(session, action: "compact") else { return }
        session.sendCommand("/compact")
    }

    /// Build the turn state file path for a session.
    /// Matches Crystal TurnState module:
    /// ~/.claude/galaxy/ledger/turn-state/{claude_session_id}.json
    private func turnStateFilePath(
        for session: Session
    ) -> String {
        let home = NSHomeDirectory()
        return "\(home)/.claude/galaxy/ledger/turn-state"
            + "/\(session.claudeSessionId).json"
    }

    /// Read and parse the turn state file for a session.
    /// Returns (uuid, user_message) or nil if file is
    /// missing or unreadable.
    private func readTurnState(
        for session: Session
    ) -> (uuid: String, userMessage: String)? {
        let path = turnStateFilePath(for: session)
        let fm = FileManager.default
        guard fm.fileExists(atPath: path),
              let data = fm.contents(atPath: path),
              let dict = try? JSONSerialization.jsonObject(
                  with: data
              ) as? [String: Any],
              let uuid = dict["uuid"] as? String,
              let msg = dict["user_message"] as? String
        else { return nil }
        return (uuid: uuid, userMessage: msg)
    }

    /// Record `turn:interrupted` in response to the user
    /// pressing Esc with the session pane focused while a
    /// turn is active. Called from
    /// `TerminalHostView.setupKeyEventMonitor`. The
    /// keystroke is the trigger — no buffer scan, no
    /// polling, no debounce timer. Idempotency comes for
    /// free: the TurnState file is deleted here, so
    /// subsequent rapid Esc presses against the same turn
    /// read TurnState as nil and bail.
    ///
    /// The recorded event flows back through the socket as
    /// `timeline.turn:interrupted`, which EventCoordinator
    /// translates into `session.endTurn()` — that's what
    /// stops the dot and closes the timeline bar.
    ///
    /// An interrupt is also where a message queued mid-turn
    /// gets picked up, and this is the earliest anything
    /// knows that: no Stop hook fires on this path, leaving
    /// the agent's first line of text as the only other
    /// signal — 17 seconds later when measured. So the
    /// ledger is asked to open that turn as soon as the
    /// interrupt itself is recorded.
    func recordEscapeInterrupt(for session: Session) {
        // Taken first: this runs in the key monitor before Escape reaches
        // the terminal, so it precedes the dequeue the interrupt causes.
        let endedAt = Date()

        guard let ledgerSessionId = session.ledgerSessionId
        else { return }
        guard let captured = readTurnState(for: session)
        else { return }

        // Cleared before the event is recorded rather than
        // after, so the opener below cannot find the turn it
        // replaces still looking live and decline to open.
        try? FileManager.default.removeItem(
            atPath: turnStateFilePath(for: session)
        )

        let claudeSessionId = session.claudeSessionId
        let transcript = transcriptPath(for: session)

        // Who interrupted matters only where a driver could have; ordinary
        // sessions record what they always did.
        var detail: [String: Any] = ["user_message": captured.userMessage]
        if session.isDriven { detail["initiated_by"] = "user" }

        TimelineService.record(
            ledgerSessionId: ledgerSessionId,
            eventType: "turn:interrupted",
            source: "galaxy-app",
            durationIdentifier:
                "turn--\(captured.uuid)",
            detailData: detail
        ) {
            // Ordered, not merely queued. Both events reach
            // Galaxy through the socket, and a start that
            // overtook this end would be read as the end of
            // the turn it just opened — a dot dark for the
            // whole turn, which is the bug this fixes.
            LedgerCommandService.openQueuedTurn(
                claudeSessionId: claudeSessionId,
                transcriptPath: transcript,
                endedAt: endedAt,
                source: "galaxy-app/interrupt"
            )
        }
    }

    /// Called when a turn ends (socket event, interrupt detection,
    /// or fallback timer). Handles all turn-end consumers with the
    /// correct turn duration.
    private func handleTurnEnd(
        for session: Session,
        duration: TimeInterval?
    ) {
        let settings = SettingsManager.shared.settings
        let turnDuration = duration ?? 0

        let isViewingThisSession =
            session.id == activeSessionId
            && activeTab == .terminal
            && isWindowFocused

        // A turn ending is only worth flagging if it ran long enough to have
        // been worth waiting for — the extra condition this path has and the
        // other two do not.
        if SessionAlerts.marksUnreadAtTurnEnd(
            isDriven: session.isDriven, turnDuration: turnDuration
        ) {
            markAttentionWanted(for: session)
        }

        // Session Idle notification
        if settings.notifySessionIdle
            && !isViewingThisSession
        {
            let minBusy = TimeInterval(
                settings.notifySessionIdleMinBusy
            )
            if turnDuration >= minBusy {
                let minIdle = TimeInterval(
                    settings.notifySessionIdleMinIdle
                )
                pendingIdleNotificationTimers[session.id]?
                    .invalidate()
                pendingIdleNotificationTimers[session.id] =
                    Timer.scheduledTimer(
                        withTimeInterval: minIdle,
                        repeats: false
                    ) { [weak self] _ in
                        guard let self else { return }
                        self.pendingIdleNotificationTimers
                            .removeValue(forKey: session.id)

                        // Re-check: still idle and not viewing?
                        guard !session.isInTurn
                        else { return }
                        let stillViewing =
                            session.id == self.activeSessionId
                            && self.activeTab == .terminal
                            && self.isWindowFocused
                        guard !stillViewing else { return }

                        // Play user-configured sound. Gated on
                        // the same !stillViewing check as the
                        // notification so the audio nudge stays
                        // 1:1 with the banner.
                        SettingsManager.shared.playSound(
                            SettingsManager.shared.settings
                                .notifySessionIdleSound,
                            for: session,
                            isDriven: session.isDriven
                        )

                        NotificationService.shared
                            .notifySessionIdle(
                                sessionId: session.id,
                                displayName:
                                    session.displayName,
                                responsePreview:
                                    self.lastResponsePreview(
                                        for: session
                                    ),
                                contextPct:
                                    session
                                    .ledgerContextPercentage,
                                linesAdded:
                                    session.ledgerLinesAdded,
                                linesRemoved:
                                    session.ledgerLinesRemoved,
                                isDriven: session.isDriven
                            )
                    }
            }
        }

        // Auto-clear
        //
        // Deliberately no `guard settings.autoClearEnabled` ahead of the
        // policy: the re-arm applies whether or not the feature is switched
        // on, so short-circuiting here would leave a session that spent its
        // crossing while enabled unable to earn another one.
        //
        // Nothing is deferred here any more, where three conditions used to be.
        // Each of them was a way of asking "is there work a reset would land in
        // front of", and the queue answers that by construction now: a clear
        // enqueued behind a waiting message goes out behind it, in the order
        // both were added, instead of being skipped and reconsidered a turn
        // later. Ordering something is a stronger guarantee than declining to
        // do it and hoping the next attempt finds a quieter moment.
        //
        // The one case worth naming, since it is the price: a message composed
        // *after* a clear is queued now lands after that clear, in the context
        // the clear made. The window is one turn end wide and the row is
        // visible in the modal the whole time.
        let decision = AutoClearPolicy.decide(
            contextPercentage: session.ledgerContextPercentage,
            threshold: settings.autoClearThreshold,
            enabled: settings.autoClearEnabled,
            armed: session.autoClearArmed
        )
        session.autoClearArmed = decision.armed

        guard decision.clear,
              let contextPct = session.ledgerContextPercentage
        else { return }

        // On the submit channel, beside the /clear it is about to send, so an
        // auto-clear and the command it issues read as one exchange. NSLog
        // put this in the unified log, where this app's output does not
        // surface at all — the one action with no acceptance report coming
        // for it was also the one leaving no trace anyone could read.
        GalaxyLog.submit(
            String(
                format: "auto-clearing %@ — context at %.0f%%",
                session.sessionRef, contextPct)
        )

        if settings.notifyAutoClearOccurred
            && !isViewingThisSession
        {
            NotificationService.shared
                .notifyAutoClearOccurred(
                    sessionId: session.id,
                    displayName: session.displayName,
                    contextPct: Int(contextPct),
                    isDriven: session.isDriven
                )
        }

        // Queued rather than sent, and `.standalone` is load-bearing: an agent
        // reads one command per prompt, so a `/clear` merged behind prose under
        // a `---` separator is read as argument text and silently does nothing
        // — the context stays full, the crossing has been spent, and nothing
        // reports a failure.
        session.enqueueMessage(
            "/clear",
            sourceLabel: "Auto-clear",
            origin: .galaxy,
            delivery: .standalone
        )
    }

    /// Extract a preview of the last assistant response by reading
    /// the session's transcript JSONL file on disk. Scans backwards
    /// from the end to find the most recent assistant message, then
    /// extracts text blocks from its content array.
    ///
    /// This is more reliable than ledger enrichment data at idle time
    /// because Claude Code writes the transcript entry synchronously
    /// before redrawing the prompt, whereas enrichment runs async.
    private func lastResponsePreview(for session: Session) -> String? {
        let transcriptPath = self.transcriptPath(for: session)
        guard FileManager.default.fileExists(atPath: transcriptPath)
        else { return nil }

        // Read the last chunk of the file — assistant messages are
        // typically in the final few KB even for large transcripts.
        guard let fileHandle = FileHandle(forReadingAtPath: transcriptPath)
        else { return nil }
        defer { fileHandle.closeFile() }

        let fileSize = fileHandle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, 32_768)
        fileHandle.seek(toFileOffset: fileSize - readSize)
        let tailData = fileHandle.readDataToEndOfFile()

        guard let tail = String(data: tailData, encoding: .utf8)
        else { return nil }

        // Scan lines in reverse to find the last assistant entry
        let lines = tail.components(separatedBy: .newlines)
        for line in lines.reversed() {
            let trimmed = line.trimmingCharacters(
                in: .whitespaces
            )
            guard !trimmed.isEmpty,
                  trimmed.hasPrefix("{") else { continue }

            guard let data = trimmed.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(
                      with: data
                  ) as? [String: Any],
                  entry["type"] as? String == "assistant",
                  let message = entry["message"] as? [String: Any]
            else { continue }

            // Extract text from content blocks
            let text: String
            if let blocks = message["content"] as? [[String: Any]] {
                text = blocks.compactMap { block -> String? in
                    guard block["type"] as? String == "text"
                    else { return nil }
                    return block["text"] as? String
                }.joined(separator: " ")
            } else if let str = message["content"] as? String {
                text = str
            } else {
                continue
            }

            guard !text.isEmpty else { continue }
            return truncateForNotification(text)
        }

        return nil
    }

    /// Build the path to a session's Claude Code transcript file.
    private func transcriptPath(for session: Session) -> String {
        let escapedPath = session.workingDirectory
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ".", with: "-")
        let home = NSHomeDirectory()
        return "\(home)/.claude/projects/\(escapedPath)"
            + "/\(session.claudeSessionId).jsonl"
    }

    /// Collapse whitespace and truncate text for a notification
    /// banner. Breaks at the last word boundary for readability.
    private func truncateForNotification(
        _ text: String,
        limit: Int = 100
    ) -> String {
        let cleaned = text
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .replacingOccurrences(
                of: "\\s+",
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespaces)

        if cleaned.count <= limit { return cleaned }
        let truncated = String(cleaned.prefix(limit))
        if let lastSpace = truncated.lastIndex(of: " ") {
            return String(truncated[..<lastSpace]) + "…"
        }
        return truncated + "…"
    }

    /// Claude stores session data in ~/.claude/projects/<escaped-path>/<session-id>.jsonl
    /// Path escaping: /Users/foo.bar/baz becomes -Users-foo-bar-baz (slashes AND dots become dashes)
    private func transcriptDirectory(for workingDirectory: String) -> URL {
        let escapedPath = workingDirectory
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ".", with: "-")
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects")
            .appendingPathComponent(escapedPath)
    }

    /// Check if Claude has a session saved on disk for the given session ID and working directory
    private func claudeSessionExists(sessionId: String, workingDirectory: String) -> Bool {
        let claudeDir = transcriptDirectory(for: workingDirectory)

        // Check for the actual session data file (not just the index)
        let sessionFile = claudeDir.appendingPathComponent("\(sessionId).jsonl")
        let exists = FileManager.default.fileExists(atPath: sessionFile.path)

        GalaxyLog.session(
            "Session file \(sessionId).jsonl \(exists ? "found" : "not found")"
            + " at \(claudeDir.path)"
        )
        return exists
    }

    // MARK: - View State Save/Restore

    // MARK: - Navigation history delegation
    //
    // Thin forwarders to the active session's NavigationCoordinator.
    // Menu actions and chrome buttons call these rather than reach
    // into Session directly, so "no active session" is handled in
    // one place.

    var canNavigateBack: Bool {
        activeSession?.navigationCoordinator.history.canGoBack
            ?? false
    }

    var canNavigateForward: Bool {
        activeSession?.navigationCoordinator
            .history.canGoForward ?? false
    }

    func navigateBack() {
        activeSession?.navigationCoordinator.navigateBack()
    }

    func navigateForward() {
        activeSession?.navigationCoordinator.navigateForward()
    }

    /// Save the current tab/subtab state to the outgoing session.
    private func saveViewState() {
        guard let session = activeSession else { return }
        session.lastActiveTab = activeTab
        session.lastActiveLedgerSubTab = activeLedgerSubTab
    }

    /// True while `activeTab` is being set from a session's own remembered tab
    /// rather than by a reader choosing a tab.
    ///
    /// `activeTab` is one global value and a session switch assigns it from the
    /// incoming session's `lastActiveTab`, so switching from a session on
    /// Terminal to one on Files moves the global from `.terminal` to `.files`
    /// while neither session's own tab changed at all. Anything keyed on
    /// entering a tab has to tell those apart, and the assignment below is the
    /// one place a restore happens.
    ///
    /// Read synchronously from a `$activeTab` subscriber, which is safe because
    /// `@Published` fires during the assignment rather than after it.
    private(set) var isRestoringTab = false

    /// Restore tab/subtab state from the incoming session.
    private func restoreViewState(for session: Session) {
        isRestoringTab = true
        activeTab = session.lastActiveTab
        isRestoringTab = false
        activeLedgerSubTab = session.lastActiveLedgerSubTab
        drainPendingShows(for: session)
    }

    /// Record an artifact.show intent for a session the user
    /// isn't currently viewing. Overrides that session's
    /// remembered tab to `.artifacts` so the regular tab
    /// restore path lands the user on the right tab when they
    /// later switch to it. Queues the artifact number for the
    /// drain step in `restoreViewState`.
    func queueArtifactShow(
        sessionId: UUID, number: Int32
    ) {
        guard let session = sessions.first(
            where: { $0.id == sessionId }
        ) else { return }
        session.lastActiveTab = .artifacts
        pendingArtifactBySession[sessionId] = number
    }

    /// Drain any queued show intents for the incoming
    /// session. Called after restoreViewState has set
    /// activeTab — the pending number fires the same
    /// published-property that ArtifactsView already
    /// watches, so the reader opens without any additional
    /// plumbing.
    private func drainPendingShows(for session: Session) {
        if let num = pendingArtifactBySession.removeValue(
            forKey: session.id
        ) {
            pendingArtifactShow = num
        }
    }

    func switchTo(sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
        guard activeSessionId != sessionId else {
            return
        }

        // Suppress navigation history recording on both the
        // outgoing and incoming sessions across the state
        // shuffle below. Without this, the save/restore/drain
        // sequence would push spurious entries into history.
        activeSession?.navigationCoordinator
            .suppressForSessionSwitch()
        session.navigationCoordinator
            .suppressForSessionSwitch()

        saveViewState()
        activeSessionId = sessionId
        restoreViewState(for: session)

        SessionPersistence.shared.markDirty()

        // Clear unread indicator immediately on switch.
        // Done here rather than solely in SessionRow's onChange(of: isSelected)
        // to avoid gesture disambiguation delays when double-click gestures
        // exist on child views. Only clears when on the terminal tab — viewing
        // Ledger keeps the indicator visible.
        let hadUnread = session.hasUnreadResponse
        let clearAllowed = isWindowFocused && activeTab == .terminal
        if hadUnread && clearAllowed {
            session.hasUnreadResponse = false
            updateDockBadge()
        }

        // Update menu state for the newly active session
        updateActiveSessionCanResume()
    }

    /// `initiatedBy` is `"user"` from the UI and `"driver"` from the session's
    /// owner, as on `stopSession`.
    func closeSession(sessionId: UUID, initiatedBy: String = "user") {
        // Filter-list index for "next session to select" math
        // (skips markers, so closing a session next to a marker
        // hops to the next/prev session, not the marker).
        let sessionList = sessions
        guard let sessionIndex = sessionList.firstIndex(
            where: { $0.id == sessionId }
        ) else { return }

        // sidebarItems index for the actual removal (interleaved
        // with markers — must come from the unified list so
        // adjacent markers stay put when a session is removed).
        guard let itemIndex = sidebarItems.firstIndex(where: {
            $0.session?.id == sessionId
        }) else { return }

        GalaxyLog.session("closeSession called for session \(sessionId.uuidString)")

        // Straight to the watchers rather than back through the timeline: the
        // recorded event returns after the session has left the sidebar, when
        // nothing maps it to a session any more.
        if sessionList[sessionIndex].isDriven {
            if let ledgerSessionId = sessionList[sessionIndex].ledgerSessionId {
                TimelineService.record(
                    ledgerSessionId: ledgerSessionId,
                    eventType: "session:dismissed",
                    source: "galaxy-app/driven",
                    detailData: ["initiated_by": initiatedBy]
                )
            }
            DrivenWatch.finish(
                "session:dismissed", sessionID: sessionId, detail: ["initiated_by": initiatedBy])
        }

        // Archive the session before removal
        let archived = PersistedClosedSession(
            session: sessionList[sessionIndex].toPersistedState(),
            closedAt: Date()
        )
        closedSessions.insert(archived, at: 0)

        // Trim archive if over retention limit
        if closedSessions.count > Self.closedSessionRetentionLimit {
            closedSessions = Array(closedSessions.prefix(Self.closedSessionRetentionLimit))
        }

        // Determine next session to select (prefer next, fall back to previous).
        // Uses session-filter indexing so markers are skipped over
        // — a session adjacent to a marker hops to the next real
        // session, not to the marker (markers aren't selectable).
        var nextActiveId: UUID? = nil
        if sessionList.count > 1 {
            if sessionIndex < sessionList.count - 1 {
                nextActiveId = sessionList[sessionIndex + 1].id
            } else {
                nextActiveId = sessionList[sessionIndex - 1].id
            }
        }

        // Notify observers before removal (e.g., EventCoordinator cache cleanup)
        onSessionClosed?(sessionId)

        // A restored session reuses this id, and would otherwise inherit a
        // delivery waiting on the object being dropped here.
        DrivenInputDelivery.shared.drop(sessionID: sessionId)

        // Clean up pending notification timers. The auto-clear latch needs no
        // cleanup here — it lives on the session, and goes when it does.
        pendingIdleNotificationTimers[sessionId]?.invalidate()
        pendingIdleNotificationTimers.removeValue(forKey: sessionId)
        NotificationService.shared.sessionClosed(sessionId)

        // Clear session callbacks to stop turn state machine activity
        let session = sessionList[sessionIndex]
        session.onTurnStart = nil
        session.onTurnEnd = nil

        // Cancel the backend lifecycle observer so it doesn't
        // re-wire callbacks on any post-removal backend churn.
        backendSubs.removeValue(forKey: session.id)

        // Remove the session item from the unified list (this
        // deallocates the backend, which kills the process).
        sidebarItems.remove(at: itemIndex)
        SessionPersistence.shared.markDirty()
        updateDockBadge()

        // Update active session and restore the next session's view state
        if activeSessionId == sessionId {
            activeSessionId = nextActiveId
            if let nextId = nextActiveId,
               let nextSession = sessions.first(where: { $0.id == nextId })
            {
                restoreViewState(for: nextSession)
            } else {
                // No session left to be the active surface, so no
                // artifacts view will notice that the diff it was
                // holding the sessions panel for is gone. Its own
                // `closeReader` ran on unmount and was correctly
                // declined by the active-session guard.
                SidebarPreferences.shared.clearAllConditions()
            }
        }

        GalaxyLog.session("Session removed, remaining count: \(sessions.count)")
    }

    /// Present a confirmation dialog and dismiss the session if confirmed.
    /// Called by both ⌘⇧W menu action and the hover X button on stopped sessions.
    func confirmAndDismissSession(sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }

        // Only allow dismissal of stopped sessions
        guard session.hasExited else {
            GalaxyLog.session("Cannot dismiss — session is still running")
            return
        }

        guard let window = SheetAlert.hostWindow() else { return }

        SheetAlert.confirm(
            in: window,
            message: "Confirm dismiss session?",
            detail: """
                "\(session.displayName)" will be removed \
                from the sidebar.
                """,
            confirm: "Confirm"
        ) { [weak self] in
            self?.closeSession(sessionId: sessionId)
        }
    }

    /// Restore a previously closed session to the sidebar.
    /// Creates a new stopped Session from the archived state,
    /// appends to the bottom of the sidebar, and makes it active unless
    /// `activate` is false, as for a driver restoring its own session.
    func restoreSession(
        closedSession: PersistedClosedSession,
        activate: Bool = true,
        initiatedBy: String = "user"
    ) {
        // Remove from closed archive
        closedSessions.removeAll { $0.session.id == closedSession.session.id }

        // Create stopped session from persisted state
        let session = Session(restoring: closedSession.session)
        sidebarItems.append(.session(session))
        if session.isDriven {
            Session.manualSendRefusalChanged()
            session.whenLedgerSessionKnown { ledgerSessionId in
                TimelineService.record(
                    ledgerSessionId: ledgerSessionId,
                    eventType: "session:restored",
                    source: "galaxy-app/driven",
                    detailData: ["initiated_by": initiatedBy]
                )
            }
        }
        // Observe backend lifecycle so callbacks wire
        // automatically when the user later resumes this session.
        observeBackendLifecycle(for: session)

        if activate {
            // Save outgoing session's view state, then activate restored session
            saveViewState()
            activeSessionId = session.id
            activeTab = .terminal
            activeLedgerSubTab = .identifiers
        }

        SessionPersistence.shared.markDirty()

        GalaxyLog.session(
            "Restored session \(session.sessionRef) (\(session.displayName)),"
            + " closed sessions remaining: \(closedSessions.count)"
        )
    }

    /// Whether there's a previous session to switch to (not at top of list)
    var canSwitchToPreviousSession: Bool {
        guard sessions.count > 1,
              let currentId = activeSessionId,
              let currentIndex = sessions.firstIndex(where: { $0.id == currentId }) else { return false }
        return currentIndex > 0
    }

    /// Whether there's a next session to switch to (not at bottom of list)
    var canSwitchToNextSession: Bool {
        guard sessions.count > 1,
              let currentId = activeSessionId,
              let currentIndex = sessions.firstIndex(where: { $0.id == currentId }) else { return false }
        return currentIndex < sessions.count - 1
    }

    /// Switch to the previous session in the list (no wrap)
    func switchToPreviousSession() {
        guard canSwitchToPreviousSession,
              let currentId = activeSessionId,
              let currentIndex = sessions.firstIndex(where: { $0.id == currentId }) else { return }

        switchTo(sessionId: sessions[currentIndex - 1].id)
    }

    /// Switch to the next session in the list (no wrap)
    func switchToNextSession() {
        guard canSwitchToNextSession,
              let currentId = activeSessionId,
              let currentIndex = sessions.firstIndex(where: { $0.id == currentId }) else { return }

        switchTo(sessionId: sessions[currentIndex + 1].id)
    }

    /// Switch to the previous tab (stops at first boundary)
    func switchToPreviousTab() {
        let allTabs = SessionTab.allCases
        guard let currentIndex = allTabs.firstIndex(of: activeTab),
              currentIndex > allTabs.startIndex else { return }
        activeTab = allTabs[allTabs.index(before: currentIndex)]
    }

    /// Switch to the next tab (stops at last boundary)
    func switchToNextTab() {
        let allTabs = SessionTab.allCases
        guard let currentIndex = allTabs.firstIndex(of: activeTab) else { return }
        let nextIndex = allTabs.index(after: currentIndex)
        guard nextIndex < allTabs.endIndex else { return }
        activeTab = allTabs[nextIndex]
    }

    /// The session a `FileSet` owner id names.
    ///
    /// The id is `Session.id.uuidString`. Spelled once here because the string
    /// form has two spellings in this app — `claudeSessionId` is the lowercased
    /// one — and two of them reaching `FileSets.group(forOwner:)` would give one
    /// session two groups of sets.
    func session(forOwnerID ownerID: String) -> Session? {
        guard let uuid = UUID(uuidString: ownerID) else { return nil }
        return sessions.first(where: { $0.id == uuid })
    }

    /// Switch to the previous inner tab within the active view (stops at first boundary)
    func switchToPreviousInnerTab() {
        switch activeTab {
        case .ledger:
            let allTabs = LedgerSubTab.allCases
            guard let currentIndex = allTabs.firstIndex(of: activeLedgerSubTab),
                  currentIndex > allTabs.startIndex else { return }
            activeLedgerSubTab = allTabs[allTabs.index(before: currentIndex)]
        // The file strip is the second inner-tab axis, and the only one that is
        // not a fixed enum — so it steps through the set rather than through
        // `allCases`, and the boundary it stops at is whatever is open.
        // `assumeIsolated` rather than a hop: both cyclers are menu actions and
        // this type is main-actor by discipline without saying so, which is why
        // the assumption has to be spelled here rather than inherited.
        case .files:
            MainActor.assumeIsolated {
                GalaxyFilesModel.shared.selectPreviousInnerTab()
            }
        // Exhaustive rather than defaulted. Both the menu item and the cheat
        // sheet enable ⌘H/⌘L off `SessionTab.hasInnerTabs`, so a view that
        // claims inner tabs and is not answered here gets an enabled menu
        // item, a documented keystroke, and nothing happening.
        case .terminal, .timeline, .agents, .artifacts:
            break
        }
    }

    /// Switch to the next inner tab within the active view (stops at last boundary)
    func switchToNextInnerTab() {
        switch activeTab {
        case .ledger:
            let allTabs = LedgerSubTab.allCases
            guard let currentIndex = allTabs.firstIndex(of: activeLedgerSubTab) else { return }
            let nextIndex = allTabs.index(after: currentIndex)
            guard nextIndex < allTabs.endIndex else { return }
            activeLedgerSubTab = allTabs[nextIndex]
        case .files:
            MainActor.assumeIsolated {
                GalaxyFilesModel.shared.selectNextInnerTab()
            }
        case .terminal, .timeline, .agents, .artifacts:
            break
        }
    }

    /// Swap two items in the sidebar (used during drag-to-reorder).
    /// Operates on sidebarItems, so sessions and markers swap
    /// interchangeably — the drag coordinator's index-based math
    /// stays valid because all rows have the same height.
    func swapItems(_ indexA: Int, _ indexB: Int) {
        guard indexA >= 0 && indexA < sidebarItems.count else { return }
        guard indexB >= 0 && indexB < sidebarItems.count else { return }
        sidebarItems.swapAt(indexA, indexB)
        SessionPersistence.shared.markDirty()
    }

    // MARK: - Sidebar changes

    /// The sidebar as `SidebarPlanner` decides against it.
    func sidebarEntries() -> [SidebarEntry] {
        sidebarItems.map { item in
            switch item {
            case .session(let s):
                return .session(
                    s.id, name: s.sidebarTitle, owner: s.driven?.owner, token: s.driven?.token)
            case .marker(let m):
                return m.toPersistedState().entry
            }
        }
    }

    /// Puts the sidebar in the decided order in one assignment, saves once,
    /// and records the change. Refused rather than applied when the change
    /// would drop or invent a session: it was decided against a sidebar that
    /// has since changed, and applying it would lose a session.
    func applySidebar(_ change: SidebarChange) -> Result<Void, DrivenFailure> {
        let current = Dictionary(sidebarItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let decided = Set(change.rows.filter { $0.kind == .session }.map(\.id))
        guard decided == Set(sessions.map(\.id)) else {
            return .failure(.init(message: "the sidebar changed while this was decided; try again"))
        }
        sidebarItems = change.rows.map { row in
            if let item = current[row.id] {
                if case .marker(let marker) = item {
                    if marker.name != row.name { marker.name = row.name }
                    if marker.emoji != row.emoji { marker.emoji = row.emoji }
                }
                return item
            }
            var digest: String?
            if case .digest(let value) = row.key { digest = value }
            return .marker(
                SessionMarker(
                    id: row.id, name: row.name, emoji: row.emoji,
                    createdBy: row.owner, tokenDigest: digest))
        }
        SessionPersistence.shared.markDirty()
        recordSidebar(change.events)
        return .success(())
    }

    /// Every change reaches the sidebar's watchers; a session's move also
    /// gets a row in its own timeline, which its watchers then hear of.
    func recordSidebar(_ events: [SidebarEvent]) {
        for event in events {
            DrivenWatch.publishSidebar(event.type, detail: event.detail)
            guard let sessionID = event.sessionID,
                let session = sessions.first(where: { $0.id == sessionID })
            else { continue }
            let detail = event.detail
            session.whenLedgerSessionKnown { ledgerSessionId in
                TimelineService.record(
                    ledgerSessionId: ledgerSessionId,
                    eventType: event.type,
                    source: "galaxy-app/sidebar",
                    detailData: detail
                )
            }
        }
    }

    // MARK: - Marker CRUD

    /// Append a new marker to the bottom of the sidebar.
    /// Empty names and empty emojis are both allowed; an empty
    /// marker (no name, no emoji) renders as just the flanking
    /// horizontal lines.
    func createMarker(name: String, emoji: String = "") {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let change = SidebarPlanner.createMarker(
            name: trimmed, emoji: emoji, at: .last, by: .user, createdBy: nil, token: nil,
            in: sidebarEntries())
        if case .success(let change) = change { _ = applySidebar(change) }
    }

    /// Kelly's edit in the window: name and emoji together.
    func renameMarker(markerId: UUID, name: String, emoji: String) {
        let change = SidebarPlanner.renameMarker(
            markerId, name: name.trimmingCharacters(in: .whitespacesAndNewlines), emoji: emoji,
            by: .user, in: sidebarEntries())
        if case .success(let change) = change { _ = applySidebar(change) }
    }

    /// Remove a marker from the sidebar. Idempotent — no-ops if
    /// the id is not found (e.g., double-click on the X).
    func removeMarker(markerId: UUID) {
        let change = SidebarPlanner.removeMarker(markerId, by: .user, in: sidebarEntries())
        if case .success(let change) = change { _ = applySidebar(change) }
    }

    /// Present a confirmation dialog and remove the marker if
    /// confirmed. Mirrors `confirmAndDismissSession`. Includes
    /// the emoji in the displayed name when set, so the user
    /// can confirm they're deleting the right marker.
    func confirmAndRemoveMarker(markerId: UUID) {
        guard let marker = markers.first(where: {
            $0.id == markerId
        }) else { return }
        guard let window = SheetAlert.hostWindow() else { return }

        let displayName: String
        if !marker.emoji.isEmpty && !marker.name.isEmpty {
            displayName = "\"\(marker.emoji) \(marker.name)\""
        } else if !marker.emoji.isEmpty {
            displayName = "\"\(marker.emoji)\""
        } else if !marker.name.isEmpty {
            displayName = "\"\(marker.name)\""
        } else {
            displayName = "this marker"
        }

        SheetAlert.confirm(
            in: window,
            message: "Remove marker?",
            detail: "\(displayName) will be removed from the sidebar.",
            confirm: "Remove"
        ) { [weak self] in
            self?.removeMarker(markerId: markerId)
        }
    }

    /// Update the dock badge to reflect the current unread session count.
    /// Only updates when the showDockBadge setting is enabled.
    /// Must be called on the main thread (NSDockTile is AppKit).
    /// Whether the user is demonstrably looking at this session right now.
    ///
    /// The one predicate both directions of the attention rule are written
    /// against: something is worth flagging when this is false, and worth
    /// forgetting when it becomes true. It was previously spelled out at each of
    /// four call sites, which is how the two directions drift apart.
    func isViewing(_ session: Session) -> Bool {
        session.id == activeSessionId
            && activeTab == .terminal
            && isWindowFocused
    }

    /// Note that a session wants attention, if anything would show it.
    ///
    /// Called for every event that means "Claude needs you" — a turn ending, a
    /// PTY bell, a permission prompt. Each of those had its own copy of this,
    /// identical but for the turn case's extra minimum-duration guard, and two
    /// of the three carried the same copy-pasted comment explaining that they
    /// mirrored the first.
    ///
    /// Silent when neither cue is enabled: with no dot and no badge there is
    /// nothing to mark, and setting the flag anyway would leave state that only
    /// surfaces later if a setting is switched on. A driven session is never
    /// marked, so it never counts toward the dock badge either.
    func markAttentionWanted(for session: Session) {
        guard SessionAlerts.marksUnread(isDriven: session.isDriven) else { return }
        let settings = SettingsManager.shared.settings
        let anythingWouldShowIt = settings.showUnreadIndicator
            || settings.showDockBadge

        guard anythingWouldShowIt, !isViewing(session) else { return }
        session.hasUnreadResponse = true
    }

    func updateDockBadge() {
        guard SettingsManager.shared.settings.showDockBadge else {
            NSApp.dockTile.badgeLabel = nil
            return
        }

        let unreadCount = sessions.filter { $0.hasUnreadResponse }.count
        NSApp.dockTile.badgeLabel = unreadCount > 0 ? "\(unreadCount)" : nil
    }

    /// Extract notification body text from a turn event.
    /// For turn-ending events, prefer assistant_response.
    /// For turn:initiated, use user_message.
    private static func bellNotificationBody(
        from event: TimelineEvent?
    ) -> String? {
        guard let event = event,
              let detailData = event.detailData,
              let data = detailData.data(using: .utf8),
              let dict = try? JSONSerialization
                  .jsonObject(with: data)
                  as? [String: Any]
        else { return nil }

        let text: String?
        switch event.eventType {
        case "turn:completed", "turn:continued":
            text = dict["assistant_response"] as? String
                ?? dict["user_message"] as? String
        case "turn:failed", "turn:interrupted",
             "turn:abandoned":
            text = dict["assistant_response"] as? String
                ?? dict["user_message"] as? String
        case "turn:initiated":
            text = dict["user_message"] as? String
        default:
            text = nil
        }

        guard let raw = text, !raw.isEmpty else {
            return nil
        }

        let cleaned = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        if cleaned.count > 150 {
            return String(cleaned.prefix(147)) + "…"
        }
        return cleaned
    }

    /// Flash this session's sidebar row on the shared cadence — three flashes
    /// of equal length, not the decreasing ones this comment used to claim.
    ///
    /// Unconditional. The debounce lives one level up in `handleBell(for:)` so
    /// the whole pipeline is gated together rather than just the flash — and the
    /// cadence relies on that, having no overlap protection of its own.
    private func triggerVisualBell(for session: Session) {
        // The rhythm is shared; where it renders is not. This drives the
        // session's flag and the sidebar row picks it up from there.
        //
        // Weakly held: the sequence outlives its own scheduling by more than a
        // second, and a session torn down inside that window should stop being
        // flashed rather than be kept alive to finish.
        VisualBellCadence.standard.run { [weak session] active in
            session?.visualBellActive = active
        }
    }

    /// Subscribe to a session's `$backend` so the callback set
    /// below (`wireSessionCallbacks`) fires automatically whenever
    /// the backend is (re)created. One subscription per session,
    /// established when the session is first registered. Survives
    /// stop → resume cycles — `releaseBackend` writes nil
    /// (subscriber ignores) and `ensureBackend` writes a new
    /// backend (subscriber re-wires). Removed in `removeSession`.
    private func observeBackendLifecycle(for session: Session) {
        backendSubs[session.id] = session.$backend
            .sink { [weak self, weak session] newBackend in
                guard let self = self,
                      let session = session,
                      let backend = newBackend else { return }
                self.wireSessionCallbacks(
                    for: session, backend: backend
                )
            }
    }

    /// Single source of truth for wiring SessionManager-owned
    /// callbacks on a session's terminal backend. Called by the
    /// observer set up in `observeBackendLifecycle(for:)` every
    /// time `session.backend` transitions to non-nil.
    ///
    /// Idempotent: each call replaces any prior wiring on the
    /// current backend, so stacking calls doesn't leak handlers.
    /// Session-level callbacks (onTurnStart, onTurnEnd) persist
    /// across backend recreation but are re-assigned here for
    /// parity with pre-refactor behavior.
    private func wireSessionCallbacks(
        for session: Session,
        backend: TerminalBackend
    ) {
        // Process exit callback — the backend conforms to
        // `LocalProcessTerminalViewDelegate` directly (e.g.
        // `SwiftTermBackend`) and exposes a Galaxy-typed
        // `onProcessTerminated` hook that we wire here. Closure
        // captures session weakly because SessionManager owns the
        // lifecycle; Session's strong hold on backend is what
        // keeps the wiring alive.
        backend.onProcessTerminated = {
            [weak self, weak session] exitCode in
            guard let self = self,
                  let session = session else { return }
            session.processDidExit(exitCode: exitCode)
            self.handleSessionExited(sessionId: session.id)
        }

        // Bell — delegates to the debounced pipeline in handleBell.
        backend.onBell = { [weak self, weak session] in
            guard let self = self,
                  let session = session else { return }
            self.handleBell(for: session)
        }

        // Cancel pending idle notification timer when turn starts.
        session.onTurnStart = { [weak self] session in
            self?.pendingIdleNotificationTimers[session.id]?
                .invalidate()
            self?.pendingIdleNotificationTimers
                .removeValue(forKey: session.id)
        }

        // Turn-end: all consumer logic (unread,
        // notifications, auto-clear). Interrupt detection
        // is no longer turn-end-triggered — it's driven
        // by the Esc keystroke via
        // recordEscapeInterrupt(for:).
        session.onTurnEnd = { [weak self] session, duration in
            self?.handleTurnEnd(for: session, duration: duration)
        }
    }

    /// Handle a bell event from the session's terminal. Single
    /// source of truth for the bell pipeline — plays sound, fires
    /// visual flash (if enabled), and posts a notification (if
    /// enabled and not viewing). Debounced: if a bell is already in
    /// flight for this session, the new event is dropped entirely.
    ///
    /// Called from the bell closure wired in `wireSessionCallbacks`. That wiring
    /// targets the backend because it runs at backend construction, before a
    /// pane adapter exists; the session pane's `onBell` is an accessor over the
    /// same storage, so the two are one installation rather than two.
    private func handleBell(for session: Session) {
        // The gate hops to the main queue and holds the window itself, so what
        // is left here is only what a bell should do — which is the point of
        // gating around the whole response rather than inside it.
        session.bellDebounce.fire { [weak self] in
            guard let self = self else { return }

            let settings = SettingsManager.shared.settings
            let alerts = SessionAlerts.bell(
                isDriven: session.isDriven,
                visualFlash: settings.bellVisualFlash,
                notify: settings.notifyTerminalBell,
                isViewing: self.isViewing(session)
            )

            // Play sound (regardless of focus)
            if alerts.sound {
                SettingsManager.shared.playSound(settings.bellSound)
            }

            // Visual flash (regardless of focus, honors setting).
            // `bellVisualFlash` gates both cues: the sidebar
            // flash (persistent attention) and an in-pane pulse
            // (immediate in-place acknowledgment). Pulse fires
            // once at the start of the bell sequence; the
            // sidebar continues its 3-flash cadence.
            if alerts.flash {
                self.triggerVisualBell(for: session)
                if let view = session.backend?.view {
                    TerminalVisualBell.pulse(over: view)
                }
            }

            // A PTY bell while this session is not the focused terminal means
            // Claude wants attention — a permission prompt, a question form, or
            // another notification.
            self.markAttentionWanted(for: session)

            // Terminal bell notification (honors setting, driven and viewing)
            guard alerts.banner else { return }

            guard let lsid = session.ledgerSessionId else { return }
            let sessionId = session.id
            let displayName = session.displayName
            let isDriven = session.isDriven

            Task {
                do {
                    let event = try await TimelineQueryService
                        .shared
                        .fetchMostRecentTurnEvent(
                            ledgerSessionId: lsid
                        )
                    let bodyText = Self.bellNotificationBody(from: event)
                    await MainActor.run {
                        NotificationService.shared.notifyTerminalBell(
                            sessionId: sessionId,
                            displayName: displayName,
                            bodyText: bodyText,
                            isDriven: isDriven
                        )
                    }
                } catch {
                    // Best-effort — send without body
                    await MainActor.run {
                        NotificationService.shared.notifyTerminalBell(
                            sessionId: sessionId,
                            displayName: displayName,
                            bodyText: nil,
                            isDriven: isDriven
                        )
                    }
                }
            }
        }
    }

}

