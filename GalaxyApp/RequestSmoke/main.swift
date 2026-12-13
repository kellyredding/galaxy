import Foundation

// Sandboxed smoke check for galaxy.sock's request routing: a real
// SocketListener on a /tmp socket, wired as the app wires it, answering
// requests while this process's main thread is blocked for three seconds.
// The log goes to a sink here, never galaxy.log. Run via `make smoke`. Exits
// non-zero if any check fails.

var failures = 0

func check(_ name: String, _ body: () throws -> Bool) {
    do {
        if try body() {
            print("PASS  \(name)")
        } else {
            print("FAIL  \(name)")
            failures += 1
        }
    } catch {
        print("FAIL  \(name) — threw: \(error)")
        failures += 1
    }
}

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

/// One client connection: writes a line, then reads reply lines, each with
/// the seconds since the write.
func exchange(
    _ path: String, _ line: String, replies wanted: Int, timeout: TimeInterval = 6
) -> [(text: String, after: TimeInterval)] {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return [] }
    defer { close(fd) }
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
    guard connected == 0 else { return [] }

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

func envelope(_ event: String, detail: [String: Any] = [:], acked: Bool = false) -> String {
    var object: [String: Any] = [
        "v": 1, "event": event, "ledger_session_id": 7, "session_identifiers": ["smoke"], "ts": 0,
        "detail_data": detail,
    ]
    if acked {
        object["ack"] = true
        object["accept_by_ms"] = RequestAdmission.nowMs() + 5000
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

let blockFor: TimeInterval = 3
let quick: TimeInterval = 0.2
let sessionID = UUID()
let filesReply = Data(#"{"ok":true,"file_sets":[]}"#.utf8)

// MARK: - Wiring, as EventCoordinator wires the app

let snapshots = SessionsSnapshotStore()
snapshots.publish(
    SessionsSnapshot(
        live: [
            LiveSessionFacts(
                id: sessionID, name: "Smoke worker", driven: .issue(owner: "Smoke lead"),
                directory: "/tmp", persona: nil, ledgerSessionId: 7, claudeSessionId: "smoke",
                contextPercentage: nil, running: true, inTurn: false, runningAgents: 0,
                waitingAgents: 0, waitingOn: [], inboxDepth: 0),
        ],
        dismissed: [], sidebar: [.session(sessionID, name: "Smoke worker", owner: "Smoke lead")]))

func wire(_ listener: SocketListener) {
    AgentRequestRoutes.install(
        on: listener, snapshots: snapshots,
        claims: { $0.hasPrefix("file_set.") || DrivenReplyCoding.requests.contains($0) },
        answer: { _ in filesReply })
}

// MARK: - The listener, with main blocked

let logs = Lines()
GalaxyLog.sink = logs.add

let socketPath = "/tmp/galaxy-request-smoke-\(getpid()).sock"
let listener = SocketListener(socketPath: socketPath)
wire(listener)
let seen = Seen()
let routed = listener.onRequest
listener.onRequest = { envelope, trace in
    seen.note(envelope.event)
    return routed?(envelope, trace)
}

check("the listener starts on a /tmp socket") { listener.start() }

let status = envelope("session.status", detail: ["id": sessionID.uuidString])

// Main is free here, so this only waits for the listener to be ready.
var warmed = false
DispatchQueue.global().async {
    for _ in 0..<40 where !warmed {
        if !exchange(socketPath, status, replies: 1, timeout: 1).isEmpty { warmed = true }
        if !warmed { Thread.sleep(forTimeInterval: 0.05) }
    }
}
pumpMain(until: { warmed }, for: 3)
check("a status read answers with main free") { warmed }

final class Results: @unchecked Sendable {
    var status: [(text: String, after: TimeInterval)] = []
    var files: [(text: String, after: TimeInterval)] = []
    var hookWrittenAt: TimeInterval?
    var acked: [(text: String, after: TimeInterval)] = []
}
let results = Results()
let group = DispatchGroup()

let blockStart = StallClock.now()
DispatchQueue.global().async(group: group) {
    results.status = exchange(socketPath, status, replies: 1)
}
DispatchQueue.global().async(group: group) {
    results.files = exchange(socketPath, envelope("file_set.list"), replies: 1)
}
DispatchQueue.global().async(group: group) {
    Thread.sleep(forTimeInterval: 0.05)
    results.hookWrittenAt = StallClock.now()
    // Held open half a second: here, a client that wrote and hung up at once
    // was never read, main blocked or not. Why is not known.
    _ = exchange(socketPath, envelope("timeline.turn:started"), replies: 1, timeout: 0.5)
}
DispatchQueue.global().async(group: group) {
    results.acked = exchange(
        socketPath, envelope("session.status", detail: ["id": sessionID.uuidString], acked: true),
        replies: 2)
}
Thread.sleep(forTimeInterval: blockFor)
let blockEnd = StallClock.now()
var finished = false
group.notify(queue: .global()) { finished = true }
pumpMain(until: { finished }, for: 8)
// The last reply's log line is written once its send completes.
pumpMain(until: { false }, for: 0.2)

check("a status read answers in under 200 ms while main is blocked") {
    guard let reply = results.status.first, let body = object(reply.text),
        let session = body["session"] as? [String: Any]
    else { return false }
    print("      status answered after \(StallPolicy.seconds(reply.after))")
    return reply.after < quick && body["ok"] as? Bool == true
        && session["id"] as? String == sessionID.uuidString
}

check("a hook event is read in under 200 ms while a files request waits on main") {
    guard let written = results.hookWrittenAt, let read = seen.at("timeline.turn:started") else {
        print("      hook event never read")
        logs.all.forEach { print("      \($0)") }
        return false
    }
    print("      hook event read after \(StallPolicy.seconds(read - written))")
    return read - written < quick
}

check("the files request is answered once main is free") {
    guard let reply = results.files.first else { return false }
    print("      files request answered after \(StallPolicy.seconds(reply.after))")
    return reply.after >= blockFor - 0.2 && object(reply.text)?["ok"] as? Bool == true
}

check("an acked status read acks and answers in under 200 ms while main is blocked") {
    guard results.acked.count == 2 else { return false }
    print(
        "      acked status: ack after \(StallPolicy.seconds(results.acked[0].after)),"
            + " answer after \(StallPolicy.seconds(results.acked[1].after))")
    return object(results.acked[0].text)?["ack"] as? Bool == true
        && results.acked[1].after < quick
        && object(results.acked[1].text)?["ok"] as? Bool == true
}

check("a status read's log line shows no main hop; the files request's does") {
    let requests = logs.all.filter { $0.hasPrefix("[Galaxy/request] ") }
    let statusLines = requests.filter { $0.contains("session.status: received") }
    let filesLines = requests.filter { $0.contains("file_set.list: received") }
    let acked = statusLines.filter { $0.contains("→ ack +") }
    return statusLines.count == 3 && acked.count == 1
        && statusLines.allSatisfy { !$0.contains("→ main") && $0.contains("→ reply +0.") }
        && filesLines.count == 1 && filesLines[0].contains("→ main +")
}

check("only the files request is named as waiting on the blocked main thread") {
    let waited = RequestTraceBook.shared.events(waitingFrom: blockStart + 0.5, to: blockEnd)
    print("      waited: \(waited)")
    return waited == ["file_set.list"]
}

listener.stop()

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
