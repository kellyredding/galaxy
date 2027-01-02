import Foundation
import AppKit
import Combine
import Galactic

class Session: Identifiable, ObservableObject {
    /// The agent this session runs. The only place Galaxy names one: the
    /// submit bytes, the pacing, the readiness bound, what closes a completion
    /// popup, and which commands never report acceptance all come from here
    /// rather than being assumed of whatever is on the other end of the PTY.
    private let harness: AgentHarness = ClaudeCodeHarness()

    /// What "the prompt was taken" means for a Galaxy session, for one send.
    ///
    /// The prompt appearing in the agent's transcript, or, where
    /// `turnStartCounts`, `isInTurn` flipping when its UserPromptSubmit hook
    /// reaches the socket. The transcript is the one that stays prompt under
    /// load — the hook once ran ten seconds late and a delivered resume was
    /// retried. Built per send because the receipt counts only what is written
    /// after it is taken.
    private func submitVerification(
        _ receipt: ClaudeTranscriptReceipt, turnStartCounts: Bool
    ) -> SubmitVerification {
        SubmitVerification(
            isAccepted: { [weak self] in
                turnStartCounts && (self?.isInTurn ?? false) || receipt.hasArrived()
            },
            isAlive: { [weak self] in
                guard let self else { return false }
                return self.isRunning && !self.hasExited
            },
            mayPress: { [weak self] in self?.isInTurn == false }
        )
    }

    /// UUID used for SwiftUI Identifiable AND as Claude's session ID
    let id: UUID

    /// Human-readable session reference for display (e.g., "rich-grass-hides")
    let sessionRef: String

    /// User-assigned name for this session. Galaxy-only — not shared with ledger.
    /// When set, displayName shows "givenName (sessionRef)".
    @Published var givenName: String?

    /// Every rename of a live session, the user's in the sidebar or a driver's,
    /// passes here. An empty name opts out of any name. A name that changes
    /// what the sidebar shows is marked on the session's timeline.
    func rename(to name: String) {
        let shown = sidebarTitle
        givenName = name
        SessionPersistence.shared.markDirty()
        guard let marker = RenameMarker.event(shown: shown, renamedTo: name) else { return }
        whenLedgerSessionKnown { ledgerSessionId in
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: marker.eventType,
                source: marker.source,
                detailData: marker.detail
            )
        }
    }

    /// Display string for user-facing contexts that benefit from the
    /// disambiguating session ref (menu, dialogs, notifications,
    /// stopped screen). The sidebar uses `sidebarTitle` instead.
    ///
    /// Three-state givenName logic:
    /// - givenName is non-empty string → "givenName (sessionRef)"
    /// - givenName is nil + suggested name exists → "suggestedName (sessionRef)"
    /// - givenName is nil + no suggested name → bare sessionRef
    /// - givenName is "" (explicitly cleared) → bare sessionRef
    var displayName: String {
        formattedName(includeRef: true)
    }

    /// Sidebar variant of `displayName` that omits the "(sessionRef)"
    /// suffix once the row carries a custom or suggested name — the
    /// ref is redundant there and crowds a narrow, single-line,
    /// tail-truncated column. Unnamed sessions still fall through to
    /// the bare sessionRef, which is their only label.
    var sidebarTitle: String {
        formattedName(includeRef: false)
    }

    /// Builds the three-state name string. When `includeRef` is false
    /// the "(sessionRef)" suffix is dropped from the two named cases;
    /// the unnamed case still returns the bare ref regardless.
    private func formattedName(includeRef: Bool) -> String {
        if let name = givenName, !name.isEmpty {
            return includeRef ? "\(name) (\(sessionRef))" : name
        }
        if givenName == nil, let suggested = ledgerSuggestedName, !suggested.isEmpty {
            return includeRef ? "\(suggested) (\(sessionRef))" : suggested
        }
        return sessionRef
    }

    @Published var isRunning: Bool = false
    @Published var hasExited: Bool = false
    @Published var exitCode: Int32?
    /// True when the session was stopped by the user (stop button, ⌘W).
    /// Prevents "exited unexpectedly" notifications for intentional stops.
    var userInitiatedStop: Bool = false
    /// Who asked for the current lifecycle's stop, `"user"` or `"driver"`; nil
    /// when nobody did, so a driven session's `session:exited` can tell a crash.
    var stopInitiatedBy: String?
    /// Whether this session has something waiting the user has not seen.
    ///
    /// Set by `SessionManager.markAttentionWanted(for:)` whenever a notable
    /// event lands on a session nobody is looking at — a turn ending, a bell, a
    /// permission prompt. Cleared by `attentionAutoClear` as soon as one of the
    /// surfaces rendering it is being viewed.
    ///
    /// Three surfaces render it, each gated by its own setting: the sidebar and
    /// collapsed-sidebar dots and the tab dot on `showUnreadIndicator`, the dock
    /// badge count on `showDockBadge`.
    ///
    /// The dock badge resyncs from `didSet` rather than by convention. It used
    /// to be every caller's job to remember, documented here in capitals, and
    /// six sites remembered while three wrote the badge directly and bypassed
    /// the helper — which is what a convention that cannot be enforced buys.
    @Published var hasUnreadResponse: Bool = false {
        didSet {
            guard oldValue != hasUnreadResponse else { return }
            SessionManager.shared.updateDockBadge()
        }
    }
    @Published var visualBellActive: Bool = false

    /// Collapses a burst of bells on this session into one event — no sound,
    /// no flash, no notification for the ones that arrive mid-window.
    ///
    /// Sized from the flash cadence itself rather than from a figure copied
    /// alongside it, so the gate cannot reopen while the flash it is meant to
    /// outlast is still running. The previous arrangement kept a literal here
    /// and described it in a comment as 100ms shorter than the arithmetic
    /// actually gave.
    ///
    /// Deliberately not `@Published`, and its predecessor should not have been.
    /// It is coordination state that no view reads or ever read; publishing it
    /// invalidated all eighteen observers of a session twice per bell, on a
    /// path this codebase separately documents as costing 80–300ms of main
    /// thread per fan-out.
    let bellDebounce = TerminalBellDebounce(
        window: VisualBellCadence.standard.totalDuration
    )

    // MARK: - Turn State
    //
    // Socket-driven turn model: isInTurn is the single source of
    // truth for "Claude is working." Set by startTurn() on the
    // hooks' timeline.turn:initiated socket event, and ahead of it
    // for a context reset Galaxy types or a send the transcript
    // confirms. Cleared by endTurn() in response to turn-end
    // socket events (completed/failed/continued/interrupted).

    /// True when the session is in an active turn (Claude is
    /// working). The hooks' socket events drive it; only
    /// `deliverCommand` sets it before one arrives.
    @Published var isInTurn: Bool = false

    /// True once Claude has finished its on_resume / on_startup
    /// hook and is at (or imminently at) the prompt. Driven by
    /// the `session:ready` socket event emitted by the Crystal
    /// hook. Replaces the legacy buffer-scan path that polled
    /// SwiftTerm's `terminal.buffer` for a literal marker line.
    /// Reset to false on `startProcess`, `releaseBackend`, and
    /// `processDidExit` so each new lifecycle starts unready.
    @Published private(set) var isReady: Bool = false

    /// Whether `markReady` has ever fired for this process.
    ///
    /// `isReady` cannot answer this: a context reset clears it and the matching
    /// `session:ready` restores it, so a session mid-reset and a session that
    /// never got its startup signal look identical through that flag alone.
    /// Only the second is safe to mark ready by hand, and this is what tells
    /// them apart. Reset in `startProcess` — a new process is a new lifecycle —
    /// and deliberately nowhere else.
    @Published private(set) var hasEverBeenReady: Bool = false

    /// Whether this launch opens with a turn the inbox must wait out. Set in
    /// `startProcess`, and by a resume that sends `/galaxy:resume`.
    @Published private(set) var openingWait: OpeningWait = .quiet

    /// Which launch a persona lookup answers for, so a slow answer from an
    /// earlier launch cannot settle a later one.
    private var launchGeneration = 0

    /// Whether this launch has already recorded `session:input-ready`.
    private var inputReadyRecorded = false

    /// When the reset or resume still owed a `session:ready` began: the lower
    /// bound for asking the timeline whether it happened, which is what tells
    /// a lost readiness signal from a slow one.
    private(set) var resetSentAt: Date?

    private var heldReset: HeldReset?

    /// This session's terminal panes, as a unit — the focus memory, the
    /// cross-pane scrollback flag, and the unsaved-work checks.
    ///
    /// Owned here rather than app-wide because the answers are per session:
    /// the quit sheet names which *sessions* hold unsaved notes, which a single
    /// shared registry could not say. Held by the session and not by the pane
    /// host, so registrations survive the stop/resume cycles that destroy and
    /// recreate the host view.
    let paneRegistry = TerminalPaneCoordinator()

    /// Ids of the agents currently running for this session.
    ///
    /// Tracked as a set rather than a counter because the events
    /// driving it are not guaranteed to arrive once per agent:
    /// resuming a subagent re-fires Claude Code's SubagentStart
    /// hook, and an agent that dies abnormally can emit no end
    /// event at all. A counter turns both into permanent drift,
    /// since the decrement clamps at zero and an over-count is
    /// never worked back off. Set membership is idempotent, so
    /// a repeated start and a missing stop are both harmless.
    /// Number of currently running agents.
    ///
    /// A projection of the agents database, never an
    /// accumulator. Whoever last read the database replaces it
    /// wholesale; socket events trigger a read rather than
    /// adjusting this themselves. The distinction is the whole
    /// point: a counter fed by deltas keeps every event it ever
    /// missed, because nothing later can tell it what the right
    /// answer was. A projection is wrong only until the next
    /// read, and every path that could change the number takes
    /// one — an agent event, a session exiting, the socket
    /// reconnecting, or the periodic sweep.
    @Published private(set) var runningAgentCount: Int = 0

    /// Replace the count with what the database just reported.
    ///
    /// Guarded, because `@Published` fires on every write and not only on a
    /// change. The agents fetch calls this on every tab switch and every agent
    /// lifecycle event, and an unchanged count then invalidated every view
    /// observing this session — each of which re-ordered its own list.
    func setRunningAgentCount(_ count: Int) {
        let next = max(0, count)
        guard next != runningAgentCount else { return }
        runningAgentCount = next
    }

    /// Of `runningAgentCount`, the agents whose turn ended with background work
    /// they launched still open, and that work. Guarded like the count: reconcile
    /// reports the same list every minute.
    @Published private(set) var waitingAgentCount = 0
    @Published private(set) var waitingOn: [WaitingTask] = []

    /// Replace both with what reconcile just reported.
    func setWaitingAgents(count: Int, on tasks: [WaitingTask]) {
        let next = max(0, count)
        if next != waitingAgentCount { waitingAgentCount = next }
        if tasks != waitingOn { waitingOn = tasks }
    }

    /// From the agents list, which names the waiting agents but not their work.
    func setWaitingAgents(_ agentIds: Set<String>) {
        setWaitingAgents(
            count: agentIds.count,
            on: WaitingAgentsReport.kept(waitingOn, waiting: agentIds))
    }

    /// When a working agent last wrote to its transcript, in epoch milliseconds.
    /// Not `@Published`: it moves every minute and nothing on screen shows it.
    let lastAgentWrite = CurrentValueSubject<Int?, Never>(nil)

    func setLastAgentWrite(_ written: Int?) {
        if written != lastAgentWrite.value { lastAgentWrite.send(written) }
    }

    /// What the green count shows: live agents that are not waiting.
    var workingAgentCount: Int { liveAgents.working }

    var liveAgents: LiveAgents {
        LiveAgents(live: runningAgentCount, waiting: waitingAgentCount, tasks: waitingOn)
    }

    /// Which turn `isInTurn` is about. Read only while it is set.
    private var runningTurn = RunningTurn()

    /// Every turn end that has arrived, ignored ones included.
    private var turnEndsSeen = 0

    /// When the current turn started (startTurn called).
    /// Used to compute turn duration for notification/unread gates.
    private(set) var turnStartTime: Date?

    /// Read-only accessor for the current turn's start time.
    /// Returns nil when the session is not in a turn. Used by
    /// EventCoordinator's heartbeat log to compute "BUSY for
    /// Ns" without duplicating turn state.
    var currentTurnStartedAt: Date? { turnStartTime }

    /// Persistent callback fired when a new turn starts
    /// (isInTurn goes true). Set by SessionManager to cancel
    /// pending idle notification timers.
    var onTurnStart: ((Session) -> Void)?

    /// Persistent callback fired when the turn ends. Passes
    /// the turn duration (seconds) for consumers that gate on
    /// minimum busy time.
    var onTurnEnd: ((Session, TimeInterval?) -> Void)?

    // MARK: - View State (per-session, not persisted)
    // Tracks which tab/subtab this session was on when the user switched
    // away. Restored by SessionManager when switching back.

    /// Last active main tab for this session. Defaults to terminal.
    var lastActiveTab: SessionTab = .terminal

    /// Last active ledger subtab for this session. Defaults to identifiers.
    var lastActiveLedgerSubTab: LedgerSubTab = .identifiers

    // MARK: - Reader / detail identifiers (for navigation history)
    //
    // Hoisted from view-local @State so NavigationCoordinator can
    // observe changes (for recording) and mutate directly (for
    // restoration on back/forward). The views themselves still own
    // the resolved full objects (ArtifactSummary, AgentRun); only
    // the identifier lives here.

    /// Number of the artifact currently open in ArtifactsView's
    /// reader. nil when the reader is closed (viewing the index).
    @Published var openArtifactNumber: Int32? = nil

    /// agentId of the agent currently open in AgentsView's detail
    /// view. nil when viewing the index.
    @Published var selectedAgentId: String? = nil

    /// Absolute path of the file selected in the Files strip. nil when
    /// nothing is open.
    ///
    /// The strip itself lives on the session's `FileSet`, which is where
    /// the tabs, their order and their reader state are. What is here is
    /// only the identifier, for the same reason the two above are: the
    /// coordinator has to be able to observe it and write it back.
    @Published var selectedFilePath: String? = nil

    /// Id of the file set the Files strip belongs to — the route's second
    /// identifier, since a path alone is ambiguous once a session has several
    /// sets.
    @Published var selectedFileSetID: String? = nil

    // MARK: - History title caches
    //
    // Populated by views as they load summaries. Used by
    // NavigationCoordinator to resolve human-readable titles for
    // history entries at push time.

    fileprivate var artifactTitles: [Int32: String] = [:]
    fileprivate var artifactTypes: [Int32: String] = [:]
    fileprivate var agentTitles: [String: String] = [:]

    func recordArtifactInfo(
        number: Int32, title: String, type: String
    ) {
        artifactTitles[number] = title
        artifactTypes[number] = type
    }

    func artifactTitle(for number: Int32) -> String? {
        guard let title = artifactTitles[number] else { return nil }
        let type = artifactTypes[number] ?? "artifact"
        return "(\(type)) — \(title) (Artifact #\(number))"
    }

    func recordAgentInfo(
        id: String, type: String, description: String?
    ) {
        let desc = description ?? "Agent \(id.prefix(8))"
        agentTitles[id] = "(\(type)) — \(desc)"
    }

    func agentTitle(for id: String) -> String? {
        agentTitles[id]
    }

    fileprivate var fileTitles: [String: String] = [:]

    /// Name the file, and the folder holding it.
    ///
    /// The folder is not decoration. A strip fills up with `main.swift`,
    /// `index.ts` and `README.md`, and a history menu listing three of the
    /// same name is a menu that cannot be used.
    func recordFileInfo(path: String) {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().lastPathComponent
        fileTitles[path] =
            parent.isEmpty
            ? url.lastPathComponent
            : "\(url.lastPathComponent) (\(parent))"
    }

    func fileTitle(for path: String) -> String? {
        fileTitles[path]
    }

    fileprivate var fileSetNames: [String: String] = [:]

    /// A custom set's name, for history titles. The default set is left out,
    /// so its entries read as they always have.
    func recordFileSetInfo(id: String, name: String, isDefault: Bool) {
        fileSetNames[id] = isDefault ? nil : name
    }

    func fileSetName(for id: String) -> String? {
        fileSetNames[id]
    }

    // MARK: - Navigation coordinator
    //
    // Owns the per-session history stack and observes state
    // changes (tab, subtab, reader/detail identifiers) to
    // record navigation events. Lazy so initialization defers
    // to first access — by then SessionManager.shared has been
    // set up by the app launch path.
    private(set) lazy var navigationCoordinator:
        NavigationCoordinator
        = NavigationCoordinator(
            session: self,
            sessionManager: SessionManager.shared
        )

    // MARK: - Ledger Enrichment Data
    // Populated by EventCoordinator.applyEnrichmentData() on each
    // session.metrics event. Plain var (not @Published) until a
    // specific property is promoted for UI rendering.

    /// Ledger session ID for fast event matching. Set when the event
    /// system first matches this session via session_identifiers array.
    /// Optional because it's not known until the first event or
    /// enrichment call.
    var ledgerSessionId: Int64? {
        didSet {
            guard let ledgerSessionId, !ledgerSessionWaiters.isEmpty else { return }
            let waiters = ledgerSessionWaiters
            ledgerSessionWaiters.removeAll()
            waiters.forEach { $0(ledgerSessionId) }
        }
    }

    private var ledgerSessionWaiters: [(Int64) -> Void] = []

    /// Runs `action` with the ledger session id as soon as there is one: at
    /// once if it is known, otherwise when the first event or enrichment
    /// assigns it. A session closed before that never runs it.
    func whenLedgerSessionKnown(_ action: @escaping (Int64) -> Void) {
        if let ledgerSessionId {
            action(ledgerSessionId)
        } else {
            ledgerSessionWaiters.append(action)
        }
    }

    /// Compact identity tag for diagnostic logging. Re-evaluated on every
    /// access so the ledger session id is picked up as soon as enrichment
    /// assigns it; the stable sessionRef is the fallback before then.
    /// Lets diagnostic logs be filtered per session, e.g.
    /// `grep "Galaxy/dbg/unread" galaxy.log | grep L412` (by ledger id)
    /// or `... | grep rich-grass-hides` (by ref).
    var diagnosticTag: String {
        let sid = ledgerSessionId.map { "L\($0)" } ?? "?"
        return "sid=\(sid) ref=\(sessionRef)"
    }

    /// All Claude session UUIDs accumulated through resumes/clears
    var ledgerSessionIdentifiers: [String]?

    /// Most recent Claude session UUID
    var ledgerCurrentSessionIdentifier: String?

    /// LLM-suggested session name from the ledger. Iteratively improves
    /// across enrichment cycles. Used as the display name fallback when
    /// givenName is nil (never set). Promoted to @Published because it
    /// drives sidebar row 1 display via displayName.
    @Published var ledgerSuggestedName: String?

    /// All known Claude process IDs for this session
    var ledgerClaudePids: [Int]?

    /// Currently active Claude process PID
    var ledgerCurrentClaudePid: Int?

    /// Working directory reported by the ledger.
    /// Promoted to @Published — drives sidebar line 3 display and
    /// StatusLineService polling directory.
    @Published var ledgerCwd: String?

    /// Git root / project directory
    var ledgerProjectDir: String?

    /// Current git branch
    var ledgerGitBranch: String?

    /// Raw model identifier (e.g., "claude-sonnet-4-20250514")
    var ledgerModelId: String?

    /// Human-readable model name (e.g., "Sonnet 4")
    var ledgerModelDisplayName: String?

    /// Claude CLI version string
    var ledgerClaudeVersion: String?

    /// Context window usage (0–100)
    var ledgerContextPercentage: Double?

    /// Tokens consumed so far
    var ledgerTokensUsed: Int?

    /// Token context window maximum
    var ledgerTokensMax: Int?

    /// Running session cost in USD
    var ledgerCostUsd: Double?

    /// Lines of code added this session
    var ledgerLinesAdded: Int?

    /// Lines of code removed this session
    var ledgerLinesRemoved: Int?

    /// ISO timestamp when the ledger session started
    var ledgerStartedAt: String?

    /// ISO timestamp of last ledger update
    var ledgerUpdatedAt: String?

    /// Raw JSON string of suggested name state data (attempts, quality,
    /// finalized, status, exchange_count, last_attempt_at). Parsed inline
    /// by LedgerSuggestedNameView. Not persisted — re-fetched on relaunch.
    var ledgerSuggestedNameData: String?

    /// Monotonically increasing counter bumped after each enrichment
    /// batch. LedgerView observes this single @Published property
    /// instead of promoting all ledger fields to @Published.
    /// Lifecycle: starts at 0, increments on each enrichment,
    /// resets to 0 on app relaunch (Session objects are recreated).
    @Published var ledgerVersion: Int = 0

    /// Persona name for this session (nil for vanilla Claude sessions)
    let personaName: String?

    /// Whether vibe mode was active at launch
    let isVibe: Bool

    /// Set only on a session `galaxy session new` created, and never removed.
    @Published var driven: DrivenState? {
        didSet {
            guard driven != oldValue else { return }
            applyInputGates()
            if driven?.locked != oldValue?.locked {
                if isInputLocked {
                    holdQueuedPersonEntries()
                    resumeHeldInput()
                } else {
                    pauseHeldInput()
                }
                Self.manualSendRefusalChanged()
            }
            SessionPersistence.shared.markDirty()
        }
    }

    /// Ids of queued entries a person composed. The inbox entry carries no
    /// origin, so this is how a lock finds the ones it must hold.
    private var personEntryIDs: Set<UUID> = []

    private static let heldLabelSuffix = " (held: session locked)"

    /// The inbox reads the refusal only when it redraws, so it is told when
    /// a lock changes; otherwise Send now keeps the state it last drew.
    static func manualSendRefusalChanged() {
        MainActor.assumeIsolated {
            AgentInboxPresenter.shared.manualSendRefusalChanged()
        }
    }

    /// Pauses a person's messages already waiting when the lock is taken,
    /// in place, so the automatic drain the owner's messages ride does not
    /// carry them into the session.
    private func holdQueuedPersonEntries() {
        personEntryIDs.formIntersection(inbox.entries.map(\.id))
        let snapshot = inbox.entries
        for (index, entry) in snapshot.enumerated()
        where personEntryIDs.contains(entry.id) && entry.state == .ready {
            // The inbox offers no relabel, so the entry is replaced and moved
            // back to where it stood.
            var held = entry
            held.state = .paused
            held.sourceLabel += Self.heldLabelSuffix
            inbox.remove(id: entry.id)
            inbox.enqueue(held)
            inbox.move(
                fromOffsets: IndexSet(integer: inbox.entries.count - 1), toOffset: index)
            SessionSubmit.log(
                "inbox held \(entry.sourceLabel): \(inputLockReason ?? "locked")")
        }
    }

    private var heldInputPause = HeldInputPause()

    /// Pauses what a held resume kept back as its lock comes off. Relabeling
    /// is left out on purpose: replacing an entry would drop the driver's
    /// stall tracking for it.
    private func pauseHeldInput() {
        let waiting = inbox.entries
            .filter { $0.state == .ready && !personEntryIDs.contains($0.id) }
            .map(\.id)
        let paused = heldInputPause.lockReleased(
            resumeHeld: openingWait.resumeUnstarted, waiting: waiting)
        guard heldInputPause.isActive else { return }
        paused.forEach { inbox.setState(.paused, for: $0) }
        SessionSubmit.log(
            "inbox paused \(paused.count) waiting until the driver locks again:"
                + " lock released on a held resume session=\(sessionRef)")
    }

    private func resumeHeldInput() {
        let paused = inbox.entries
            .filter { $0.state == .paused && !personEntryIDs.contains($0.id) }
            .map(\.id)
        let resumed = heldInputPause.lockTaken(paused: paused)
        guard !resumed.isEmpty else { return }
        resumed.forEach { inbox.setState(.ready, for: $0) }
        SessionSubmit.log(
            "inbox resumed \(resumed.count) paused since the lock was released"
                + " session=\(sessionRef)")
        inboxConsumer.wake()
    }

    var isDriven: Bool { driven != nil }

    var isInputLocked: Bool { driven?.locked == true }

    /// Why a person's input is refused, or nil while they may type.
    var inputLockReason: String? {
        guard let driven, driven.locked else { return nil }
        return "Locked by \(driven.owner)"
    }

    /// One-shot closures fired on the next endTurn() call, then
    /// cleared. Used by post-turn workflows (e.g. snapshot/artifact
    /// review-message send after a /galaxy:resume turn completes).
    /// Lifetime is bounded by session death (processDidExit clears)
    /// and by context-reset events (sendCommand for /clear and
    /// /compact clears, since reset invalidates anything queued
    /// against the prior lifecycle).
    private var oneShotTurnEndActions: [() -> Void] = []

    /// Whether the endTurn now running fired one-shot post-turn actions.
    ///
    /// True only for the span of `onTurnEnd`, which is where the auto-clear
    /// decision is taken. An action that has fired may still have work in
    /// flight — the review-message flows wait three seconds before they
    /// send — and a clear landing in that gap wipes the context the message
    /// was written about, leaving it to arrive at an agent that no longer
    /// remembers what it is a review of.
    private(set) var didFirePostTurnActions = false

    /// Whether a context-threshold crossing is still owed an auto-clear.
    ///
    /// Per session, because each session crosses its own line. Starts armed so
    /// a session resumed already over the threshold is cleared at the end of
    /// its first turn rather than after a needless round trip below it, and is
    /// re-armed on a fresh process for the same reason.
    ///
    /// See `AutoClearPolicy` for why this is a latch rather than an interval —
    /// which matters more here than it looks, because Galaxy's reading is
    /// polled by enrichment rather than handed over with the turn that ended,
    /// so an interval can expire against a number nothing has refreshed.
    var autoClearArmed = true

    /// Current terminal font size for this session (transient, not persisted)
    @Published var terminalFontSize: CGFloat {
        didSet {
            applyPerSessionFontSize()
        }
    }

    /// The terminal backend backing this session. Published so
    /// SessionManager can observe lifecycle transitions (creation in
    /// `init`/`ensureBackend`, teardown in `releaseBackend`) and
    /// re-wire its callbacks without duplicating setup code at every
    /// call site. See `SessionManager.observeBackendLifecycle`.
    @Published private(set) var backend: TerminalBackend?

    /// Terminal engine pinned at this session's construction time
    /// (D-pane). In-memory only — not persisted. Re-set by
    /// `ensureBackend` so a resumed session captures the current
    /// global setting fresh.
    private(set) var engine: TerminalEngine = .swiftTerm

    /// Currently-open Shell pane attached to this session, or nil
    /// when no shell is open. Held weakly because the pane's strong
    /// owner is `SplitState` (per-session UI state) — Session just
    /// needs visibility for cross-pane operations like the session-
    /// switch focus-event suppression that
    /// `SessionManager.suppressFocusEventsAcrossPanes` performs.
    /// Auto-clears when SplitState releases its strong ref on close.
    weak var shellPane: ShellTerminalPane?

    /// The session pane's adapter, so a pane-directed command can name this
    /// pane when nothing holds first responder.
    ///
    /// Weak for the same reason `shellPane` is: the strong owner is the view
    /// that caches it, and a pane that cannot be released could not clear this.
    weak var sessionPane: SessionTerminalPane?

    let createdAt: Date
    let workingDirectory: String

    private var cancellables = Set<AnyCancellable>()
    private var terminalCancellables = Set<AnyCancellable>()

    /// Pending post-ready actions registered via `waitForReady`,
    /// keyed by UUID so each subscription can self-remove from the
    /// dictionary when its `.first()` completes. Two additional
    /// cleanup paths beyond self-removal:
    ///   1. `processDidExit` clears the dict on session death.
    ///   2. `sendCommand` for `/clear` and `/compact` clears the
    ///      dict before queueing new post-ready actions, since
    ///      context reset invalidates any pre-queued actions
    ///      that were waiting on the prior lifecycle's
    ///      `session:ready` event.
    private var pendingReadyActions = [UUID: AnyCancellable]()

    /// Whether a post-reset follow-up is still waiting on `session:ready`.
    ///
    /// Read where a decision would put fresh input into the session: a
    /// resume or a compact that has not yet reported ready still owes a
    /// command, and anything sent ahead of it arrives out of order.
    var hasPendingReadyActions: Bool { !pendingReadyActions.isEmpty }

    // MARK: - The inbox

    /// Messages composed for this session and not yet delivered.
    ///
    /// Per session rather than per app, because a message is addressed to a
    /// conversation and not to Galaxy: two sessions each drain at their own
    /// turn ends, and neither can reach the other's queue.
    ///
    /// Everything routed here survives the surface that composed it, which is
    /// the point. A scrollback comment lives only in a web view's textarea, and
    /// that view is torn down before the send — so a send that cannot land has
    /// nowhere to put the text back.
    let inbox = AgentInbox()

    /// Drains this session's inbox whenever it can take a prompt.
    ///
    /// Bound to the session, so its existence is the gate: nothing can drain
    /// into a terminal that is not there.
    private(set) lazy var inboxConsumer = AgentInboxConsumer(
        inbox: inbox, host: self)

    /// Put a composed message in this session's inbox.
    ///
    /// The whole producer-facing surface, and deliberately usable while the
    /// session is stopped: the message being queued is one nobody can retype,
    /// so refusing it because no agent is up would destroy exactly what the
    /// queue exists to keep. It waits for the session to come back.
    ///
    /// A person's message to a locked session is held paused rather than
    /// refused, for the same reason: its composing surface is already gone.
    func enqueueMessage(
        _ text: String,
        sourceLabel: String,
        origin: InboxOrigin,
        delivery: AgentInboxEntry.Delivery = .coalescable,
        retry: SubmitRetryPolicy = .resubmit,
        driverInput: DrivenInputStalls.Input? = nil
    ) {
        let held = origin == .person && isInputLocked
        let id = UUID()
        let pausedForDriver = origin == .driver && heldInputPause.driverQueued(id)
        let entry = AgentInboxEntry(
            id: id,
            body: text,
            sourceLabel: held ? sourceLabel + Self.heldLabelSuffix : sourceLabel,
            delivery: delivery,
            retry: retry,
            state: held || pausedForDriver ? .paused : .ready)
        if let driverInput { watchForStall(of: entry.id, driverInput) }
        inbox.enqueue(entry)
        if origin == .person { personEntryIDs.insert(entry.id) }

        // On the standing submit channel rather than a transient one, for
        // the same reason the rest of that channel exists: a queued message
        // is invisible from outside until it lands, and when one does not
        // land the first question is always whether it was ever produced.
        // A producer that reaches the queue and a producer that silently
        // never called are indistinguishable at the terminal, and this is
        // the line that tells them apart.
        SessionSubmit.log(
            "inbox enqueued \(sourceLabel) — \(text.utf8.count) bytes,"
                + " \(inbox.entries.count) waiting"
                + (held ? ", held paused: \(inputLockReason ?? "locked")" : "")
                + (pausedForDriver ? ", paused until the driver locks again" : "")
                + (submitBlockReason.map { ", blocked: \($0.phrase)" } ?? ""))

        inboxConsumer.wake()
    }

    private var inputStalls = DrivenInputStalls()
    private var inputStallWatch: AnyCancellable?

    /// Inbox messages typed and not yet seen taken.
    private var typedReceipts = AgentInboxReceipts()
    /// Entries whose text reached the terminal, for `wasTyped`.
    private var typedEntryIDs: Set<UUID> = []

    /// Tells the session's owner, through its watchers, if the inbox gives up
    /// on a message of theirs.
    private func watchForStall(of entry: UUID, _ input: DrivenInputStalls.Input) {
        if inputStallWatch == nil {
            inputStallWatch = inbox.$entries.dropFirst().sink { [weak self] entries in
                self?.reportStalledInputs(entries)
            }
        }
        inputStalls.track(input, entry: entry)
    }

    /// Takes an unconfirmed message of the owner's out of the inbox.
    @MainActor
    func discardUnconfirmedInput(_ inputID: String) -> Result<DrivenInputStalls.Input, DrivenFailure> {
        // One taken since it was marked leaves as delivered, and is refused.
        inboxConsumer.confirmLateArrivals()
        return inputStalls.discardable(inputID: inputID, in: Self.stallQueue(inbox.entries))
            .map { entry, input in
                inbox.remove(id: entry)
                SessionSubmit.log("driver input \(inputID) discarded session=\(sessionRef)")
                return input
            }
    }

    private static func stallQueue(_ entries: [AgentInboxEntry]) -> [(id: UUID, isStalled: Bool)] {
        entries.map { (id: $0.id, isStalled: $0.state == .stalled) }
    }

    private func reportStalledInputs(_ entries: [AgentInboxEntry]) {
        for input in inputStalls.newlyStalled(in: Self.stallQueue(entries)) {
            record(input, as: DrivenInputStalls.eventType, "unconfirmed")
        }
    }

    private func record(_ input: DrivenInputStalls.Input, as eventType: String, _ word: String) {
        SessionSubmit.log("driver input \(input.inputID) \(word) session=\(sessionRef)")
        whenLedgerSessionKnown { ledgerSessionId in
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: eventType,
                source: "galaxy-app/driven",
                detailData: input.detail)
        }
    }

    init(workingDirectory: String, sessionRef: String, personaName: String? = nil, isVibe: Bool = false, resumeSessionId: UUID? = nil, driven: DrivenState? = nil) {
        // Use provided resume UUID if resuming a specific session, otherwise generate new
        self.id = resumeSessionId ?? UUID()
        self.sessionRef = sessionRef
        self.personaName = personaName
        self.isVibe = isVibe
        self.driven = driven
        self.claudeSessionId = self.id.uuidString.lowercased()
        self.createdAt = Date()
        self.workingDirectory = workingDirectory

        // Initialize terminal font size from the settings default, held
        // inside the zoom window — the setting has never been through a zoom
        // gesture, so nothing has bounded it yet.
        self.terminalFontSize = TerminalFontSizeBounds.standard.clamped(
            SettingsManager.shared.settings.defaultTerminalFontSize
        )

        // Create terminal backend with default configuration.
        // Engine is pinned to whichever was active at construction
        // time and stays for this session lifecycle.
        self.engine = SettingsManager.shared.settings.terminalEngine
        self.backend = TerminalBackendFactory.make(
            engine: self.engine,
            kind: .session,
            frame: NSRect(x: 0, y: 0, width: 800, height: 600)
        )

        configureTerminal()
    }

    /// Push the current `AppSettings` model into the backend
    /// and subscribe to future changes so they apply
    /// automatically. Called from `init` and `ensureBackend`
    /// after the backend is constructed, handing the apply this
    /// session's own font size rather than the configured
    /// default.
    private func configureTerminal() {
        guard let backend = backend else { return }

        // Initial apply of the full settings model + per-session
        // font size override + cursor style. Cursor is applied
        // explicitly (not via applySettings) because SwiftTerm
        // fuses shape + blink into one value; the shared terminal
        // cursor settings drive this pane's native caret, which is
        // Claude's prompt cursor now that it's no longer hidden.
        backend.applySettings(
            SettingsManager.shared.settings, fontSize: terminalFontSize
        )
        // Show the engine's own caret: it is Claude's prompt cursor, since
        // Claude draws none of its own. Asserted here, beside the rest of this
        // terminal's appearance, rather than from the view that happens to
        // mount it — the other app already does it here, and a backend
        // outlives the views that come and go over it.
        backend.setCaretHidden(false)
        backend.applyCursor(
            style: SettingsManager.shared.settings.terminalCursorStyle,
            blink: SettingsManager.shared.settings.terminalCursorBlink
        )
        applyInputGates()

        // Re-apply on every settings change. Stored in
        // `terminalCancellables` so `releaseBackend()` can
        // cancel these independently of non-terminal
        // subscriptions.
        SettingsManager.shared.$settings
            .removeDuplicates()
            .dropFirst()  // Skip current value (already applied above)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] settings in
                guard let self else { return }
                self.backend?.applySettings(
                    settings, fontSize: self.terminalFontSize
                )
                self.backend?.applyCursor(
                    style: settings.terminalCursorStyle,
                    blink: settings.terminalCursorBlink
                )
                self.applyInputGates()
            }
            .store(in: &terminalCancellables)
    }

    /// Called on every change and on every backend creation, since a fresh
    /// backend starts unlocked. Driven sessions block rewind even when released.
    func applyInputGates() {
        guard let backend else { return }
        backend.isUserInputLocked = isInputLocked
        backend.blocksDoubleEscape =
            isDriven || SettingsManager.shared.settings.blockRewind
    }

    /// Push this session's own size to the backend, for the
    /// zoom gestures.
    ///
    /// Only the font — a zoom has no business rebuilding the
    /// colour table or reallocating scrollback, which is why
    /// this is not a settings re-apply.
    private func applyPerSessionFontSize() {
        guard let backend = backend else { return }
        let family = SettingsManager.shared.settings.terminalFontFamily
        backend.setFont(
            resolveTerminalFont(
                family: family, size: terminalFontSize
            )
        )
    }

    /// Create the terminal backend if it doesn't exist yet.
    /// Called by SessionManager before resuming a stopped session.
    /// Re-pins the session's engine to the current global setting
    /// (so a resume after the user flipped engines picks up the
    /// new choice) and runs full configuration (theme, font,
    /// scrollback, observers).
    func ensureBackend() {
        guard backend == nil else { return }
        self.engine = SettingsManager.shared.settings.terminalEngine
        self.backend = TerminalBackendFactory.make(
            engine: self.engine,
            kind: .session,
            frame: NSRect(x: 0, y: 0, width: 800, height: 600)
        )
        configureTerminal()
        GalaxyLog.session(
            "\(sessionRef): created terminal backend on demand "
            + "(engine=\(self.engine.rawValue))"
        )
    }

    /// Release the terminal backend to free memory (~32MB
    /// scrollback buffer). Called after a session exits and the
    /// terminal is no longer needed. Safe to call multiple times.
    /// A subsequent `ensureBackend()` will recreate everything.
    ///
    /// Does NOT call `removeFromSuperview()` on the backend's view —
    /// SwiftUI manages the view hierarchy. The TerminalHostView
    /// holds its own strong reference and releases it when SwiftUI
    /// tears down the FocusableTerminalView during the hasExited
    /// transition.
    func releaseBackend() {
        guard backend != nil else { return }

        // Clear callbacks to break any retain cycles. The backend
        // owns its own LPTV delegate plumbing internally (e.g.
        // `SwiftTermBackend` conforms to LPTV directly), so
        // releasing the backend drops that automatically.
        backend?.onBell = nil
        backend?.onProcessTerminated = nil

        // Clear readiness — a future ensureBackend() +
        // startProcess() cycle will re-arm via session:ready.
        isReady = false

        // Release the backend — TerminalHostView retains its own
        // copy of the underlying view until SwiftUI tears it down
        // via the hasExited transition.
        backend = nil

        // Cancel terminal-specific Combine subscriptions only.
        // ensureBackend() will re-subscribe via configureTerminal().
        // Uses a dedicated set so non-terminal subscriptions in
        // cancellables are unaffected.
        terminalCancellables.removeAll()

        GalaxyLog.session("\(sessionRef): released terminal backend")
    }

    /// The zoom window this session's terminal obeys.
    ///
    /// Named once and delegated to rather than restated: the shell pane
    /// reaches the same rule through the engine's own pane defaults, and two
    /// spellings of one window is how the two panes of a single split come to
    /// stop at different limits or move by different steps.
    private var fontSizeBounds: TerminalFontSizeBounds { .standard }

    /// Increase terminal font size by one step
    func increaseTerminalFontSize() {
        terminalFontSize = fontSizeBounds.increased(from: terminalFontSize)
    }

    /// Decrease terminal font size by one step
    func decreaseTerminalFontSize() {
        terminalFontSize = fontSizeBounds.decreased(from: terminalFontSize)
    }

    /// Check if terminal font size can be increased
    var canIncreaseTerminalFontSize: Bool {
        fontSizeBounds.canIncrease(from: terminalFontSize)
    }

    /// Check if terminal font size can be decreased
    var canDecreaseTerminalFontSize: Bool {
        fontSizeBounds.canDecrease(from: terminalFontSize)
    }

    /// Reset terminal font size to the default from settings.
    ///
    /// Clamped, because the setting has never been through a zoom gesture and
    /// so was never bounded by one. A persisted size from outside the window
    /// would otherwise leave one direction permanently dead.
    func resetTerminalFontSize() {
        terminalFontSize = fontSizeBounds.clamped(
            SettingsManager.shared.settings.defaultTerminalFontSize
        )
    }

    /// Claude's session ID used for --session-id / --resume flags
    /// and event matching. Updated from ledger enrichment when the
    /// session identifier changes (e.g., after /clear or resume).
    /// Initialized from session.id at creation.
    /// Promoted to @Published so StoppedSessionView re-renders
    /// resumeCommand when the identifier changes.
    @Published var claudeSessionId: String

    /// Send a slash command to the terminal (e.g., "/clear", "/compact").
    /// Only works when session is running.
    ///
    /// By default the send is verified: Galactic watches for the prompt to
    /// reach Claude Code's transcript or its UserPromptSubmit hook, and
    /// presses submit again if neither reports it. Readiness itself is
    /// not observable from here — five signals were measured and every
    /// one reported ready against a prompt that did not exist — so this
    /// path is correct because it is confirmed, not because it is timed.
    ///
    /// Pass `verifyAccepted: false` only when no such confirmation can
    /// ever arrive. "The caller already knows Claude is ready" is not a
    /// reason — `session:ready` was the belief that made resume unreliable
    /// for a week, and it fires before the input layer paints. Nor is "a
    /// person is watching this one": that reasoning kept the acceptance
    /// signal off the sends carrying the most text.
    ///
    /// The commands that genuinely cannot be confirmed are detected rather
    /// than declared — see `isContextResetCommand` — so a caller does not
    /// have to remember which they are.
    ///
    /// Detect the commands that bypass the agent's prompt-submit pipeline, so
    /// no acceptance report will ever arrive for them.
    ///
    /// The set is the harness's to name — which commands an agent intercepts
    /// is a fact about that agent, and Galaxy held its own copy of the answer
    /// for as long as there was nowhere else to put it. What Galaxy still owns
    /// is the *response*: it treats a match as a synthetic Galaxy-initiated
    /// turn, optimistically calling `startTurn`, because no `turn:initiated`
    /// socket event is coming.
    private func isContextResetCommand(_ command: String) -> Bool {
        harness.acceptanceBypassingCommands.contains(
            command.trimmingCharacters(in: .whitespaces)
        )
    }

    /// Trim this session's terminal scrollback before a context reset,
    /// so the post-reset session opens on a clean buffer instead of
    /// inheriting the prior session's history. Routes through the
    /// backend's trim (a local scrollback wipe plus a viewport reflow);
    /// nothing is queued against the turn lifecycle.
    func trimTerminalBuffer() {
        backend?.trimBuffer()
    }

    /// Reflow this session's terminal viewport — send a form feed
    /// (Ctrl+L) so the child repaints its current screen. Used on
    /// resume, once the session is ready, to force a clean repaint of
    /// the restored view. Leaves the scrollback untouched.
    func reflowTerminalBuffer() {
        backend?.reflowBuffer()
    }

    /// Ask Claude to run one of Galaxy's skills.
    ///
    /// A named seam rather than callers writing the slash themselves.
    /// Invoking a skill and triggering a Claude Code built-in are separate
    /// intents that happen to share a syntax, and keeping them apart means
    /// submission mechanics can change without auditing every call site for
    /// literal command text.
    ///
    /// The leading slash opens Claude Code's completion popup, which consumes
    /// the submit keystroke. `sendCommand` deals with that for every automated
    /// prompt — there is nothing skill-specific about it.
    func sendSkill(
        _ skill: String, verifyAccepted: Bool = true
    ) {
        sendCommand("/\(skill)", verifyAccepted: verifyAccepted)
    }

    /// - Parameter outcome: Runs exactly once with what became of the prompt,
    ///   after any retries have settled — including on the paths that refuse to
    ///   send at all. A caller holding the message needs an answer on every
    ///   path, because silence here is indistinguishable from a verification
    ///   still running and would leave it waiting forever.
    func sendCommand(
        _ command: String,
        verifyAccepted: Bool = true,
        retry: SubmitRetryPolicy = .resubmit,
        entryIDs: [UUID] = [],
        outcome: ((SubmitOutcome) -> Void)? = nil
    ) {
        guard isRunning && !hasExited else {
            SessionSubmit.log("sendCommand refused — session not running")
            outcome?(.abandoned)
            return
        }
        commandBacklog.append(
            PendingCommand(
                command: command, verifyAccepted: verifyAccepted,
                retry: retry, entryIDs: entryIDs, outcome: outcome))
        pumpCommands()
    }

    /// A command waiting for the one in flight.
    private struct PendingCommand {
        let command: String
        let verifyAccepted: Bool
        let retry: SubmitRetryPolicy
        /// The inbox entries this carries.
        let entryIDs: [UUID]
        let outcome: ((SubmitOutcome) -> Void)?
    }

    /// Commands waiting their turn, oldest first.
    ///
    /// One gesture at a time. A send is not one write but a sequence — wait
    /// for readiness, write the text, then press Return — and two running at
    /// once interleave into a composer that ends up holding both commands and
    /// then receiving two Returns. Nothing downstream can put that right,
    /// because by then both are one line of input.
    private var commandBacklog: [PendingCommand] = []
    private var commandInFlight = false

    /// Set while a reset waits for its screen: the queue stands aside.
    private var isAwaitingRedraw = false

    /// Finds the transcript a send is confirmed in.
    private let transcriptFinder = ClaudeTranscriptFinder()

    /// The conversation this process was opened on with `--resume`.
    private var resumedConversationId: String?

    /// Start the next command, if nothing is going out already.
    ///
    /// Everything the send decides is decided in `deliverCommand`, at the
    /// moment of writing, rather than when the command was handed over. That
    /// is the rule the context-reset steps below already state for the inbox
    /// route: a queue puts an unknown amount of time between deciding and
    /// writing, and anything settled up front is settled in the wrong context
    /// by the time the command lands. This queue is another such delay, so the
    /// same rule covers it.
    private func pumpCommands() {
        guard !commandInFlight, !commandBacklog.isEmpty else { return }
        guard isRunning && !hasExited else {
            // The session went away with commands still waiting. Each gets the
            // answer its caller is owed rather than silence, which would leave
            // one holding a message it cannot recompose waiting forever.
            let dropped = commandBacklog
            commandBacklog.removeAll()
            SessionSubmit.log(
                "sendCommand dropped \(dropped.count) — session not running")
            for pending in dropped { pending.outcome?(.abandoned) }
            return
        }
        commandInFlight = true
        let next = commandBacklog.removeFirst()
        if let gate = ResetGate(next.command, harness: harness, launch: launchGeneration) {
            // Trimmed here rather than by the caller: any earlier and the agent
            // fills the buffer again before a queued reset goes out.
            isAwaitingRedraw = true
            // Or a ready arriving during the looks types what an earlier reset owed.
            pendingReadyActions.removeAll()
            trimTerminalBuffer()
            lookForRedraw(next, gate)
            return
        }
        let deliver = { [self] (transcript: URL?) in
            deliverCommand(
                next.command, verifyAccepted: next.verifyAccepted,
                retry: next.retry, transcript: transcript,
                entryIDs: next.entryIDs, outcome: next.outcome)
        }

        // Only a send that will be confirmed from the transcript waits for it.
        guard next.verifyAccepted, !isInTurn else {
            deliver(nil)
            return
        }
        findTranscript { [self] transcript in
            guard isRunning && !hasExited else {
                // Back in the lane, which answers all it holds as dropped.
                commandBacklog.insert(next, at: 0)
                commandInFlight = false
                pumpCommands()
                return
            }
            deliver(transcript)
        }
    }

    /// Types a reset only once Claude Code has drawn on the blanked screen.
    private func lookForRedraw(_ reset: PendingCommand, _ gate: ResetGate) {
        var gate = gate
        let drawn = backend.map {
            $0.isKittyKeyboardActive && $0.hasReceivedOutput && $0.hasVisibleContent
        }
        let verdict = gate.look(
            running: isRunning && !hasExited && drawn != nil,
            launch: launchGeneration, drawn: drawn == true, driven: driven)
        if verdict == .lookAgain {
            DispatchQueue.main.asyncAfter(deadline: .now() + harness.readinessPollInterval) {
                [self] in lookForRedraw(reset, gate)
            }
            return
        }
        isAwaitingRedraw = false
        switch verdict {
        case .type:
            deliverCommand(
                reset.command, verifyAccepted: reset.verifyAccepted,
                retry: reset.retry, transcript: nil,
                entryIDs: reset.entryIDs, outcome: reset.outcome)
        case .release, .hold:
            giveUpReset(gate, verdict, outcome: reset.outcome)
        case .abandon:
            SessionSubmit.log("  session gone before the write")
            finishCommand()
            reset.outcome?(.abandoned)
        case .lookAgain:
            break
        }
    }

    /// Nothing is typed, so a dropped reset leaves nothing to undo.
    private func giveUpReset(
        _ gate: ResetGate, _ verdict: ResetGate.Verdict,
        outcome: ((SubmitOutcome) -> Void)?
    ) {
        if verdict == .release {
            autoClearArmed = true
        } else {
            awaitReset()
            heldReset = HeldReset(command: gate.command, since: resetSentAt)
        }
        let detail = gate.failureDetail(verdict)
        SessionSubmit.log(
            "\(gate.command) not typed session=\(sessionRef): nothing drawn,"
                + " inbox \(verdict == .release ? "released" : "held")")
        whenLedgerSessionKnown { ledgerSessionId in
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: ResetGate.failedEventType,
                source: "galaxy-app/reset",
                detailData: detail
            )
        }
        // Its inbox row is done with: kept, it would be typed a second time.
        outcome?(.unverifiable)
        finishCommand()
        noteInputReadyIfFirst()
        inboxConsumer.wake()
    }

    /// A reset's bookkeeping apart from its turn: what was queued against the
    /// old context is dropped, and `/handoff` waits for the new one.
    private func awaitReset() {
        isReady = false
        resetSentAt = Date()
        pendingReadyActions.removeAll()
        oneShotTurnEndActions.removeAll()

        // Registered here rather than by the caller: a session still ready
        // would send it into the context the reset is about to throw away.
        waitForReady { [weak self] in
            self?.sendSkill("handoff")
        }
    }

    private func findTranscript(then found: @escaping (URL) -> Void) {
        let sessionId = claudeSessionId
        transcriptFinder.find(
            sessionId: sessionId, workingDirectory: workingDirectory,
            resumed: sessionId == resumedConversationId
        ) { [self] transcript, seconds in
            if seconds > 1 {
                SessionSubmit.log(
                    "transcript lookup session=\(id.uuidString.prefix(8)) took "
                        + String(format: "%.1fs", seconds))
            }
            // A `/clear` can move the session to another conversation meanwhile.
            guard claudeSessionId == sessionId else {
                findTranscript(then: found)
                return
            }
            found(transcript)
        }
    }

    /// Release the lane and start whatever is behind.
    private func finishCommand() {
        commandInFlight = false
        pumpCommands()
    }

    private func deliverCommand(
        _ command: String,
        verifyAccepted: Bool,
        retry: SubmitRetryPolicy,
        transcript: URL?,
        entryIDs: [UUID],
        outcome: ((SubmitOutcome) -> Void)?
    ) {
        // Capture pre-send turn state. If we're already in a turn,
        // the on_user_prompt_submit hook's turn:initiated event
        // can't serve as a submit-acceptance signal (isInTurn is
        // already true), so skip verification and fall back to
        // fire-and-forget.
        let wasInTurn = isInTurn

        // Whether an acceptance report can arrive at all. Detected from the
        // harness rather than left to the caller — a caller that forgot would
        // wait out the full window on every context reset and then press
        // submit again into the fresh session.
        let bypassesAcceptance = isContextResetCommand(command)

        // Galaxy-initiated context-reset commands (/clear,
        // /compact) bypass Claude Code's UserPromptSubmit hook
        // entirely — they're intercepted at the TUI level
        // before the prompt-submit pipeline runs. As a result,
        // no turn:initiated socket event ever fires for them
        // and Galaxy would never enter a turn. We compensate by
        // treating these as synthetic turns: optimistically
        // startTurn here, and rely on the matching
        // context:cleared / context:compacted socket event
        // (handled in EventCoordinator) to call endTurn.
        //
        // Also reset isReady so that the post-reset /handoff
        // chain (waitForReady) waits for the matching
        // session:ready event (ref="clear"/"compact") emitted
        // from on_clear / on_compact rather than firing
        // immediately on the previous resume's stale isReady=true.
        //
        // Context reset also invalidates anything queued against
        // the prior lifecycle: post-ready actions (e.g., a
        // /handoff still waiting on a previous compact's
        // session:ready) and post-turn-end actions (e.g., a
        // queued review-message send). Clear both before this
        // cycle's actions register so the new lifecycle's events
        // fire only this cycle's actions.
        if bypassesAcceptance {
            startTurn(source: "sendCommand:\(command)")
            awaitReset()
        }

        // One trailing space, and it is load-bearing — do not tidy it away.
        //
        // A leading slash opens Claude Code's completion popup, and the popup
        // consumes the submit keystroke, which made the prompts Galaxy drives
        // itself the least reliable ones in the app: the text landed and then
        // nothing submitted it. The popup filters on the token under the
        // cursor, so a space ends that token, leaves nothing to match, and
        // closes it. Being a state change in the TUI rather than a wait for
        // one, it needs no keystroke paced against a render nobody can observe.
        //
        // It rides in the same write as the command deliberately. Sending it as
        // a separately paced piece was considered and is unnecessary: the popup
        // closes on batched input, measured against /clear and /handoff, so
        // splitting it would add a moving part to fix something that is not
        // broken.
        //
        // Unconditional, because branching on it would buy nothing: Claude Code
        // trims the input, so a plain message carries the space harmlessly, and
        // slash commands take arguments, so an empty one parses as none.
        //
        // Composed inside the delivery seam rather than here, so what closes a
        // completion popup is the agent's answer.

        // Anchors the submit diagnostics: everything that follows is relative
        // to this line, and it is the only one naming the session and the
        // decisions this app made. Logged before the write rather than after,
        // so a readiness timeout still leaves a record of what was attempted.
        SessionSubmit.log(
            "sendCommand session=\(id.uuidString.prefix(8)) "
                + "verifyAccepted=\(verifyAccepted) wasInTurn=\(wasInTurn) "
                + "bypasses=\(bypassesAcceptance) retry=\(retry)"
        )

        guard let backend = backend else {
            SessionSubmit.log("  no backend — nothing sent")
            outcome?(.abandoned)
            finishCommand()
            return
        }

        // Opt out by value, not by skipping the call. Three reasons a send is
        // unverifiable, and all of them are about whether a report can arrive
        // rather than whether anyone would notice: the caller has independent
        // confirmation, the command bypasses the agent's prompt pipeline, or a
        // turn is already running so there is no turn-start left to wait for.
        let verifiable = verifyAccepted && !wasInTurn && !bypassesAcceptance
        let receipt = verifiable
            ? transcript.map { ClaudeTranscriptReceipt(transcript: $0, prompt: command) }
            : nil
        // Read before the write: a file this very prompt creates doesn't count.
        let turnStartCounts = ClaudeTranscriptFinder.turnStartCounts(
            inbox: !entryIDs.isEmpty, transcript: transcript)
        var endsWhenTyped = 0

        backend.deliverPrompt(
            command,
            harness: harness,
            isAlive: { [weak self] in
                guard let self else { return false }
                return self.isRunning && !self.hasExited
            },
            willType: { [weak self] in
                guard let self else { return }
                self.typedEntryIDs.formUnion(entryIDs)
                self.typedReceipts.typing(
                    command, receipt: receipt, for: entryIDs,
                    queued: self.inbox.entries.map(\.id))
                endsWhenTyped = self.turnEndsSeen
            },
            verification: receipt.map {
                submitVerification($0, turnStartCounts: turnStartCounts)
            },
            retry: retry,
            // Only a queued message waits out the long watch.
            watchRounds: entryIDs.isEmpty ? 1 : AgentInboxConsumer.attemptCeiling,
            // Releases the lane on every path this seam can end on, including
            // the ones that never wrote — a gesture abandoned before its write
            // would otherwise hold everything behind it for the life of the
            // session.
            then: { [weak self] in self?.finishCommand() },
            outcome: { [weak self] result in
                if result == .accepted, let receipt, let self {
                    if TranscriptTurn.mayOpen(
                        text: command, transcriptConfirmed: receipt.hasArrived(),
                        running: self.isRunning && !self.hasExited, inTurn: self.isInTurn,
                        endsWhenTyped: endsWhenTyped, endsNow: self.turnEndsSeen)
                    {
                        self.startTurn(source: "transcript")
                    }
                    self.watchForCutOff(command, receipt: receipt)
                }
                outcome?(result)
            }
        )
    }

    /// Accepted is not the same as whole: Claude Code drops text from the
    /// middle of long typed input and reports nothing. Waits for the
    /// transcript, since acceptance can come first from the prompt hook.
    private func watchForCutOff(
        _ sent: String,
        receipt: ClaudeTranscriptReceipt,
        deadline: Date = Date() + 5
    ) {
        guard !sent.hasPrefix("/") else { return }
        if receipt.hasArrived() {
            if let shortfall = receipt.shortfall(of: sent) {
                recoverCutOff(sent, shortfall: shortfall)
            }
            return
        }
        guard Date() < deadline else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.watchForCutOff(sent, receipt: receipt, deadline: deadline)
        }
    }

    /// Keeps the whole text on the timeline and queues a pointer to it.
    /// Resending it typed would only risk the same loss.
    private func recoverCutOff(_ sent: String, shortfall: PromptShortfall) {
        SessionSubmit.log(
            "  CUT OFF — \(shortfall.receivedCharacters) of "
                + "\(shortfall.sentCharacters) characters reached the transcript")

        guard let ledgerSessionId else {
            SessionSubmit.log("  not recovered — no ledger session to keep it on")
            return
        }

        TimelineService.recordReturningID(
            ledgerSessionId: ledgerSessionId,
            eventType: "prompt:truncated",
            source: "galaxy-app/inbox",
            detailData: [
                "message": sent,
                "sent_characters": shortfall.sentCharacters,
                "received_characters": shortfall.receivedCharacters,
            ]
        ) { [weak self] id in
            guard let self else { return }
            guard let id else {
                SessionSubmit.log("  not recovered — the full text was not recorded")
                return
            }
            self.enqueueMessage(
                ReviewDelivery.cutOffPointer(
                    receivedCharacters: shortfall.receivedCharacters,
                    sentCharacters: shortfall.sentCharacters,
                    readCommand: ReviewStore.galaxyTimeline.readCommand(id)
                ),
                sourceLabel: "Cut-off recovery",
                origin: .galaxy,
                delivery: .standalone
            )
        }
    }

    // MARK: - Turn State (socket-driven)

    /// Called when a turn-start signal arrives (socket
    /// turn:initiated event, or sendCommand). Sets
    /// isInTurn and fires the onTurnStart callback.
    ///
    /// `ref` is the timeline event row ID (when called from
    /// a socket event) — surfaced in the log so an agent can
    /// `grep "ref=N"` to correlate state transitions with
    /// `galaxy-timeline list --json` rows.
    func startTurn(
        source: String = "unknown",
        ref: String? = nil,
        turnID: String? = nil
    ) {
        let refTag = ref.map { " ref=\($0)" } ?? ""
        runningTurn.started(turnID, whileRunning: isInTurn)
        if isInTurn {
            // Surfaced so a stale-busy session that swallows fresh
            // turn:initiated events leaves a fingerprint in the log.
            GalaxyLog.events(
                "[\(sessionRef)] TurnState:"
                + " startTurn while already in turn"
                + " turn=\(runningTurn.id ?? "?")"
                + "\(refTag) source=\(source)"
            )
            return
        }
        GalaxyLog.events(
            "[\(sessionRef)] TurnState: startTurn"
            + "\(refTag) source=\(source)"
            + " isInTurn: false→true"
        )
        isInTurn = true
        turnStartTime = Date()
        if openingWait.resumeUnstarted {
            openingWait.turnStarted()
            SessionSubmit.log("inbox hold lifted: a turn started session=\(sessionRef)")
        }
        onTurnStart?(self)
    }

    /// Called when an authoritative turn-end signal
    /// arrives (socket event). Clears turn state and
    /// fires the onTurnEnd callback with the turn's
    /// duration.
    ///
    /// `ref` mirrors `startTurn` — the timeline event row
    /// ID, surfaced in the log for grep-based correlation
    /// with the timeline DB.
    func endTurn(
        source: String = "unknown",
        ref: String? = nil,
        turnID: String? = nil
    ) {
        // Deferred so it runs on the way out of every path, including the one
        // just below that returns without a transition: an end for a turn
        // already closed is still a chance to send what waits. A message typed
        // and lost isn't typed again; it stays marked for a person or sender.
        //
        // Unconditional, including the interrupt this app infers from a
        // keystroke rather than receives. Suppressing that one was tried and
        // reverted: it bought almost nothing, because a wrong interrupt clears
        // the turn flag either way and the next wake from any source drains
        // through the same open window. What it cost was real — a reader who
        // aborts a turn and walks away leaves the message sitting beside an
        // idle agent. False interrupts are answered where they are made, in
        // `TurnInterrupt`.
        defer { inboxConsumer.wake() }

        turnEndsSeen += 1

        let refTag = ref.map { " ref=\($0)" } ?? ""
        if !isInTurn {
            // Silent bail-out under the old code path;
            // surfaced now so a stale-idle session that
            // swallows turn:completed events leaves an
            // obvious fingerprint.
            //
            // Except for turn:continued, which is a point event the
            // Stop hook records when the agent worked with no turn
            // open. Arriving on an idle session is what it is *for*,
            // so logging it as ignored describes the normal case as a
            // defect and buries the ones that are.
            if !source.hasSuffix("turn:continued") {
                GalaxyLog.events(
                    "[\(sessionRef)] TurnState:"
                    + " endTurn IGNORED (not in turn)"
                    + "\(refTag) source=\(source)"
                )
            }
            return
        }
        if runningTurn.outlives(source, of: turnID) {
            GalaxyLog.events(
                "[\(sessionRef)] TurnState:"
                + " endTurn IGNORED (another turn's)"
                + "\(refTag) source=\(source)"
            )
            return
        }
        GalaxyLog.events(
            "[\(sessionRef)] TurnState: endTurn"
            + "\(refTag) source=\(source)"
            + " isInTurn: true→false"
        )
        isInTurn = false
        openingWait.turnEnded(eventID: ref.flatMap { Int64($0) })
        defer { noteInputReadyIfFirst() }

        let duration = turnStartTime.map {
            Date().timeIntervalSince($0)
        }
        turnStartTime = nil

        // Drain one-shot post-turn actions. Drain BEFORE
        // calling them so the source array is empty before
        // any action runs — protects against an action that
        // re-enters endTurn or re-registers a new one-shot.
        let firedPostTurnActions = !oneShotTurnEndActions.isEmpty
        if firedPostTurnActions {
            let actions = oneShotTurnEndActions
            oneShotTurnEndActions.removeAll()
            for action in actions {
                action()
            }
        }

        // Raised across onTurnEnd only, so the auto-clear decision taken
        // inside it can see that work is still on its way out.
        didFirePostTurnActions = firedPostTurnActions
        onTurnEnd?(self, duration)
        didFirePostTurnActions = false
    }

    /// Register a closure to fire on the next endTurn(). Fires
    /// once, then unregisters. If the session is currently in a
    /// turn, the action waits for that turn to end. If between
    /// turns, the action waits for the next startTurn → endTurn
    /// cycle. Multiple actions can be queued; all fire together
    /// on the next endTurn.
    func onceAfterTurnEnd(_ action: @escaping () -> Void) {
        oneShotTurnEndActions.append(action)
    }

    /// Marks this session as ready. Called from
    /// EventCoordinator on receipt of a `session:ready`
    /// socket event (refs: resume / clear / compact).
    /// Idempotent — repeat calls during the same lifecycle
    /// are no-ops. Reset to false on `startProcess`,
    /// `releaseBackend`, `processDidExit`, and inside
    /// `sendCommand` for context-reset commands.
    func markReady() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  self.isRunning, !self.hasExited
            else { return }
            if !self.isReady {
                self.isReady = true
                self.hasEverBeenReady = true
                self.resetSentAt = nil
                SessionSubmit.log(
                    "markReady session=\(self.sessionRef)")
            }
            self.noteInputReadyIfFirst()
            // The other moment worth waking for, and the one a turn end cannot
            // cover: `/clear` and `/compact` are intercepted before the prompt
            // pipeline, so they produce no Stop and end no turn. A queue that
            // only watched turn ends would sit through a context reset waiting
            // for a boundary that never comes. This also catches a session
            // coming back with messages queued while it was down.
            self.inboxConsumer.wake()
        }
    }

    // MARK: - Opening turn

    /// Ask claude-persona whether this launch submits an opening message.
    /// Off the main thread; until it answers, the inbox treats the opening as
    /// coming, which costs at most the lookup's few milliseconds.
    private func lookUpOpening(persona: String, launcher: String, generation: Int) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let started = Date()
            let answer = Self.runPersonaLookup(persona: persona, launcher: launcher)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            DispatchQueue.main.async {
                guard let self, self.launchGeneration == generation else { return }
                let expects: Bool
                switch answer {
                case .some(let value):
                    expects = value
                    SessionSubmit.log(
                        "opening lookup session=\(self.sessionRef) persona=\(persona)"
                            + " opening=\(value) (\(elapsed)ms)")
                case .none:
                    // No way to tell, and blocking on a turn that may never
                    // come would strand the inbox, so a quiet start is assumed.
                    expects = false
                    GalaxyLog.submit(
                        "opening lookup FAILED session=\(self.sessionRef) persona=\(persona)"
                            + " (\(elapsed)ms) — assuming no opening; needs"
                            + " claude-persona 1.6.0's show --json")
                }
                self.openingWait.resolve(expectsOpening: expects)
                self.noteInputReadyIfFirst()
                self.inboxConsumer.wake()
            }
        }
    }

    /// `claude-persona show <persona> --json`, read for its opening message.
    private static func runPersonaLookup(persona: String, launcher: String) -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launcher)
        process.arguments = ["show", persona, "--json"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return OpeningWait.expectsOpening(personaJSON: data)
    }

    /// A resume that sends `/galaxy:resume` opens with that turn, so the inbox
    /// and `session:input-ready` wait for it to end.
    func expectResumeTurn() {
        openingWait.expectTurn()
    }

    /// The opening a launch expected never came, as a person judged it, or a
    /// `/galaxy:resume` that could not be sent.
    func releaseOpeningWait(trigger: String) {
        guard openingWait.isAwaiting else { return }
        SessionSubmit.log(
            "opening wait released (\(trigger)) session=\(sessionRef)")
        openingWait.release()
        noteInputReadyIfFirst()
        inboxConsumer.wake()
    }

    /// A `/galaxy:resume` that wasn't accepted opens no turn. A locked driven
    /// session holds its inbox instead of draining it into whatever prompt
    /// swallowed the resume; anything else releases the wait as before.
    func resumeNotTaken(_ outcome: SubmitOutcome) {
        let holds = OpeningWait.holdsResume(
            accepted: outcome == .accepted,
            turnRunning: isInTurn || outcome == .unverifiable,
            driven: isDriven,
            locked: isInputLocked,
            running: isRunning && !hasExited)
        guard holds else {
            releaseOpeningWait(trigger: "/galaxy:resume not accepted")
            return
        }
        openingWait.resumeNotTaken()
        guard openingWait.resumeUnstarted else { return }
        let submitOutcome = outcome == .abandoned ? "abandoned" : "unconfirmed"
        SessionSubmit.log(
            "inbox held: /galaxy:resume \(submitOutcome), no turn started"
                + " session=\(sessionRef)")
        let detail = openingWait.inputHeldDetail(outcome: submitOutcome)
        whenLedgerSessionKnown { ledgerSessionId in
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: OpeningWait.inputHeldEventType,
                source: "galaxy-app/driven",
                detailData: detail
            )
        }
    }

    /// Ends a resume hold whose lock has come off, typing nothing: what it
    /// kept back was paused at the release. Called once the lock's own row is
    /// recorded, so a driver reads the release before the input-ready it led to.
    func liftResumeHold(releasedBy releaser: DrivenState.Releaser) {
        guard openingWait.resumeUnstarted, !isInputLocked else { return }
        SessionSubmit.log(
            "inbox hold lifted: lock released by \(releaser.rawValue) session=\(sessionRef)")
        openingWait.releaseOnUnlock(by: releaser)
        noteInputReadyIfFirst()
        inboxConsumer.wake()
    }

    /// Record `session:input-ready` the first time this launch can take a
    /// prompt. Driven sessions only, like their other lifecycle events, and a
    /// timeline row so a driver that subscribes late still finds it.
    private func noteInputReadyIfFirst() {
        guard isDriven, !inputReadyRecorded, submitBlockReason == nil else { return }
        inputReadyRecorded = true
        let detail = openingWait.inputReadyDetail
        SessionSubmit.log(
            "input ready session=\(sessionRef)"
                + " opening=\(openingWait.openingEventID.map(String.init) ?? "none")")
        whenLedgerSessionKnown { ledgerSessionId in
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: OpeningWait.inputReadyEventType,
                source: "galaxy-app/driven",
                detailData: detail
            )
        }
    }

    /// Run `action` once a resume's `session:ready` arrives, and start the
    /// clock that lets a lost one be recovered the way a reset's is. Without
    /// the clock, a lost resume signal held the queue until another resume.
    func awaitResumeReady(then action: @escaping () -> Void) {
        resetSentAt = Date()
        waitForReady(then: action)
    }

    /// Whether a lost readiness signal can be looked for: a reset or resume
    /// went out from here and nothing has reported it ready since.
    var canRecoverLostReady: Bool {
        submitBlockReason == .awaitingReset && resetSentAt != nil
    }

    /// Set while a lost-readiness check runs, so a burst of idle reports
    /// spawns one timeline query rather than one each.
    private var isCheckingLostReady = false

    /// Mark ready a session whose post-reset `session:ready` was lost, once the
    /// timeline records the reset. Without it, nothing reopened the queue
    /// until the next reset; `outcome` reports whether this one did.
    func recoverLostReady(
        trigger: String,
        outcome: ((Bool) -> Void)? = nil
    ) {
        guard canRecoverLostReady,
              let sentAt = resetSentAt,
              let lsid = ledgerSessionId,
              !isCheckingLostReady
        else {
            outcome?(false)
            return
        }
        isCheckingLostReady = true

        Task { [weak self] in
            let reset: TimelineEvent?
            let failure: Error?
            do {
                reset = try await TimelineQueryService.shared
                    .fetchContextReset(ledgerSessionId: lsid, since: sentAt)
                failure = nil
            } catch {
                reset = nil
                failure = error
            }

            await MainActor.run {
                guard let self else { return }
                self.isCheckingLostReady = false

                // Re-read: the real signal may have landed, or another reset
                // gone out, while the query ran.
                guard self.resetSentAt == sentAt,
                      self.submitBlockReason == .awaitingReset
                else {
                    outcome?(self.resetSentAt == nil)
                    return
                }

                if let failure {
                    GalaxyLog.events(
                        "[\(self.sessionRef)] \(trigger): lost-ready check"
                        + " failed: \(failure)"
                    )
                    outcome?(false)
                    return
                }
                guard let reset else {
                    GalaxyLog.events(
                        "[\(self.sessionRef)] \(trigger): still awaiting reset"
                        + " — none recorded since \(sentAt)"
                    )
                    outcome?(false)
                    return
                }
                GalaxyLog.events(
                    "[\(self.sessionRef)] \(trigger): session:ready never"
                    + " arrived; timeline has \(reset.eventType)"
                    + " ref=\(reset.id) — marking ready"
                )
                self.markReady()
                outcome?(true)
            }
        }
    }

    /// Run `action` once the session is ready. Fires
    /// immediately if already ready; otherwise subscribes
    /// to `$isReady` and fires on the first true value.
    ///
    /// The wait is bounded by session lifetime and by
    /// context-reset events: `processDidExit` clears any
    /// pending actions on session death, and `sendCommand`
    /// for `/clear` / `/compact` clears them before
    /// queueing new ones (since a context reset
    /// invalidates anything queued against the prior
    /// lifecycle). No wall-clock timeout — `/compact` on a
    /// large session can take well over 30 seconds for
    /// Claude to summarize before its `session:ready`
    /// fires, and a fixed timeout there silently dropped
    /// the queued `/handoff`.
    func waitForReady(
        then action: @escaping () -> Void
    ) {
        if isReady {
            action()
            return
        }

        let id = UUID()
        pendingReadyActions[id] = $isReady
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { [weak self] _ in
                    // Self-remove when our `.first()`
                    // finishes. Fires after delivery;
                    // explicit cancel via `removeAll`
                    // bypasses this path (Combine
                    // doesn't deliver completion on
                    // upstream cancel) but the entry
                    // is already removed by then.
                    self?.pendingReadyActions
                        .removeValue(forKey: id)
                },
                receiveValue: { _ in action() }
            )
    }

    /// Returns the CLI command to resume this session outside of Galaxy.
    /// Uses `claude-persona <name>` for persona sessions, `claude` for vanilla.
    var resumeCommand: String {
        var cmd = "cd \(workingDirectory)"
        if let persona = personaName {
            cmd += " && claude-persona \(persona)"
            cmd += " --resume \(claudeSessionId)"
            if isVibe {
                cmd += " --vibe"
            }
        } else {
            cmd += " && claude --resume \(claudeSessionId)"
            if isVibe {
                cmd += " --dangerously-skip-permissions"
            }
        }
        if isDriven {
            let extra = DrivenLaunch.arguments(
                persona: personaName != nil, callerSettings: driven?.settings)
            cmd += " " + extra.map(Self.shellQuoted).joined(separator: " ")
        }
        return cmd
    }

    private static func shellQuoted(_ argument: String) -> String {
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:~"))
        guard argument.unicodeScalars.contains(where: { !plain.contains($0) }) else {
            return argument
        }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Persistence

    /// Snapshot this session's persistable state.
    ///
    /// Twenty-six fields, mirrored by `init(restoring:)` below except for the
    /// last two, which are observations of a running session rather than state
    /// to restore. This direction is compiler-checked: `PersistedSession` has
    /// no hand-written initialiser, so a field added to it makes this call a
    /// missing-argument error. The other direction is not.
    func toPersistedState() -> PersistedSession {
        PersistedSession(
            id: id,
            sessionRef: sessionRef,
            givenName: givenName,
            claudeSessionId: claudeSessionId,
            workingDirectory: workingDirectory,
            personaName: personaName,
            isVibe: isVibe,
            createdAt: createdAt,
            driven: driven,
            ledgerSessionId: ledgerSessionId,
            ledgerSessionIdentifiers: ledgerSessionIdentifiers,
            ledgerSuggestedName: ledgerSuggestedName,
            ledgerCwd: ledgerCwd,
            ledgerProjectDir: ledgerProjectDir,
            ledgerGitBranch: ledgerGitBranch,
            ledgerModelDisplayName: ledgerModelDisplayName,
            ledgerContextPercentage: ledgerContextPercentage,
            ledgerTokensUsed: ledgerTokensUsed,
            ledgerTokensMax: ledgerTokensMax,
            ledgerCostUsd: ledgerCostUsd,
            ledgerLinesAdded: ledgerLinesAdded,
            ledgerLinesRemoved: ledgerLinesRemoved,
            ledgerStartedAt: ledgerStartedAt,
            ledgerUpdatedAt: ledgerUpdatedAt,
            inboxDepth: inbox.entries.count,
            submitBlockReason: submitBlockReason?.rawValue,
            lostReadyRecoverable: canRecoverLostReady
        )
    }

    /// Restore a session from persisted state. Creates in stopped
    /// state with no backend and no running process. The backend
    /// is lazily created by ensureBackend() on resume.
    /// Rebuild from the persisted shape.
    ///
    /// The silent half of the pair. A field added to `PersistedSession` and to
    /// `toPersistedState()` but not read here compiles, writes correctly, and
    /// then quietly fails to come back — there is no test for this, so confirm
    /// a new field by quitting and relaunching rather than by reading.
    init(restoring state: PersistedSession) {
        self.id = state.id
        self.sessionRef = state.sessionRef
        self.claudeSessionId = state.claudeSessionId
        self.createdAt = state.createdAt
        self.workingDirectory = state.workingDirectory
        self.personaName = state.personaName
        self.isVibe = state.isVibe
        self.driven = state.driven
        // Clamped for the same reason as the other initializer: a settings
        // value has never been bounded by a zoom gesture.
        self.terminalFontSize = TerminalFontSizeBounds.standard.clamped(
            SettingsManager.shared.settings.defaultTerminalFontSize
        )

        // No backend — stopped sessions don't need one.
        // ensureBackend() creates it on resume.
        self.backend = nil

        // Restore Galaxy-only state
        self.givenName = state.givenName

        // Stopped state — no running process
        self.isRunning = false
        self.hasExited = true

        // Restore ledger enrichment data (immediate sidebar content)
        self.ledgerSessionId = state.ledgerSessionId
        self.ledgerSessionIdentifiers = state.ledgerSessionIdentifiers
        self.ledgerSuggestedName = state.ledgerSuggestedName
        self.ledgerCwd = state.ledgerCwd
        self.ledgerProjectDir = state.ledgerProjectDir
        self.ledgerGitBranch = state.ledgerGitBranch
        self.ledgerModelDisplayName = state.ledgerModelDisplayName
        self.ledgerContextPercentage = state.ledgerContextPercentage
        self.ledgerTokensUsed = state.ledgerTokensUsed
        self.ledgerTokensMax = state.ledgerTokensMax
        self.ledgerCostUsd = state.ledgerCostUsd
        self.ledgerLinesAdded = state.ledgerLinesAdded
        self.ledgerLinesRemoved = state.ledgerLinesRemoved
        self.ledgerStartedAt = state.ledgerStartedAt
        self.ledgerUpdatedAt = state.ledgerUpdatedAt

        // No configureTerminal() — nothing to configure
    }

    func startProcess(executablePath: String, resume: Bool = false) {
        // Start process directly (not via shell) so the backend can
        // properly monitor it. No backend means nothing to start.
        guard backend != nil else {
            GalaxyLog.session("Cannot start process - no backend")
            return
        }

        // Set readiness/running synchronously, before the environment
        // capture is dispatched. resumeSession() registers its
        // waitForReady action and refreshes menu state immediately
        // after this call returns, and both read these flags. The PTY
        // spawn itself happens on the main-thread hop below; the
        // session:ready event that drives the queued /galaxy:resume
        // only arrives once the resumed hook lifecycle completes — long
        // after the spawn — so deferring the spawn is safe.
        //
        // Reset readiness — each new lifecycle starts unready. The
        // on_resume / on_startup hook emits `session:ready` once it
        // completes, flipping this back to true via markReady().
        isReady = false
        hasEverBeenReady = false
        resetSentAt = nil
        isRunning = true

        // claude-persona submits a persona's opening message on a fresh launch
        // and skips it on a resume; plain `claude` is launched with none.
        launchGeneration += 1
        inputReadyRecorded = false
        resumedConversationId = resume ? claudeSessionId : nil
        if let persona = personaName, !resume {
            openingWait = .pendingLookup
            lookUpOpening(persona: persona, launcher: executablePath, generation: launchGeneration)
        } else {
            openingWait = .quiet
        }

        // A fresh process is a fresh crossing. A session resumed above the
        // line should be cleared at the end of its first turn, not made to
        // wait for a reading below a line it is nowhere near.
        autoClearArmed = true

        // Build args and determine executable.
        var args = ClaudeConversation.launchArguments(
            sessionId: claudeSessionId, persona: personaName, resume: resume, vibe: isVibe)
        let execName: String

        if let persona = personaName {
            // Persona session: launch via claude-persona
            execName = "claude-persona"

            if resume {
                GalaxyLog.session(
                    "Resuming persona '\(persona)' session \(claudeSessionId)"
                    + " in \(workingDirectory)"
                )
            } else {
                GalaxyLog.session(
                    "Starting persona '\(persona)' session with ID \(claudeSessionId)"
                )
            }
        } else {
            // Vanilla Claude session
            execName = "claude"

            if resume {
                GalaxyLog.session(
                    "Resuming Claude session \(claudeSessionId) in \(workingDirectory)"
                )
            } else {
                GalaxyLog.session("Starting new Claude session with ID \(claudeSessionId)")
            }
        }

        if isDriven {
            args.append(
                contentsOf: DrivenLaunch.arguments(
                    persona: personaName != nil, callerSettings: driven?.settings))
        }

        // Vanilla Claude sessions need CLAUDE_CLI_SESSION_ID in the env;
        // persona sessions get it via claude-persona's --settings mechanism.
        let injectSessionId = (personaName == nil)
        let sessionId = claudeSessionId

        // Sourcing the login profile can take ~0.2-0.3s, so capture the
        // environment off the main thread, then spawn back on main. This
        // gives the session the same environment a terminal (the Shell
        // pane) gets — profile secrets, full PATH, locale — instead of
        // launchd's minimal env.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard self != nil else { return }
            let envArray = Self.buildChildEnvironment(
                injectSessionId: injectSessionId,
                sessionId: sessionId
            )

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard let backend = self.backend else {
                    // Backend released between the synchronous guard above
                    // and now (effectively impossible mid-start). Undo the
                    // optimistic running state rather than leave a phantom.
                    self.isRunning = false
                    GalaxyLog.session("backend released before spawn for \(self.sessionRef)")
                    return
                }
                backend.startProcess(
                    executable: executablePath,
                    args: args,
                    environment: envArray,
                    execName: execName,
                    currentDirectory: self.workingDirectory
                )
                GalaxyLog.session(
                    "Started process for \(self.sessionRef) in \(self.workingDirectory)"
                )
            }
        }
    }

    /// Build the child process environment. Runs OFF the main thread
    /// because the login-shell capture sources the profile (~0.2-0.3s).
    ///
    /// Base is the user's login-shell environment (captured via
    /// `ShellEnvironment.loginShellEnvironment`) so a Galaxy session gets
    /// the same environment a terminal does — profile-exported secrets,
    /// the full PATH, locale. Falls back to this process's own
    /// (launchd-minimal) environment if the capture fails, so a session
    /// can always start.
    ///
    /// On top of the base it re-applies Galaxy's existing massaging:
    /// strip vars that interfere with a child session, force a
    /// known-good TERM/LANG, ensure ~/.local/bin is on PATH, and (for
    /// vanilla Claude sessions) inject CLAUDE_CLI_SESSION_ID.
    private static func buildChildEnvironment(
        injectSessionId: Bool,
        sessionId: String
    ) -> [String] {
        // Base: the login shell's environment; fall back to this
        // process's own environment if the capture fails.
        var envArray = ShellEnvironment.loginShellEnvironment()
            ?? ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }

        // Strip environment variables that interfere with child sessions:
        // - TERM/COLORTERM/LANG: overridden below for terminal behavior
        // - CLAUDECODE: set by running Claude Code sessions; if Galaxy.app
        //   was launched from within a Claude session, this prevents child
        //   processes from starting ("nested session" detection)
        // - CLAUDE_CLI_SESSION_ID: set by Claude Persona sessions; if Galaxy.app
        //   was launched from within such a session, the inherited value would
        //   cause ledger hooks to resolve to the parent session instead of this one
        // - CLAUDE_CODE_*: the same hazard from the other direction. Launching
        //   Galaxy.app from inside a Claude Code session — an agent restarting
        //   it with `open` — leaks CLAUDE_CODE_SESSION_ID and
        //   CLAUDE_CODE_CHILD_SESSION in, so a session spawned here would carry
        //   the launching session's identity. The whole family goes, since
        //   CLAUDE_CODE_ENTRYPOINT and CLAUDE_CODE_EXECPATH describe the parent
        //   too
        // - the inherited terminal identity: replaced below with Galaxy's own.
        //   See TerminalIdentity for which entries and why
        envArray = envArray.filter {
            !$0.hasPrefix("TERM=") &&
            !$0.hasPrefix("COLORTERM=") &&
            !$0.hasPrefix("LANG=") &&
            !TerminalIdentity.isInherited($0) &&
            !$0.hasPrefix("CLAUDECODE=") &&
            !$0.hasPrefix("CLAUDE_CLI_SESSION_ID=") &&
            !$0.hasPrefix("CLAUDE_CODE_")
        }
        envArray.append("TERM=xterm-256color")
        envArray.append(TerminalIdentity.declaration)
        // Don't set COLORTERM=truecolor — this makes Claude Code use 24-bit
        // true color RGB values from its own theme, bypassing the ANSI palette.
        // Without it, Claude Code falls back to ANSI indexed colors, which are
        // controlled by our installed palette and match Terminal.app's rendering.
        envArray.append("LANG=en_US.UTF-8")

        // Ensure ~/.local/bin is in PATH. When the login-shell capture
        // succeeds the profile already rebuilds PATH (this is then a
        // no-op); on the fallback path Galaxy.app inherits launchd's
        // minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin),
        // which doesn't include ~/.local/bin where claude-persona
        // resolves `claude` via PATH lookup.
        let localBin = "\(NSHomeDirectory())/.local/bin"
        if let pathIndex = envArray.firstIndex(where: { $0.hasPrefix("PATH=") }) {
            let existing = envArray[pathIndex]
            if !existing.contains(localBin) {
                envArray[pathIndex] = "\(existing):\(localBin)"
            }
        } else {
            envArray.append("PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:\(localBin)")
        }

        // Point non-interactive Bash tool calls at the user's bashrc.
        // Claude Code's Bash tool spawns `bash -c`, which sources a
        // startup file only when BASH_ENV names one. Without it, shell
        // functions defined in ~/.bashrc (version-manager shims, etc.)
        // are unavailable to tool calls — the login-shell environment we
        // captured above carries exported vars and PATH but not shell
        // functions. Set BASH_ENV to ~/.bashrc when that file exists and
        // the captured environment didn't already provide one (never
        // override a user-set value). Computed from NSHomeDirectory(), so
        // nothing is hardcoded to a specific home — correct for any user.
        let bashrc = "\(NSHomeDirectory())/.bashrc"
        let hasBashEnv = envArray.contains { $0.hasPrefix("BASH_ENV=") }
        if !hasBashEnv && FileManager.default.fileExists(atPath: bashrc) {
            envArray.append("BASH_ENV=\(bashrc)")
        }

        // Inject CLAUDE_CLI_SESSION_ID for vanilla Claude sessions so ledger
        // hooks resolve via Tier 1 (env var) instead of Tier 2 (PID). This
        // prevents PID-recycling from cross-linking ledger sessions.
        if injectSessionId {
            envArray.append("CLAUDE_CLI_SESSION_ID=\(sessionId)")
        }

        return envArray
    }

    func processDidExit(exitCode: Int32) {
        DispatchQueue.main.async {
            self.isRunning = false
            self.hasExited = true
            self.exitCode = exitCode

            // Clear turn state — a dead process can't be in a turn.
            if self.isInTurn {
                self.isInTurn = false
                self.turnStartTime = nil
            }

            // A dead process is not ready. Next resume cycle
            // re-arms via session:ready.
            if self.isReady {
                self.isReady = false
            }

            // A dead process owns no running agents. Its rows
            // are swept by the periodic reconcile; this is the
            // superscript catching up now rather than at the
            // next tick, since a session that has visibly
            // exited should not still be advertising work.
            self.runningAgentCount = 0
            self.setWaitingAgents(count: 0, on: [])
            self.setLastAgentWrite(nil)

            // A dead process can't have an active scrollback —
            // the TerminalHostView is being torn down by SwiftUI
            // as part of the hasExited transition. Reset
            // defensively so any subscriber reflects clean state.
            //
            // Cleared from here rather than from the host's teardown because
            // the registry outlives the host across a stop/resume, so a host
            // going away is not evidence the flag should drop.
            self.paneRegistry.setScrollbackOpen(false, kind: .session)

            // Cancel any pending post-turn-end actions (e.g., a
            // queued review-message send waiting on the next turn
            // boundary). Session is dead — no turn will end.
            self.oneShotTurnEndActions.removeAll()

            // Cancel any pending post-ready actions (e.g., a
            // /handoff still waiting on session:ready). Nothing
            // upstream can fire them now and they'd be invalid
            // for any future resumed lifecycle anyway.
            self.pendingReadyActions.removeAll()
            self.resetSentAt = nil

            // The inbox is deliberately NOT cleared here, unlike the two
            // stores above, and the difference is what each of them holds.
            // Those are *actions* — closures bound to a lifecycle that has
            // ended, meaningless to run against the next one. The inbox holds
            // *text a person wrote*, whose composing surface was destroyed
            // before it was ever handed over.
            //
            // Discarding it would be the failure this queue exists to prevent,
            // arriving by a different route: a message the reader can never
            // retype, gone without being shown to anyone. Keeping it costs a
            // message arriving into a fresher context than it was written
            // against — visible in the modal, and the reader's to delete. One
            // of those is recoverable and the other is not.

            // Release the backend to free ~32MB scrollback buffer.
            // The view shows StoppedSessionView now, not the terminal.
            self.releaseBackend()
        }
    }

    /// Terminate the Claude process gracefully. Routes through
    /// the backend, which performs the SIGHUP → SIGTERM →
    /// SIGKILL escalation. SIGHUP first because it's the
    /// canonical "terminal hangup" signal — Claude Code,
    /// claude-persona, and vibe sessions all exit cleanly on
    /// SIGHUP and have a chance to flush state; the harder
    /// signals fire only if the process refuses to exit
    /// within bounded grace periods.
    func terminateProcess() {
        guard let backend = backend else {
            GalaxyLog.session("Cannot terminate - no backend")
            return
        }
        backend.terminateProcess(signal: SIGHUP)
    }
}

// MARK: - AgentInboxHost

/// What the inbox needs from a session, and nothing more.
extension Session: AgentInboxHost {

    /// Whether this session can read a prompt right now.
    ///
    /// Stricter than "not mid-turn", and the last two terms are the reason
    /// Galaxy needs its own answer rather than the sibling app's. A context
    /// reset here is followed by a `/handoff` that waits on `session:ready`,
    /// and a resume is followed by `/galaxy:resume` the same way. Those are
    /// out of the inbox's scope on purpose — they are owed to a lifecycle
    /// rather than to a turn — so the queue has to stand aside until they have
    /// gone, or it races a sequence that must arrive in order.
    ///
    /// `isReady` covers the same ground from the other side: a session that has
    /// spawned but not reported ready is one whose input layer may not exist
    /// yet.
    var canSendNow: Bool { submitBlockReason == nil }

    /// Send-now is a person pushing a message out, which a lock refuses; the
    /// automatic drain the owner's messages ride is unaffected.
    var manualSendRefusal: String? { inputLockReason }

    /// The block, worded for someone looking at the inbox. Names the menu item
    /// only where it would be enabled.
    var sendBlockReason: String? {
        if let line = heldReset?.line(resetSentAt: resetSentAt) { return line }
        switch submitBlockReason {
        case nil: return nil
        case .notRunning: return "the session isn't running"
        case .exited: return "the session has exited"
        case .inTurn: return "the agent is mid-turn, and it will send when that ends"
        case .awaitingReset:
            return canRecoverLostReady
                ? "the session hasn't reported ready since its reset or "
                    + "resume; Sessions ▸ Mark Session Ready can check and "
                    + "release it"
                : "the session hasn't reported ready since its reset or resume"
        case .neverReady:
            return "the session never reported ready; Sessions ▸ Mark Session "
                + "Ready releases it"
        case .awaitingOpening:
            return "the session's opening turn hasn't ended yet; if it never "
                + "started, Sessions ▸ Mark Session Ready releases it"
        case .resumeUnstarted:
            return "its resume started no turn, so Claude Code may be showing a "
                + "prompt; nothing is typed in until a turn starts or you take it "
                + "over (Ledger tab ▸ Force release), and then what's queued here "
                + "stays paused until the driver locks the session again"
        }
    }

    /// Why a queued message cannot go out, or nil when one could.
    ///
    /// The reason rather than a bare bool, because a refusal is otherwise
    /// invisible: nothing reaches the terminal and the row does not move. Each
    /// case is a different problem. `.neverReady` can be released by hand, and
    /// `.awaitingReset` too once the timeline shows the reset happened.
    ///
    /// The order is load-bearing. `hasPendingReadyActions` is tested ahead of
    /// `isReady`, and `.neverReady` is additionally gated on
    /// `hasEverBeenReady`, so that one guarantee holds: `.neverReady` is
    /// reported only by a session that has never been at a prompt and owes
    /// nothing. `sendCommand` clears the pending actions and *then* registers
    /// the post-reset wait, so a resetting session passes through a window with
    /// an empty dictionary and a false `isReady` — ordering alone would call
    /// that `.neverReady` and invite a hand-release that fires the queued
    /// `/handoff` out of order.
    enum SubmitBlock: String {
        case notRunning = "not-running"
        case exited = "exited"
        case inTurn = "in-turn"
        case awaitingReset = "awaiting-reset"
        case neverReady = "never-reported-ready"
        /// Ready, but the launch's opening turn has not ended yet.
        case awaitingOpening = "awaiting-opening"
        /// A locked driven session's `/galaxy:resume` was not taken, and no
        /// turn has started since. Never released by hand: releasing the lock
        /// lifts it.
        case resumeUnstarted = "resume-started-no-turn"

        /// Human phrasing, for the log.
        var phrase: String {
            switch self {
            case .notRunning: return "not running"
            case .exited: return "exited"
            case .inTurn: return "in a turn"
            case .awaitingReset: return "waiting on a post-reset session:ready"
            case .neverReady: return "never reported ready"
            case .awaitingOpening: return "waiting for its opening turn"
            case .resumeUnstarted: return "held: its resume started no turn"
            }
        }
    }

    /// The blocks a lost signal leaves standing: a readiness report, or an
    /// opening turn that never came. Mid-turn, stopped and exited end without
    /// the reader.
    var canReleaseBlock: Bool {
        submitBlockReason == .awaitingReset || submitBlockReason == .neverReady
            || submitBlockReason == .awaitingOpening
    }

    /// Through `markReady`, so a `/galaxy:resume` or `/handoff` the session
    /// owes still goes ahead of the queue. Unforced, a reset or resume is
    /// released only once the timeline records it.
    func releaseBlock(force: Bool, completion: @escaping (Bool) -> Void) {
        guard canReleaseBlock else {
            completion(false)
            return
        }
        if submitBlockReason == .awaitingOpening {
            releaseOpeningWait(trigger: "inbox\(force ? ", forced" : "")")
            completion(true)
            return
        }
        if !force {
            if canRecoverLostReady {
                recoverLostReady(trigger: "inbox ready", outcome: completion)
                return
            }
            guard submitBlockReason == .neverReady else {
                completion(false)
                return
            }
        }
        SessionSubmit.log(
            "mark-ready by hand (inbox\(force ? ", forced" : ""))"
                + " session=\(sessionRef)")
        markReady()
        completion(true)
    }

    var submitBlockReason: SubmitBlock? {
        if !isRunning { return .notRunning }
        if hasExited { return .exited }
        if isInTurn { return .inTurn }
        if hasPendingReadyActions || isAwaitingRedraw { return .awaitingReset }
        if !isReady {
            return hasEverBeenReady ? .awaitingReset : .neverReady
        }
        if openingWait.resumeUnstarted { return .resumeUnstarted }
        if openingWait.isAwaiting { return .awaitingOpening }
        return nil
    }

    /// Put one unit in front of the agent and report what became of it.
    ///
    /// Routed through `sendCommand` rather than at the backend, so a queued
    /// message inherits everything an automated send already knows: the
    /// readiness wait, the pacing, the trailing space that closes a completion
    /// popup, the harness's own list of commands no acceptance can be reported
    /// for, and the synthetic-turn bookkeeping a context reset needs.
    /// Reimplementing any of that here would be a second copy of the one
    /// function this codebase went to some trouble to have only once.
    func deliver(
        _ unit: AgentInboxUnit,
        accepted: @escaping (Bool) -> Void
    ) {
        SessionSubmit.log(
            "inbox delivering \(unit.entryIDs.count) "
                + "entr\(unit.entryIDs.count == 1 ? "y" : "ies") "
                + "session=\(sessionRef) retry=\(unit.retry)")

        typedEntryIDs.subtract(unit.entryIDs)
        sendCommand(
            unit.body,
            retry: unit.retry,
            entryIDs: unit.entryIDs,
            outcome: { [weak self] outcome in
                switch outcome {
                // Unverifiable: no report was ever possible, so the entry has
                // done all it can. Either way, no late cut-off watch is owed.
                case .accepted, .unverifiable:
                    self?.typedReceipts.remove(unit.entryIDs)
                    accepted(true)
                case .unconfirmed, .abandoned:
                    accepted(false)
                }
            })
    }

    func wasTyped(_ unit: AgentInboxUnit) -> Bool {
        !typedEntryIDs.isDisjoint(with: unit.entryIDs)
    }

    func hasSinceArrived(_ entryID: UUID) -> Bool {
        typedReceipts.hasArrived(entryID)
    }

    /// A late arrival is checked for a cut as any accepted send is, and a
    /// driver's mark of unconfirmed is taken back.
    func didDeliver(_ entryIDs: [UUID]) {
        for send in typedReceipts.remove(entryIDs) {
            watchForCutOff(send.prompt, receipt: send.receipt)
        }
        for input in inputStalls.confirmed(entryIDs) {
            record(input, as: DrivenInputStalls.confirmedEventType, "confirmed")
        }
    }
}
