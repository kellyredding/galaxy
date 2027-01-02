import Foundation

// Sandboxed smoke check for galaxy.sock's request routing: a real
// SocketListener on a /tmp socket, wired as the app wires it, answering
// requests while this process's main thread is blocked. The log goes to a sink
// here, never galaxy.log. Run via `make smoke`. Exits non-zero if any check
// fails.

// MARK: - Fixtures

final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }
}

/// When the listener's queue first decoded each event.
final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [String: TimeInterval] = [:]

    func note(_ event: String) {
        lock.lock(); defer { lock.unlock() }
        if times[event] == nil { times[event] = StallClock.now() }
    }

    func at(_ event: String) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return times[event]
    }
}

/// Which envelopes the listener read, by `ref`, and how many times each.
final class Reads: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var pads: [String: Int] = [:]

    func note(_ envelope: EventEnvelope) {
        guard let ref = envelope.ref else { return }
        lock.lock(); defer { lock.unlock() }
        counts[ref, default: 0] += 1
        if let pad = envelope.detailData?["pad"]?.value as? String { pads[ref] = pad.count }
    }

    func distinct(_ prefix: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts.keys.filter { $0.hasPrefix(prefix) }.count
    }

    func times(_ ref: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[ref] ?? 0
    }

    func pad(_ ref: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return pads[ref]
    }
}

func waitFor(_ seconds: TimeInterval, _ done: () -> Bool) -> Bool {
    let deadline = StallClock.now() + seconds
    while !done() {
        guard StallClock.now() < deadline else { return false }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return true
}

func connectUnix(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in bytes.enumerated() where index < buffer.count - 1 { buffer[index] = byte }
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        return nil
    }
    return fd
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written > 0 else { return false }
        offset += written
    }
    return true
}

/// How a hook publisher leaves after writing its line: at once; after
/// polling 100 ms for a reply, as publishers did before they half-closed; or
/// half-closing and waiting up to 30 s for Galaxy's close.
enum HangUp { case atOnce, afterPoll, afterGalaxyCloses }

/// False when the line wasn't written, or Galaxy's close never came.
@discardableResult
func publish(_ path: String, _ line: String, _ hangUp: HangUp) -> Bool {
    guard let fd = connectUnix(path) else { return false }
    defer { close(fd) }
    guard writeAll(fd, Array((line + "\n").utf8)) else { return false }
    var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    switch hangUp {
    case .atOnce:
        return true
    case .afterPoll:
        _ = poll(&poller, 1, 100)
        return true
    case .afterGalaxyCloses:
        shutdown(fd, SHUT_WR)
        let deadline = StallClock.now() + 30
        var byte: UInt8 = 0
        while StallClock.now() < deadline {
            guard poll(&poller, 1, 100) >= 0 else { return false }
            guard poller.revents != 0 else { continue }
            let count = read(fd, &byte, 1)
            if count <= 0 { return count == 0 }
        }
        return false
    }
}

/// One client connection: writes a line, then reads reply lines, each with
/// the seconds since the write.
func exchange(
    _ path: String, _ line: String, replies wanted: Int, timeout: TimeInterval = 60
) -> [(text: String, after: TimeInterval)] {
    guard let fd = connectUnix(path) else { return [] }
    defer { close(fd) }

    let start = StallClock.now()
    let payload = Array((line + "\n").utf8)
    guard write(fd, payload, payload.count) == payload.count else { return [] }

    var replies: [(text: String, after: TimeInterval)] = []
    var pending = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while replies.count < wanted {
        let left = timeout - (StallClock.now() - start)
        guard left > 0 else { break }
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, Int32(left * 1000)) > 0 else { break }
        let count = read(fd, &chunk, chunk.count)
        guard count > 0 else { break }
        pending.append(contentsOf: chunk[0..<count])
        while let newline = pending.firstIndex(of: 0x0A) {
            let text = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
            pending = Data(pending[pending.index(after: newline)...])
            replies.append((text, StallClock.now() - start))
        }
    }
    return replies
}

func envelope(
    _ event: String, detail: [String: Any] = [:], acked: Bool = false, ref: String? = nil
) -> String {
    var object: [String: Any] = [
        "v": 1, "event": event, "ledger_session_id": 7, "session_identifiers": ["smoke"], "ts": 0,
        "detail_data": detail,
    ]
    if let ref { object["ref"] = ref }
    if acked {
        object["ack"] = true
        object["accept_by_ms"] = RequestAdmission.nowMs() + 60_000
        object["request_id"] = "smoke-1"
    }
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

func object(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

/// Runs the main run loop, which drains the main queue, until `done` or the
/// deadline.
func pumpMain(until done: () -> Bool, for seconds: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: seconds)
    let keepAlive = Timer(timeInterval: 0.05, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: .default)
    while !done(), Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    keepAlive.invalidate()
}

// `RequestSmoke --listen <path>`: a bare listener that prints "listening",
// then "read <ref>" for each envelope it reads, until terminated. The SIGSTOP
// check runs it as a child; a load run can too.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--listen" {
    GalaxyLog.sink = { _ in }
    let bare = SocketListener(socketPath: CommandLine.arguments[2])
    bare.onRequest = { envelope, _ in
        FileHandle.standardOutput.write(Data("read \(envelope.ref ?? "-")\n".utf8))
        return nil
    }
    guard bare.start() else { exit(2) }
    FileHandle.standardOutput.write(Data("listening\n".utf8))
    dispatchMain()
}

let sessionID = UUID()
let filesReply = Data(#"{"ok":true,"file_sets":[]}"#.utf8)

// MARK: - Wiring, as EventCoordinator wires the app

func smokeSnapshot(inTurn: Bool) -> SessionsSnapshot {
    SessionsSnapshot(
        live: [
            LiveSessionFacts(
                id: sessionID, name: "Smoke worker", driven: .issue(owner: "Smoke lead"),
                directory: "/tmp", persona: nil, ledgerSessionId: 7, claudeSessionId: "smoke",
                contextPercentage: nil, running: true, inTurn: inTurn, runningAgents: 0,
                waitingAgents: 0, waitingOn: [], inboxDepth: 0, ledgerCwd: nil,
                ledgerGitBranch: nil, turnStartedAt: nil),
        ],
        dismissed: [], sidebar: [.session(sessionID, name: "Smoke worker", owner: "Smoke lead")])
}

let snapshots = SessionsSnapshotStore()
snapshots.publish(smokeSnapshot(inTurn: false))

let busyHolds = Lines()

func wire(_ listener: SocketListener) {
    AgentRequestRoutes.install(
        on: listener, snapshots: snapshots,
        claims: { $0.hasPrefix("file_set.") || DrivenReplyCoding.requests.contains($0) },
        answer: { _ in filesReply },
        sendArrived: { busyHolds.add("held") })
}

// MARK: - The listener, with main blocked

let logs = Lines()
GalaxyLog.sink = logs.add

let socketPath = "/tmp/galaxy-request-smoke-\(getpid()).sock"
let listener = SocketListener(socketPath: socketPath)
wire(listener)
let seen = Seen()
let reads = Reads()
let routed = listener.onRequest
listener.onRequest = { envelope, trace in
    seen.note(envelope.event)
    reads.note(envelope)
    return routed?(envelope, trace)
}

check("the listener starts on a /tmp socket") { listener.start() }

let status = envelope("session.status", detail: ["id": sessionID.uuidString])

// Main is free here, so this only waits for the listener to be ready.
var warmed = false
DispatchQueue.global().async {
    for _ in 0..<40 where !warmed {
        // Long enough that only a failed connect is tried again, so one read
        // is what the log check counts.
        if !exchange(socketPath, status, replies: 1, timeout: 30).isEmpty { warmed = true }
        if !warmed { Thread.sleep(forTimeInterval: 0.05) }
    }
}
pumpMain(until: { warmed }, for: 30)
check("a status read answers with main free") { warmed }

/// Each exchange's replies, and when its last one had been read.
final class Results: @unchecked Sendable {
    var status: [(text: String, after: TimeInterval)] = []
    var statusAt: TimeInterval?
    var files: [(text: String, after: TimeInterval)] = []
    var filesAt: TimeInterval?
    var hookWrittenAt: TimeInterval?
    var acked: [(text: String, after: TimeInterval)] = []
    var ackedAt: TimeInterval?
    var layout: [(text: String, after: TimeInterval)] = []
    var layoutAt: TimeInterval?
}
let results = Results()
/// The exchanges that must not wait on main, and the one that must.
let offMain = DispatchGroup()
let onMain = DispatchGroup()

let blockStart = StallClock.now()
DispatchQueue.global().async(group: offMain) {
    results.status = exchange(socketPath, status, replies: 1)
    results.statusAt = StallClock.now()
}
DispatchQueue.global().async(group: onMain) {
    results.files = exchange(socketPath, envelope("file_set.list"), replies: 1)
    results.filesAt = StallClock.now()
}
DispatchQueue.global().async(group: offMain) {
    // Written once the files request is read, so it comes behind one waiting on main.
    _ = waitFor(30) { seen.at("file_set.list") != nil }
    results.hookWrittenAt = StallClock.now()
    // Hangs up at once, as hooks do: see the OBSERVED note in UnixStreamServer.
    _ = exchange(socketPath, envelope("timeline.turn:started"), replies: 0)
}
DispatchQueue.global().async(group: offMain) {
    results.acked = exchange(
        socketPath, envelope("session.status", detail: ["id": sessionID.uuidString], acked: true),
        replies: 2)
    results.ackedAt = StallClock.now()
}
DispatchQueue.global().async(group: offMain) {
    results.layout = exchange(socketPath, envelope("sidebar.layout"), replies: 1)
    results.layoutAt = StallClock.now()
}
// Main is held, by these waits, until what doesn't wait on it is through,
// however slow the machine; if it did wait, they give up and the checks fail.
_ = offMain.wait(timeout: .now() + 30)
_ = waitFor(30) { seen.at("timeline.turn:started") != nil && seen.at("file_set.list") != nil }
// Two turns of the listener's queue: a reply it sent itself is logged by the second.
let throughQueue = DispatchSemaphore(value: 0)
listener.probe { listener.probe { throughQueue.signal() } }
_ = throughQueue.wait(timeout: .now() + 30)
let filesAnsweredEarly = logs.all.contains { $0.contains("file_set.list: received") }
// What doesn't wait on main is answered before this; what does, after.
let blockEnd = StallClock.now()

/// Read before main was released.
func beforeMainFree(_ time: TimeInterval?) -> Bool { time.map { $0 < blockEnd } ?? false }
var finished = false
offMain.notify(queue: .global()) { onMain.notify(queue: .global()) { finished = true } }
pumpMain(until: { finished }, for: 60)
// Each reply's log line is written once its send completes: the warm-up's,
// both status reads', the layout read's and the files request's.
pumpMain(until: { logs.all.filter { $0.hasPrefix("[Galaxy/request] ") }.count >= 5 }, for: 30)

check("a status read answers while main is blocked") {
    guard let reply = results.status.first, let body = object(reply.text),
        let session = body["session"] as? [String: Any]
    else { return false }
    print("      status answered after \(StallPolicy.seconds(reply.after))")
    return beforeMainFree(results.statusAt) && body["ok"] as? Bool == true
        && session["id"] as? String == sessionID.uuidString
}

check("a layout read answers its session's row while main is blocked") {
    guard let reply = results.layout.first,
        let items = object(reply.text)?["items"] as? [[String: Any]]
    else { return false }
    return beforeMainFree(results.layoutAt) && items.first?["running"] as? Bool == true
        && items.first?["ledger_session_id"] as? Int == 7
}

check("a hook event is read while a files request waits on main") {
    guard let written = results.hookWrittenAt, let read = seen.at("timeline.turn:started") else {
        print("      hook event never read")
        logs.all.forEach { print("      \($0)") }
        return false
    }
    print("      hook event read after \(StallPolicy.seconds(read - written))")
    return beforeMainFree(read)
}

check("the files request is answered once main is free") {
    guard let reply = results.files.first, let at = results.filesAt else { return false }
    print("      files request answered after \(StallPolicy.seconds(reply.after))")
    return !filesAnsweredEarly && at > blockEnd && object(reply.text)?["ok"] as? Bool == true
}

check("an acked status read acks and answers while main is blocked") {
    guard results.acked.count == 2 else { return false }
    print(
        "      acked status: ack after \(StallPolicy.seconds(results.acked[0].after)),"
            + " answer after \(StallPolicy.seconds(results.acked[1].after))")
    return object(results.acked[0].text)?["ack"] as? Bool == true
        && beforeMainFree(results.ackedAt)
        && object(results.acked[1].text)?["ok"] as? Bool == true
}

check("a status read's log line shows no main hop; the files request's does") {
    let requests = logs.all.filter { $0.hasPrefix("[Galaxy/request] ") }
    let statusLines = requests.filter { $0.contains("session.status: received") }
    let filesLines = requests.filter { $0.contains("file_set.list: received") }
    let acked = statusLines.filter { $0.contains("→ ack +") }
    return statusLines.count == 3 && acked.count == 1
        && statusLines.allSatisfy { !$0.contains("→ main") && $0.contains("→ reply +") }
        && filesLines.count == 1 && filesLines[0].contains("→ main +")
}

check("only the files request is named as waiting on the blocked main thread") {
    let waited = RequestTraceBook.shared.events(waitingFrom: blockStart, to: blockEnd)
    print("      waited: \(waited)")
    return waited == ["file_set.list"]
}

// MARK: - Hook events from clients that hang up early

func hook(_ ref: String, pad: Int = 0) -> String {
    envelope(
        "timeline.turn:started", detail: pad > 0 ? ["pad": String(repeating: "x", count: pad)] : [:],
        ref: ref)
}

/// Runs each client on its own thread and waits for all of them.
func together(_ clients: [() -> Void]) {
    let all = DispatchGroup()
    for client in clients { DispatchQueue.global().async(group: all, execute: client) }
    all.wait()
}

check("20 clients that write and hang up at once are all read") {
    together((0..<20).map { index in { publish(socketPath, hook("free-\(index)"), .atOnce) } })
    _ = waitFor(30) { reads.distinct("free-") == 20 }
    print("      read \(reads.distinct("free-"))/20")
    return reads.distinct("free-") == 20
}

check("a 25 KB envelope written and hung up on at once is read whole, once") {
    publish(socketPath, hook("big-free", pad: 25_000), .atOnce)
    _ = waitFor(30) { reads.times("big-free") > 0 }
    // Once a later client is read and closed, whatever the big one's hang-up
    // set going has run.
    let through = publish(socketPath, hook("after-big"), .afterGalaxyCloses)
    print("      read \(reads.times("big-free")) time(s), pad \(reads.pad("big-free") ?? 0)")
    return through && reads.times("big-free") == 1 && reads.pad("big-free") == 25_000
}

check("21 clients that write while the listener's queue is blocked are all read") {
    let blocked = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    listener.probe {
        blocked.signal()
        _ = release.wait(timeout: .now() + 60)
    }
    _ = blocked.wait(timeout: .now() + 30)
    // The 25 KB client can't finish until the queue reads it; the other 20
    // write and leave, and only then is the queue released.
    var halfClosed = false
    let big = DispatchGroup()
    DispatchQueue.global().async(group: big) {
        halfClosed = publish(socketPath, hook("blocked-big", pad: 25_000), .afterGalaxyCloses)
    }
    together(
        (0..<10).map { index in { publish(socketPath, hook("blocked-close-\(index)"), .atOnce) } }
            + (0..<10).map { index in { publish(socketPath, hook("blocked-poll-\(index)"), .afterPoll) } })
    let readWhileBlocked = reads.distinct("blocked-")
    release.signal()
    _ = big.wait(timeout: .now() + 60)
    _ = waitFor(30) { reads.distinct("blocked-") == 21 }
    print("      read \(reads.distinct("blocked-"))/21; the 25 KB client saw Galaxy close: \(halfClosed)")
    return readWhileBlocked == 0 && reads.distinct("blocked-") == 21 && reads.pad("blocked-big") == 25_000
        && halfClosed
}

/// A `--listen` child of this binary, its output gathered line by line.
final class Child: @unchecked Sendable {
    let process = Process()
    let output = Lines()
    private var pending = Data()

    init?(listeningOn path: String) {
        guard let executable = Bundle.main.executableURL else { return nil }
        process.executableURL = executable
        process.arguments = ["--listen", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.take(handle.availableData)
        }
        do { try process.run() } catch { return nil }
    }

    private func take(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of: 0x0A) {
            output.add(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
            pending = Data(pending[pending.index(after: newline)...])
        }
    }

    func reads(_ prefix: String) -> Int {
        Set(output.all.filter { $0.hasPrefix("read \(prefix)") }).count
    }

    func end() {
        kill(process.processIdentifier, SIGCONT)
        process.terminate()
        process.waitUntilExit()
    }
}

check("10 clients that hang up at once are read after the listener's process resumes") {
    guard let child = Child(listeningOn: socketPath + ".child") else { return false }
    defer { child.end() }
    guard waitFor(30, { child.output.all.contains("listening") }) else { return false }
    let pid = child.process.processIdentifier
    kill(pid, SIGSTOP)
    // 0x7f in the low byte is a child stopped, not ended.
    var state: Int32 = 0
    guard waitFor(30, { waitpid(pid, &state, WUNTRACED | WNOHANG) == pid }), state & 0xff == 0x7f
    else { return false }
    together((0..<10).map { index in { publish(socketPath + ".child", hook("stopped-\(index)"), .atOnce) } })
    let readWhileStopped = child.reads("stopped-")
    kill(pid, SIGCONT)
    _ = waitFor(30) { child.reads("stopped-") == 10 }
    print("      read \(child.reads("stopped-"))/10")
    return readWhileStopped == 0 && child.reads("stopped-") == 10
}

check("a burst of 50 clients that hang up at once is read while four `yes` load the CPU") {
    let load: [Process] = (0..<4).compactMap { _ in
        let yes = Process()
        yes.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        yes.standardOutput = FileHandle.nullDevice
        return (try? yes.run()) == nil ? nil : yes
    }
    defer {
        for yes in load {
            yes.terminate()
            yes.waitUntilExit()
        }
    }
    let start = StallClock.now()
    together((0..<50).map { index in { publish(socketPath, hook("burst-\(index)"), .atOnce) } })
    _ = waitFor(30) { reads.distinct("burst-") == 50 }
    print("      read \(reads.distinct("burst-"))/50 in \(StallPolicy.seconds(StallClock.now() - start))")
    return load.count == 4 && reads.distinct("burst-") == 50
}

// MARK: - A turn's events, as a driver reading status on each hears them

/// The session's own turn state, which the relay's copy brings the snapshot
/// up to.
var liveInTurn = false

/// What a status read over the socket says of the turn, or nil with no answer.
func inTurnRead() -> Bool? {
    guard let reply = exchange(socketPath, status, replies: 1).first,
        let session = object(reply.text)?["session"] as? [String: Any]
    else { return nil }
    return session["in_turn"] as? Bool
}

/// Relays one event whose routing leaves the turn `running`, reading status
/// at the moment it is published: what the read found, and how many times
/// the relay copied the sessions.
func relayReading(leavingTurn running: Bool) -> (inTurn: Bool?, copies: Int) {
    var heard: Bool?
    var copies = 0
    WatchRelay.relay(
        to: sessionID, snapshots: snapshots,
        apply: { liveInTurn = running },
        inTurn: { liveInTurn },
        copy: {
            copies += 1
            snapshots.publish(smokeSnapshot(inTurn: liveInTurn))
        },
        publish: { heard = inTurnRead() })
    return (heard, copies)
}

check("a status read on hearing a turn start finds the turn running") {
    let heard = relayReading(leavingTurn: true)
    return heard.inTurn == true && heard.copies == 1
}

check("a status read on hearing a turn end finds the turn over") {
    let heard = relayReading(leavingTurn: false)
    return heard.inTurn == false && heard.copies == 1
}

check("an event that leaves the turn as the copy has it copies nothing") {
    let heard = relayReading(leavingTurn: false)
    return heard.inTurn == false && heard.copies == 0
}

check("a turn started with no event, not yet copied, is copied before the next event goes out") {
    // As sending a context reset starts its turn.
    liveInTurn = true
    let before = inTurnRead()
    let heard = relayReading(leavingTurn: true)
    return before == false && heard.inTurn == true && heard.copies == 1
}

/// Busy holds taken by a request while main is blocked.
func busyHoldsTaken(_ event: String) -> Int {
    let before = busyHolds.all.count
    let sent = DispatchGroup()
    DispatchQueue.global().async(group: sent) {
        _ = exchange(socketPath, envelope(event), replies: 1)
    }
    // Read, then the listener's queue through with it, main blocked throughout.
    _ = waitFor(30) { seen.at(event) != nil }
    let through = DispatchSemaphore(value: 0)
    listener.probe { through.signal() }
    _ = through.wait(timeout: .now() + 30)
    let taken = busyHolds.all.count - before
    pumpMain(until: { sent.wait(timeout: .now()) == .success }, for: 30)
    return taken
}

check("a driver's send or clear takes the busy hold before main answers, a stop none") {
    busyHoldsTaken("session.send") == 1 && busyHoldsTaken("session.clear") == 1
        && busyHoldsTaken("session.stop") == 0
}

// MARK: - The watch socket's named streams

/// One subscriber of the watch socket, its lines read as they come.
final class Watcher {
    private let fd: Int32
    private var pending = Data()

    /// With no `name`, connects and says nothing.
    init?(_ path: String, following name: String?) {
        guard let fd = connectUnix(path) else { return nil }
        self.fd = fd
        // Only so that a listener that stops reading fails a check.
        var limit = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        if let name { _ = subscribe(name) }
    }

    deinit { close(fd) }

    /// Writes the subscribe line, then `padding` spaces.
    func subscribe(_ name: String, padding: Int = 0) -> Bool {
        let line = #"{"v":1,"subscribe":"\#(name)"}"# + "\n"
        return writeAll(fd, Array((line + String(repeating: " ", count: padding)).utf8))
    }

    /// The next line, or nil once Galaxy hangs up or a generous limit passes.
    func next() -> [String: Any]? {
        let deadline = StallClock.now() + 30
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let newline = pending.firstIndex(of: 0x0A) {
                let text = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending = Data(pending[pending.index(after: newline)...])
                return object(text)
            }
            let left = deadline - StallClock.now()
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard left > 0, poll(&poller, 1, Int32(left * 1000)) > 0 else { return nil }
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            pending.append(contentsOf: chunk[0..<count])
        }
    }
}

let watchPath = "/tmp/galaxy-watch-smoke-\(getpid()).sock"
// Far past the app's 5s, which a held process could let pass before a subscribe
// line is read.
let watch = WatchSocketListener(socketPath: watchPath, handshakeDeadline: 60)
check("the watch listener starts on a /tmp socket") { watch.start() }

check("the app's own watch listener gives a subscriber 5s to name its stream") {
    WatchSocketListener(socketPath: watchPath + ".unused").handshakeDeadline == 5
}

check("a subscriber that sends no line is refused once the listener's time is up") {
    let hasty = WatchSocketListener(socketPath: watchPath + ".hasty", handshakeDeadline: 0.05)
    guard hasty.start() else { return false }
    defer { hasty.stop() }
    let silent = Watcher(watchPath + ".hasty", following: nil)
    return silent?.next()?["error"] as? String == "no subscribe line within 0s" && silent?.next() == nil
}

/// The smoke session's row under another name.
func named(_ name: String) -> SessionsSnapshot {
    var snapshot = smokeSnapshot(inTurn: false)
    snapshot.sidebar = [.session(sessionID, name: name, owner: "Smoke lead")]
    return snapshot
}

/// What a `sidebar.layout` request over galaxy.sock says of the session.
func layoutRow() -> [String: Any]? {
    guard let reply = exchange(socketPath, envelope("sidebar.layout"), replies: 1).first else { return nil }
    return (object(reply.text)?["items"] as? [[String: Any]])?.first
}

snapshots.publish(named("Smoke worker"))
// Wired as EventCoordinator wires it, each line stamped with its change's number.
var changes: Int64 = 0
snapshots.onLayoutChange = {
    changes += 1
    watch.publishLayoutChange(ts: changes)
}

/// Whether a line is the layout's, for change number `n`, in a watch's form
/// with no `detail`.
func isChange(_ line: [String: Any]?, _ n: Int) -> Bool {
    guard let line else { return false }
    return NSDictionary(dictionary: line).isEqual(to: [
        "v": 1, "event_id": NSNull(), "type": "layout:changed", "session_id": "layout",
        "occurred_at": "1970-01-01T00:00:0\(n)Z",
    ])
}

let layoutWatcher = Watcher(watchPath, following: "layout")
let sidebarWatcher = Watcher(watchPath, following: "sidebar")

check("a layout and a sidebar subscriber are each acknowledged by name") {
    layoutWatcher?.next()?["subscribed"] as? String == "layout"
        && sidebarWatcher?.next()?["subscribed"] as? String == "sidebar"
}

check("a change straight after the acknowledgement sends a line, and the new state reads back") {
    snapshots.publish(named("Renamed"))
    return isChange(layoutWatcher?.next(), 1) && layoutRow()?["name"] as? String == "Renamed"
}

check("a copy that answers the same sends nothing: the next line is the next change's") {
    snapshots.publish(named("Renamed"))
    snapshots.publish(named("Renamed"))
    snapshots.publish(named("Again"))
    return isChange(layoutWatcher?.next(), 2) && changes == 2
}

check("a layout subscriber gets no sidebar or session lines, and a sidebar one no layout lines") {
    // A subscriber follows the one stream it first named. A Unix socket holds
    // about 8 KB, so this write ends only once the listener has read that line.
    guard layoutWatcher?.subscribe("sidebar", padding: 64 * 1024) == true else { return false }
    watch.publishSidebar(event: "sidebar:marker-created", ts: 0, detail: ["marker_id": "m"])
    watch.publish(event: "session.idle", ref: nil, ts: 0, sessionID: sessionID)
    snapshots.publish(named("Third"))
    // Each was sent the other's lines first, so one that got them would read them first.
    let sidebar = sidebarWatcher?.next()
    return isChange(layoutWatcher?.next(), 3) && sidebar?["type"] as? String == "sidebar:marker-created"
        && sidebar?["session_id"] as? String == "sidebar"
}

check("a turn starting or ending sends its line from the relay's own copy") {
    liveInTurn = false
    snapshots.publish(smokeSnapshot(inTurn: false))
    guard isChange(layoutWatcher?.next(), 4) else { return false }
    let started = relayReading(leavingTurn: true)
    guard started.copies == 1, isChange(layoutWatcher?.next(), 5),
        layoutRow()?["in_turn"] as? Bool == true
    else { return false }
    let ended = relayReading(leavingTurn: false)
    return ended.copies == 1 && isChange(layoutWatcher?.next(), 6)
        && layoutRow()?["in_turn"] as? Bool == false
}

// An app without a stream does this with its name: it reads as a bad session id.
check("a name that is no stream is refused and hung up on") {
    let unknown = Watcher(watchPath, following: "windows")
    return unknown?.next()?["error"] as? String == #"expected {"v":1,"subscribe":"<session id>"}"#
        && unknown?.next() == nil
}

snapshots.onLayoutChange = nil
watch.stop()
listener.stop()

finishSmoke()
