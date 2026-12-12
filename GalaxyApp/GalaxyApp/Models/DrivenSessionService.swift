import Foundation
import Galactic

/// What a driven session's owner can do to it, plus the person's force release.
///
/// Never shows UI: every outcome is a reply, because the caller is a program
/// with nobody at Galaxy's window to answer a dialog. Every operation that
/// writes to a session requires the owner's token, and all but `lock`,
/// `release`, `restore` and `rename` also require the lock to be held, so an
/// owner can never act on a session the person has taken over. A rename is a
/// label, touching neither the session's input nor its process.
@MainActor
final class DrivenSessionService {
    static let shared = DrivenSessionService()

    private var manager: SessionManager { SessionManager.shared }

    // MARK: - Creating

    /// `placement`, when given, files the session in the sidebar as it is
    /// made (`session new --under`); checked first, so a bad one makes
    /// nothing.
    func create(
        directory: String,
        persona: String?,
        name: String?,
        owner: String,
        placement rawPlacement: Any? = nil
    ) async -> DrivenReply {
        let owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return .failure(.init(message: "an owner is required")) }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            return .failure(.init(message: "no such directory: \(directory)"))
        }

        if let refusal = await startFolderRefusal(directory) {
            return .failure(.init(message: refusal))
        }

        if let persona {
            guard manager.claudePersonaPath != nil else {
                return .failure(.init(message: "claude-persona is not installed"))
            }
            let toml = NSHomeDirectory() + "/.claude-persona/personas/\(persona).toml"
            guard FileManager.default.fileExists(atPath: toml) else {
                return .failure(.init(message: "no such persona: \(persona)"))
            }
            if let refusal = await personaFolderRefusal(persona) {
                return .failure(.init(message: refusal))
            }
        }

        // Waited for after every await above, so no drag can start between
        // the gate opening and the session being filed.
        if rawPlacement != nil {
            guard await SidebarService.shared.dragGate.waitUntilIdle() else {
                return .failure(SidebarDragGate.refusal)
            }
        }

        let placement: SidebarPlacement?
        switch SidebarRequest.newSessionPlacement(rawPlacement, rows: manager.sidebarEntries()) {
        case .success(let value): placement = value
        case .failure(let failure): return .failure(failure)
        }

        let driven = DrivenState.issue(owner: owner)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = manager.createSession(
            workingDirectory: directory,
            personaName: persona,
            givenName: (trimmedName?.isEmpty ?? true) ? nil : trimmedName,
            isVibe: true,
            driven: driven,
            activate: false
        )
        GalaxyLog.events("driven session \(session.sessionRef) created for \(owner)")
        var reply: [String: Any] = [
            "id": session.id.uuidString,
            "token": driven.token,
            "name": session.sidebarTitle,
            "owner": owner,
        ]
        if let placement {
            let rows = manager.sidebarEntries()
            let filed = SidebarLayout.moving(session.id, to: placement, in: rows).flatMap { after in
                manager.applySidebar(SidebarChange(rows: after, events: [], reply: [:]))
            }
            if case .failure(let failure) = filed {
                GalaxyLog.events("driven session \(session.sessionRef) left at the bottom: \(failure.message)")
            }
            reply["marker_id"] = SidebarPlanner.nullable(
                SidebarLayout.section(of: session.id, in: manager.sidebarEntries())?.uuidString)
        }
        return .success(reply)
    }

    // MARK: - The lock

    func lock(id: String, token: String) -> DrivenReply {
        authorize(id: id, token: token, requireLock: false).flatMap { session, driven in
            guard !driven.locked else {
                return .failure(.init(message: "session is already locked"))
            }
            session.driven?.lock()
            record("lock:acquired", on: session, detail: ["owner": driven.owner])
            return .success(["id": session.id.uuidString, "locked": true])
        }
    }

    func release(id: String, token: String) -> DrivenReply {
        authorize(id: id, token: token, requireLock: true).flatMap { session, driven in
            session.driven?.release(by: .owner)
            record(
                "lock:released", on: session,
                detail: ["owner": driven.owner, "released_by": DrivenState.Releaser.owner.rawValue]
            ) { [weak session] in session?.liftResumeHold(releasedBy: .owner) }
            return .success(["id": session.id.uuidString, "locked": false])
        }
    }

    /// The person's backstop, from the Ledger tab. Needs no token: it exists
    /// for the day the owner cannot be asked.
    func forceRelease(sessionID: UUID) -> DrivenReply {
        guard let session = manager.sessions.first(where: { $0.id == sessionID }),
            let driven = session.driven
        else {
            return .failure(.init(message: "session is not drivable"))
        }
        guard driven.locked else { return .failure(.init(message: "session is not locked")) }
        session.driven?.release(by: .user)
        record(
            "lock:revoked", on: session,
            detail: ["owner": driven.owner, "released_by": DrivenState.Releaser.user.rawValue]
        ) { [weak session] in session?.liftResumeHold(releasedBy: .user) }
        GalaxyLog.events("driven session \(session.sessionRef) force-released by the user")
        return .success(["id": session.id.uuidString, "locked": false])
    }

    // MARK: - Driving

    /// Input ids each session has accepted, with their content hashes, so a
    /// resend is recognised. Learned from the session's recorded inputs the
    /// first time it is sent to after launch, and kept current from there.
    private var acceptedInputs: [UUID: [String: String]] = [:]
    private var learnedInputs: Set<UUID> = []
    private var learningInputs: [UUID: Task<Void, Never>] = [:]

    /// Answers as soon as the input is accepted, not once it is recorded:
    /// recording and delivery follow, one at a time per session, and their
    /// outcome reaches the session's watchers as `session.input:sent` or
    /// `session.input:failed`, and a sent one the inbox gives up on as
    /// `session.input:unconfirmed`.
    func send(id: String, token: String, input: Any?) async -> DrivenReply {
        let first = authorize(id: id, token: token, requireLock: true)
        guard case .success(let (session, _)) = first else { return first.map { _ in [:] } }
        let send: DrivenSend
        switch DrivenSend.parse(input) {
        case .success(let value): send = value
        case .failure(let failure): return .failure(failure)
        }

        await learnAcceptedInputs(of: session)

        // Checked again: the lock or the session may have changed while the
        // recorded inputs were read.
        let authorized = authorize(id: id, token: token, requireLock: true)
        guard case .success(let (current, driven)) = authorized, current === session else {
            return authorized.map { _ in [:] }
        }

        let reply: [String: Any] = ["id": session.id.uuidString, "input_id": send.inputID]
        switch send.decision(given: acceptedInputs[session.id] ?? [:]) {
        case .duplicate:
            return .success(reply.merging(["duplicate": true]) { $1 })
        case .conflict:
            return .failure(
                .init(message: "input id \(send.inputID) was already used for different content"))
        case .accept:
            break
        }

        let sessionID = session.id
        acceptedInputs[sessionID, default: [:]][send.inputID] = send.contentHash
        DrivenInputDelivery.shared.deliver(send, to: session, owner: driven.owner) { [weak self] eventID in
            guard eventID == nil else { return }
            self?.acceptedInputs[sessionID]?[send.inputID] = nil
            DrivenWatch.publish(
                "session.input:failed", sessionID: sessionID, detail: ["input_id": send.inputID])
        }
        return .success(reply.merging(["duplicate": false]) { $1 })
    }

    /// Reads the ids a session already accepted from its timeline, once per
    /// launch. A session with no ledger session yet has recorded nothing, so
    /// there is nothing to read until it has one; a failed read is tried again
    /// on the next send.
    private func learnAcceptedInputs(of session: Session) async {
        let sessionID = session.id
        guard !learnedInputs.contains(sessionID), let ledgerSessionId = session.ledgerSessionId
        else { return }
        if let learning = learningInputs[sessionID] {
            await learning.value
            return
        }
        let learning = Task { @MainActor in
            defer { self.learningInputs[sessionID] = nil }
            guard
                let events = try? await TimelineQueryService.shared.fetchDrivenInputs(
                    ledgerSessionId: ledgerSessionId)
            else {
                GalaxyLog.events("could not read the recorded inputs of driven session \(sessionID)")
                return
            }
            for event in events {
                guard let recorded = DrivenSend.accepted(fromRecordedDetail: event.detailData)
                else { continue }
                if self.acceptedInputs[sessionID]?[recorded.id] == nil {
                    self.acceptedInputs[sessionID, default: [:]][recorded.id] = recorded.hash
                }
            }
            self.learnedInputs.insert(sessionID)
        }
        learningInputs[sessionID] = learning
        await learning.value
    }

    /// Takes a message of the owner's that went unconfirmed out of the inbox.
    /// Its id stays accepted, so a resend still needs a new one.
    func discard(id: String, token: String, inputID: Any?) -> DrivenReply {
        authorize(id: id, token: token, requireLock: true).flatMap { session, _ in
            guard let inputID = inputID as? String, !inputID.isEmpty else {
                return .failure(.init(message: "discard needs an input id"))
            }
            return session.discardUnconfirmedInput(inputID).map { input in
                record(DrivenInputStalls.discardedEventType, on: session, detail: input.detail)
                return ["id": session.id.uuidString, "input_id": inputID]
            }
        }
    }

    /// The same reset the menu's Clear session issues, queued the way
    /// auto-clear queues it so it cannot overtake a message sent just before.
    /// The post-reset handoff follows on its own.
    func clear(id: String, token: String) -> DrivenReply {
        authorize(id: id, token: token, requireLock: true).flatMap { session, _ in
            guard session.isRunning, !session.hasExited else {
                return .failure(.init(message: "session is not running"))
            }
            session.enqueueMessage(
                "/clear", sourceLabel: "Driver clear", origin: .driver, delivery: .standalone)
            return .success(["id": session.id.uuidString])
        }
    }

    /// Answers once decided; see `SessionManager.resumeDriven`. The start
    /// folder and the persona's folders are checked again, since their trust
    /// may have changed since `new`.
    func resume(id: String, token: String, stopHolder: Bool) async -> DrivenReply {
        let first = authorize(id: id, token: token, requireLock: true)
        guard case .success(let (session, _)) = first else { return first.map { _ in [:] } }

        // A missing folder is left to resumeDriven, which names it as gone.
        if session.hasExited, FileManager.default.fileExists(atPath: session.workingDirectory),
            let refusal = await startFolderRefusal(session.workingDirectory)
        {
            return .failure(.init(message: refusal))
        }

        if session.hasExited, let persona = session.personaName,
            let refusal = await personaFolderRefusal(persona)
        {
            return .failure(.init(message: refusal))
        }

        // Checked again: the lock or the session may have changed meanwhile.
        let authorized = authorize(id: id, token: token, requireLock: true)
        guard case .success(let (current, _)) = authorized, current === session else {
            return authorized.map { _ in [:] }
        }
        return await manager.resumeDriven(session, stopHolder: stopHolder)
    }

    func stop(id: String, token: String) -> DrivenReply {
        authorize(id: id, token: token, requireLock: true).flatMap { session, _ in
            guard session.isRunning, !session.hasExited else {
                return .failure(.init(message: "session is not running"))
            }
            manager.stopSession(sessionId: session.id, initiatedBy: "driver")
            return .success(["id": session.id.uuidString])
        }
    }

    // MARK: - Dismissing

    /// What the menu's Dismiss session does, for a stopped session. Never
    /// stops one: a driver says so with `stop` first. Already dismissed
    /// answers the same, so a retry is harmless.
    func dismiss(id: String, token: String) -> DrivenReply {
        if openSession(id) == nil, let dismissed = dismissedSession(id) {
            return authorizeDismissed(dismissed, token: token).map { _ in
                ["id": dismissed.session.id.uuidString, "dismissed": true]
            }
        }
        return authorize(id: id, token: token, requireLock: true).flatMap { session, _ in
            guard !(session.isRunning && !session.hasExited) else {
                return .failure(.init(message: "session is running; stop it first"))
            }
            manager.closeSession(sessionId: session.id, initiatedBy: "driver")
            return .success(["id": session.id.uuidString, "dismissed": true])
        }
    }

    /// What the Restore Session dialog does, without taking focus. The
    /// session comes back stopped and still locked; already open answers the
    /// same.
    func restore(id: String, token: String) -> DrivenReply {
        if openSession(id) != nil {
            return authorize(id: id, token: token, requireLock: false).map { session, _ in
                ["id": session.id.uuidString, "dismissed": false]
            }
        }
        guard let dismissed = dismissedSession(id) else {
            return .failure(.init(message: "no such session: \(id)"))
        }
        return authorizeDismissed(dismissed, token: token).map { _ in
            manager.restoreSession(closedSession: dismissed, activate: false, initiatedBy: "driver")
            return ["id": dismissed.session.id.uuidString, "dismissed": false]
        }
    }

    // MARK: - Naming

    /// What renaming a session in the sidebar does. Only an open session: a
    /// dismissed one is restored first, like every other change to it.
    func rename(id: String, token: String, name: Any?) -> DrivenReply {
        if openSession(id) == nil, dismissedSession(id) != nil {
            return .failure(.init(message: "session is dismissed; restore it first"))
        }
        return authorize(id: id, token: token, requireLock: false).flatMap { session, _ in
            DrivenRename.name(from: name).map { newName in
                let previous = session.givenName
                session.givenName = newName
                SessionPersistence.shared.markDirty()
                record(
                    "session:renamed", on: session,
                    detail: DrivenRename.detail(name: newName, previous: previous))
                return ["id": session.id.uuidString, "name": session.sidebarTitle]
            }
        }
    }

    // MARK: - Reading

    func status(id: String) -> DrivenReply {
        if let session = openSession(id) {
            guard session.isDriven else {
                return .failure(.init(message: "session is not drivable"))
            }
            return .success(["session": DrivenSessionReport.live(session)])
        }
        if let dismissed = dismissedSession(id) {
            guard dismissed.session.driven != nil else {
                return .failure(.init(message: "session is not drivable"))
            }
            return .success(["session": DrivenSessionReport.dismissed(dismissed.session)])
        }
        return .failure(.init(message: "no such session: \(id)"))
    }

    /// The open session, driven or not, that a caller runs inside, from the
    /// ledger sessions it found above itself. Never a listing.
    func whoami(ledgerSessionIds raw: Any?) -> DrivenReply {
        let wanted = SessionWhoami.ledgerSessionIds(from: raw)
        guard !wanted.isEmpty else {
            return .failure(.init(message: "whoami needs the caller's ledger sessions"))
        }
        let open = manager.sessions.map { (id: $0.id, ledgerSessionId: $0.ledgerSessionId) }
        guard let id = SessionWhoami.match(wanted, in: open),
            let session = openSession(id.uuidString)
        else {
            return .failure(.init(message: "not running inside one of Galaxy's open sessions"))
        }
        return .success(["session": DrivenSessionReport.live(session)])
    }

    func list(owner: String?, includeDismissed: Bool) -> DrivenReply {
        var reports = manager.sessions
            .filter { session in
                guard let driven = session.driven else { return false }
                return owner.map { $0 == driven.owner } ?? true
            }
            .map(DrivenSessionReport.live)

        if includeDismissed {
            reports += manager.closedSessions
                .filter { closed in
                    guard let driven = closed.session.driven else { return false }
                    return owner.map { $0 == driven.owner } ?? true
                }
                .map { DrivenSessionReport.dismissed($0.session) }
        }
        return .success(["sessions": reports])
    }

    // MARK: - Requests

    /// One `galaxy session` request, answered in the shape the CLI reads.
    func answer(event: String, detail: [String: Any]) async -> DrivenReply {
        if event.hasPrefix("sidebar.") {
            return await SidebarService.shared.answer(event: event, detail: detail)
        }
        let id = detail["id"] as? String ?? ""
        let token = detail["token"] as? String ?? ""
        switch event {
        case "session.create":
            guard let directory = detail["directory"] as? String,
                let owner = detail["owner"] as? String
            else {
                return .failure(.init(message: "create needs a directory and an owner"))
            }
            return await create(
                directory: directory,
                persona: detail["persona"] as? String,
                name: detail["name"] as? String,
                owner: owner,
                placement: detail["placement"])
        case "session.lock": return lock(id: id, token: token)
        case "session.release": return release(id: id, token: token)
        case "session.send": return await send(id: id, token: token, input: detail["input"])
        case "session.discard": return discard(id: id, token: token, inputID: detail["input_id"])
        case "session.clear": return clear(id: id, token: token)
        case "session.resume":
            return await resume(
                id: id, token: token, stopHolder: detail["stop_holder"] as? Bool ?? false)
        case "session.stop": return stop(id: id, token: token)
        case "session.dismiss": return dismiss(id: id, token: token)
        case "session.restore": return restore(id: id, token: token)
        case "session.rename": return rename(id: id, token: token, name: detail["name"])
        case "session.status": return status(id: id)
        case "session.whoami": return whoami(ledgerSessionIds: detail["ledger_session_ids"])
        case "session.list":
            return list(
                owner: detail["owner"] as? String,
                includeDismissed: detail["include_dismissed"] as? Bool ?? false)
        default:
            return .failure(.init(message: "unknown request: \(event)"))
        }
    }

    // MARK: - Private

    /// Why a locked session started in this folder would stop at Claude Code's
    /// trust dialog, or nil when it wouldn't.
    private func startFolderRefusal(_ directory: String) async -> String? {
        let decision = await Task.detached(priority: .userInitiated) {
            ClaudeTrust.decide(directory: directory, git: GitLocator.gitPath)
        }.value
        return ClaudeTrust.refusal(for: directory, decision: decision)
    }

    /// Why a locked session launched with this persona would stop at Claude
    /// Code's prompt about one of its extra folders, or nil when none would.
    private func personaFolderRefusal(_ persona: String) async -> String? {
        guard let launcher = manager.claudePersonaPath else { return nil }
        let shown: Data
        do {
            shown = try await ProcessRunner(binaryPath: launcher)
                .run(args: ["show", persona, "--json"], timeout: 10)
        } catch {
            return "could not read persona \(persona)'s folders: \(error.localizedDescription)"
        }
        guard let folders = ClaudeTrust.personaDirectories(personaJSON: shown) else {
            return "could not read persona \(persona)'s folders from claude-persona show --json"
        }
        guard !folders.isEmpty else { return nil }
        let decision = await Task.detached(priority: .userInitiated) {
            ClaudeTrust.decide(folders: folders, git: GitLocator.gitPath)
        }.value
        return ClaudeTrust.refusal(persona: persona, decision: decision)
    }

    private func openSession(_ id: String) -> Session? {
        manager.sessions.first {
            $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    private func dismissedSession(_ id: String) -> PersistedClosedSession? {
        manager.closedSessions.first {
            $0.session.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    private func authorizeDismissed(
        _ dismissed: PersistedClosedSession, token: String
    ) -> Result<DrivenState, DrivenFailure> {
        guard let driven = dismissed.session.driven else {
            return .failure(.init(message: "session is not drivable"))
        }
        guard driven.accepts(token: token) else {
            return .failure(.init(message: "token does not match"))
        }
        return .success(driven)
    }

    private func authorize(
        id: String, token: String, requireLock: Bool
    ) -> Result<(Session, DrivenState), DrivenFailure> {
        guard let session = openSession(id) else {
            return .failure(.init(message: "no such session: \(id)"))
        }
        guard let driven = session.driven else {
            return .failure(.init(message: "session is not drivable"))
        }
        guard driven.accepts(token: token) else {
            return .failure(.init(message: "token does not match"))
        }
        if requireLock, !driven.locked {
            return .failure(.init(message: "session is not locked"))
        }
        return .success((session, driven))
    }

    /// Held until the session's first ledger event when there is no timeline
    /// to record into yet, so a lock change in that window still reaches the
    /// session's watchers. The lock taken at creation is not recorded.
    /// `then` runs on the main queue once the row is written.
    private func record(
        _ eventType: String, on session: Session, detail: [String: Any],
        then: (() -> Void)? = nil
    ) {
        session.whenLedgerSessionKnown { ledgerSessionId in
            TimelineService.record(
                ledgerSessionId: ledgerSessionId,
                eventType: eventType,
                source: "galaxy-app/driven",
                detailData: detail,
                onRecorded: then.map { then in { DispatchQueue.main.async(execute: then) } }
            )
        }
    }
}

/// A driven session as `status` and `list` report it.
enum DrivenSessionReport {
    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    static func live(_ session: Session) -> [String: Any] {
        var report = common(
            id: session.id,
            name: session.sidebarTitle,
            driven: session.driven,
            directory: session.workingDirectory,
            persona: session.personaName,
            ledgerSessionId: session.ledgerSessionId,
            claudeSessionId: session.claudeSessionId,
            contextPercentage: session.ledgerContextPercentage
        )
        report["running"] = session.isRunning && !session.hasExited
        report["in_turn"] = session.isInTurn
        report["running_agents"] = session.runningAgentCount
        report.merge(
            WaitingAgentsReport.fields(
                count: session.waitingAgentCount, tasks: session.waitingOn, now: Date())
        ) { _, waiting in waiting }
        report["inbox_depth"] = session.inbox.entries.count
        report["dismissed"] = false
        return report
    }

    static func dismissed(_ state: PersistedSession) -> [String: Any] {
        let name = (state.givenName?.isEmpty == false ? state.givenName : nil)
            ?? state.ledgerSuggestedName ?? state.sessionRef
        var report = common(
            id: state.id,
            name: name,
            driven: state.driven,
            directory: state.workingDirectory,
            persona: state.personaName,
            ledgerSessionId: state.ledgerSessionId,
            claudeSessionId: state.claudeSessionId,
            contextPercentage: state.ledgerContextPercentage
        )
        report["running"] = false
        report["in_turn"] = false
        report["running_agents"] = 0
        report.merge(WaitingAgentsReport.fields(count: 0, tasks: [], now: Date())) { _, waiting in waiting }
        report["inbox_depth"] = state.inboxDepth ?? 0
        report["dismissed"] = true
        return report
    }

    private static func common(
        id: UUID,
        name: String,
        driven: DrivenState?,
        directory: String,
        persona: String?,
        ledgerSessionId: Int64?,
        claudeSessionId: String,
        contextPercentage: Double?
    ) -> [String: Any] {
        [
            "id": id.uuidString,
            "name": name,
            "owner": driven?.owner ?? NSNull(),
            "locked": driven?.locked ?? false,
            "last_locked_at": timestamp(driven?.lastLockedAt),
            "last_released_at": timestamp(driven?.lastReleasedAt),
            "last_released_by": driven?.lastReleasedBy?.rawValue ?? NSNull(),
            "directory": directory,
            "persona": persona ?? NSNull(),
            "ledger_session_id": ledgerSessionId.map { NSNumber(value: $0) } ?? NSNull(),
            "claude_session_id": claudeSessionId,
            "context_percentage": contextPercentage ?? NSNull(),
        ]
    }

    private static func timestamp(_ date: Date?) -> Any {
        date.map { iso8601.string(from: $0) } ?? NSNull()
    }
}
