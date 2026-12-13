import Foundation

// Sandboxed smoke check for the stall watchdog. Runs as its own process, with
// the log sink, the capturer and the capture folder injected, so nothing here
// reaches galaxy.log, ~/.claude/galaxy or /usr/bin/sample. Run via `make smoke`.
// Exits non-zero if any check fails.
//
// The watchdog cases block this process's real main queue, and a stand-in for
// the socket listener's queue, for seconds at a time: about ten seconds in all.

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

let plenty: Int64 = 50_000_000_000

func tempFolder() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("stall-smoke-\(UUID().uuidString)")
        .appendingPathComponent("stalls")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Runs the main run loop, which drains the main queue, until `seconds` pass.
func pumpMain(for seconds: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: seconds)
    let keepAlive = Timer(timeInterval: 0.05, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: .default)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: deadline)
    }
    keepAlive.invalidate()
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    private var _captures: [URL] = []
    private var mainBlock: TimeInterval?
    private var socketBlock: TimeInterval?

    init(blockMain: TimeInterval?, blockSocket: TimeInterval?) {
        mainBlock = blockMain
        socketBlock = blockSocket
    }

    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    var captures: [URL] { lock.lock(); defer { lock.unlock() }; return _captures }

    func log(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    func capture(_ file: URL) { lock.lock(); _captures.append(file); lock.unlock() }

    /// Each block fires once, queued just ahead of the probe it delays, so the
    /// probe waits the whole block whatever the tick's phase.
    func takeMainBlock() -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        let block = mainBlock
        mainBlock = nil
        return block
    }

    func takeSocketBlock() -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        let block = socketBlock
        socketBlock = nil
        return block
    }
}

func watch(
    blockMain: TimeInterval? = nil,
    blockSocket: TimeInterval? = nil,
    for seconds: TimeInterval,
    requests: RequestTraceBook = RequestTraceBook(),
    appState: (() -> String)? = nil,
    meanwhile: (() -> Void)? = nil
) -> (lines: [String], captures: [URL], folder: URL) {
    let recorder = Recorder(blockMain: blockMain, blockSocket: blockSocket)
    let folder = tempFolder()
    let standIn = DispatchQueue(label: "stall-smoke.socket-queue")
    let dog = StallWatchdog(
        folder: folder,
        log: { recorder.log($0) },
        capturer: { file, ended in
            recorder.capture(file)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { ended(0) }
        },
        freeBytes: { plenty },
        requests: requests,
        mainProbe: { answer in
            if let block = recorder.takeMainBlock() {
                DispatchQueue.main.async { Thread.sleep(forTimeInterval: block) }
            }
            DispatchQueue.main.async(execute: answer)
        },
        appState: appState
    )
    dog.setSocketProbe { answer in
        if let block = recorder.takeSocketBlock() {
            standIn.async { Thread.sleep(forTimeInterval: block) }
        }
        standIn.async(execute: answer)
    }
    dog.start()
    meanwhile?()
    pumpMain(for: seconds)
    dog.stop()
    pumpMain(for: 0.3)
    return (recorder.lines, recorder.captures, folder)
}

/// The seconds an end line reports, for lines that start with `subject`.
func durations(_ lines: [String], _ subject: String) -> [Double] {
    lines.compactMap { line in
        guard line.hasPrefix(subject + " ") else { return nil }
        let rest = line.dropFirst(subject.count + 1)
        guard let end = rest.range(of: "s (") else { return nil }
        return Double(rest[rest.startIndex..<end.lowerBound])
    }
}

// MARK: - Classifier

typealias Verdict = StallPolicy.Verdict

let verdicts: [(String, TimeInterval, TimeInterval?, TimeInterval?, Verdict)] = [
    ("everything answering", 0, 0.3, 0.2, .fine),
    ("nothing outstanding", 0, nil, nil, .fine),
    ("main just under a second", 0, 0.99, nil, .fine),
    ("main at a second", 0, 1.0, nil, .mainBlocked),
    ("main blocked, socket queue fine", 0, 1.2, 0.1, .mainBlocked),
    ("socket queue stuck behind main", 0, 1.2, 1.5, .mainBlocked),
    ("socket queue blocked, main fine", 0, 0.1, 1.5, .socketBlocked),
    ("socket queue blocked, main idle", 0, nil, 1.5, .socketBlocked),
    ("watchdog late under a second", 0.6, 0.9, 0.2, .fine),
    ("watchdog a second late", 1.0, 0.1, 0.1, .paused),
    ("whole process paused with both late", 1.3, 1.5, 1.5, .paused),
]

for (name, lateness, mainAge, socketAge, expected) in verdicts {
    check("classifier: \(name)") {
        StallPolicy.verdict(lateness: lateness, mainAge: mainAge, socketAge: socketAge) == expected
    }
}

check("classifier: a watched queue under a second reads ok") {
    StallPolicy.status(of: "socket queue", worstAge: 0.3) == "socket queue ok"
}

check("classifier: a watched queue over a second reads blocked") {
    StallPolicy.status(of: "socket queue", worstAge: 3.2) == "socket queue blocked 3.20s"
}

check("classifier: an unwatched queue says nothing") {
    StallPolicy.status(of: "socket queue", worstAge: nil) == nil
}

check("classifier: the watchdog on time and late") {
    StallPolicy.watchdogStatus(worstLateness: 0.1) == "watchdog on time"
        && StallPolicy.watchdogStatus(worstLateness: 0.6) == "watchdog late 0.60s"
}

// MARK: - Pause lines

/// Feeds one tick per (lateness, seconds since the last) pair, starting at
/// time 1000, and returns the lines that came back with the tick's time.
func pauseLines(_ ticks: [(TimeInterval, TimeInterval)]) -> [(at: TimeInterval, line: String)] {
    var fold = StallPauseFold()
    var now: TimeInterval = 1000
    var out: [(at: TimeInterval, line: String)] = []
    for (lateness, gap) in ticks {
        now += gap
        if let line = fold.tick(lateness: lateness, now: now) { out.append((now, line)) }
    }
    return out
}

let lateTick: (TimeInterval, TimeInterval) = (1.2, 0.25)
let onTime: (TimeInterval, TimeInterval) = (0.0, 0.25)

check("pauses: ten late ticks in a row make one line, when the last ends") {
    let ticks = Array(repeating: lateTick, count: 10) + [onTime]
    let lines = pauseLines(ticks)
    return lines.count == 1
        && lines[0].line == "whole process paused 12.00s (10 late ticks, worst 1.20s)"
}

check("pauses: the line names the worst of the late ticks") {
    let lines = pauseLines([(1.1, 0.25), (3.4, 0.25), (1.5, 0.25), onTime])
    return lines.count == 1
        && lines[0].line == "whole process paused 6.00s (3 late ticks, worst 3.40s)"
}

check("pauses: a lone late tick says so") {
    pauseLines([lateTick, onTime]).map(\.line)
        == ["whole process paused 1.20s (1 late tick, worst 1.20s)"]
}

check("pauses: nothing is logged while the pause goes on") {
    pauseLines(Array(repeating: lateTick, count: 10)).isEmpty
}

check("pauses: ticks under a second late are no pause") {
    pauseLines([(0.99, 0.25), (0.6, 0.25), onTime]).isEmpty
}

check("pauses: an on-time tick ends an episode, so the next late tick starts another") {
    var fold = StallPauseFold()
    _ = fold.tick(lateness: 1.2, now: 1000)
    let first = fold.tick(lateness: 0, now: 1000.25)
    _ = fold.tick(lateness: 2.0, now: 1100)
    let second = fold.tick(lateness: 0, now: 1100.25)
    return first == "whole process paused 1.20s (1 late tick, worst 1.20s)"
        && second == "whole process paused 2.00s (1 late tick, worst 2.00s)"
}

check("pauses: a second episode 10s after the first is folded into the next allowed line") {
    let lines = pauseLines([
        lateTick, onTime,
        (0, 10), lateTick, onTime,
        (0, 60), lateTick, onTime,
    ])
    return lines.count == 2
        && lines[0].line == "whole process paused 1.20s (1 late tick, worst 1.20s)"
        && lines[1].line == "whole process paused 1.20s (1 late tick, worst 1.20s); 1 earlier pause not logged"
}

check("pauses: lines come at most 60s apart, and the count says how many were folded") {
    let lines = pauseLines([
        lateTick, onTime,
        (0, 20), lateTick, onTime,
        (0, 20), lateTick, onTime,
        (0, 20), lateTick, onTime,
        (0, 20), lateTick, onTime,
    ])
    return lines.count == 2
        && lines[1].at - lines[0].at >= StallPauseFold.spacing
        && lines[1].line.hasSuffix("; 2 earlier pauses not logged")
}

check("pauses: the count starts over after a line carries it") {
    let lines = pauseLines([
        lateTick, onTime,
        (0, 10), lateTick, onTime,
        (0, 60), lateTick, onTime,
        (0, 61), lateTick, onTime,
    ])
    return lines.count == 3 && !lines[2].line.contains("not logged")
}

// MARK: - Capture budget

check("budget: a fresh launch may sample") {
    StallCaptureBudget().decide(now: 1000, freeBytes: plenty) == .sample
}

check("budget: one sample in flight at a time") {
    var budget = StallCaptureBudget()
    budget.started(at: 1000)
    return budget.decide(now: 1200, freeBytes: plenty) == .skip(.inFlight)
}

check("budget: samples start at least 120s apart") {
    var budget = StallCaptureBudget()
    budget.started(at: 1000)
    budget.finished()
    return budget.decide(now: 1045, freeBytes: plenty) == .skip(.tooSoon(sinceLast: 45))
        && budget.decide(now: 1120, freeBytes: plenty) == .sample
}

check("budget: at most 10 samples a launch") {
    var budget = StallCaptureBudget()
    for i in 0..<10 {
        guard budget.decide(now: Double(i) * 200, freeBytes: plenty) == .sample else {
            return false
        }
        budget.started(at: Double(i) * 200)
        budget.finished()
    }
    return budget.decide(now: 5000, freeBytes: plenty) == .skip(.launchLimit)
}

check("budget: no sample under 2 GB free") {
    StallCaptureBudget().decide(now: 1000, freeBytes: 1_900_000_000)
        == .skip(.lowDisk(freeBytes: 1_900_000_000))
}

check("budget: free space unknown still samples") {
    StallCaptureBudget().decide(now: 1000, freeBytes: nil) == .sample
}

check("budget: each skip says why") {
    StallCaptureBudget.Skip.inFlight.reason == "another sample is still running"
        && StallCaptureBudget.Skip.tooSoon(sinceLast: 45).reason
            == "last one 45s ago, 120s apart"
        && StallCaptureBudget.Skip.launchLimit.reason == "10 taken this launch"
        && StallCaptureBudget.Skip.lowDisk(freeBytes: 1_900_000_000).reason
            == "1.9 GB free, needs 2 GB"
}

// MARK: - Capture files

func stamp(_ second: Int) -> String {
    String(format: "20261213-0758%02d", second)
}

check("files: a capture is named for its kind and local time") {
    var parts = DateComponents()
    parts.year = 2026; parts.month = 12; parts.day = 13
    parts.hour = 7; parts.minute = 58; parts.second = 12
    guard let date = Calendar.current.date(from: parts) else { return false }
    return StallCaptureBudget.fileName(kind: "main", at: date)
        == "galaxy-stall-main-20261213-075812.txt"
}

check("files: the oldest beyond 20 go, whatever their kind") {
    var names = (0..<22).map { i in
        "galaxy-stall-\(i.isMultiple(of: 2) ? "main" : "socket")-\(stamp(i)).txt"
    }
    names += ["notes.txt", "galaxy-stall-by-hand.txt"]
    let doomed = Set(StallCaptureBudget.prunable(names.shuffled()))
    return doomed == ["galaxy-stall-main-\(stamp(0)).txt", "galaxy-stall-socket-\(stamp(1)).txt"]
}

check("files: pruning a folder keeps the newest 20 and nothing else changes") {
    let folder = tempFolder()
    let fm = FileManager.default
    for i in 0..<23 {
        fm.createFile(atPath: folder.appendingPathComponent("galaxy-stall-main-\(stamp(i)).txt").path,
                      contents: Data("x".utf8))
    }
    fm.createFile(atPath: folder.appendingPathComponent("notes.txt").path, contents: Data())
    StallCaptureBudget.prune(folder: folder)
    let left = Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
    let kept = Set((3..<23).map { "galaxy-stall-main-\(stamp($0)).txt" })
    return left == kept.union(["notes.txt"])
}

// MARK: - Requests

check("requests: a quick request reads received, main, reply") {
    StallPolicy.requestLine(event: "session.status", toMain: 0.01, total: 0.03, clientGone: false)
        == "session.status: received → main +0.01s → reply +0.03s"
}

check("requests: one over a second is SLOW") {
    StallPolicy.requestLine(event: "session.send", toMain: 6.4, total: 6.52, clientGone: false)
        == "SLOW session.send: received → main +6.40s → reply +6.52s"
}

check("requests: a reply nobody read says the client was gone") {
    StallPolicy.requestLine(event: "session.send", toMain: 6.4, total: 6.52, clientGone: true)
        == "SLOW session.send: received → main +6.40s → client gone +6.52s"
}

check("requests: an acked request reads received, ack, main, reply") {
    StallPolicy.requestLine(event: "session.send", toAck: 0.01, toMain: 0.02, total: 0.05, clientGone: false)
        == "session.send: received → ack +0.01s → main +0.02s → reply +0.05s"
}

check("requests: one refused past its deadline says expired") {
    StallPolicy.requestLine(event: "session.send", toMain: nil, expired: true, total: 0.01, clientGone: false)
        == "session.send: received → expired → reply +0.01s"
        && StallPolicy.requestLine(
            event: "session.send", toAck: 1.4, toMain: nil, expired: true, total: 1.41, clientGone: false)
        == "SLOW session.send: received → ack +1.40s → expired → reply +1.41s"
}

check("requests: a trace carries its ack and its refusal into the line") {
    let acked = RequestTrace(event: "session.send", at: 10)
    acked.markAck(at: 10.01)
    acked.markMainStart(at: 10.02)
    let refused = RequestTrace(event: "session.lock", at: 10)
    refused.markExpired()
    return acked.finish(clientGone: false, at: 10.05)
        == "session.send: received → ack +0.01s → main +0.02s → reply +0.05s"
        && refused.finish(clientGone: false, at: 10.01) == "session.lock: received → expired → reply +0.01s"
}

check("requests: a second exactly is not SLOW") {
    !StallPolicy.requestLine(event: "file_set.list", toMain: 0.9, total: 1.0, clientGone: false)
        .hasPrefix("SLOW")
}

check("requests: the waited clause counts and names them") {
    StallPolicy.requestsClause([]) == nil
        && StallPolicy.requestsClause(["session.status"]) == "1 request waited: session.status"
        && StallPolicy.requestsClause(["session.send", "session.status"])
            == "2 requests waited: session.send, session.status"
}

check("requests: a request waited on a stall it overlapped before reaching main") {
    let trace = RequestTrace(event: "session.send", at: 10)
    trace.markMainStart(at: 15)
    let late = RequestTrace(event: "session.list", at: 20)
    return trace.waited(from: 12, to: 14) && !trace.waited(from: 16, to: 18)
        && !late.waited(from: 12, to: 14)
}

check("requests: a request answered off main never waited on a stall") {
    let read = RequestTrace(event: "session.status", at: 10)
    read.markOffMain()
    _ = read.finish(clientGone: false, at: 10.01)
    return !read.waited(from: 9, to: 14)
}

// MARK: - Watchdog

let blocked = watch(
    blockMain: 2.5, for: 3.6,
    requests: {
        let book = RequestTraceBook()
        let early = RequestTrace(event: "session.list")
        early.markMainStart()
        book.add(early)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            book.add(RequestTrace(event: "session.status"))
        }
        return book
    }(),
    appState: { "app active=no, window visible=no" }
)
let mainSeconds = durations(blocked.lines, "main thread blocked")
let mainEnd = blocked.lines.first { $0.hasPrefix("main thread blocked ") && $0.contains("s (") }

check("watchdog: a 2.5s main block is one stall of 2.3–3.0s") {
    mainSeconds.count == 1 && (2.3...3.0).contains(mainSeconds[0])
}

check("watchdog: its start is logged once") {
    blocked.lines.filter { $0.hasPrefix("main thread blocked, no answer for ") }.count == 1
}

check("watchdog: it asks for exactly one sample, named for the main thread") {
    blocked.captures.count == 1
        && blocked.captures[0].lastPathComponent.hasPrefix("galaxy-stall-main-")
        && blocked.captures[0].deletingLastPathComponent().path == blocked.folder.path
}

check("watchdog: the stall line names the sample and the other queues") {
    guard let line = mainEnd, let file = blocked.captures.first else { return false }
    return line.contains("(socket queue ok, pool ok, watchdog on time)")
        && line.hasSuffix("; sample → stalls/\(file.lastPathComponent)")
}

check("watchdog: the stall line carries app state, load and the waiting request") {
    guard let line = mainEnd else { return false }
    return line.contains("; app active=no, window visible=no; load ")
        && line.contains("; 1 request waited: session.status;")
}

check("watchdog: a main stall is not also a socket-queue stall") {
    durations(blocked.lines, "socket queue blocked").isEmpty
}

let brief = watch(blockMain: 0.5, for: 1.5)

check("watchdog: a 0.5s main block logs nothing and samples nothing") {
    brief.lines.isEmpty && brief.captures.isEmpty
}

let socketStall = watch(blockSocket: 2.5, for: 3.6)
let socketSeconds = durations(socketStall.lines, "socket queue blocked")

check("watchdog: a blocked socket queue is a socket-queue stall") {
    socketSeconds.count == 1 && (2.3...3.0).contains(socketSeconds[0])
}

check("watchdog: main answered through it") {
    durations(socketStall.lines, "main thread blocked").isEmpty
        && socketStall.lines.contains { $0.hasPrefix("socket queue blocked ") && $0.contains("(main thread ok,") }
}

check("watchdog: a socket-queue stall samples too, named for it") {
    socketStall.captures.count == 1
        && socketStall.captures[0].lastPathComponent.hasPrefix("galaxy-stall-socket-")
}

// MARK: - Result

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
