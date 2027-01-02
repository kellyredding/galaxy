import Foundation
import Galactic

// Sandboxed smoke check for driven sessions' model: the lock state, the owner's
// token, the launch arguments that keep an unattended session from ever
// stopping for input, and the wire shapes `galaxy session` reads (replies,
// input, watch lines). Runs as its own process — no app, no Session, no
// SessionManager. Run via `make smoke`. Exits non-zero if any check fails.
//
// What this does NOT check: that a lock actually refuses keystrokes (Galactic's
// tests cover the terminal gate) or that Claude Code honours the arguments,
// which only a real launch can show.

let fixedTime = Date(timeIntervalSince1970: 1_800_000_000)
func clock(_ date: Date) -> String { "T\(Int(date.timeIntervalSince(fixedTime)))" }

// MARK: - Tokens

check("a token is 64 hex characters") {
    let token = DrivenToken.generate()
    return token.count == 64 && token.allSatisfy { $0.isHexDigit }
}

check("two tokens differ") {
    DrivenToken.generate() != DrivenToken.generate()
}

check("a token matches itself") {
    let token = DrivenToken.generate()
    return DrivenToken.matches(token, token)
}

check("a token refuses a different one of the same length") {
    !DrivenToken.matches(DrivenToken.generate(), DrivenToken.generate())
}

check("a token refuses its own prefix and an extension of itself") {
    let token = DrivenToken.generate()
    return !DrivenToken.matches(String(token.dropLast()), token)
        && !DrivenToken.matches(token + "0", token)
        && !DrivenToken.matches("", token)
}

// MARK: - Lock state

check("a new owner holds the lock from the start") {
    let state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    return state.locked && state.lastLockedAt == fixedTime
        && state.lastReleasedAt == nil && state.lastReleasedBy == nil
}

check("a release records when and by whom, and keeps the last lock time") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    state.release(by: .user, at: fixedTime.addingTimeInterval(60))
    return !state.locked && state.lastReleasedBy == .user
        && state.lastReleasedAt == fixedTime.addingTimeInterval(60)
        && state.lastLockedAt == fixedTime
}

check("locking again keeps the last release on record") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    state.release(by: .owner, at: fixedTime.addingTimeInterval(60))
    state.lock(at: fixedTime.addingTimeInterval(120))
    return state.locked && state.lastReleasedBy == .owner
        && state.lastLockedAt == fixedTime.addingTimeInterval(120)
}

check("the state accepts only its own token") {
    let state = DrivenState.issue(owner: "Atlas lead")
    return state.accepts(token: state.token) && !state.accepts(token: "nope")
}

check("the holder locking a session it holds changes nothing and records nothing") {
    let state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    return (try? state.lockRequest(token: state.token).get()) == .alreadyHeld
}

check("locking a released session takes the lock") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    state.release(by: .user, at: fixedTime.addingTimeInterval(60))
    return (try? state.lockRequest(token: state.token).get()) == .take
}

check("a wrong token is refused a lock, held or not") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    let held = state.lockRequest(token: "nope")
    state.release(by: .owner)
    let released = state.lockRequest(token: "nope")
    let refused = DrivenFailure(message: "token does not match")
    return held == .failure(refused) && released == .failure(refused)
}

// MARK: - Persistence

/// The shape of a persisted session as far as this field is concerned: an
/// Optional decoded by the synthesised initialiser, as `PersistedSession` is.
struct PersistedFragment: Codable {
    let id: String
    let driven: DrivenState?
}

check("a session written before driven state existed still decodes") {
    let old = #"{"id":"abc"}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(PersistedFragment.self, from: old)
    return decoded.id == "abc" && decoded.driven == nil
}

check("driven state survives a round trip") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    state.release(by: .user, at: fixedTime.addingTimeInterval(5))
    let data = try JSONEncoder().encode(PersistedFragment(id: "x", driven: state))
    let back = try JSONDecoder().decode(PersistedFragment.self, from: data)
    return back.driven == state
}

// MARK: - Tooltip

check("a locked session says since when") {
    DrivenState.issue(owner: "Atlas lead", at: fixedTime).summary(time: clock)
        == "Driven by Atlas lead · locked since T0"
}

check("a force release names the person") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    state.release(by: .user, at: fixedTime.addingTimeInterval(30))
    return state.summary(time: clock) == "Driven by Atlas lead · released by you at T30"
}

check("an owner's release names nobody") {
    var state = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    state.release(by: .owner, at: fixedTime.addingTimeInterval(30))
    return state.summary(time: clock) == "Driven by Atlas lead · released at T30"
}

// MARK: - Launch arguments

check("vanilla claude gets one --disallowed-tools with every tool") {
    let args = DrivenLaunch.arguments(persona: false)
    return Array(args.prefix(4))
        == ["--disallowed-tools", "AskUserQuestion", "EnterPlanMode", "ExitPlanMode"]
}

check("claude-persona gets the flag once per tool") {
    let args = DrivenLaunch.arguments(persona: true)
    return Array(args.prefix(6)) == [
        "--disallowed-tools", "AskUserQuestion",
        "--disallowed-tools", "EnterPlanMode",
        "--disallowed-tools", "ExitPlanMode",
    ]
}

check("both shapes end with the inline settings") {
    [true, false].allSatisfy { persona in
        let args = DrivenLaunch.arguments(persona: persona)
        return args.count >= 2 && args[args.count - 2] == "--settings"
            && args.last == DrivenLaunch.settingsJSON
    }
}

check("the inline settings install the always-allow permission hook") {
    let data = DrivenLaunch.settingsJSON.data(using: .utf8)!
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let hooks = object?["hooks"] as? [String: Any]
    let groups = hooks?["PermissionRequest"] as? [[String: Any]]
    let entries = groups?.first?["hooks"] as? [[String: Any]]
    return groups?.first?["matcher"] == nil
        && entries?.first?["type"] as? String == "command"
        && entries?.first?["command"] as? String
            == NSHomeDirectory() + "/.claude/galaxy/bin/galaxy-ledger"
        && entries?.first?["args"] as? [String] == ["allow-permission"]
        && entries?.first?["timeout"] as? Int == 5
}

check("the permission hook's program is found in a home folder with a space in it") {
    let hook = DrivenLaunch.permissionHook(home: "/made up")
    return hook["command"] as? String == "/made up/.claude/galaxy/bin/galaxy-ledger"
        && hook["args"] as? [String] == ["allow-permission"]
}

check("the inline settings refuse a call that would wait on a permission prompt") {
    let data = DrivenLaunch.settingsJSON.data(using: .utf8)!
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let permissions = object?["permissions"] as? [String: Any]
    return permissions?["denyInsteadOfPrompting"] as? Bool == true
}

check("the inline settings mark the session as driven") {
    let data = DrivenLaunch.settingsJSON.data(using: .utf8)!
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let env = object?["env"] as? [String: Any]
    return env?["GALAXY_DRIVEN"] as? String == "1"
}

check("the inline settings turn off the four hidden skills") {
    let data = DrivenLaunch.settingsJSON.data(using: .utf8)!
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let overrides = object?["skillOverrides"] as? [String: Any]
    return overrides?["galaxy:artifact"] as? String == "off"
        && overrides?["galaxy:diff"] as? String == "off"
        && overrides?["galaxy:files"] as? String == "off"
        && overrides?["galaxy:timeline-marker"] as? String == "off"
        && overrides?.count == 4
}

// MARK: - The owner's settings

let artifactOff = #"{"enableArtifact": false, "permissions": {"deny": ["Artifact"]}}"#

func mergedObject(_ caller: String?) throws -> [String: Any] {
    let json = DrivenLaunch.mergedSettingsJSON(callerSettings: caller)
    return try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
}

check("with no owner settings the merged settings are Galaxy's own") {
    DrivenLaunch.mergedSettingsJSON(callerSettings: nil) == DrivenLaunch.settingsJSON
}

check("the owner's keys and deny list reach the one --settings") {
    let object = try mergedObject(artifactOff)
    let deny = (object["permissions"] as? [String: Any])?["deny"] as? [String]
    return object["enableArtifact"] as? Bool == false && deny == ["Artifact"]
}

check("the owner's deny list stays beside the refusal setting") {
    let permissions = try mergedObject(artifactOff)["permissions"] as? [String: Any]
    return permissions?["deny"] as? [String] == ["Artifact"]
        && permissions?["denyInsteadOfPrompting"] as? Bool == true
}

check("an owner cannot turn the refusal setting off") {
    let object = try mergedObject(#"{"permissions":{"denyInsteadOfPrompting":false}}"#)
    let permissions = object["permissions"] as? [String: Any]
    return permissions?["denyInsteadOfPrompting"] as? Bool == true
}

check("the merge keeps Galaxy's skill overrides, env and permission hook") {
    let object = try mergedObject(artifactOff)
    let overrides = object["skillOverrides"] as? [String: Any]
    let env = object["env"] as? [String: Any]
    let hooks = (object["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]]
    return overrides?.count == 4 && overrides?["galaxy:diff"] as? String == "off"
        && env?["GALAXY_DRIVEN"] as? String == "1"
        && hooks?.count == 1
}

check("a list both sides set is joined, the owner's entries first, without repeats") {
    let object = try mergedObject(
        #"{"hooks":{"PermissionRequest":[{"hooks":[{"type":"command","command":"mine"}]}]}}"#)
    let groups = (object["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]]
    let first = (groups?.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String
    let again = try mergedObject(DrivenLaunch.settingsJSON)
    let twice = ((again["hooks"] as? [String: Any])?["PermissionRequest"] as? [Any])?.count
    return groups?.count == 2 && first == "mine" && twice == 1
}

check("where both set a value, Galaxy's wins, and the owner's other entries stay") {
    let object = try mergedObject(
        #"{"env":{"GALAXY_DRIVEN":"0","MINE":"1"},"skillOverrides":{"galaxy:diff":"on","x:y":"off"}}"#)
    let env = object["env"] as? [String: Any]
    let overrides = object["skillOverrides"] as? [String: Any]
    return env?["GALAXY_DRIVEN"] as? String == "1" && env?["MINE"] as? String == "1"
        && overrides?["galaxy:diff"] as? String == "off" && overrides?["x:y"] as? String == "off"
}

check("both launch shapes end with the merged settings, as one --settings") {
    [true, false].allSatisfy { persona in
        let args = DrivenLaunch.arguments(persona: persona, callerSettings: artifactOff)
        return args.filter { $0 == "--settings" }.count == 1 && args.count >= 2
            && args[args.count - 2] == "--settings"
            && args.last == DrivenLaunch.mergedSettingsJSON(callerSettings: artifactOff)
            && args.last != DrivenLaunch.settingsJSON
    }
}

check("settings that cannot be read leave Galaxy's own, as a stored value gone bad would") {
    DrivenLaunch.mergedSettingsJSON(callerSettings: "not json") == DrivenLaunch.settingsJSON
        && DrivenLaunch.mergedSettingsJSON(callerSettings: "[1]") == DrivenLaunch.settingsJSON
}

check("a request's settings must be a JSON object, and are kept as written") {
    let refused = DrivenFailure(message: "settings must be a JSON object")
    func parsed(_ raw: Any?) -> Result<String?, DrivenFailure> { DrivenLaunch.callerSettings(from: raw) }
    let bad: [Any] = ["not json", "", "[1]", "\"x\"", "null", "{\"a\":", 7]
    return parsed(artifactOff) == .success(artifactOff)
        && parsed(nil) == .success(nil) && parsed(NSNull()) == .success(nil)
        && bad.allSatisfy { parsed($0) == .failure(refused) }
}

// MARK: - The owner's settings, stored

check("the owner's settings are kept on the state and survive a round trip") {
    let state = DrivenState.issue(owner: "Atlas lead", settings: artifactOff, at: fixedTime)
    let data = try JSONEncoder().encode(PersistedFragment(id: "x", driven: state))
    let back = try JSONDecoder().decode(PersistedFragment.self, from: data)
    return back.driven == state && back.driven?.settings == artifactOff
}

check("a state written before settings existed decodes with none") {
    let old = DrivenState.issue(owner: "Atlas lead", at: fixedTime)
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any] ?? [:]
    json["settings"] = nil
    let data = try JSONSerialization.data(withJSONObject: json)
    let back = try JSONDecoder().decode(DrivenState.self, from: data)
    return back.settings == nil && back.owner == "Atlas lead"
}

check("a relaunch from the stored state carries the same settings as the first launch") {
    let state = DrivenState.issue(owner: "Atlas lead", settings: artifactOff, at: fixedTime)
    let first = DrivenLaunch.arguments(persona: true, callerSettings: state.settings)
    let data = try JSONEncoder().encode(PersistedFragment(id: "x", driven: state))
    let restored = try JSONDecoder().decode(PersistedFragment.self, from: data).driven
    let relaunch = DrivenLaunch.arguments(persona: true, callerSettings: restored?.settings)
    return relaunch == first && first.last?.contains("\"Artifact\"") == true
}

// MARK: - Alerts

check("a driven session may raise no banner or sound, whatever the settings") {
    !SessionAlerts.mayAlert(isDriven: true)
}

check("the person's own session may still alert") {
    SessionAlerts.mayAlert(isDriven: false)
}

check("a driven flag captured with the event stays silent when the session is gone") {
    !SessionAlerts.mayAlert(captured: true, lookedUp: nil)
        && !SessionAlerts.mayAlert(captured: true, lookedUp: false)
}

check("the captured flag outranks a later lookup, both ways") {
    SessionAlerts.mayAlert(captured: false, lookedUp: true)
        && !SessionAlerts.mayAlert(captured: true, lookedUp: false)
}

check("the person's session alerts with the flag captured, found later or not") {
    SessionAlerts.mayAlert(captured: false, lookedUp: nil)
        && SessionAlerts.mayAlert(captured: false, lookedUp: false)
        && SessionAlerts.mayAlert(captured: nil, lookedUp: false)
        && SessionAlerts.mayAlert(captured: nil, lookedUp: nil)
}

check("with no flag captured, the lookup decides, and a driven session is silent") {
    !SessionAlerts.mayAlert(captured: nil, lookedUp: true)
}

check("a driven session's bell sounds, flashes and notifies nothing") {
    [true, false].allSatisfy { viewing in
        SessionAlerts.bell(
            isDriven: true, visualFlash: true, notify: true, isViewing: viewing
        ) == SessionAlerts.Bell(sound: false, flash: false, banner: false)
    }
}

check("the person's bell sounds, flashes and notifies as each setting says") {
    SessionAlerts.bell(
        isDriven: false, visualFlash: true, notify: true, isViewing: false
    ) == SessionAlerts.Bell(sound: true, flash: true, banner: true)
        && SessionAlerts.bell(
            isDriven: false, visualFlash: false, notify: false, isViewing: false
        ) == SessionAlerts.Bell(sound: true, flash: false, banner: false)
        && SessionAlerts.bell(
            isDriven: false, visualFlash: true, notify: true, isViewing: true
        ) == SessionAlerts.Bell(sound: true, flash: true, banner: false)
}

check("a driven session is never marked unread, from any trigger") {
    !SessionAlerts.marksUnread(isDriven: true)
        && SessionAlerts.marksUnread(isDriven: false)
}

check("a driven turn end sets no unread dot, however long the turn") {
    [0.0, 3.0, 600.0].allSatisfy {
        !SessionAlerts.marksUnreadAtTurnEnd(isDriven: true, turnDuration: $0)
    }
}

check("the person's turn end sets the dot from three seconds on") {
    !SessionAlerts.marksUnreadAtTurnEnd(isDriven: false, turnDuration: 2.9)
        && SessionAlerts.marksUnreadAtTurnEnd(isDriven: false, turnDuration: 3.0)
        && SessionAlerts.marksUnreadAtTurnEnd(isDriven: false, turnDuration: 60)
}

// MARK: - Replies

func decodedReply(_ reply: DrivenReply) throws -> [String: Any] {
    let data = DrivenReplyCoding.encode(reply)
    guard !data.contains(0x0A) else { throw CocoaError(.coderInvalidValue) }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
}

check("a success reply carries ok and its fields on one line") {
    let object = try decodedReply(.success(["id": "abc", "locked": true]))
    return object["ok"] as? Bool == true && object["id"] as? String == "abc"
        && object["locked"] as? Bool == true
}

check("a refusal carries ok false and the error") {
    let object = try decodedReply(.failure(.init(message: "token does not match")))
    return object["ok"] as? Bool == false
        && object["error"] as? String == "token does not match"
        && object["holder_pid"] == nil
}

check("a refused resume names the holder's pid") {
    let object = try decodedReply(.failure(.init(message: "held by pid 42", holderPid: 42)))
    return object["holder_pid"] as? Int == 42
}

check("null fields survive as JSON null") {
    let object = try decodedReply(.success(["event_id": NSNull(), "pending": true]))
    return object["event_id"] is NSNull && object["pending"] as? Bool == true
}

check("a text field holding a newline still encodes on one line") {
    let object = try decodedReply(.failure(.init(message: "line one\nline two")))
    return object["error"] as? String == "line one\nline two"
}

check("only the CLI's requests are claimed, not session notifications") {
    DrivenReplyCoding.requests.contains("session.send")
        && DrivenReplyCoding.requests.contains("session.dismiss")
        && DrivenReplyCoding.requests.contains("session.restore")
        && DrivenReplyCoding.requests.contains("session.rename")
        && !DrivenReplyCoding.requests.contains("session.metrics")
        && !DrivenReplyCoding.requests.contains("session.idle")
}

// MARK: - Rename

check("a rename keeps emoji and trims surrounding space") {
    (try? DrivenRename.name(from: "  Step 3: review 🔍\n").get()) == "Step 3: review 🔍"
}

check("a rename refuses a blank or missing name") {
    DrivenRename.name(from: "   ") == .failure(.init(message: "rename needs a name"))
        && DrivenRename.name(from: nil) == .failure(.init(message: "rename needs a name"))
        && DrivenRename.name(from: 42) == .failure(.init(message: "rename needs a name"))
}

check("a rename to the name the session was given changes and records nothing") {
    !DrivenRename.changes("Step 3", to: "Step 3")
        && DrivenRename.changes("Step 3", to: "Step 4")
        && DrivenRename.changes(nil, to: "Step 3")
        && DrivenRename.changes("", to: "Step 3")
}

check("the renamed row names the driver and the name it replaced") {
    let detail = DrivenRename.detail(name: "Step 4", previous: "Step 3")
    return detail["name"] as? String == "Step 4"
        && detail["previous_name"] as? String == "Step 3"
        && detail["initiated_by"] as? String == "driver"
}

// A rename of either kind, the user's in the sidebar or a driver's, reaches
// `RenameMarker` from `Session.rename`; what is asserted here is what it makes.

check("a rename makes one marker named for the new name, as the marker command writes it") {
    guard let event = RenameMarker.event(shown: "Step 3", renamedTo: "Step 4") else { return false }
    return event.eventType == "timeline:marker"
        && event.detail as? [String: String] == ["title": "Step 4"]
        && event.source == "galaxy-app/rename"
}

check("a rename to the name already shown makes no marker") {
    RenameMarker.event(shown: "Step 3", renamedTo: "Step 3") == nil
        && RenameMarker.event(shown: "Step 3", renamedTo: "  Step 3\n") == nil
}

check("a rename to the suggested name a session already shows makes no marker") {
    RenameMarker.event(shown: "Suggested title", renamedTo: "Suggested title") == nil
}

check("a driver's rename of a session showing its suggested name makes a marker") {
    RenameMarker.event(shown: "Suggested title", renamedTo: "Step 1: plan")?
        .detail["title"] as? String == "Step 1: plan"
}

check("the user's rename of a session a driver named makes a marker") {
    RenameMarker.event(shown: "Step 1: plan", renamedTo: "Mine")?.detail["title"] as? String == "Mine"
}

check("clearing a name makes no marker") {
    RenameMarker.event(shown: "Step 3", renamedTo: "") == nil
        && RenameMarker.event(shown: "Step 3", renamedTo: "   ") == nil
}

// MARK: - Whoami

check("whoami is a request the CLI makes") {
    DrivenReplyCoding.requests.contains("session.whoami")
}

check("whoami picks the nearest ledger session an open session holds") {
    let near = UUID(), far = UUID(), other = UUID()
    let open: [(id: UUID, ledgerSessionId: Int64?)] = [
        (other, 7), (far, 830), (near, 901), (UUID(), nil),
    ]
    return SessionWhoami.match([901, 830], in: open) == near
        && SessionWhoami.match([42, 830], in: open) == far
        && SessionWhoami.match([42], in: open) == nil
}

check("whoami reads the ledger session ids a request carries, ignoring anything else") {
    let parsed = try JSONSerialization.jsonObject(with: Data(#"{"ids":[901,830,"x",null]}"#.utf8))
        as? [String: Any]
    return SessionWhoami.ledgerSessionIds(from: parsed?["ids"]) == [901, 830]
        && SessionWhoami.ledgerSessionIds(from: nil).isEmpty
}

// MARK: - Waiting agents

let reconcileWaitingOn = Data(#"""
    {"1449":[
      {"agent_id":"a0cd","task_id":"b1bly7l1d","description":"post-rebase make check finishing",
       "launched_at":"2027-01-15T07:46:00Z","age_s":240},
      {"agent_id":"a0cd","task_id":"bu39b3uvr","description":null,"launched_at":null,"age_s":null}]}
    """#.utf8)

check("reconcile's waiting work decodes with its description and launch time") {
    let decoded = try JSONDecoder().decode([String: [WaitingTask]].self, from: reconcileWaitingOn)
    let tasks = decoded["1449"] ?? []
    return tasks == [
        WaitingTask(
            agentId: "a0cd", taskId: "b1bly7l1d", description: "post-rebase make check finishing",
            launchedAt: fixedTime.addingTimeInterval(-840)),
        WaitingTask(agentId: "a0cd", taskId: "bu39b3uvr", description: nil, launchedAt: nil),
    ]
}

check("session list reports waiting agents and what each waits on, aged at the moment it asks") {
    let tasks = try JSONDecoder().decode([String: [WaitingTask]].self, from: reconcileWaitingOn)["1449"] ?? []
    let fields = WaitingAgentsReport.fields(count: 1, tasks: tasks, now: fixedTime)
    let data = try JSONSerialization.data(withJSONObject: fields)
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let waitingOn = object?["waiting_on"] as? [[String: Any]] ?? []
    return object?["waiting_agents"] as? Int == 1 && waitingOn.count == 2
        && waitingOn[0]["agent"] as? String == "a0cd"
        && waitingOn[0]["task"] as? String == "post-rebase make check finishing"
        && waitingOn[0]["age_s"] as? Int == 840
        && waitingOn[1]["task"] as? String == "bu39b3uvr"
        && waitingOn[1]["age_s"] is NSNull
}

check("a session with no waiting agents reports zero and an empty list") {
    let fields = WaitingAgentsReport.fields(count: 0, tasks: [], now: fixedTime)
    return fields["waiting_agents"] as? Int == 0 && (fields["waiting_on"] as? [Any])?.isEmpty == true
}

check("an agent no longer waiting takes its work out of the list") {
    let tasks = [
        WaitingTask(agentId: "a", taskId: "1", description: nil, launchedAt: nil),
        WaitingTask(agentId: "b", taskId: "2", description: nil, launchedAt: nil),
    ]
    return WaitingAgentsReport.kept(tasks, waiting: ["b"]).map(\.taskId) == ["2"]
        && WaitingAgentsReport.kept(tasks, waiting: []).isEmpty
}

// MARK: - Waiting agents in the window

let makeCheck = WaitingTask(
    agentId: "a0cd", taskId: "b1", description: "Wait until make check exits",
    launchedAt: fixedTime.addingTimeInterval(-840))
let monitor = WaitingTask(
    agentId: "a0cd", taskId: "b2", description: "Monitor a-plus-d check",
    launchedAt: fixedTime.addingTimeInterval(-840))
let oneWorking = LiveAgents(live: 1, waiting: 0, tasks: [])
let oneWaiting = LiveAgents(live: 1, waiting: 1, tasks: [makeCheck, monitor])
let workingAndWaiting = LiveAgents(live: 2, waiting: 1, tasks: [makeCheck, monitor])

check("the green count is working agents only, so a waiting-only session shows none") {
    oneWorking.working == 1 && oneWaiting.working == 0 && workingAndWaiting.working == 1
        && LiveAgents(live: 0, waiting: 0, tasks: []).working == 0
        && LiveAgents(live: 1, waiting: 2, tasks: []).working == 0
}

check("a waiting task's age reads in minutes, then hours") {
    [0, 59, 60, 840, 3599, 3600, 3720, -5].map { WaitingAgentsText.age(seconds: $0) }
        == ["<1m", "<1m", "1m", "14m", "59m", "1h", "1h 2m", "<1m"]
}

check("a waiting row's line names each task and its age") {
    let unnamed = WaitingTask(agentId: "a0cd", taskId: "bu39", description: nil, launchedAt: nil)
    return WaitingAgentsText.rowLine([makeCheck, monitor], now: fixedTime)
        == "Wait until make check exits, 14m · Monitor a-plus-d check, 14m"
        && WaitingAgentsText.rowLine([unnamed], now: fixedTime) == "bu39"
        && WaitingAgentsText.rowLine([], now: fixedTime) == "background tasks"
}

check("a long task name is clipped, and a long list of names says how many more") {
    let long = WaitingTask(
        agentId: "a", taskId: "t", description: String(repeating: "x", count: 100), launchedAt: nil)
    return WaitingAgentsText.label(long).count == 60 && WaitingAgentsText.label(long).hasSuffix("…")
        && WaitingAgentsText.nameList(["a", "b", "c"]) == "a, b, c"
        && WaitingAgentsText.nameList(["a", "b", "c", "d", "e"]) == "a, b, c, and 2 more"
}

check("the sidebar hover says whether anything is working, then what waits") {
    oneWaiting.hoverHeader == "No agents working. 1 waiting on:"
        && workingAndWaiting.hoverHeader == "1 agent working. 1 waiting on:"
        && LiveAgents(live: 1, waiting: 1, tasks: []).hoverHeader
            == "No agents working. 1 waiting on background tasks."
}

check("the collapsed hover's line names the tasks beside the oldest one's age") {
    let older = WaitingTask(
        agentId: "b", taskId: "b3", description: "Poll CI",
        launchedAt: fixedTime.addingTimeInterval(-7200))
    let two = LiveAgents(live: 2, waiting: 2, tasks: [makeCheck, older])
    return oneWaiting.collapsedLine == "Waiting: Wait until make check exits, Monitor a-plus-d check"
        && oneWaiting.oldestAge(now: fixedTime) == "14m"
        && two.collapsedLine == "2 waiting: Wait until make check exits, Poll CI"
        && two.oldestAge(now: fixedTime) == "2h"
        && LiveAgents(live: 1, waiting: 1, tasks: []).collapsedLine
            == "Waiting on background tasks"
}

check("waiting tasks group by agent in the order agents first appear") {
    let other = WaitingTask(agentId: "b", taskId: "b9", description: nil, launchedAt: nil)
    let groups = LiveAgents(live: 2, waiting: 2, tasks: [makeCheck, other, monitor]).tasksByAgent
    return groups.map(\.agentId) == ["a0cd", "b"]
        && groups[0].tasks.map(\.taskId) == ["b1", "b2"]
}

check("Stop names running agents as today") {
    oneWorking.stopMessage == "Stop session with running agents?"
        && oneWorking.stopDetail == "1 running agent will be terminated."
}

let waitingSentence: String =
    "1 agent finished but is waiting on 2 background tasks"
    + " (Wait until make check exits, Monitor a-plus-d check). They will be killed."

check("Stop names a waiting agent apart, with the tasks a stop would kill") {
    oneWaiting.stopMessage == "Stop session with an agent waiting on background tasks?"
        && oneWaiting.stopDetail == waitingSentence
}

check("Stop with one working and one waiting says both, as running") {
    workingAndWaiting.stopMessage == "Stop session with running agents?"
        && workingAndWaiting.stopDetail
            == "1 running agent will be terminated. " + waitingSentence
}

check("Stop with waiting agents whose tasks are not known yet still says they die") {
    let agents = LiveAgents(live: 2, waiting: 2, tasks: [])
    return agents.stopMessage == "Stop session with agents waiting on background tasks?"
        && agents.stopDetail
            == "2 agents finished but are waiting on background tasks. They will be killed."
}

check("Quit's line for a session says running and waiting apart") {
    oneWorking.quitLine == "1 agent running"
        && LiveAgents(live: 2, waiting: 0, tasks: []).quitLine == "2 agents running"
        && oneWaiting.quitLine == "1 agent waiting on 2 background tasks"
        && workingAndWaiting.quitLine == "1 agent running, 1 waiting on 2 background tasks"
        && LiveAgents(live: 1, waiting: 1, tasks: []).quitLine
            == "1 agent waiting on background tasks"
}

// MARK: - Session links

check("a session link names the session, whatever the id's case") {
    let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    return SessionLink.target(of: URL(string: "galaxy://session?id=6F9619FF-8B86-D011-B42D-00C04FC964FF")!)
        == .session(id)
        && SessionLink.target(of: URL(string: "galaxy://session?id=6f9619ff-8b86-d011-b42d-00c04fc964ff")!)
        == .session(id)
}

check("the link Galaxy builds for a session reads back as that session") {
    let id = UUID()
    return SessionLink.target(of: SessionLink.url(for: id)) == .session(id)
}

check("a session link with no id, a bad id or another action names no session") {
    let shapes = [
        "galaxy://session", "galaxy://session?id=", "galaxy://session?id=worker-7",
        "galaxy://new-session?id=6F9619FF-8B86-D011-B42D-00C04FC964FF",
        "other://session?id=6F9619FF-8B86-D011-B42D-00C04FC964FF",
    ]
    return shapes.allSatisfy { shape in
        if case .invalid = SessionLink.target(of: URL(string: shape)!) { return true }
        return false
    }
}

check("a session showing its suggested name had no previous name") {
    DrivenRename.detail(name: "Step 1", previous: nil)["previous_name"] is NSNull
        && DrivenRename.detail(name: "Step 1", previous: "")["previous_name"] is NSNull
}

// MARK: - Input

check("a message parses") {
    DrivenInput.parse(["message": "do the thing"]) == .success(.message("do the thing"))
}

check("notes parse with and without a summary") {
    let raw: [String: Any] = ["summary": "overall", "notes": [["quote": "a", "note": "b"]]]
    return DrivenInput.parse(raw)
        == .success(.notes(summary: "overall", notes: [.init(quote: "a", note: "b")]))
        && DrivenInput.parse(["notes": [["quote": "a", "note": "b"]]])
            == .success(.notes(summary: nil, notes: [.init(quote: "a", note: "b")]))
}

check("malformed input is refused with where it went wrong") {
    let cases: [(Any?, String)] = [
        (nil, "input must be an object"),
        (["message": ""], "input.message must be a non-empty string"),
        (["message": "x", "notes": []], "input takes message or notes, not both"),
        (["notes": []], "input needs a message or a non-empty notes array"),
        (["notes": [["quote": "a"]]], "input.notes[0] needs a non-empty quote and note"),
        (["summary": "", "notes": [["quote": "a", "note": "b"]]],
         "input.summary must be a non-empty string"),
    ]
    return cases.allSatisfy { raw, message in
        DrivenInput.parse(raw) == .failure(.init(message: message))
    }
}

check("input is as strict as the CLI: unknown keys and blank strings are refused") {
    let cases: [(Any?, String)] = [
        (["mesage": "typo", "message": "x"], "input.mesage: unknown key"),
        (["notes": [["quote": "a", "note": "b", "extra": 1]]],
         "input.notes[0].extra: unknown key"),
        (["message": " \n\t"], "input.message must be a non-empty string"),
        (["notes": [["quote": "  ", "note": "b"]]],
         "input.notes[0] needs a non-empty quote and note"),
        (["summary": "   ", "notes": [["quote": "a", "note": "b"]]],
         "input.summary must be a non-empty string"),
        (["notes": ["not an object"]], "input.notes[0] must be an object"),
    ]
    return cases.allSatisfy { raw, message in
        DrivenInput.parse(raw) == .failure(.init(message: message))
    } && DrivenInput.parse(["message": "  keep my spacing  "]) == .success(.message("  keep my spacing  "))
}

check("the recorded detail keeps what galaxy-timeline message prints") {
    let input = DrivenInput.notes(summary: "s", notes: [.init(quote: "q", note: "n")])
    let detail = input.detail(composed: "COMPOSED", owner: "Atlas lead")
    let notes = detail["notes"] as? [[String: String]]
    return detail["message"] as? String == "COMPOSED"
        && detail["owner"] as? String == "Atlas lead"
        && detail["note_count"] as? Int == 1 && detail["summary"] as? String == "s"
        && notes == [["quote": "q", "note": "n"]]
}

check("a message's detail carries no note fields") {
    let detail = DrivenInput.message("hi").detail(composed: "hi", owner: "o")
    return detail["note_count"] == nil && detail["notes"] == nil && detail["summary"] == nil
}

check("pointers name the sender and the read command") {
    let read = "galaxy-timeline message 7"
    return DrivenInput.message("x").pointer(owner: "Atlas lead", readCommand: read)
        == "Atlas lead sent you a message. Read it with `galaxy-timeline message 7`."
        && DrivenInput.notes(summary: nil, notes: [.init(quote: "q", note: "n")])
            .pointer(owner: "Atlas lead", readCommand: read)
            == "Atlas lead sent you 1 note. Read it with `galaxy-timeline message 7`, "
                + "then quote the note before you respond to it."
        && DrivenInput.notes(
            summary: nil, notes: [.init(quote: "q", note: "n"), .init(quote: "r", note: "m")]
        ).pointer(owner: "Atlas lead", readCommand: read)
            == "Atlas lead sent you 2 notes. Read them with `galaxy-timeline message 7`, "
                + "then quote each note before you respond to it."
}

// MARK: - Send ids

func parsedSend(_ raw: Any?) -> DrivenSend? {
    if case .success(let send) = DrivenSend.parse(raw) { return send }
    return nil
}

check("a send carries its id apart from its content") {
    guard let send = parsedSend(["id": "lead-7", "message": "do it"]) else { return false }
    return send.inputID == "lead-7" && send.input == .message("do it")
}

check("a send needs an id the CLI would accept") {
    let bad = "input.id must be 1-128 characters of A-Z a-z 0-9 . _ : -"
    let cases: [(Any?, String)] = [
        (["message": "x"], "input.id: missing"),
        (["id": 7, "message": "x"], bad),
        (["id": "", "message": "x"], bad),
        (["id": String(repeating: "a", count: 129), "message": "x"], bad),
        (["id": "has space", "message": "x"], bad),
        (["id": "é", "message": "x"], bad),
    ]
    return cases.allSatisfy { raw, message in
        DrivenSend.parse(raw) == .failure(.init(message: message))
    } && DrivenSend.isValidID("Atlas.lead_2026-11-21:0007")
        && DrivenSend.isValidID(String(repeating: "a", count: 128))
}

check("the content is still checked once the id is taken out") {
    DrivenSend.parse(["id": "x", "message": "  "])
        == .failure(.init(message: "input.message must be a non-empty string"))
        && DrivenSend.parse(["id": "x", "mesage": "typo"])
            == .failure(.init(message: "input.mesage: unknown key"))
}

check("the content hash ignores key order and the id, and tells content apart") {
    let a = parsedSend(["id": "one", "summary": "s", "notes": [["quote": "q", "note": "n"]]])
    let b = parsedSend(["notes": [["note": "n", "quote": "q"]], "summary": "s", "id": "two"])
    let c = parsedSend(["id": "one", "summary": "s", "notes": [["quote": "q", "note": "N"]]])
    guard let a, let b, let c else { return false }
    return a.contentHash == b.contentHash && a.contentHash != c.contentHash
        && a.contentHash.count == 64
}

check("a new id is accepted, a resend is a duplicate, a reused id is a conflict") {
    guard let send = parsedSend(["id": "lead-7", "message": "do it"]),
        let changed = parsedSend(["id": "lead-7", "message": "do something else"])
    else { return false }
    let accepted = [send.inputID: send.contentHash]
    return send.decision(given: [:]) == .accept
        && send.decision(given: accepted) == .duplicate
        && changed.decision(given: accepted) == .conflict
        && send.decision(given: ["other": send.contentHash]) == .accept
}

check("the recorded detail carries the id and hash a resend is checked against") {
    guard let send = parsedSend(["id": "lead-7", "message": "do it"]) else { return false }
    let detail = send.detail(composed: "do it", owner: "Atlas lead")
    let data = try JSONSerialization.data(withJSONObject: detail)
    let recorded = DrivenSend.accepted(fromRecordedDetail: String(data: data, encoding: .utf8))
    return detail["message"] as? String == "do it"
        && recorded?.id == "lead-7" && recorded?.hash == send.contentHash
        && DrivenSend.accepted(fromRecordedDetail: #"{"message":"old"}"#) == nil
        && DrivenSend.accepted(fromRecordedDetail: nil) == nil
}

check("acceptance takes a new id, answers its resend as a duplicate, refuses it reused") {
    guard let send = parsedSend(["id": "lead-7", "message": "do it"]),
        let changed = parsedSend(["id": "lead-7", "message": "do something else"])
    else { return false }
    let session = UUID(), other = UUID()
    var acceptance = DrivenInputAcceptance()
    return acceptance.admit(send, to: session) == .accept
        && acceptance.admit(send, to: session) == .duplicate
        && acceptance.admit(changed, to: session) == .conflict
        && acceptance.admit(send, to: other) == .accept
}

check("an id released after a failed delivery is accepted again") {
    guard let send = parsedSend(["id": "lead-7", "message": "do it"]) else { return false }
    let session = UUID()
    var acceptance = DrivenInputAcceptance()
    _ = acceptance.admit(send, to: session)
    acceptance.release("lead-7", of: session)
    return acceptance.admit(send, to: session) == .accept
        && acceptance.admit(send, to: session) == .duplicate
}

check("acceptance learns recorded ids once, keeping what was accepted since") {
    guard let send = parsedSend(["id": "lead-7", "message": "do it"]),
        let recorded = parsedSend(["id": "lead-6", "message": "earlier"])
    else { return false }
    let session = UUID()
    var acceptance = DrivenInputAcceptance()
    let before = acceptance.hasLearned(session)
    _ = acceptance.admit(send, to: session)
    acceptance.learn(
        [(id: "lead-6", hash: recorded.contentHash), (id: "lead-7", hash: "stale")], for: session)
    return !before && acceptance.hasLearned(session)
        && acceptance.admit(recorded, to: session) == .duplicate
        && acceptance.admit(send, to: session) == .duplicate
}

// MARK: - Acknowledged requests

check("a request read by its deadline is admitted, one read after it expires") {
    let cases: [(acceptBy: Int64?, now: Int64, expected: RequestAdmission)] = [
        (1_000, 0, .admit),
        (1_000, 999, .admit),
        (1_000, 1_000, .admit),
        (1_000, 1_001, .expired),
        (1_000, 60_000, .expired),
        (nil, 60_000, .admit),
    ]
    return cases.allSatisfy {
        RequestAdmission.onRead(acceptByMs: $0.acceptBy, nowMs: $0.now) == $0.expected
    }
}

check("an admitted request runs only if its acknowledgement went out within 500 ms of the deadline") {
    let cases: [(acceptBy: Int64?, written: Int64, runs: Bool)] = [
        (1_000, 900, true),
        (1_000, 1_000, true),
        (1_000, 1_500, true),
        (1_000, 1_501, false),
        (1_000, 9_000, false),
        (nil, 9_000, true),
    ]
    return cases.allSatisfy {
        RequestAdmission.mayRun(acceptByMs: $0.acceptBy, ackWrittenAtMs: $0.written) == $0.runs
    }
}

check("the acknowledgement is one line the CLI tells from a reply, and the refusal says expired") {
    let ack = RequestAdmission.ackLine
    let ackObject = try JSONSerialization.jsonObject(with: ack.dropLast()) as? [String: Any]
    let expired = try JSONSerialization.jsonObject(
        with: RequestAdmission.expiredReply(event: "session.send")) as? [String: Any]
    return ack.last == 0x0A && ack.dropLast().contains(0x0A) == false
        && ackObject?["ack"] as? Bool == true && ackObject?["ok"] == nil
        && expired?["ok"] as? Bool == false && expired?["error_type"] as? String == "expired"
        && (expired?["error"] as? String)?.contains("session.send") == true
}

// MARK: - Unconfirmed input

typealias Stalls = DrivenInputStalls

check("an owner's message the inbox gives up on is reported once") {
    var stalls = Stalls()
    let entry = UUID(), input = Stalls.Input(inputID: "lead-7", sentEventID: 41)
    stalls.track(input, entry: entry)
    return stalls.newlyStalled(in: [(entry, false)]).isEmpty
        && stalls.newlyStalled(in: [(entry, true)]) == [input]
        && stalls.newlyStalled(in: [(entry, true)]).isEmpty
}

check("a person's message, or Galaxy's own, is never reported") {
    var stalls = Stalls()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: UUID())
    return stalls.newlyStalled(in: [(UUID(), true)]).isEmpty
}

check("messages that stall together are each reported, in queue order") {
    var stalls = Stalls()
    let first = UUID(), second = UUID(), waiting = UUID()
    let one = Stalls.Input(inputID: "lead-1", sentEventID: 1)
    let two = Stalls.Input(inputID: "lead-2", sentEventID: 2)
    stalls.track(two, entry: second)
    stalls.track(one, entry: first)
    stalls.track(.init(inputID: "lead-3", sentEventID: 3), entry: waiting)
    return stalls.newlyStalled(in: [(first, true), (UUID(), true), (second, true), (waiting, false)])
        == [one, two]
}

check("a message put back in line is reported again if it stalls again") {
    var stalls = Stalls()
    let entry = UUID(), input = Stalls.Input(inputID: "lead-7", sentEventID: 41)
    stalls.track(input, entry: entry)
    _ = stalls.newlyStalled(in: [(entry, true)])
    return stalls.newlyStalled(in: [(entry, false)]).isEmpty
        && stalls.newlyStalled(in: [(entry, true)]) == [input]
}

check("a message that left the queue is forgotten") {
    var stalls = Stalls()
    let entry = UUID()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: entry)
    _ = stalls.newlyStalled(in: [])
    return stalls.newlyStalled(in: [(entry, true)]).isEmpty
}

check("an unconfirmed input's row names the input and the message it was sent as") {
    let data = try JSONSerialization.data(
        withJSONObject: Stalls.Input(inputID: "lead-7", sentEventID: 41).detail)
    let detail = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let line = try watchLine("timeline." + Stalls.eventType, ref: "44")
    return detail?["input_id"] as? String == "lead-7" && detail?["sent_event_id"] as? Int == 41
        && line["type"] as? String == "session.input:unconfirmed" && line["event_id"] as? Int == 44
}

func refusal(_ result: Result<(entry: UUID, input: Stalls.Input), DrivenFailure>) -> String? {
    if case .failure(let failure) = result { return failure.message }
    return nil
}

check("an owner may discard its own unconfirmed message, and only that one") {
    var stalls = Stalls()
    let first = UUID(), second = UUID()
    let one = Stalls.Input(inputID: "lead-1", sentEventID: 1)
    stalls.track(one, entry: first)
    stalls.track(.init(inputID: "lead-2", sentEventID: 2), entry: second)
    guard
        case .success(let found) = stalls.discardable(
            inputID: "lead-1", in: [(UUID(), true), (second, true), (first, true)])
    else { return false }
    return found.entry == first && found.input == one
}

check("a message still waiting to go out can't be discarded") {
    var stalls = Stalls()
    let entry = UUID()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: entry)
    return refusal(stalls.discardable(inputID: "lead-7", in: [(entry, false)]))
        == "input lead-7 is still waiting to be delivered; only an unconfirmed message can be discarded"
}

check("a message put back in line can't be discarded until it stalls again") {
    var stalls = Stalls()
    let entry = UUID()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: entry)
    _ = stalls.newlyStalled(in: [(entry, true)])
    _ = stalls.newlyStalled(in: [(entry, false)])
    return refusal(stalls.discardable(inputID: "lead-7", in: [(entry, false)])) != nil
        && refusal(stalls.discardable(inputID: "lead-7", in: [(entry, true)])) == nil
}

check("a person's unconfirmed message, or Galaxy's own, can't be discarded") {
    var stalls = Stalls()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: UUID())
    let theirs = UUID()
    return refusal(stalls.discardable(inputID: theirs.uuidString, in: [(theirs, true)]))
        == "no message you sent as \(theirs.uuidString) is in the session's inbox"
        && refusal(stalls.discardable(inputID: "lead-7", in: [(theirs, true)])) != nil
}

check("a delivered or discarded message, or an unknown id, can't be discarded") {
    var stalls = Stalls()
    let entry = UUID()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: entry)
    _ = stalls.newlyStalled(in: [])
    let gone = "no message you sent as lead-7 is in the session's inbox"
    return refusal(stalls.discardable(inputID: "lead-7", in: [])) == gone
        && refusal(stalls.discardable(inputID: "lead-7", in: [(entry, true)])) == gone
        && refusal(stalls.discardable(inputID: "lead-9", in: [])) != nil
}

check("a marked message that leaves as delivered is confirmed once") {
    var stalls = Stalls()
    let entry = UUID(), input = Stalls.Input(inputID: "lead-7", sentEventID: 41)
    stalls.track(input, entry: entry)
    _ = stalls.newlyStalled(in: [(entry, true)])
    // As the app sees it: the queue changes before delivery is reported.
    _ = stalls.newlyStalled(in: [])
    return stalls.confirmed([entry]) == [input] && stalls.confirmed([entry]).isEmpty
}

check("a marked message held, then taken, is still confirmed") {
    var stalls = Stalls()
    let entry = UUID(), input = Stalls.Input(inputID: "lead-7", sentEventID: 41)
    stalls.track(input, entry: entry)
    _ = stalls.newlyStalled(in: [(entry, true)])
    _ = stalls.newlyStalled(in: [(entry, false)])
    return stalls.confirmed([entry]) == [input]
}

check("only a driver's message that was marked unconfirmed is confirmed") {
    var stalls = Stalls()
    let prompt = UUID(), theirs = UUID()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: prompt)
    _ = stalls.newlyStalled(in: [(prompt, false), (theirs, true)])
    return stalls.confirmed([prompt, theirs]).isEmpty
}

check("a discard of a message that was taken is refused as already taken") {
    var stalls = Stalls()
    let entry = UUID()
    stalls.track(.init(inputID: "lead-7", sentEventID: 41), entry: entry)
    _ = stalls.newlyStalled(in: [(entry, true)])
    _ = stalls.confirmed([entry])
    return refusal(stalls.discardable(inputID: "lead-7", in: []))
        == "input lead-7 was already taken; there is nothing to discard"
}

check("a confirmation carries the ids of the very mark it takes back") {
    var stalls = Stalls()
    let first = UUID(), second = UUID()
    stalls.track(.init(inputID: "lead-1", sentEventID: 1), entry: first)
    stalls.track(.init(inputID: "lead-2", sentEventID: 2), entry: second)
    let marks = stalls.newlyStalled(in: [(first, true), (second, true)])
    guard marks.count == 2 else { return false }
    // The second first, so a mix-up with its neighbour would show.
    let later = stalls.confirmed([second])
    let earlier = stalls.confirmed([first])
    return later == [marks[1]] && earlier == [marks[0]]
        && NSDictionary(dictionary: later[0].detail).isEqual(to: marks[1].detail)
        && NSDictionary(dictionary: earlier[0].detail).isEqual(to: marks[0].detail)
}

check("a confirmed input's row names the input and the message it was sent as") {
    let line = try watchLine("timeline." + Stalls.confirmedEventType, ref: "46")
    return Stalls.Input(inputID: "lead-7", sentEventID: 41).detail.keys.sorted()
        == ["input_id", "sent_event_id"]
        && line["type"] as? String == "session.input:confirmed" && line["event_id"] as? Int == 46
}

check("a discard is a request, and its event reaches watchers by its row") {
    let line = try watchLine("timeline." + Stalls.discardedEventType, ref: "45")
    return DrivenReplyCoding.requests.contains("session.discard")
        && line["type"] as? String == "session.input:discarded" && line["event_id"] as? Int == 45
}

// MARK: - Watch lines

func watchLine(_ event: String, ref: String?, detail: [String: Any]? = nil) throws -> [String: Any] {
    let data = WatchLine.encode(
        event: event, ref: ref, ts: 1_800_000_000, sessionID: "abc-id", detail: detail)
    guard !data.contains(0x0A) else { throw CocoaError(.coderInvalidValue) }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
}

check("an event with no row to read carries its detail, and others carry none") {
    let failed = try watchLine("session.input:failed", ref: nil, detail: ["input_id": "lead-7"])
    let plain = try watchLine("timeline.turn:completed", ref: "5")
    return failed["event_id"] is NSNull
        && (failed["detail"] as? [String: String]) == ["input_id": "lead-7"]
        && plain["detail"] == nil
}

check("a timeline event's line carries its row id and an unprefixed type") {
    let line = try watchLine("timeline.turn:completed", ref: "171809")
    return line["v"] as? Int == 1 && line["event_id"] as? Int == 171809
        && line["type"] as? String == "turn:completed"
        && line["session_id"] as? String == "abc-id"
        && line["occurred_at"] as? String == "2027-01-15T08:00:00Z"
}

check("anything else has a null event id and keeps its name") {
    let line = try watchLine("session.idle", ref: nil)
    return line["event_id"] is NSNull && line["type"] as? String == "session.idle"
}

check("a non-timeline ref is not mistaken for a row id") {
    let line = try watchLine("session:ready", ref: "startup")
    return line["event_id"] is NSNull && line["type"] as? String == "session:ready"
}

check("a subscribe line gives back the id exactly as written") {
    let id = "9b2d8c4e-1111-4a2b-8c3d-000000000001"
    return WatchSubscribeRequest.sessionID(
        from: Data(#"{"v":1,"subscribe":"\#(id)"}"#.utf8)) == id
}

check("anything that is not a subscribe line is refused") {
    [#"{"v":1}"#, #"{"subscribe":"not-a-uuid"}"#, "nonsense"].allSatisfy {
        WatchSubscribeRequest.sessionID(from: Data($0.utf8)) == nil
    }
}

check("a subscriber may fall behind by the capacity and no more") {
    var backpressure = WatchBackpressure()
    let kept = (0..<WatchBackpressure.capacity).allSatisfy { _ in backpressure.sent() }
    return kept && !backpressure.sent()
}

check("delivered lines make room again") {
    var backpressure = WatchBackpressure()
    for _ in 0..<WatchBackpressure.capacity { _ = backpressure.sent() }
    backpressure.delivered()
    return backpressure.sent()
}

// MARK: - Exits

check("an exit someone asked for names who; a crash names nobody") {
    let stopped = DrivenExit.detail(exitCode: 0, initiatedBy: "driver")
    let crashed = DrivenExit.detail(exitCode: 1, initiatedBy: nil)
    return DrivenExit.eventType == "session:exited"
        && stopped["initiated_by"] as? String == "driver"
        && stopped["exit_code"] as? Int == 0
        && crashed["initiated_by"] == nil
        && crashed["exit_code"] as? Int == 1
        && DrivenExit.detail(exitCode: nil, initiatedBy: nil).isEmpty
}

// MARK: - Trusted folders

func trustConfig(_ projects: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["projects": projects, "numStartups": 3])
}

let gitForSmoke = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"]
    .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"

// Real git, asked once for each folder: every start of it can be held up, and
// for longer on a busy machine than the 3s the app gives it.
var gitAnswers: [[String]: String?] = [:]

func topLevel(of folder: String, git: String = gitForSmoke) -> String? {
    if let known = gitAnswers[[git, folder]] { return known }
    let answer = ClaudeTrust.gitTopLevel(of: folder, git: git, timeout: 60)
    gitAnswers[[git, folder]] = answer
    return answer
}

func decideStart(_ directory: String, config: Data) -> ClaudeTrust.Decision {
    ClaudeTrust.decide(directory: directory, config: config, home: "/h") { topLevel(of: $0) }
}

check("a folder Claude Code trusts is trusted") {
    let config = try trustConfig(["/work/repo": ["hasTrustDialogAccepted": true]])
    return decideStart("/work/repo", config: config) == .trusted
        && decideStart("/work/repo/", config: config) == .trusted
}

check("a folder that is listed but not accepted, or not listed, is untrusted") {
    let config = try trustConfig([
        "/work/declined": ["hasTrustDialogAccepted": false],
        "/work/unanswered": ["allowedTools": []],
    ])
    return decideStart("/work/declined", config: config) == .untrusted
        && decideStart("/work/unanswered", config: config) == .untrusted
        && decideStart("/work/absent", config: config) == .untrusted
}

func realPathOf(_ url: URL) -> String? {
    guard let real = realpath(url.path, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}

check("a folder trusted under its real path is trusted under a symlink to it") {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("lock-smoke-trust-\(UUID().uuidString)")
    let real = base.appendingPathComponent("real")
    let link = base.appendingPathComponent("link")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    guard let key = realPathOf(real) else { return false }
    let config = try trustConfig([key: ["hasTrustDialogAccepted": true]])
    return decideStart(link.path, config: config) == .trusted
}

check("a /private/tmp folder trusted by its real path is trusted however it is spelled") {
    let short = URL(fileURLWithPath: "/tmp/lock-smoke-private-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: short, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: short) }
    guard let key = realPathOf(short), key.hasPrefix("/private/") else { return false }
    let config = try trustConfig([key: ["hasTrustDialogAccepted": true]])
    return decideStart(short.path, config: config) == .trusted
        && decideStart(key, config: config) == .trusted
        && decideStart(key + "/", config: config) == .trusted
}

check("an unreadable config is neither trusted nor reported as untrusted") {
    guard case .unreadable = decideStart("/work/repo", config: Data("{".utf8)) else { return false }
    return ClaudeTrust.refusal(for: "/work/repo", decision: .unreadable("could not parse"))?
        .contains("cannot tell whether Claude Code trusts /work/repo") == true
}

check("the refusal names the folder and what to do, and a trusted folder has none") {
    let refusal = ClaudeTrust.refusal(for: "/work/repo", decision: .untrusted) ?? ""
    return refusal.contains("/work/repo") && refusal.contains("trust it first")
        && ClaudeTrust.refusal(for: "/work/repo", decision: .trusted) == nil
}

// MARK: - A persona's extra folders

// Scratch folders under /tmp, so each is given as /tmp/… while Claude Code keys
// it by its /private/tmp/… realpath, and a fake home for `~`. No check writes
// in them, so all share one set.
struct FolderFixture {
    static let projectFiles = [
        "parent/mcp/.mcp.json", "parent/settings/.claude/settings.json",
        "parent/local/.claude/settings.local.json",
    ]

    let home: String
    let real: String

    init() throws {
        home = "/tmp/lock-smoke-folders-\(UUID().uuidString)"
        let fm = FileManager.default
        for folder in [
            "trusted-repo/sub", "mid-repo/mid/deep", "parent/nested-repo/sub", "parent/plain/deeper",
            "loose", "parent/mcp", "parent/settings/.claude", "parent/local/.claude",
        ] {
            try fm.createDirectory(atPath: "\(home)/\(folder)", withIntermediateDirectories: true)
        }
        for file in Self.projectFiles {
            try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(home)/\(file)"))
        }
        for repo in ["trusted-repo", "mid-repo", "parent/nested-repo"] {
            try Self.emptyRepository("\(home)/\(repo)")
        }
        guard let real = realPathOf(URL(fileURLWithPath: home)), real.hasPrefix("/private/") else {
            throw CocoaError(.fileNoSuchFile)
        }
        self.real = real
    }

    /// Keyed by realpath, as Claude Code saves trust.
    func config(trusting folders: [String]? = nil) throws -> Data {
        let keys = folders ?? ["\(real)/trusted-repo", "\(real)/mid-repo/mid", "\(real)/parent"]
        return try trustConfig(Dictionary(uniqueKeysWithValues: keys.map {
            ($0, ["hasTrustDialogAccepted": true])
        }))
    }

    func decide(
        _ folders: [String], trusting: [String]? = nil, git: String = gitForSmoke
    ) throws -> ClaudeTrust.FoldersDecision {
        ClaudeTrust.decide(folders: folders, config: try config(trusting: trusting), home: home) {
            topLevel(of: $0, git: git)
        }
    }

    func decideStart(_ directory: String, trusting: [String]? = nil) throws -> ClaudeTrust.Decision {
        ClaudeTrust.decide(directory: directory, config: try config(trusting: trusting), home: home) {
            topLevel(of: $0)
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: home) }

    /// The least git takes for a repository, so that making one starts nothing.
    private static func emptyRepository(_ path: String) throws {
        for folder in ["objects", "refs"] {
            try FileManager.default.createDirectory(
                atPath: "\(path)/.git/\(folder)", withIntermediateDirectories: true)
        }
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: "\(path)/.git/HEAD"))
    }
}

let sharedFolders = Result { try FolderFixture() }

check("a persona's JSON lists its folders, and one without any lists none") {
    let listed = Data(#"{"name":"galaxy-dev","directories":["~/projects/a","/work/b"]}"#.utf8)
    let none = Data(#"{"name":"plain"}"#.utf8)
    return ClaudeTrust.personaDirectories(personaJSON: listed) == ["~/projects/a", "/work/b"]
        && ClaudeTrust.personaDirectories(personaJSON: none) == []
        && ClaudeTrust.personaDirectories(personaJSON: Data("not json".utf8)) == nil
        && ClaudeTrust.personaDirectories(personaJSON: Data(#"{"directories":[]}"#.utf8)) == nil
}

check("~ expands against the home it is given") {
    ClaudeTrust.expand("~", home: "/h") == "/h"
        && ClaudeTrust.expand("~/projects/a", home: "/h") == "/h/projects/a"
        && ClaudeTrust.expand("/work/b", home: "/h") == "/work/b"
}

// A longer wait in the app would hold a driven session's start as long.
check("the app's own trust decisions give git 3s") {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/Driven/ClaudeTrust.swift")
    return source.contains("git: String, timeout: TimeInterval = 3) -> String? {")
        && source.components(separatedBy: "gitTopLevel(of: $0, git: git)").count == 3
}

check("git finds a scratch repo's top level from a folder inside it, and none outside one") {
    let fixture = try sharedFolders.get()
    let top = topLevel(of: "\(fixture.home)/trusted-repo/sub")
    return top.flatMap { realPathOf(URL(fileURLWithPath: $0)) } == "\(fixture.real)/trusted-repo"
        && topLevel(of: "\(fixture.home)/loose") == nil
}

check("a trusted repo top level, and a folder inside that repo, are trusted") {
    let fixture = try sharedFolders.get()
    return try fixture.decide(["\(fixture.home)/trusted-repo"]) == .trusted
        && fixture.decide(["\(fixture.home)/trusted-repo/sub"]) == .trusted
}

check("inside a repo, a trusted folder between the top level and the folder covers it") {
    let fixture = try sharedFolders.get()
    return try fixture.decide(["\(fixture.home)/mid-repo/mid/deep"]) == .trusted
        && fixture.decide(["\(fixture.home)/mid-repo"]) == .untrusted(["\(fixture.real)/mid-repo"])
}

check("a repo inside a trusted parent is untrusted, named by its top level once") {
    let fixture = try sharedFolders.get()
    let nested = "\(fixture.real)/parent/nested-repo"
    return try fixture.decide(["\(fixture.home)/parent/nested-repo"]) == .untrusted([nested])
        && fixture.decide([
            "\(fixture.home)/parent/nested-repo", "\(fixture.home)/parent/nested-repo/sub",
        ]) == .untrusted([nested])
}

check("a plain folder under a trusted ancestor is trusted") {
    let fixture = try sharedFolders.get()
    return try fixture.decide(["\(fixture.home)/parent/plain"]) == .trusted
        && fixture.decide(["\(fixture.home)/parent/plain/deeper"]) == .trusted
}

check("a plain folder no ancestor of which is trusted is untrusted, named as given") {
    let fixture = try sharedFolders.get()
    return try fixture.decide(["~/loose"]) == .untrusted(["\(fixture.home)/loose"])
}

check("an extra folder is never trusted through home or a folder above it") {
    let fixture = try sharedFolders.get()
    let above = (fixture.real as NSString).deletingLastPathComponent
    return try fixture.decide(["~/loose"], trusting: [fixture.real])
        == .untrusted(["\(fixture.home)/loose"])
        && fixture.decide(["~/loose"], trusting: [above]) == .untrusted(["\(fixture.home)/loose"])
        && fixture.decide(["~"], trusting: [fixture.real]) == .trusted
}

check("~, /tmp and /private/tmp spellings decide alike") {
    let fixture = try sharedFolders.get()
    return try fixture.decide(["~/trusted-repo/sub", "~/parent/plain"]) == .trusted
        && fixture.decide(["\(fixture.real)/trusted-repo/sub", "\(fixture.real)/parent/plain"])
            == .trusted
        && fixture.decide(["~/parent/nested-repo"])
            == .untrusted(["\(fixture.real)/parent/nested-repo"])
}

check("every untrusted folder is named, and a missing folder is skipped") {
    let fixture = try sharedFolders.get()
    return try fixture.decide([
        "~/trusted-repo", "~/loose", "~/parent/nested-repo", "~/absent",
    ]) == .untrusted(["\(fixture.home)/loose", "\(fixture.real)/parent/nested-repo"])
}

check("a git that fails is taken as no repository") {
    let fixture = try sharedFolders.get()
    return try fixture.decide(["~/parent/nested-repo"], git: "/nonexistent/git") == .trusted
        && fixture.decide(["~/loose"], git: "/nonexistent/git")
            == .untrusted(["\(fixture.home)/loose"])
}

check("an unreadable config decides no folder") {
    guard
        case .unreadable = ClaudeTrust.decide(
            folders: ["/tmp"], config: Data("{".utf8), home: "/h", topLevel: { topLevel(of: $0) })
    else { return false }
    return ClaudeTrust.refusal(persona: "p", decision: .unreadable("could not parse"))?
        .contains("cannot tell whether Claude Code trusts persona p's folders") == true
}

check("the folders refusal names each folder with what to do, once") {
    let one = ClaudeTrust.refusal(persona: "galaxy-dev", decision: .untrusted(["/w/a"])) ?? ""
    let two = ClaudeTrust.refusal(persona: "galaxy-dev", decision: .untrusted(["/w/a", "/w/b"])) ?? ""
    return one == "persona galaxy-dev adds a folder Claude Code has not trusted, and a driven "
        + "session cannot answer its prompt: open claude in /w/a once and accept"
        && two.hasSuffix("open claude in /w/a once and accept; open claude in /w/b once and accept")
        && two.contains("adds 2 folders")
        && ClaudeTrust.refusal(persona: "galaxy-dev", decision: .trusted) == nil
}

// MARK: - A start folder under a trusted parent

check("a plain start folder under a trusted parent is trusted") {
    let fixture = try sharedFolders.get()
    return try fixture.decideStart("\(fixture.home)/parent/plain") == .trusted
        && fixture.decideStart("\(fixture.home)/parent/plain/deeper") == .trusted
}

check("a git repo under a trusted parent is an untrusted start folder") {
    let fixture = try sharedFolders.get()
    return try fixture.decideStart("\(fixture.home)/parent/nested-repo") == .untrusted
        && fixture.decideStart("\(fixture.home)/parent/nested-repo/sub") == .untrusted
}

check("inside a repo, a start folder is trusted by the top level or a folder between") {
    let fixture = try sharedFolders.get()
    return try fixture.decideStart("\(fixture.home)/trusted-repo/sub") == .trusted
        && fixture.decideStart("\(fixture.home)/mid-repo/mid/deep") == .trusted
        && fixture.decideStart("\(fixture.home)/mid-repo") == .untrusted
}

check("a plain start folder holding .mcp.json is untrusted under a trusted parent") {
    let fixture = try sharedFolders.get()
    return try fixture.decideStart("\(fixture.home)/parent/mcp") == .untrusted
}

check("a plain start folder holding .claude/settings.json is untrusted under a trusted parent") {
    let fixture = try sharedFolders.get()
    return try fixture.decideStart("\(fixture.home)/parent/settings") == .untrusted
}

check("a plain start folder holding .claude/settings.local.json is untrusted under a trusted parent") {
    let fixture = try sharedFolders.get()
    return try fixture.decideStart("\(fixture.home)/parent/local") == .untrusted
}

check("a start folder is never trusted through home or a folder above it") {
    let fixture = try sharedFolders.get()
    let above = (fixture.real as NSString).deletingLastPathComponent
    return try fixture.decideStart("\(fixture.home)/loose", trusting: [fixture.real]) == .untrusted
        && fixture.decideStart("\(fixture.home)/loose", trusting: [above]) == .untrusted
}

check("a start folder's own entry trusts it, project files and all") {
    let fixture = try sharedFolders.get()
    let own = ["\(fixture.real)/parent/mcp", "\(fixture.real)/parent/nested-repo", fixture.real]
    return try fixture.decideStart("\(fixture.home)/parent/mcp", trusting: own) == .trusted
        && fixture.decideStart("\(fixture.home)/parent/nested-repo", trusting: own) == .trusted
        && fixture.decideStart(fixture.home, trusting: own) == .trusted
}

(try? sharedFolders.get())?.remove()

// MARK: - Resuming a conversation

/// A scratch home holding one conversation, filed under `named`, and the
/// folders a session might be started in.
struct ConversationFixture {
    let home = "/tmp/lock-smoke-conversation-\(UUID().uuidString)"
    let sessionId = UUID().uuidString.lowercased()
    let real: String

    init() throws {
        let fm = FileManager.default
        for folder in ["work/plain.dir", "work/under_score dir/child"] {
            try fm.createDirectory(atPath: "\(home)/\(folder)", withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(
            atPath: "\(home)/link", withDestinationPath: "\(home)/work/plain.dir")
        try fm.createSymbolicLink(atPath: "\(home)/linked-parent", withDestinationPath: "\(home)/work")
        guard let real = realPathOf(URL(fileURLWithPath: home)), real.hasPrefix("/private/") else {
            throw CocoaError(.fileNoSuchFile)
        }
        self.real = real
    }

    /// The folder Claude Code files under, spelled out rather than computed.
    func filed(_ suffix: String) -> String {
        "\(home)/.claude/projects/" + real.replacingOccurrences(of: "/", with: "-") + suffix
    }

    func file(under folder: String) throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: URL(fileURLWithPath: "\(folder)/\(sessionId).jsonl"))
    }

    func lookup(_ directory: String) -> String {
        ClaudeConversation.transcript(
            sessionId: sessionId, workingDirectory: directory, home: home).path
    }

    /// Where a resume from `directory` finds the conversation, if anywhere.
    /// Real paths, so a search that spells /tmp as /private/tmp still compares equal.
    func found(_ directory: String) -> String? {
        ClaudeConversation.found(sessionId: sessionId, workingDirectory: directory, home: home)
            .flatMap { realPathOf($0) }
    }

    func transcript(in folder: String) -> String? {
        realPathOf(URL(fileURLWithPath: "\(folder)/\(sessionId).jsonl"))
    }

    /// What a resume from `directory` launches, as SessionManager decides it.
    func resumeArguments(from directory: String) -> [String] {
        ClaudeConversation.launchArguments(
            sessionId: sessionId, persona: nil, resume: found(directory) != nil, vibe: false)
    }

    func remove() { try? FileManager.default.removeItem(atPath: home) }
}

check("a session whose folder is a symlink finds its conversation and resumes") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    try fixture.file(under: fixture.filed("-work-plain-dir"))
    return ["\(fixture.real)/link", "\(fixture.real)/linked-parent/plain.dir", "\(fixture.home)/link"]
        .allSatisfy { fixture.resumeArguments(from: $0) == ["--resume", fixture.sessionId] }
}

check("an ordinary folder finds its conversation where it always did") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let folder = fixture.filed("-work-plain-dir")
    try fixture.file(under: folder)
    let plain = "\(fixture.real)/work/plain.dir"
    return fixture.lookup(plain) == "\(folder)/\(fixture.sessionId).jsonl"
        && fixture.resumeArguments(from: plain) == ["--resume", fixture.sessionId]
        && fixture.resumeArguments(from: plain + "/") == ["--resume", fixture.sessionId]
}

check("every character but a letter or digit is a dash in the folder's name") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let folder = fixture.filed("-work-under-score-dir-child")
    try fixture.file(under: folder)
    let directory = "\(fixture.real)/work/under_score dir/child"
    return fixture.lookup(directory) == "\(folder)/\(fixture.sessionId).jsonl"
        && fixture.resumeArguments(from: directory) == ["--resume", fixture.sessionId]
}

check("a session with no conversation on disk starts under its own id") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    return ["work/plain.dir", "link"].allSatisfy {
        fixture.resumeArguments(from: "\(fixture.real)/\($0)") == ["--session-id", fixture.sessionId]
    }
}

check("a folder replaced by a symlink still finds its older conversation") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let folder = fixture.filed("-link")
    try fixture.file(under: folder)
    return fixture.lookup("\(fixture.real)/link") == "\(folder)/\(fixture.sessionId).jsonl"
        && fixture.resumeArguments(from: "\(fixture.real)/link") == ["--resume", fixture.sessionId]
}

check("a link between the two project folders changes nothing, in place or removed") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let folder = fixture.filed("-work-plain-dir")
    try fixture.file(under: folder)
    let projectLink = fixture.filed("-link")
    let resumes = {
        fixture.lookup("\(fixture.real)/link") == "\(folder)/\(fixture.sessionId).jsonl"
            && fixture.resumeArguments(from: "\(fixture.real)/link") == ["--resume", fixture.sessionId]
    }
    try FileManager.default.createSymbolicLink(
        atPath: projectLink, withDestinationPath: folder)
    let linked = FileManager.default.fileExists(atPath: "\(projectLink)/\(fixture.sessionId).jsonl")
        && resumes()
    try FileManager.default.removeItem(atPath: projectLink)
    return linked && resumes()
}

check("a conversation filed under an unrelated folder is found and resumes") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let shortened = "-" + String(repeating: "x", count: 200) + "-1273my"
    let elsewhere = fixture.filed("-moved-away")
    try fixture.file(under: elsewhere)
    let plain = "\(fixture.real)/work/plain.dir"
    guard fixture.found(plain) == fixture.transcript(in: elsewhere),
        fixture.found("\(fixture.real)/link") == fixture.transcript(in: elsewhere)
    else { return false }
    try FileManager.default.removeItem(atPath: elsewhere)
    let hashed = "\(fixture.home)/.claude/projects/\(shortened)"
    try fixture.file(under: hashed)
    return fixture.found(plain) == fixture.transcript(in: hashed)
        && fixture.resumeArguments(from: plain) == ["--resume", fixture.sessionId]
}

check("only another conversation elsewhere still starts under its own id") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let other = fixture.filed("-moved-away")
    try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
    try Data("{}\n".utf8).write(to: URL(fileURLWithPath: "\(other)/\(UUID().uuidString.lowercased()).jsonl"))
    let plain = "\(fixture.real)/work/plain.dir"
    return fixture.found(plain) == nil
        && fixture.resumeArguments(from: plain) == ["--session-id", fixture.sessionId]
}

check("a conversation in the session's own folder is used over one elsewhere") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let own = fixture.filed("-work-plain-dir")
    try fixture.file(under: own)
    try fixture.file(under: fixture.filed("-aaa-before"))
    try fixture.file(under: fixture.filed("-zzz-after"))
    let plain = "\(fixture.real)/work/plain.dir"
    return fixture.found(plain) == fixture.transcript(in: own)
        && fixture.found("\(fixture.real)/link") == fixture.transcript(in: own)
        && fixture.resumeArguments(from: plain) == ["--resume", fixture.sessionId]
}

check("a folder that is gone is looked for as it was given") {
    ClaudeConversation.transcript(
        sessionId: "abc", workingDirectory: "/nonexistent/my.app", home: "/h"
    ).path == "/h/.claude/projects/-nonexistent-my-app/abc.jsonl"
}

check("every launch shape carries exactly its own arguments") {
    func launch(_ persona: String?, resume: Bool, vibe: Bool) -> [String] {
        ClaudeConversation.launchArguments(sessionId: "abc", persona: persona, resume: resume, vibe: vibe)
    }
    return launch(nil, resume: true, vibe: false) == ["--resume", "abc"]
        && launch(nil, resume: false, vibe: false) == ["--session-id", "abc"]
        && launch(nil, resume: true, vibe: true) == ["--resume", "abc", "--dangerously-skip-permissions"]
        && launch(nil, resume: false, vibe: true)
            == ["--session-id", "abc", "--dangerously-skip-permissions"]
        && launch("p", resume: true, vibe: false) == ["p", "--resume", "abc"]
        && launch("p", resume: false, vibe: false) == ["p", "--session-id", "abc"]
        && launch("p", resume: true, vibe: true) == ["p", "--resume", "abc", "--vibe"]
        && launch("p", resume: false, vibe: true) == ["p", "--session-id", "abc", "--vibe"]
}

// MARK: - Finding the transcript a send is confirmed in

/// The disk's lookups, noting what each was asked and on which thread.
final class LookupWatch {
    private(set) var asked: [(what: String, onMain: Bool)] = []
    var searched: Bool { asked.contains { $0.what == "search" } }

    private func note(_ what: String) { asked.append((what, Thread.isMainThread)) }

    func finder(home: String) -> ClaudeTranscriptFinder {
        let disk = ClaudeTranscriptFinder.Lookups.disk(home: home)
        return ClaudeTranscriptFinder(
            lookups: .init(
                own: {
                    self.note("own")
                    return disk.own($0, $1)
                },
                exists: {
                    self.note("exists \($0.path)")
                    return disk.exists($0)
                },
                search: {
                    self.note("search")
                    return disk.search($0)
                }))
    }
}

/// Asks, then runs the main queue until the answer arrives.
func ask(
    _ finder: ClaudeTranscriptFinder, about fixture: ConversationFixture, resumed: Bool
) -> (path: String, onMain: Bool)? {
    var answer: (path: String, onMain: Bool)?
    finder.find(
        sessionId: fixture.sessionId, workingDirectory: "\(fixture.real)/work/plain.dir",
        resumed: resumed
    ) { transcript, _ in
        answer = (transcript.path, Thread.isMainThread)
    }
    let deadline = Date() + 30
    while answer == nil && Date() < deadline { RunLoop.main.run(until: Date() + 0.01) }
    return answer
}

check("a conversation in its own folder is found without asking about any other") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let own = fixture.filed("-work-plain-dir")
    try fixture.file(under: own)
    try fixture.file(under: fixture.filed("-aaa-before"))
    let watch = LookupWatch()
    let answer = ask(watch.finder(home: fixture.home), about: fixture, resumed: true)
    let transcript = "\(own)/\(fixture.sessionId).jsonl"
    return answer?.path == transcript && !watch.searched
        && watch.asked.allSatisfy { $0.what == "own" || $0.what == "exists \(transcript)" }
}

check("no transcript lookup runs on the main thread, and the answer arrives on it") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    try fixture.file(under: fixture.filed("-moved-away"))
    let watch = LookupWatch()
    let answer = ask(watch.finder(home: fixture.home), about: fixture, resumed: true)
    return answer?.onMain == true && !watch.asked.isEmpty && !watch.asked.contains { $0.onMain }
}

check("a resumed conversation filed under another folder is found for a send") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let elsewhere = fixture.filed("-moved-away")
    try fixture.file(under: elsewhere)
    let answer = ask(LookupWatch().finder(home: fixture.home), about: fixture, resumed: true)
    return answer.flatMap { realPathOf(URL(fileURLWithPath: $0.path)) }
        == fixture.transcript(in: elsewhere)
}

check("a fresh conversation with no transcript answers the path it will have, unsearched") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let watch = LookupWatch()
    let answer = ask(watch.finder(home: fixture.home), about: fixture, resumed: false)
    return answer?.path == fixture.lookup("\(fixture.real)/work/plain.dir") && !watch.searched
}

check("a second ask about a found transcript looks nothing up") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    try fixture.file(under: fixture.filed("-moved-away"))
    let watch = LookupWatch()
    let finder = watch.finder(home: fixture.home)
    let first = ask(finder, about: fixture, resumed: true)
    let asked = watch.asked.count
    let second = ask(finder, about: fixture, resumed: true)
    return first != nil && second?.path == first?.path && watch.asked.count == asked
}

check("a path answered for a transcript not yet written is looked for again") {
    let fixture = try ConversationFixture()
    defer { fixture.remove() }
    let finder = LookupWatch().finder(home: fixture.home)
    let before = ask(finder, about: fixture, resumed: true)
    let elsewhere = fixture.filed("-moved-away")
    try fixture.file(under: elsewhere)
    let after = ask(finder, about: fixture, resumed: true)
    return before?.path == fixture.lookup("\(fixture.real)/work/plain.dir")
        && after.flatMap { realPathOf(URL(fileURLWithPath: $0.path)) }
            == fixture.transcript(in: elsewhere)
}

// MARK: - Opening turn

check("a persona's JSON says whether a fresh launch opens with a turn") {
    let opening = Data(#"{"name":"tools-dev","initial_message":"Ask me which tool."}"#.utf8)
    let quiet = Data(#"{"name":"assist-ant-work","initial_message":null}"#.utf8)
    return OpeningWait.expectsOpening(personaJSON: opening) == true
        && OpeningWait.expectsOpening(personaJSON: quiet) == false
}

check("an unreadable persona reply is not taken as an answer") {
    OpeningWait.expectsOpening(personaJSON: Data("not json".utf8)) == nil
        && OpeningWait.expectsOpening(personaJSON: Data(#"{"name":"x"}"#.utf8)) == nil
        && OpeningWait.expectsOpening(personaJSON: Data("[]".utf8)) == nil
}

check("a launch waits while its persona lookup is unanswered") {
    OpeningWait.pendingLookup.isAwaiting && !OpeningWait.quiet.isAwaiting
}

check("an expected opening holds until the first turn ends, and names that turn") {
    var wait = OpeningWait.pendingLookup
    wait.resolve(expectsOpening: true)
    let heldBefore = wait.isAwaiting
    wait.turnEnded(eventID: 172606)
    let afterFirst = (wait.isAwaiting, wait.openingEventID)
    wait.turnEnded(eventID: 172609)
    return heldBefore && afterFirst == (false, 172606) && wait.openingEventID == 172606
}

check("a lookup that finds no opening releases at once and names no turn") {
    var wait = OpeningWait.pendingLookup
    wait.resolve(expectsOpening: false)
    return !wait.isAwaiting && wait.openingEventID == nil
        && (wait.inputReadyDetail["opening_event_id"] is NSNull)
}

check("an opening that ends before the lookup answers still counts") {
    var wait = OpeningWait.pendingLookup
    wait.turnEnded(eventID: 41)
    let stillWaiting = wait.isAwaiting
    wait.resolve(expectsOpening: true)
    return stillWaiting && !wait.isAwaiting && wait.openingEventID == 41
}

check("a resume holds for its /galaxy:resume turn, and never as a resume hold") {
    var wait = OpeningWait.quiet
    wait.expectTurn()
    let held = wait.isAwaiting && !wait.resumeUnstarted
    wait.turnEnded(eventID: 9)
    return held && !wait.isAwaiting && wait.openingEventID == 9 && !wait.resumeUnstarted
}

check("releasing by hand ends the wait and says so in the event") {
    var wait = OpeningWait.pendingLookup
    wait.resolve(expectsOpening: true)
    wait.release()
    return !wait.isAwaiting && wait.inputReadyDetail["released_by_hand"] as? Bool == true
        && (wait.inputReadyDetail["opening_event_id"] is NSNull)
}

check("a resume that isn't taken holds, and the held row names the reason") {
    var wait = OpeningWait.quiet
    wait.expectTurn()
    wait.resumeNotTaken()
    let detail = wait.inputHeldDetail(outcome: "unconfirmed")
    return wait.isAwaiting && wait.resumeUnstarted
        && OpeningWait.inputHeldEventType == "session:input-held"
        && detail["reason"] as? String == "resume_started_no_turn"
        && detail["submit_outcome"] as? String == "unconfirmed"
}

check("a turn starting lifts the resume hold, and its end names that turn") {
    var wait = OpeningWait.quiet
    wait.expectTurn()
    wait.resumeNotTaken()
    wait.turnStarted()
    let lifted = !wait.resumeUnstarted && wait.isAwaiting
    wait.turnEnded(eventID: 9)
    return lifted && !wait.isAwaiting && wait.openingEventID == 9
        && wait.inputReadyDetail["released_by_hand"] == nil
}

check("taking over a held resume lifts the hold, naming who released the lock, not a hand") {
    var wait = OpeningWait.quiet
    wait.expectTurn()
    wait.resumeNotTaken()
    wait.releaseOnUnlock(by: .user)
    let detail = wait.inputReadyDetail
    return !wait.resumeUnstarted && !wait.isAwaiting
        && detail["released_by"] as? String == "user"
        && detail["released_by_hand"] == nil
        && (detail["opening_event_id"] is NSNull)
}

check("releasing the lock lifts nothing unless the resume is held") {
    var awaiting = OpeningWait.quiet
    awaiting.expectTurn()
    awaiting.releaseOnUnlock(by: .owner)
    var quiet = OpeningWait.quiet
    quiet.releaseOnUnlock(by: .user)
    return awaiting.isAwaiting && awaiting.inputReadyDetail["released_by"] == nil
        && !quiet.isAwaiting && quiet.inputReadyDetail["released_by"] == nil
}

check("a hand release still says so, and names no lock release") {
    var wait = OpeningWait.pendingLookup
    wait.resolve(expectsOpening: true)
    wait.release()
    return wait.inputReadyDetail["released_by_hand"] as? Bool == true
        && wait.inputReadyDetail["released_by"] == nil
}

check("a lock released on a held resume pauses everything waiting, and later driver input") {
    let (a, b, late) = (UUID(), UUID(), UUID())
    var pause = HeldInputPause()
    let paused = pause.lockReleased(resumeHeld: true, waiting: [a, b])
    return paused == [a, b] && pause.isActive && pause.driverQueued(late)
        && pause.pausedIDs == [a, b, late]
}

check("re-locking sends what the release paused and is still paused, and ends the pause") {
    let (a, sentByHand, late, persons) = (UUID(), UUID(), UUID(), UUID())
    var pause = HeldInputPause()
    _ = pause.lockReleased(resumeHeld: true, waiting: [a, sentByHand])
    _ = pause.driverQueued(late)
    let resumed = pause.lockTaken(paused: [persons, a, late])
    return resumed == [a, late] && !pause.isActive && pause.pausedIDs.isEmpty
        && !pause.driverQueued(UUID())
}

check("the pause outlasts a turn the person starts, until the driver locks again") {
    let queued = UUID()
    var wait = OpeningWait.quiet
    wait.expectTurn()
    wait.resumeNotTaken()
    var pause = HeldInputPause()
    _ = pause.lockReleased(resumeHeld: wait.resumeUnstarted, waiting: [queued])
    wait.turnStarted()
    wait.turnEnded(eventID: 12)
    let stillPaused = pause.isActive && pause.driverQueued(UUID())
    return stillPaused && !wait.isAwaiting && wait.openingEventID == 12
        && pause.lockTaken(paused: [queued]) == [queued]
}

check("a lock released or taken with nothing held changes nothing") {
    let waiting = UUID()
    var pause = HeldInputPause()
    let released = pause.lockReleased(resumeHeld: false, waiting: [waiting])
    let queuedPaused = pause.driverQueued(UUID())
    let taken = pause.lockTaken(paused: [waiting])
    return released.isEmpty && !queuedPaused && taken.isEmpty && pause == HeldInputPause()
}

check("a second release before the re-lock pauses nothing more") {
    let (first, second) = (UUID(), UUID())
    var pause = HeldInputPause()
    _ = pause.lockReleased(resumeHeld: true, waiting: [first])
    let again = pause.lockReleased(resumeHeld: true, waiting: [second])
    return again.isEmpty && pause.pausedIDs == [first]
}

check("a resume not taken holds nothing after the first turn ended, or on a quiet launch") {
    var ended = OpeningWait.quiet
    ended.expectTurn()
    ended.turnEnded(eventID: 9)
    ended.resumeNotTaken()
    var quiet = OpeningWait.quiet
    quiet.resumeNotTaken()
    return !ended.resumeUnstarted && !ended.isAwaiting
        && !quiet.resumeUnstarted && !quiet.isAwaiting
}

check("only a running, locked driven session with no turn holds a resume not taken") {
    func holds(
        accepted: Bool = false, turnRunning: Bool = false, driven: Bool = true,
        locked: Bool = true, running: Bool = true
    ) -> Bool {
        OpeningWait.holdsResume(
            accepted: accepted, turnRunning: turnRunning, driven: driven,
            locked: locked, running: running)
    }
    return holds()
        && !holds(locked: false)
        && !holds(driven: false)
        && !holds(driven: false, locked: false)
        && !holds(accepted: true)
        && !holds(turnRunning: true)
        && !holds(running: false)
}

// MARK: - A reset onto a blank screen

let claude = ClaudeCodeHarness()
let lockedWorker = DrivenState.issue(owner: "Atlas lead", at: fixedTime)

/// Looks until one settles it, the screen drawn from look `drawnAt` on.
func settle(
    _ command: String = "/clear", drawnAt: Int = .max, driven: DrivenState? = nil
) -> (Int, ResetGate.Verdict) {
    var gate = ResetGate(command, harness: claude, launch: 3)!
    var looks = 0
    var verdict = ResetGate.Verdict.lookAgain
    while verdict == .lookAgain && looks < 1000 {
        looks += 1
        verdict = gate.look(running: true, launch: 3, drawn: looks >= drawnAt, driven: driven)
    }
    return (looks, verdict)
}

/// A file of this repository's, for what it says and for wiring no smoke target runs.
func repoFile(_ path: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

func sessionMethod(_ name: String) throws -> String {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/Session.swift")
    guard let start = source.range(of: "func \(name)("),
          let end = source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex)
    else { return "" }
    return String(source[start.lowerBound..<end.lowerBound])
}

func inOrder(_ text: String, _ parts: [String]) -> Bool {
    var rest = text[...]
    return parts.allSatisfy { part in
        guard let found = rest.range(of: part) else { return false }
        rest = rest[found.upperBound...]
        return true
    }
}

check("a screen drawn at once is typed into on the first look") {
    settle(drawnAt: 1) == (1, .type) && settle(drawnAt: 1, driven: lockedWorker) == (1, .type)
}

check("a screen drawn late is typed into on that look, the last one included") {
    settle(drawnAt: 7) == (7, .type) && settle(drawnAt: 100) == (100, .type)
}

check("a reset blanks the screen, looks for all of Galactic's wait, then goes out as before") {
    let pump = try sessionMethod("pumpCommands")
    let look = try sessionMethod("lookForRedraw")
    let deliver = try sessionMethod("deliverCommand")
    let session = try repoFile("GalaxyApp/GalaxyApp/Models/Session.swift")
    return inOrder(pump, ["isAwaitingRedraw = true", "trimTerminalBuffer()", "lookForRedraw("])
        && inOrder(look, [
            "$0.isKittyKeyboardActive && $0.hasReceivedOutput && $0.hasVisibleContent",
            "harness.readinessPollInterval", "case .type:", "deliverCommand(",
        ])
        && inOrder(deliver, ["startTurn(", "awaitReset()", "backend.deliverPrompt("])
        && !deliver.contains("trimTerminalBuffer()")
        && session.contains(
            "if hasPendingReadyActions || isAwaitingRedraw { return .awaitingReset }")
}

check("never drawn is given up after the readiness bound's worth of looks, not a clock's") {
    let bound = Int((claude.inputReadinessTimeout / claude.readinessPollInterval).rounded())
    let gate = try repoFile("GalaxyApp/GalaxyApp/Models/ResetGate.swift")
    return bound == 100 && settle().0 == 100 && settle(drawnAt: 101).1 == .hold
        && !gate.contains("Date()")
}

check("giving up types nothing: no text, no submit, no key") {
    let giveUp = try sessionMethod("giveUpReset")
    return !giveUp.isEmpty
        && ["backend", "send", "deliver", "submit"].allSatisfy { !giveUp.contains($0) }
}

check("never drawn in a locked driven session drops the reset") {
    settle(driven: lockedWorker) == (100, .release)
}

check("a dropped reset re-arms auto-clear, finishes its row and frees the queue, no turn") {
    let giveUp = try sessionMethod("giveUpReset")
    return inOrder(giveUp, [
        "if verdict == .release {\n            autoClearArmed = true\n        } else {",
        "awaitReset()", "outcome?(.unverifiable)", "finishCommand()", "inboxConsumer.wake()",
    ])
        && !giveUp.contains("startTurn") && !giveUp.contains("pendingReadyActions")
}

check("input-ready, which the look was blocking, is noted once a reset is given up") {
    let giveUp = try sessionMethod("giveUpReset")
    return inOrder(giveUp, [
        "finishCommand()", "noteInputReadyIfFirst()", "inboxConsumer.wake()",
    ])
}

check("what an earlier reset or resume owed is cancelled as the look begins") {
    let pump = try sessionMethod("pumpCommands")
    return inOrder(pump, [
        "if let gate = ResetGate(", "pendingReadyActions.removeAll()", "lookForRedraw(next, gate)",
    ])
        && !pump.contains("oneShotTurnEndActions")
}

check("never drawn in a released or undriven session holds the reset") {
    var released = lockedWorker
    released.release(by: .user, at: fixedTime.addingTimeInterval(1))
    return settle(driven: released) == (100, .hold) && settle(driven: nil) == (100, .hold)
}

check("a held reset gets its bookkeeping but no turn, with /handoff owed first") {
    let owed = try sessionMethod("awaitReset")
    let giveUp = try sessionMethod("giveUpReset")
    return inOrder(owed, [
        "isReady = false", "resetSentAt = Date()", "pendingReadyActions.removeAll()",
        "oneShotTurnEndActions.removeAll()", "waitForReady", "sendSkill(\"handoff\")",
    ])
        && !owed.contains("startTurn") && !owed.contains("isInTurn")
        && inOrder(giveUp, ["awaitReset()", "HeldReset(command: gate.command, since: resetSentAt)"])
}

check("a held clear's inbox line says what happened and what to do") {
    HeldReset(command: "/clear", since: fixedTime).line(resetSentAt: fixedTime)
        == "/clear hasn't run: Claude Code wasn't at its prompt, so nothing was typed; "
            + "run /clear in the terminal and what's queued goes in after it"
}

check("the held line stops once the session is ready or gone, or the wait is replaced") {
    let held = HeldReset(command: "/clear", since: fixedTime)
    let reason = try repoFile("GalaxyApp/GalaxyApp/Models/Session.swift")
    return held.line(resetSentAt: nil) == nil
        && held.line(resetSentAt: fixedTime.addingTimeInterval(5)) == nil
        && HeldReset(command: "/clear", since: nil).line(resetSentAt: nil) == nil
        && reason.contains("heldReset?.line(resetSentAt: resetSentAt) { return line }")
}

check("another Clear from the menu isn't refused by a held one, and can be typed") {
    let send = try sessionMethod("sendCommand")
    return !send.isEmpty && !send.contains("submitBlockReason") && !send.contains("canSendNow")
        && !send.contains("heldReset") && settle(drawnAt: 1) == (1, .type)
}

check("a reset given up records its command, the reason and what became of the inbox") {
    let gate = ResetGate(" /clear ", harness: claude, launch: 3)!
    let released = gate.failureDetail(.release), held = gate.failureDetail(.hold)
    return ResetGate.failedEventType == "session:reset-failed"
        && released as NSDictionary
            == ["command": "/clear", "reason": "nothing_drawn", "inbox": "released"]
        && held as NSDictionary
            == ["command": "/clear", "reason": "nothing_drawn", "inbox": "held"]
}

check("both ways of giving up record one event and one submit log line") {
    let giveUp = try sessionMethod("giveUpReset")
    return giveUp.components(separatedBy: "TimelineService.record(").count == 2
        && giveUp.components(separatedBy: "SessionSubmit.log(").count == 2
        && giveUp.contains("eventType: ResetGate.failedEventType")
        && giveUp.contains("source: \"galaxy-app/reset\"")
        && giveUp.contains(#"not typed session=\(sessionRef): nothing drawn,"#)
        && giveUp.contains(#"inbox \(verdict == .release ? "released" : "held")"#)
}

check("the timeline registers a reset not typed and labels it") {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/TimelineModels.swift")
    return source.contains("ResetGate.failedEventType:\n        EventRegistration(")
        && source.contains(
            "case ResetGate.failedEventType:\n            return \"Reset Not Typed\"")
}

check("the driven sessions doc describes a reset not typed") {
    let doc = try repoFile("docs/driven-sessions.md")
    return [
        "`session:reset-failed`", "\"nothing_drawn\"", "\"released\" | \"held\"",
        "it types nothing", "`/compact`",
    ].allSatisfy { doc.contains($0) }
}

check("a process exited or relaunched while looking is abandoned, drawn or not") {
    return [true, false].allSatisfy { drawn in
        var exited = ResetGate("/clear", harness: claude, launch: 3)!
        var relaunched = exited
        let looking = exited.look(running: true, launch: 3, drawn: false, driven: nil)
        return looking == .lookAgain
            && exited.look(running: false, launch: 3, drawn: drawn, driven: nil) == .abandon
            && relaunched.look(running: true, launch: 4, drawn: drawn, driven: lockedWorker)
                == .abandon
    }
}

check("an abandoned reset is for the launch it began in, and answers abandoned") {
    let pump = try sessionMethod("pumpCommands")
    let look = try sessionMethod("lookForRedraw")
    return pump.contains("ResetGate(next.command, harness: harness, launch: launchGeneration)")
        && look.contains("launch: launchGeneration")
        && inOrder(look, ["case .abandon:", "finishCommand()", "reset.outcome?(.abandoned)"])
}

check("/compact waits as /clear does, and is the one named") {
    let gate = ResetGate("/compact", harness: claude, launch: 3)!
    return settle("/compact") == (100, .hold)
        && settle("/compact", driven: lockedWorker) == (100, .release)
        && gate.failureDetail(.hold)["command"] as? String == "/compact"
        && HeldReset(command: gate.command, since: fixedTime).line(resetSentAt: fixedTime)?
            .hasPrefix("/compact hasn't run:") == true
        && HeldReset(command: gate.command, since: fixedTime).line(resetSentAt: fixedTime)?
            .contains("run /compact in the terminal") == true
}

check("no other command ever waits") {
    let others = ["/handoff", "/galaxy:resume", "/clear now", "run /compact", "hello", ""]
    let pump = try sessionMethod("pumpCommands")
    return others.allSatisfy { ResetGate($0, harness: claude, launch: 3) == nil }
        && inOrder(pump, [
            "if let gate = ResetGate(", "lookForRedraw(next, gate)\n            return",
            "guard next.verifyAccepted, !isInTurn else {", "findTranscript",
        ])
}

// MARK: - A message typed once
//
// Session isn't compiled here, so its wiring to Galactic is read as text.

check("a send that isn't confirmed from the transcript has no receipt or lookup") {
    let pump = try sessionMethod("pumpCommands")
    let deliver = try sessionMethod("deliverCommand")
    return inOrder(pump, [
        "guard next.verifyAccepted, !isInTurn else {", "deliver(nil)", "return",
        "findTranscript",
    ]) && inOrder(deliver, [
        "let receipt = verifiable\n            ? transcript.map {", ": nil\n",
        "verification: receipt.map {",
    ])
}

check("a turn starting counts for an inbox send only with no transcript to read") {
    let written = FileManager.default.temporaryDirectory
        .appendingPathComponent("turn-start-\(UUID().uuidString).jsonl")
    try Data().write(to: written)
    defer { try? FileManager.default.removeItem(at: written) }
    func counts(inbox: Bool, _ transcript: URL?) -> Bool {
        ClaudeTranscriptFinder.turnStartCounts(inbox: inbox, transcript: transcript)
    }
    // A long folder path or a new session: the path named holds no file.
    let unwritten = written.appendingPathExtension("unwritten")
    return !counts(inbox: true, written)
        && counts(inbox: true, unwritten) && counts(inbox: true, nil)
        && counts(inbox: false, written) && counts(inbox: false, unwritten)
}

check("a send's verification takes a turn starting only where it counts") {
    let verification = try sessionMethod("submitVerification")
    let deliver = try sessionMethod("deliverCommand")
    return verification.contains(
        "\n                turnStartCounts && (self?.isInTurn ?? false) || receipt.hasArrived()\n")
        && inOrder(deliver, [
            "ClaudeTranscriptFinder.turnStartCounts(\n"
                + "            inbox: !entryIDs.isEmpty, transcript: transcript)\n",
            "\n                submitVerification($0, turnStartCounts: turnStartCounts)\n",
        ])
}

check("no send presses submit again while a turn is running") {
    return try sessionMethod("submitVerification").contains(
        "},\n            mayPress: { [weak self] in self?.isInTurn == false }\n        )")
}

// Every send, the inbox's or not: one can end the look for an earlier message.
check("everything typed is told to the receipts") {
    return try sessionMethod("deliverCommand").contains(
        "willType: { [weak self] in\n"
            + "                guard let self else { return }\n"
            + "                self.typedEntryIDs.formUnion(entryIDs)\n"
            + "                self.typedReceipts.typing(\n"
            + "                    command, receipt: receipt, for: entryIDs,\n")
}

check("only a queued message waits out the long watch") {
    return try sessionMethod("deliverCommand").contains(
        "watchRounds: entryIDs.isEmpty ? 1 : AgentInboxConsumer.attemptCeiling,")
}

check("a discard, a turn starting and an idle report look for a late record") {
    let coordinator = try repoFile("GalaxyApp/GalaxyApp/Models/EventCoordinator.swift")
    return inOrder(
        try sessionMethod("discardUnconfirmedInput"),
        ["\n        inboxConsumer.confirmLateArrivals()\n", "inputStalls.discardable("])
        && inOrder(coordinator, [
            "if envelope.event == Self.turnStartEvent {",
            "sessions.first(where: { $0.id == appSessionId })?\n"
                + "                .inboxConsumer.confirmLateArrivals()\n",
            "WatchRelay.relay(",
            // A wake looks too, so the idle report's one does.
            "if envelope.event == \"session.idle\" {",
            "\n                session.inboxConsumer.wake()\n",
        ])
}

check("a session answers for what it typed, and records a confirmation") {
    let typed = try sessionMethod("wasTyped")
    let arrived = try sessionMethod("hasSinceArrived")
    let delivered = try sessionMethod("didDeliver")
    // Each answer is the whole body: a part of it would pass with a "!" lost.
    return typed.hasSuffix("{\n        !typedEntryIDs.isDisjoint(with: unit.entryIDs)")
        && arrived.hasSuffix("{\n        typedReceipts.hasArrived(entryID)")
        && delivered.contains(
            "for input in inputStalls.confirmed(entryIDs) {\n"
                + "            record(input, as: DrivenInputStalls.confirmedEventType, \"confirmed\")\n")
}

check("the driven sessions doc says a message is typed once, and which record counts") {
    let doc = try repoFile("docs/driven-sessions.md")
    return [
        "## A message is typed once", "never types\none again by itself",
        "about 19 seconds in all", "`session.input:confirmed`",
        "**Only a record with the message's text counts.**",
        "the one written when it's taken", "the mark stays",
        "starting doesn't count either", "unless Galaxy has no\ntranscript to read",
    ].allSatisfy { doc.contains($0) }
        && !doc.contains("counts only when one message could own it")
}

// MARK: - A turn shown from the transcript

/// A send that may show its turn, but for what a check changes.
func mayShowTurn(
    _ text: String = "fix the build", confirmed: Bool = true, running: Bool = true,
    inTurn: Bool = false, endsSinceTyped: Int = 0
) -> Bool {
    TranscriptTurn.mayOpen(
        text: text, transcriptConfirmed: confirmed, running: running, inTurn: inTurn,
        endsWhenTyped: 4, endsNow: 4 + endsSinceTyped)
}

check("only the transcript's own confirmation shows a turn") {
    mayShowTurn() && !mayShowTurn(confirmed: false)
}

check("a command shows no turn from the transcript, leading space or not") {
    mayShowTurn("look in /tmp\n/and here")
        && ["/clear", "/compact", "/handoff", "/galaxy:resume", "/handoff the rest", " \n/model"]
            .allSatisfy { !mayShowTurn($0) }
}

check("a session that isn't running shows no turn") {
    mayShowTurn() && !mayShowTurn(running: false)
}

check("a turn already showing isn't opened again") {
    mayShowTurn() && !mayShowTurn(inTurn: true)
}

check("no turn is shown once one has ended since the message was typed") {
    mayShowTurn() && !mayShowTurn(endsSinceTyped: 1) && !mayShowTurn(endsSinceTyped: 2)
}

check("the session asks with its own state, and opens the turn before it answers the sender") {
    return inOrder(try sessionMethod("deliverCommand"), [
        "willType:", "endsWhenTyped = self.turnEndsSeen",
        "if result == .accepted, let receipt",
        "TranscriptTurn.mayOpen(",
        "text: command, transcriptConfirmed: receipt.hasArrived(),",
        "running: self.isRunning && !self.hasExited, inTurn: self.isInTurn,",
        "endsWhenTyped: endsWhenTyped, endsNow: self.turnEndsSeen)",
        "self.startTurn(source: \"transcript\")",
        "outcome?(result)",
    ])
}

check("every turn end is counted, one with no turn showing too") {
    let end = try sessionMethod("endTurn")
    return inOrder(end, ["\n        turnEndsSeen += 1\n", "if !isInTurn {"])
}

check("the hook's later event names a turn opened from the transcript, and starts no second one") {
    var turn = RunningTurn()
    turn.started("before", whileRunning: false)
    turn.started(nil, whileRunning: false)
    let unnamed = turn.id == nil
    turn.started("hook", whileRunning: true)
    let start = try sessionMethod("startTurn")
    return unnamed && turn.id == "hook"
        && inOrder(start, [
            "runningTurn.started(turnID, whileRunning: isInTurn)", "if isInTurn {",
            "\n            return\n", "isInTurn = true", "turnStartTime = Date()",
        ])
}

// Nothing the transcript keeps reaches a late start, so it opens a turn as it always has.
check("the hook's event for a turn already ended is taken as it always was") {
    var turn = RunningTurn()
    turn.started(nil, whileRunning: false)
    turn.started("hook", whileRunning: false)
    let start = try sessionMethod("startTurn")
    return turn.id == "hook" && !turn.outlives("timeline.turn:abandoned", of: "hook")
        && !start.contains("turnEndsSeen") && !start.contains("TranscriptTurn")
}

check("an earlier hook's event leaves the next turn running, and that turn's end closes it") {
    var turn = RunningTurn()
    turn.started(nil, whileRunning: false)
    turn.started("earlier", whileRunning: true)
    return turn.id == "earlier"
        && ["completed", "continued", "failed", "interrupted"].allSatisfy {
            !turn.outlives("timeline.turn:\($0)", of: "next")
        }
}

/// What runs when Escape is pressed in a turn.
func escapeRecorder() throws -> String {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/SessionManager.swift")
    guard let start = source.range(of: "func recordEscapeInterrupt("),
        let end = source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex)
    else { return "" }
    return String(source[start.lowerBound..<end.lowerBound])
}

check("an Esc before the hook has written records nothing") {
    return inOrder(try escapeRecorder(), [
        "guard let captured = readTurnState(for: session)\n        else { return }\n",
        "TimelineService.record(",
    ])
}

// Galaxy can't see Claude Code's menus, so an Esc alone is no proof a turn stopped.
check("before the hook has written, an Esc that only closes a menu can't end a running turn") {
    let recorder = try escapeRecorder()
    let pane = try repoFile("GalaxyApp/GalaxyApp/Views/SessionPaneView.swift")
    return !recorder.isEmpty && !recorder.contains("endTurn(") && !pane.contains("endTurn(")
        && pane.contains("SessionManager.shared.recordEscapeInterrupt(for: session)")
}

check("the driven sessions doc says when a turn reads as started") {
    let doc = try repoFile("docs/driven-sessions.md")
    guard let start = doc.range(of: "## Two sockets"),
        let end = doc.range(of: "\n## ", range: start.upperBound..<doc.endIndex)
    else { return false }
    let section = doc[start.upperBound..<end.lowerBound]
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return [
        "**A turn can read as started before `turn:initiated` is heard.**",
        "`in_turn` also turns true once the transcript shows that a message Galaxy typed was taken",
        "A message starting with `/` waits for the hook, as does one a turn has ended since.",
    ].allSatisfy { section.contains($0) }
}

// MARK: - Reads from a snapshot

func liveFacts(
    _ id: UUID = UUID(), name: String = "Worker", owner: String? = "Atlas lead",
    ledgerSessionId: Int64? = 901, waitingOn: [WaitingTask] = [], locked: Bool = true,
    persona: String? = "builder", running: Bool = true, inTurn: Bool = true, runningAgents: Int = 2,
    ledgerCwd: String? = "/work/atlas/api", ledgerGitBranch: String? = "fix/build",
    turnStartedAt: Date? = fixedTime
) -> LiveSessionFacts {
    var driven = owner.map { DrivenState.issue(owner: $0, at: fixedTime) }
    driven?.release(by: .user, at: fixedTime.addingTimeInterval(60))
    if locked { driven?.lock(at: fixedTime.addingTimeInterval(120)) }
    return LiveSessionFacts(
        id: id, name: name, driven: driven, directory: "/work/atlas", persona: persona,
        ledgerSessionId: ledgerSessionId, claudeSessionId: "c1a0de", contextPercentage: 41.5,
        running: running, inTurn: inTurn, runningAgents: runningAgents,
        waitingAgents: waitingOn.isEmpty ? 0 : 1, waitingOn: waitingOn, inboxDepth: 3,
        ledgerCwd: ledgerCwd, ledgerGitBranch: ledgerGitBranch, turnStartedAt: turnStartedAt)
}

func dismissedFacts(
    _ id: UUID = UUID(), givenName: String? = nil, suggestedName: String? = nil,
    owner: String? = "Atlas lead"
) -> DismissedSessionFacts {
    DismissedSessionFacts(
        id: id, givenName: givenName, suggestedName: suggestedName, sessionRef: "galaxy-7",
        driven: owner.map { DrivenState.issue(owner: $0, at: fixedTime) }, directory: "/work/old",
        persona: nil, ledgerSessionId: nil, claudeSessionId: "0ld", contextPercentage: nil,
        inboxDepth: nil)
}

/// The reply as the CLI reads it.
func wire(_ reply: DrivenReply) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: DrivenReplyCoding.encode(reply))) as? [String: Any]
}

func sameJSON(_ actual: Any?, _ expected: String) -> Bool {
    guard let actual = actual as? [String: Any],
        let expected = (try? JSONSerialization.jsonObject(with: Data(expected.utf8))) as? [String: Any]
    else { return false }
    return NSDictionary(dictionary: actual).isEqual(to: expected)
}

let liveID = UUID(uuidString: "6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9")!
let launched = WaitingTask(
    agentId: "a0cd", taskId: "b1", description: "make check", launchedAt: fixedTime.addingTimeInterval(-840))

check("status reports an open session with exactly today's keys and values") {
    let snapshot = SessionsSnapshot(live: [liveFacts(liveID, waitingOn: [launched])], dismissed: [], sidebar: [])
    let reply = wire(DrivenReads.status(id: liveID.uuidString, in: snapshot, now: fixedTime))
    return reply?["ok"] as? Bool == true
        && sameJSON(reply?["session"], #"""
            {"id":"6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9","name":"Worker","owner":"Atlas lead",
             "locked":true,"last_locked_at":"2027-01-15T08:02:00Z",
             "last_released_at":"2027-01-15T08:01:00Z","last_released_by":"user",
             "directory":"/work/atlas","persona":"builder","ledger_session_id":901,
             "claude_session_id":"c1a0de","context_percentage":41.5,"running":true,"in_turn":true,
             "running_agents":2,"waiting_agents":1,
             "waiting_on":[{"agent":"a0cd","task":"make check","age_s":840}],
             "inbox_depth":3,"dismissed":false}
            """#)
}

check("status reports a dismissed session with exactly today's keys and values") {
    let id = UUID(uuidString: "0A1B2C3D-4E5F-4061-8728-394A5B6C7D8E")!
    let snapshot = SessionsSnapshot(
        live: [], dismissed: [dismissedFacts(id, givenName: "", suggestedName: "Fix the build")],
        sidebar: [])
    let reply = wire(DrivenReads.status(id: id.uuidString, in: snapshot, now: fixedTime))
    return sameJSON(reply?["session"], #"""
        {"id":"0A1B2C3D-4E5F-4061-8728-394A5B6C7D8E","name":"Fix the build","owner":"Atlas lead",
         "locked":true,"last_locked_at":"2027-01-15T08:00:00Z","last_released_at":null,
         "last_released_by":null,"directory":"/work/old","persona":null,"ledger_session_id":null,
         "claude_session_id":"0ld","context_percentage":null,"running":false,"in_turn":false,
         "running_agents":0,"waiting_agents":0,"waiting_on":[],"inbox_depth":0,"dismissed":true}
        """#)
}

check("a dismissed session is named by its given name, then its suggested one, then its ref") {
    func name(_ facts: DismissedSessionFacts) -> String? {
        let snapshot = SessionsSnapshot(live: [], dismissed: [facts], sidebar: [])
        return (wire(DrivenReads.status(id: facts.id.uuidString, in: snapshot, now: fixedTime))?["session"]
            as? [String: Any])?["name"] as? String
    }
    return name(dismissedFacts(givenName: "Mine", suggestedName: "Suggested")) == "Mine"
        && name(dismissedFacts(givenName: nil, suggestedName: "Suggested")) == "Suggested"
        && name(dismissedFacts()) == "galaxy-7"
}

check("status finds a session whatever the id's case, and refuses one not driven or not there") {
    let undriven = liveFacts(owner: nil), gone = dismissedFacts(owner: nil)
    let snapshot = SessionsSnapshot(live: [liveFacts(liveID), undriven], dismissed: [gone], sidebar: [])
    func error(_ id: String) -> String? {
        wire(DrivenReads.status(id: id, in: snapshot, now: fixedTime))?["error"] as? String
    }
    let found = wire(DrivenReads.status(id: liveID.uuidString.lowercased(), in: snapshot, now: fixedTime))
    return found?["ok"] as? Bool == true
        && error(undriven.id.uuidString) == "session is not drivable"
        && error(gone.id.uuidString) == "session is not drivable"
        && error("nope") == "no such session: nope"
}

check("a session's waiting work is aged when the read is answered, not when it was copied") {
    let snapshot = SessionsSnapshot(live: [liveFacts(liveID, waitingOn: [launched])], dismissed: [], sidebar: [])
    func age(at now: Date) -> Int? {
        let session = wire(DrivenReads.status(id: liveID.uuidString, in: snapshot, now: now))?["session"]
        return ((session as? [String: Any])?["waiting_on"] as? [[String: Any]])?.first?["age_s"] as? Int
    }
    return age(at: fixedTime) == 840 && age(at: fixedTime.addingTimeInterval(60)) == 900
}

check("list keeps driven sessions, by owner when asked, and dismissed ones only when asked") {
    let mine = liveFacts(name: "Mine"), theirs = liveFacts(name: "Theirs", owner: "Other lead")
    let undriven = liveFacts(name: "The user's", owner: nil)
    let old = dismissedFacts(givenName: "Old"), oldTheirs = dismissedFacts(givenName: "Old theirs", owner: "Other lead")
    let snapshot = SessionsSnapshot(
        live: [mine, undriven, theirs], dismissed: [old, oldTheirs, dismissedFacts(owner: nil)], sidebar: [])
    func names(_ owner: String?, _ includeDismissed: Bool) -> [String] {
        let reply = wire(DrivenReads.list(owner: owner, includeDismissed: includeDismissed, in: snapshot, now: fixedTime))
        return (reply?["sessions"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }
    return names(nil, false) == ["Mine", "Theirs"]
        && names("Atlas lead", false) == ["Mine"]
        && names(nil, true) == ["Mine", "Theirs", "Old", "Old theirs"]
        && names("Other lead", true) == ["Theirs", "Old theirs"]
}

check("whoami reports the nearest open session, driven or not, from a snapshot") {
    let near = liveFacts(name: "Near", owner: nil, ledgerSessionId: 901)
    let far = liveFacts(name: "Far", ledgerSessionId: 830)
    let snapshot = SessionsSnapshot(live: [far, near], dismissed: [], sidebar: [])
    let reply = wire(DrivenReads.whoami(ledgerSessionIds: [901, 830] as [Any], in: snapshot, now: fixedTime))
    return (reply?["session"] as? [String: Any])?["name"] as? String == "Near"
        && wire(DrivenReads.whoami(ledgerSessionIds: [42] as [Any], in: snapshot, now: fixedTime))?["error"]
            as? String == "not running inside one of Galaxy's open sessions"
        && wire(DrivenReads.whoami(ledgerSessionIds: nil, in: snapshot, now: fixedTime))?["error"]
            as? String == "whoami needs the caller's ledger sessions"
}

check("the reads are exactly status, list, whoami and the sidebar's layout, and nothing that changes") {
    let snapshot = SessionsSnapshot(
        live: [liveFacts(liveID)], dismissed: [], sidebar: [.session(liveID, name: "Worker", owner: "Atlas lead")])
    let layout = wire(DrivenReads.answer(event: "sidebar.layout", detail: [:], in: snapshot, now: fixedTime)!)
    return DrivenReads.events == ["session.status", "session.list", "session.whoami", "sidebar.layout"]
        && DrivenReads.events.isSubset(of: DrivenReplyCoding.requests)
        && (layout?["items"] as? [[String: Any]])?.first?["id"] as? String == liveID.uuidString
        && DrivenReads.answer(event: "session.lock", detail: [:], in: snapshot, now: fixedTime) == nil
}

check("a session leaving the sidebar reads as dismissed to a watcher until the next copy") {
    let store = SessionsSnapshotStore()
    let open = SessionsSnapshot(live: [liveFacts(liveID)], dismissed: [], sidebar: [])
    store.publish(open)
    let before = store.isOpen(liveID) && !store.isDismissed(liveID)
    store.noteClosing(liveID)
    let closing = !store.isOpen(liveID) && store.isDismissed(liveID)
    // A copy made after the session left is believed, so a restore reads open.
    store.publish(open)
    return before && closing && store.isOpen(liveID) && !store.isDismissed(liveID)
}

// MARK: - The layout's sessions

/// A copy with one row for each session, below `above`.
func layoutCopy(_ sessions: [LiveSessionFacts], above: [SidebarEntry] = []) -> SessionsSnapshot {
    let rows = above + sessions.map {
        SidebarEntry.session($0.id, name: $0.name, owner: $0.driven?.owner, token: $0.driven?.token)
    }
    return SessionsSnapshot(live: sessions, dismissed: [], sidebar: rows)
}

/// The layout's answer over that copy.
func layoutReply(
    _ sessions: [LiveSessionFacts], above: [SidebarEntry] = [], now: Date = fixedTime
) -> DrivenReply {
    DrivenReads.answer(
        event: "sidebar.layout", detail: [:], in: layoutCopy(sessions, above: above), now: now)!
}

func layoutItems(_ reply: DrivenReply) -> [[String: Any]] {
    wire(reply)?["items"] as? [[String: Any]] ?? []
}

/// A session just opened: running, with nothing heard from the ledger.
func newFacts(_ id: UUID = UUID()) -> LiveSessionFacts {
    liveFacts(
        id, owner: nil, ledgerSessionId: nil, persona: nil, inTurn: false, runningAgents: 0,
        ledgerCwd: nil, ledgerGitBranch: nil, turnStartedAt: nil)
}

let fixesMarker = SidebarEntry.marker(
    UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, name: "Fixes", emoji: "🔧",
    createdBy: "Atlas lead", tokenDigest: MarkerToken.digest(of: "m1-token"))

check("the layout gives a driven session in a turn everything its row is drawn from") {
    let facts = liveFacts(liveID, waitingOn: [launched], runningAgents: 3)
    return sameJSON(layoutItems(layoutReply([facts], above: [fixesMarker])).last, #"""
        {"kind":"session","id":"6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9","name":"Worker",
         "owner":"Atlas lead","marker_id":"11111111-2222-4333-8444-555555555555","yours":false,
         "running":true,"in_turn":true,"running_agents":3,"waiting_agents":1,"locked":true,
         "persona":"builder","cwd":"/work/atlas/api","git_branch":"fix/build",
         "ledger_session_id":901,"turn_started_at":"2027-01-15T08:00:00Z"}
        """#)
}

check("a session opened by hand, running and in a turn, reads the same, with locked null") {
    return sameJSON(layoutItems(layoutReply([liveFacts(liveID, owner: nil)])).first, #"""
        {"kind":"session","id":"6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9","name":"Worker",
         "owner":null,"marker_id":null,"yours":false,
         "running":true,"in_turn":true,"running_agents":2,"waiting_agents":0,"locked":null,
         "persona":"builder","cwd":"/work/atlas/api","git_branch":"fix/build",
         "ledger_session_id":901,"turn_started_at":"2027-01-15T08:00:00Z"}
        """#)
}

check("a stopped session keeps its folder and branch, runs nothing and has no turn") {
    let facts = liveFacts(
        liveID, locked: false, running: false, inTurn: false, runningAgents: 0, turnStartedAt: nil)
    return sameJSON(layoutItems(layoutReply([facts])).first, #"""
        {"kind":"session","id":"6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9","name":"Worker",
         "owner":"Atlas lead","marker_id":null,"yours":false,
         "running":false,"in_turn":false,"running_agents":0,"waiting_agents":0,"locked":false,
         "persona":"builder","cwd":"/work/atlas/api","git_branch":"fix/build",
         "ledger_session_id":901,"turn_started_at":null}
        """#)
}

check("a session with nothing known yet is in the folder it started in, the rest null") {
    return sameJSON(layoutItems(layoutReply([newFacts(liveID)])).first, #"""
        {"kind":"session","id":"6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9","name":"Worker",
         "owner":null,"marker_id":null,"yours":false,
         "running":true,"in_turn":false,"running_agents":0,"waiting_agents":0,"locked":null,
         "persona":null,"cwd":"/work/atlas","git_branch":null,
         "ledger_session_id":null,"turn_started_at":null}
        """#)
}

check("an empty branch reads as none") {
    layoutItems(layoutReply([liveFacts(ledgerGitBranch: "")])).first?["git_branch"] is NSNull
}

check("a detached checkout reads as HEAD, as the row shows it, not the ledger's commit") {
    layoutItems(layoutReply([liveFacts(ledgerGitBranch: ":1a2b3c4")])).first?["git_branch"] as? String
        == "HEAD"
}

check("the layout says of a driven session what status says") {
    let facts = liveFacts(liveID, waitingOn: [launched], runningAgents: 3)
    let snapshot = SessionsSnapshot(live: [facts], dismissed: [], sidebar: [])
    let status = wire(DrivenReads.status(id: liveID.uuidString, in: snapshot, now: fixedTime))?["session"]
        as? [String: Any]
    let item = layoutItems(layoutReply([facts])).first
    let shared = [
        "running", "in_turn", "running_agents", "waiting_agents", "locked", "persona",
        "ledger_session_id",
    ]
    return shared.allSatisfy { key in
        guard let told = status?[key] as? NSObject else { return false }
        return item?[key] as? NSObject == told
    }
}

check("each kind of layout item carries exactly these keys, so a new one is added on purpose") {
    let items = layoutItems(layoutReply(
        [liveFacts(waitingOn: [launched]), liveFacts(owner: nil), newFacts()], above: [fixesMarker]))
    let session: Set<String> = [
        "kind", "id", "name", "owner", "marker_id", "yours",
        "running", "in_turn", "running_agents", "waiting_agents", "locked", "persona", "cwd",
        "git_branch", "ledger_session_id", "turn_started_at",
    ]
    return items.count == 4
        && Set(items[0].keys) == ["kind", "id", "name", "emoji", "created_by", "yours"]
        && items.dropFirst().allSatisfy { Set($0.keys) == session }
}

check("no token, and no digest of one, is anywhere in the layout's answer") {
    let facts = liveFacts(liveID)
    let token = facts.driven!.token
    let reply = layoutReply([facts], above: [fixesMarker])
    let text = String(decoding: DrivenReplyCoding.encode(reply), as: UTF8.self)
    let secrets = [token, MarkerToken.digest(of: token), "m1-token", MarkerToken.digest(of: "m1-token")]
    return text.contains(liveID.uuidString) && text.contains(fixesMarker.id.uuidString)
        && secrets.allSatisfy { !text.contains($0) }
}

check("time passing alone changes nothing in the layout") {
    let facts = liveFacts(liveID, waitingOn: [launched])
    let first = wire(layoutReply([facts], now: fixedTime))
    let later = wire(layoutReply([facts], now: fixedTime.addingTimeInterval(3600)))
    guard let first, let later else { return false }
    return NSDictionary(dictionary: first).isEqual(to: later)
}

check("the copy takes the folder, branch and turn's start from the session itself") {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/SessionsSnapshotter.swift")
    return [
        "ledgerCwd: session.ledgerCwd,", "ledgerGitBranch: session.ledgerGitBranch,",
        "turnStartedAt: session.turnStartTime)",
    ].allSatisfy { source.contains($0) }
        && !source.contains("StatusLineService.shared")
}

check("the layout looks each session up in a table made once, not by a search per row") {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/Sidebar/SidebarPlanner.swift")
    guard let start = source.range(of: "static func layout("),
        let end = source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex)
    else { return false }
    let body = String(source[start.lowerBound..<end.lowerBound])
    return inOrder(body, ["Dictionary(", "snapshot.live.map", "rows.enumerated().map", "live[entry.id]"])
        && !body.contains("snapshot.open(") && !body.contains("live.first")
}

check("the driven sessions doc says what the layout gives for each session") {
    let doc = try repoFile("docs/driven-sessions.md")
    guard let start = doc.range(of: "## Arranging the sidebar"),
        let end = doc.range(of: "\n## ", range: start.upperBound..<doc.endIndex)
    else { return false }
    let section = doc[start.upperBound..<end.lowerBound]
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return [
        "`running`", "`in_turn`", "`running_agents`", "`waiting_agents`", "`locked`", "`persona`",
        "`cwd`", "`git_branch`", "`ledger_session_id`", "`turn_started_at`",
        "`locked` is null for a session never driven",
        "`turn_started_at` is null outside a turn",
        "`persona`, `git_branch` and `ledger_session_id` are null when there is none",
        "`git_branch` is the one the session's status line last reported, so it can trail the row",
    ].allSatisfy { section.contains($0) }
}

// MARK: - Watching the layout

/// Whether each copy in turn changed the layout, starting from none.
func layoutChanged(_ copies: [SessionsSnapshot]) -> [Bool] {
    var changes = LayoutChanges()
    return copies.map { changes.note($0) }
}

check("the first copy after launch is no change, and nor is one that answers the same") {
    let copy = layoutCopy([liveFacts(liveID)])
    return layoutChanged([copy, copy, copy]) == [false, false, false]
        && layoutChanged([.empty, copy]) == [false, true]
}

check("anything the layout answers counts once: names, rows, markers and order") {
    let first = liveFacts(liveID), second = liveFacts(name: "Other")
    let base = layoutCopy([first, second], above: [fixesMarker])
    let others = [
        layoutCopy([liveFacts(liveID, name: "Renamed"), second], above: [fixesMarker]),
        layoutCopy([liveFacts(liveID, inTurn: false), second], above: [fixesMarker]),
        layoutCopy([liveFacts(liveID, locked: false), second], above: [fixesMarker]),
        layoutCopy([liveFacts(liveID, ledgerGitBranch: "main"), second], above: [fixesMarker]),
        layoutCopy([second, first], above: [fixesMarker]),
        layoutCopy([first, second]),
    ]
    return others.allSatisfy {
        layoutChanged([base, $0, $0, base]) == [false, true, false, true]
    }
}

check("what the layout doesn't say is no change: a dismissed session, which work waits") {
    let other = WaitingTask(
        agentId: "a2", taskId: "b2", description: "another wait", launchedAt: fixedTime)
    let base = layoutCopy([liveFacts(liveID, waitingOn: [launched])])
    var changed = layoutCopy([liveFacts(liveID, waitingOn: [other])])
    changed.sidebar = base.sidebar
    changed.dismissed = [dismissedFacts()]
    return layoutChanged([base, changed]) == [false, false]
}

check("the whole answer is compared, asked by nobody, so a field added to it counts") {
    let source = try repoFile("GalaxyApp/GalaxyApp/Models/Driven/SessionsSnapshot.swift")
    return source.contains("SidebarPlanner.layout(snapshot, as: nil) as NSDictionary")
}

check("a layout change is told only once the store holds it") {
    let store = SessionsSnapshotStore()
    var held: [String] = []
    store.onLayoutChange = { held.append(store.current.sidebar.first?.name ?? "") }
    store.publish(layoutCopy([liveFacts(liveID)]))
    store.publish(layoutCopy([liveFacts(liveID)]))
    store.publish(layoutCopy([liveFacts(liveID, name: "Renamed")]))
    return held == ["Renamed"]
}

check("the app hands each change to the watch socket, and a turn's copy is a full one") {
    let coordinator = try repoFile("GalaxyApp/GalaxyApp/Models/EventCoordinator.swift")
    let snapshotter = try repoFile("GalaxyApp/GalaxyApp/Models/SessionsSnapshotter.swift")
    return inOrder(coordinator, [
        "SessionsSnapshotStore.shared.onLayoutChange = {", "watchListener.publishLayoutChange(",
    ])
        && inOrder(coordinator, ["WatchRelay.relay(", "copy: { SessionsSnapshotter.shared.rebuild() },"])
        && snapshotter.contains("SessionsSnapshotStore.shared.publish(snapshot)")
}

check("comparing 25 rows, each in a turn with work waiting, finds no change") {
    let copy = layoutCopy((1...25).map { liveFacts(name: "Worker \($0)", waitingOn: [launched]) })
    var changes = LayoutChanges()
    _ = changes.note(copy)
    let rounds = 1000
    let start = DispatchTime.now().uptimeNanoseconds
    let unchanged = (0..<rounds).allSatisfy { _ in !changes.note(copy) }
    let each = Double(DispatchTime.now().uptimeNanoseconds - start) / Double(rounds) / 1_000_000
    print("      one comparison of 25 rows: \(String(format: "%.3f", each)) ms")
    return unchanged
}

check("the driven sessions doc says how to watch the layout") {
    let doc = try repoFile("docs/driven-sessions.md")
    guard let start = doc.range(of: "## Two sockets"),
        let end = doc.range(of: "\n## ", range: start.upperBound..<doc.endIndex)
    else { return false }
    let section = doc[start.upperBound..<end.lowerBound]
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return [
        "`galaxy session watch layout`", "`layout:changed`", "`layout:connected`",
        "`layout:disconnected`", "read the layout on `layout:connected` and `layout:changed`",
        "`wait layout`",
        "`wait layout` sees only changes made while it's connected; to miss none, use `watch layout`",
    ].allSatisfy { section.contains($0) }
}

// MARK: - New-session links

/// A scratch folder holding one session's file, as the `galaxy` command leaves it.
struct LinkFixture {
    static let token = "0123456789abcdef0123456789abcdef"
    static let session = #"{"path":"/work/a&b=c d","persona":"builder","vibe":true,"resume":"abc-123"}"#
    static let request = NewSessionLink.Request(
        path: "/work/a&b=c d", persona: "builder", vibe: true, resume: "abc-123")

    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("lock-smoke-link-\(UUID().uuidString)/link-tokens")

    init(_ contents: String = LinkFixture.session) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(contents, as: Self.token)
    }

    func write(_ contents: String, as name: String) throws {
        try Data(contents.utf8).write(to: folder.appendingPathComponent(name))
    }

    func holds(_ name: String = LinkFixture.token) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
    }

    /// A link whose own values differ from the file's.
    func link(_ token: String? = LinkFixture.token) -> URL {
        var link = "galaxy://new-session?path=/link/folder&persona=link-persona&vibe=true&resume=link-resume"
        if let token {
            link += "&token=\(token.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)"
        }
        return URL(string: link)!
    }

    func take(_ token: String? = LinkFixture.token) -> NewSessionLink.Outcome {
        NewSessionLink.take(link(token), from: folder)
    }

    func remove() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
}

let notHex = NewSessionLink.Outcome.refused("the token is not 32 hex characters")

check("the file's session is what starts, whatever the link's own values say") {
    let full = try LinkFixture()
    let plain = try LinkFixture(#"{"path":"/work/b","persona":null,"vibe":false,"resume":null}"#)
    defer { full.remove(); plain.remove() }
    return full.take() == .start(LinkFixture.request)
        && plain.take() == .start(.init(path: "/work/b", persona: nil, vibe: false, resume: nil))
}

check("the same token a second time starts nothing") {
    let fixture = try LinkFixture()
    defer { fixture.remove() }
    let first = fixture.take()
    return first == .start(LinkFixture.request) && !fixture.holds()
        && fixture.take() == .refused("no file for its token")
}

check("a new-session link with no token starts nothing") {
    let fixture = try LinkFixture()
    defer { fixture.remove() }
    return fixture.take(nil) == .refused("no token") && fixture.holds()
}

check("a token that isn't 32 hex characters starts nothing, with a file by its name") {
    let fixture = try LinkFixture()
    defer { fixture.remove() }
    let thirtyOne = String(repeating: "a", count: 31)
    let names = [thirtyOne, thirtyOne + "aa", thirtyOne + "g", thirtyOne + "Ａ"]
    for name in names { try fixture.write(LinkFixture.session, as: name) }
    return names.allSatisfy { fixture.take($0) == notHex && fixture.holds($0) }
        && fixture.take("") == notHex
}

check("a token with a path in it starts nothing") {
    let fixture = try LinkFixture()
    defer { fixture.remove() }
    // 32 characters, so only the hex check stands between it and the file.
    let outside = String(repeating: "a", count: 29)
    try fixture.write(LinkFixture.session, as: "../" + outside)
    return fixture.take("../" + outside) == notHex && fixture.holds("../" + outside)
}

check("a broken file starts nothing, and is removed") {
    try ["", "{", #"{"vibe":false}"#, #"{"path":"/work/a","vibe":"yes"}"#].allSatisfy { contents in
        let fixture = try LinkFixture(contents)
        defer { fixture.remove() }
        return fixture.take() == .refused("its file can't be read") && !fixture.holds()
    }
}

check("a file that can't be deleted starts nothing") {
    let fixture = try LinkFixture()
    func setMode(_ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: fixture.folder.path)
    }
    try setMode(0o500)
    defer {
        try? setMode(0o700)
        fixture.remove()
    }
    return fixture.take() == .refused("its file can't be deleted") && fixture.holds()
}

check("there is no time limit: a file a day old still starts its session") {
    let fixture = try LinkFixture()
    defer { fixture.remove() }
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -86_400)],
        ofItemAtPath: fixture.folder.appendingPathComponent(LinkFixture.token).path)
    return fixture.take() == .start(LinkFixture.request)
}

check("the app looks for the file in the home folder, where the command leaves it") {
    GalaxyPaths.linkTokensDir.path == NSHomeDirectory() + "/.claude/galaxy/link-tokens"
}

check("the app starts a new session only from what was taken, never from the link") {
    let app = try repoFile("GalaxyApp/GalaxyApp/GalaxyApp.swift")
    return inOrder(app, [
        "case NewSessionLink.host:\n            openNewSession(url)\n",
        "private func openNewSession(",
        "switch NewSessionLink.take(url, from: GalaxyPaths.linkTokensDir) {",
        "case .refused(let reason):", "case .start(let request):",
        "workingDirectory: request.path", "personaName: request.persona",
        "isVibe: request.vibe", "resumeSessionId: request.resume",
    ])
        && app.components(separatedBy: "createSession(").count == 2
        && !app.contains("queryItems")
}

check("a galaxy://session link is logged whole and opens its session") {
    let url = URL(string: "galaxy://session?id=6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    let app = try repoFile("GalaxyApp/GalaxyApp/GalaxyApp.swift")
    return NewSessionLink.arrival(of: url)
        == "received galaxy://session?id=6F9619FF-8B86-D011-B42D-00C04FC964FF"
        && app.contains("case SessionLink.host:\n            openLinkedSession(url)\n")
}

check("what is logged of a refused link holds no token and none of its text") {
    let broken = try LinkFixture("file-text")
    defer { broken.remove() }
    let token = LinkFixture.token
    let attempts: [(url: URL, outcome: NewSessionLink.Outcome)] = [
        (broken.link(), broken.take()),
        (broken.link(), broken.take()),
        (broken.link(nil), broken.take(nil)),
        (broken.link("secret-token"), broken.take("secret-token")),
    ]
    let logged = attempts.flatMap { attempt -> [String] in
        guard case .refused(let reason) = attempt.outcome else { return [token] }
        return [NewSessionLink.arrival(of: attempt.url), reason]
    } + [NewSessionLink.arrival(of: URL(string: "galaxy://other?token=\(token)")!)]
    let app = try repoFile("GalaxyApp/GalaxyApp/GalaxyApp.swift")
    return logged.first == "received a link, action new-session"
        && logged.allSatisfy { line in
            [token, "link/", "/link", "link-persona", "link-resume", "secret", "file-text", "?"]
                .allSatisfy { !line.contains($0) }
        }
        && app.contains("GalaxyLog.url(NewSessionLink.arrival(of: url))")
        && app.contains(#"GalaxyLog.url("new-session link ignored: \(reason)")"#)
        && !app.contains("url.absoluteString")
        && !app.contains(#"\(url)"#)
}

// MARK: - Result

// MARK: - Opening a file in another app

check("a file an app can open is opened, from the first path that exists") {
    ExternalOpen.decide(paths: ["source", "stored"], exists: { _ in true }, hasApp: { _ in true })
        == .open("source")
        && ExternalOpen.decide(
            paths: ["source", "stored"], exists: { $0 == "stored" }, hasApp: { _ in true })
            == .open("stored")
}

check("a file no app can open is tried once, not again as its copy") {
    var asked: [String] = []
    let choice = ExternalOpen.decide(
        paths: ["source", "stored"], exists: { _ in true },
        hasApp: {
            asked.append($0)
            return false
        })
    return choice == .noApp("source") && asked == ["source"]
}

check("a file that's gone is neither opened nor blamed on having no app") {
    ExternalOpen.decide(paths: ["source"], exists: { _ in false }, hasApp: { _ in false })
        == .missing
        && ExternalOpen.decide(paths: [], exists: { _ in true }, hasApp: { _ in true }) == .missing
}

// MARK: - Details written to galaxy-timeline

/// A program standing in for galaxy-timeline, in a folder of its own.
struct StandInTimeline {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("lock-smoke-timeline-\(UUID().uuidString)")
    var path: String { folder.appendingPathComponent("galaxy-timeline").path }

    init(_ body: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "#!/bin/dash\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        TimelineService.binaryPath = path
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// Launches as Galaxy does, and returns once the write is over and the program
/// has ended. The time limit only turns an `onExit` that never runs into a FAIL.
func launchTimeline(input: Data) -> Bool {
    let writes = DispatchQueue(label: "lock-smoke.timeline-stdin")
    TimelineService.stdinQueue = writes
    let exited = DispatchSemaphore(value: 0)
    TimelineService.launchFireAndForget(args: [], stdinData: input, onExit: { exited.signal() })
    writes.sync {}
    return exited.wait(timeout: .now() + 60) == .success
}

// More than a pipe holds: the write can't finish unless the program reads it or ends.
let largeDetail = Data((0..<1 << 20).map { UInt8(truncatingIfNeeded: $0) })

check("a timeline program that quits without reading its input doesn't end the app") {
    // An ignored SIGPIPE is inherited from whatever ran this, and would hide the fault.
    signal(SIGPIPE, SIG_DFL)
    // Dying here would take the results print() still holds with it.
    fflush(stdout)
    let program = try StandInTimeline(#": >"$0.ran""#)
    defer { program.remove() }
    return launchTimeline(input: largeDetail)
        && FileManager.default.fileExists(atPath: program.path + ".ran")
}

check("a living timeline program gets every byte of a text larger than a pipe holds") {
    let program = try StandInTimeline(#"exec /bin/cat >"$0.got""#)
    defer { program.remove() }
    return launchTimeline(input: largeDetail)
        && FileManager.default.contents(atPath: program.path + ".got") == largeDetail
}

check("a timeline program that can't be started still runs onExit") {
    TimelineService.binaryPath = "/nonexistent/galaxy-timeline"
    return launchTimeline(input: largeDetail)
}

finishSmoke()
