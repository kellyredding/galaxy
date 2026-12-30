import Foundation

// Sandboxed smoke check for the stall watchdog. Runs as its own process, with
// the log sink, the capturer and the capture folder injected, so nothing here
// reaches galaxy.log, ~/.claude/galaxy or /usr/bin/sample. Run via `make smoke`.
// Exits non-zero if any check fails.
//
// The watchdog cases block this process's real main queue, and a stand-in for
// the socket listener's queue, for seconds at a time: about twenty seconds in
// all. A pause is stood in for by moving the watchdog's clock ahead.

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

/// Runs the main run loop, which drains the main queue, until `seconds` pass
/// and `done` holds, giving up on `done` 30 seconds later.
func pumpMain(for seconds: TimeInterval, until done: () -> Bool = { true }) {
    let deadline = Date(timeIntervalSinceNow: seconds)
    let giveUp = deadline.addingTimeInterval(30)
    let keepAlive = Timer(timeInterval: 0.05, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: .default)
    while Date() < deadline || (!done() && Date() < giveUp) {
        _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    keepAlive.invalidate()
}

/// What a block actually did, on the watchdog's clock: when its probe went
/// out, when it held its queue from and to, and the CPU its thread got.
struct Held {
    let sent: TimeInterval
    let from: TimeInterval
    let to: TimeInterval
    let cpu: TimeInterval?
    /// Real seconds from the start of the watch to the queue's release.
    let releasedAfter: TimeInterval
    /// When the probe behind the block was answered, a while after `to` on a
    /// loaded machine.
    var answered: TimeInterval?

    var span: TimeInterval { to - from }
    var unanswered: TimeInterval { (answered ?? to) - sent }
}

func threadCPU() -> TimeInterval? {
    StallCPUReader.thread(pthread_mach_thread_np(pthread_self())).cpu
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt = StallClock.now()
    private var _lines: [String] = []
    private var _loggedAt: [TimeInterval] = []
    private var _captures: [URL] = []
    private var _held: [String: Held] = [:]
    private var mainBlock: TimeInterval?
    private var socketBlock: TimeInterval?
    private var skipped: TimeInterval = 0
    private var pauses: [TimeInterval]
    private var armed: (thread: Thread, seconds: TimeInterval)?
    private var ticksSincePause = 0
    private let blocksMain: Bool
    private var holdingMain = false

    init(blockMain: TimeInterval?, blockSocket: TimeInterval?, pauses: [TimeInterval]) {
        mainBlock = blockMain
        socketBlock = blockSocket
        blocksMain = blockMain != nil
        self.pauses = pauses
    }

    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    /// Real seconds from the start of the watch to each line.
    var loggedAt: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _loggedAt }
    var captures: [URL] { lock.lock(); defer { lock.unlock() }; return _captures }
    var held: [String: Held] { lock.lock(); defer { lock.unlock() }; return _held }

    /// Runs `body`, which blocks this queue, recording what it held as `kind`.
    func hold(_ kind: String, sent: TimeInterval, _ body: () -> Void) {
        if kind == "main" { lock.lock(); holdingMain = true; lock.unlock() }
        let cpuBefore = threadCPU()
        let from = now()
        body()
        let to = now()
        let cpuAfter = threadCPU()
        let cpu = cpuBefore.flatMap { before in cpuAfter.map { $0 - before } }
        let held = Held(sent: sent, from: from, to: to, cpu: cpu, releasedAfter: StallClock.now() - startedAt)
        lock.lock()
        _held[kind] = held
        lock.unlock()
    }

    /// Called after each probe's answer: the first behind a block ends it.
    func answered(_ kind: String) {
        let time = now()
        lock.lock(); defer { lock.unlock() }
        if _held[kind]?.answered == nil { _held[kind]?.answered = time }
    }

    func log(_ line: String) {
        lock.lock()
        _lines.append(line)
        _loggedAt.append(StallClock.now() - startedAt)
        lock.unlock()
    }

    func capture(_ file: URL) { lock.lock(); _captures.append(file); lock.unlock() }

    /// The watchdog's clock, moved ahead to stand in for the whole process
    /// pausing.
    func now() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        let time = StallClock.now() + skipped
        // After this reading, so the watchdog sleeps its tick and wakes late.
        if let pause = armed, pause.thread === Thread.current {
            skipped += pause.seconds
            armed = nil
        }
        return time
    }

    /// Called on the watchdog thread by each tick's pool ping: arms the next
    /// pause once three ticks have passed, with main held if it is to be.
    func ticked() {
        lock.lock(); defer { lock.unlock() }
        ticksSincePause += 1
        guard ticksSincePause >= 3, !pauses.isEmpty, holdingMain || !blocksMain else { return }
        armed = (Thread.current, pauses.removeFirst())
        ticksSincePause = 0
    }

    /// Every pause stood in, and the ticks after the last to log or fold it.
    var pausesTaken: Bool { lock.lock(); defer { lock.unlock() }; return pauses.isEmpty && ticksSincePause >= 3 }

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

/// Holds this queue for `seconds` and then until `released`, for 30 at most.
/// Spinning on the CPU, unlike `Thread.sleep`, it also holds on until the
/// thread has had CPU to show for it.
func block(for seconds: TimeInterval, spinning: Bool, until released: () -> Bool) {
    let start = StallClock.now()
    let cpuBefore = threadCPU() ?? 0
    while StallClock.now() - start < 30 {
        let worked = !spinning || (threadCPU() ?? 0) - cpuBefore >= 0.5
        if StallClock.now() - start >= seconds, worked, released() { return }
        if !spinning { Thread.sleep(forTimeInterval: 0.02) }
    }
}

func watch(
    blockMain: TimeInterval? = nil,
    spinMain: Bool = false,
    blockSocket: TimeInterval? = nil,
    for seconds: TimeInterval,
    requests: RequestTraceBook = RequestTraceBook(),
    appState: (() -> String)? = nil,
    busyState: (() -> String)? = nil,
    priorityEvery: TimeInterval = StallPriorityCadence.every,
    pauses: [TimeInterval] = [],
    meanwhile: (() -> Void)? = nil,
    release: @escaping (Recorder) -> Bool = { _ in true },
    until done: (Recorder) -> Bool = { _ in true }
) -> (lines: [String], loggedAt: [TimeInterval], captures: [URL], folder: URL, held: [String: Held]) {
    let recorder = Recorder(blockMain: blockMain, blockSocket: blockSocket, pauses: pauses)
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
            if let length = recorder.takeMainBlock() {
                let sent = recorder.now()
                DispatchQueue.main.async {
                    recorder.hold("main", sent: sent) {
                        block(for: length, spinning: spinMain) { release(recorder) }
                    }
                }
                meanwhile?()
            }
            DispatchQueue.main.async { answer(); recorder.answered("main") }
        },
        poolProbe: { answer in
            recorder.ticked()
            DispatchQueue.global(qos: .userInitiated).async(execute: answer)
        },
        appState: appState,
        busyState: busyState,
        priorityEvery: priorityEvery,
        clock: { recorder.now() }
    )
    dog.setSocketProbe { answer in
        if let length = recorder.takeSocketBlock() {
            let sent = recorder.now()
            standIn.async {
                recorder.hold("socket", sent: sent) {
                    block(for: length, spinning: false) { release(recorder) }
                }
            }
        }
        standIn.async { answer(); recorder.answered("socket") }
    }
    dog.start()
    pumpMain(for: seconds, until: { done(recorder) })
    dog.stop()
    pumpMain(for: 0.3)
    return (recorder.lines, recorder.loggedAt, recorder.captures, folder, recorder.held)
}

/// A stall's reported length is how long its queue went unanswered, give or
/// take the watchdog's tick, however late a loaded machine ran the block.
func reportsUnanswered(_ seconds: Double, _ held: Held?) -> Bool {
    guard let held else { return false }
    return abs(seconds - held.unanswered) <= StallPolicy.tick
}

/// The main CPU and the span it was measured over, from a line's CPU clause.
func mainCPU(_ line: String) -> (cpu: Double, span: Double)? {
    guard let range = line.range(of: "main CPU ") else { return nil }
    let words = line[range.upperBound...].split(separator: " ")
    let number = { (word: Substring) in Double(word.trimmingCharacters(in: CharacterSet(charactersIn: "s,;"))) }
    guard words.count >= 3, words[1] == "of", let cpu = number(words[0]), let span = number(words[2])
    else { return nil }
    return (cpu, span)
}

/// The priorities a line gives for `who` ("main" or "watchdog"), one or two.
func priorities(_ line: String, _ who: String) -> [Int]? {
    guard let range = line.range(of: "\(who) prio ") else { return nil }
    let word = line[range.upperBound...].prefix { $0 != "," && $0 != ";" }
    let values = word.split(separator: "→").compactMap { Int($0) }
    return values.isEmpty ? nil : values
}

func plausiblePriorities(_ line: String) -> Bool {
    guard let main = priorities(line, "main"), let watchdog = priorities(line, "watchdog") else { return false }
    return (main + watchdog).allSatisfy { (1...127).contains($0) }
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
        && lines[1].line
            == "whole process paused 1.20s (1 late tick, worst 1.20s); 1 earlier pause not logged, 1.20s in all"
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
        && lines[1].line.hasSuffix("; 2 earlier pauses not logged, 2.40s in all")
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

check("pauses: one of 2s or more is logged at once, inside the spacing, with the count before it") {
    let lines = pauseLines([
        lateTick, onTime,
        (0, 10), lateTick, onTime,
        (0, 10), (2.5, 0.25), onTime,
    ])
    return lines.count == 2
        && lines[1].line
            == "whole process paused 2.50s (1 late tick, worst 2.50s); 1 earlier pause not logged, 1.20s in all"
}

check("pauses: one just under 2s inside the spacing is still folded") {
    pauseLines([lateTick, onTime, (0, 10), (1.99, 0.25), onTime]).count == 1
}

check("pauses: stopping logs the pauses folded since the last line, once") {
    var fold = StallPauseFold()
    _ = fold.tick(lateness: 1.2, now: 1000)
    _ = fold.tick(lateness: 0, now: 1000.25)
    _ = fold.tick(lateness: 1.5, now: 1010)
    _ = fold.tick(lateness: 0, now: 1010.25)
    _ = fold.tick(lateness: 1.1, now: 1020)
    _ = fold.tick(lateness: 0, now: 1020.25)
    return fold.flush() == "whole process paused 2.60s in 2 pauses not logged till stop (worst 1.50s)"
        && fold.flush() == nil
}

check("pauses: stopping mid-pause logs it, with any folded before it") {
    var fold = StallPauseFold()
    _ = fold.tick(lateness: 1.2, now: 1000)
    _ = fold.tick(lateness: 0, now: 1000.25)
    _ = fold.tick(lateness: 1.2, now: 1010)
    _ = fold.tick(lateness: 0, now: 1010.25)
    _ = fold.tick(lateness: 1.3, now: 1020)
    return fold.flush()
        == "whole process paused 1.30s (1 late tick, worst 1.30s) until stop; 1 earlier pause not logged, 1.20s in all"
}

check("pauses: stopping with nothing pending logs nothing") {
    var fold = StallPauseFold()
    _ = fold.tick(lateness: 1.2, now: 1000)
    _ = fold.tick(lateness: 0, now: 1000.25)
    return fold.flush() == nil
}

// MARK: - CPU and priority

check("cpu: the clause gives main and process CPU over the span, and both priorities") {
    let start = StallCPUReading(at: 10, mainCPU: 1, mainPriority: 46, watchdogPriority: 47, processCPU: 2)
    let end = StallCPUReading(at: 13.3, mainCPU: 4.1, mainPriority: 4, watchdogPriority: 47, processCPU: 7.2)
    return StallPolicy.cpuClause(from: start, to: end)
        == "main CPU 3.10s of 3.30s, process CPU 5.20s, main prio 46→4, watchdog prio 47"
}

check("cpu: what couldn't be read is left out") {
    let start = StallCPUReading(at: 10, mainCPU: nil, mainPriority: nil, watchdogPriority: 47, processCPU: 2)
    let end = StallCPUReading(at: 11, mainCPU: nil, mainPriority: nil, watchdogPriority: 47, processCPU: 2.5)
    let none = StallCPUReading(at: 11, mainCPU: nil, mainPriority: nil, watchdogPriority: nil, processCPU: nil)
    return StallPolicy.cpuClause(from: start, to: end) == "process CPU 0.50s, watchdog prio 47"
        && StallPolicy.cpuClause(from: none, to: none) == nil
}

check("cpu: this thread reads back its CPU time and a priority") {
    let port = pthread_mach_thread_np(pthread_self())
    let ownCPU = { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000 }
    let from = ownCPU()
    let before = StallCPUReader.thread(port)
    // Spin for CPU got, however long that takes; the sleep parts it from wall time.
    Thread.sleep(forTimeInterval: 0.1)
    while ownCPU() - from < 0.1 {}
    let after = StallCPUReader.thread(port)
    let got = ownCPU() - from
    guard let start = before.cpu, let end = after.cpu, let priority = after.priority,
          let process = StallCPUReader.processCPU()
    else { return false }
    return abs(end - start - got) <= 0.01 && (1...127).contains(priority) && process >= end - 0.01
}

/// The send rights this task holds for a port.
func sendRights(_ port: mach_port_t) -> mach_port_urefs_t? {
    var refs: mach_port_urefs_t = 0
    let result = mach_port_get_refs(mach_task_self_, port, mach_port_right_t(MACH_PORT_RIGHT_SEND), &refs)
    return result == KERN_SUCCESS ? refs : nil
}

check("cpu: the main thread's port is borrowed, so there's no right to release") {
    let port = pthread_mach_thread_np(pthread_self())
    guard let before = sendRights(port) else { return false }
    for _ in 0..<3 { _ = pthread_mach_thread_np(pthread_self()) }
    let borrowed = sendRights(port)
    // The control: mach_thread_self does add a right, which is released here.
    let owned = mach_thread_self()
    let withOwned = sendRights(port)
    mach_port_deallocate(mach_task_self_, owned)
    return owned == port && borrowed == before && withOwned == before + 1 && sendRights(port) == before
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

let requestBook: RequestTraceBook = {
    let book = RequestTraceBook()
    let early = RequestTrace(event: "session.list")
    early.markMainStart()
    book.add(early)
    return book
}()

let blocked = watch(
    blockMain: 2.5, for: 3.6,
    requests: requestBook,
    appState: { "app active=no, window visible=no" },
    // Arrives once main's block is queued, so it waits out the whole stall.
    meanwhile: { requestBook.add(RequestTrace(event: "session.status")) },
    release: { !$0.captures.isEmpty },
    until: { !durations($0.lines, "main thread blocked").isEmpty }
)
let mainSeconds = durations(blocked.lines, "main thread blocked")
let mainEnd = blocked.lines.first { $0.hasPrefix("main thread blocked ") && $0.contains("s (") }

check("watchdog: a 2.5s main block is one stall, as long as main went unanswered") {
    guard let held = blocked.held["main"] else { return false }
    return mainSeconds.count == 1 && held.span >= 2.49 && reportsUnanswered(mainSeconds[0], held)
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
    // Whether the watchdog woke on time is the machine's doing, not the line's.
    return line.contains("(socket queue ok, pool ok, watchdog ")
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

check("watchdog: a main thread asleep through its stall shows next to no main CPU") {
    guard let line = mainEnd, let reading = mainCPU(line), let held = blocked.held["main"] else { return false }
    return reading.cpu < 0.2 && reading.span >= held.span - 0.01
}

check("watchdog: the stall's start and end lines give plausible priorities") {
    let start = blocked.lines.first { $0.hasPrefix("main thread blocked, no answer for ") }
    guard let start, let end = mainEnd else { return false }
    return mainCPU(start) != nil && plausiblePriorities(start) && plausiblePriorities(end)
}

let busy = watch(blockMain: 2.5, spinMain: true, for: 3.6,
                 release: { !$0.captures.isEmpty },
                 until: { !durations($0.lines, "main thread blocked").isEmpty })
let busyEnd = busy.lines.first { $0.hasPrefix("main thread blocked ") && $0.contains("s (") }

check("watchdog: a main thread spinning through its stall shows the CPU the thread got") {
    guard let line = busyEnd, let reading = mainCPU(line), let got = busy.held["main"]?.cpu,
          let asleep = mainEnd.flatMap(mainCPU)
    else { return false }
    return abs(reading.cpu - got) <= 0.1 && reading.cpu >= asleep.cpu + 0.3 && reading.cpu <= reading.span + 0.05
}

/// The worst late tick a pause line names: the pause stood in, plus however
/// late a loaded machine woke the watchdog on top of it.
func worstTick(_ line: String) -> Double {
    guard let range = line.range(of: "worst ") else { return 0 }
    return Double(line[range.upperBound...].prefix { $0 != "s" }) ?? 0
}

let folded = watch(for: 2.0, appState: { "app active=yes, window visible=yes" },
                   pauses: [1.2, 1.2], until: { $0.pausesTaken })
let foldedPauses = folded.lines.filter { $0.hasPrefix("whole process paused ") }

check("watchdog: a pause folded inside the spacing is logged when the watchdog stops") {
    foldedPauses.count == 2
        && foldedPauses[0].contains(" (1 late tick, ")
        && foldedPauses[1].contains(" in 1 pause not logged till stop (")
        && foldedPauses.allSatisfy { worstTick($0) >= 1.2 }
        && foldedPauses[1].contains("; app active=yes, window visible=yes; load ")
}

check("watchdog: a pause line gives CPU and priorities") {
    guard let line = foldedPauses.first else { return false }
    return mainCPU(line) != nil && line.contains(", process CPU ") && plausiblePriorities(line)
}

let long = watch(for: 2.0, pauses: [1.2, 2.5], until: { $0.pausesTaken })
let longPauses = long.lines.filter { $0.hasPrefix("whole process paused ") }

check("watchdog: a pause of 2s or more inside the spacing is logged at once") {
    longPauses.count == 2 && longPauses[1].contains(" (1 late tick, ")
        && worstTick(longPauses[1]) >= 2.5 && !longPauses[1].contains("till stop")
}

// Main is held until the line is written, or for 30 seconds if it never is.
let asleep = watch(
    blockMain: 2.5, for: 2.8, appState: { "app active=no, window visible=no" }, pauses: [1.2],
    release: { recorder in recorder.lines.contains { $0.hasPrefix("whole process paused ") } },
    until: { $0.pausesTaken && $0.held["main"] != nil })

check("watchdog: a line with app state is written when seen, not when main frees up") {
    guard let index = asleep.lines.firstIndex(where: { $0.hasPrefix("whole process paused ") }),
          let held = asleep.held["main"]
    else { return false }
    return asleep.loggedAt[index] < held.releasedAfter
}

let brief = watch(blockMain: 0.5, for: 1.5, until: { $0.held["main"] != nil })

check("watchdog: a 0.5s main block logs nothing and samples nothing") {
    guard let held = brief.held["main"] else { return false }
    // A machine that stretched the block toward a second made a stall of it.
    return held.unanswered >= StallPolicy.blockedAfter - StallPolicy.tick
        || brief.captures.isEmpty && brief.lines.allSatisfy { $0.hasPrefix("whole process paused ") }
}

let socketStall = watch(blockSocket: 2.5, for: 3.6,
                        release: { !$0.captures.isEmpty },
                        until: { !durations($0.lines, "socket queue blocked").isEmpty })
let socketSeconds = durations(socketStall.lines, "socket queue blocked")

check("watchdog: a blocked socket queue is a socket-queue stall, as long as it went unanswered") {
    guard let held = socketStall.held["socket"] else { return false }
    return socketSeconds.count == 1 && held.span >= 2.49 && reportsUnanswered(socketSeconds[0], held)
}

check("watchdog: main answered through it") {
    durations(socketStall.lines, "main thread blocked").isEmpty
        && socketStall.lines.contains { $0.hasPrefix("socket queue blocked ") && $0.contains("(main thread ok,") }
}

check("watchdog: a socket-queue stall samples too, named for it") {
    socketStall.captures.count == 1
        && socketStall.captures[0].lastPathComponent.hasPrefix("galaxy-stall-socket-")
}

// MARK: - Priority line

check("priority: the first line comes one interval after the start, then one per interval") {
    var cadence = StallPriorityCadence()
    let due = [1000, 1299.9, 1300, 1301, 1599.9, 1600.1, 1650].map { cadence.isDue(at: $0) }
    return cadence.every == 300 && due == [false, false, true, false, false, true, false]
}

check("priority: a late tick brings one line, never a burst") {
    var cadence = StallPriorityCadence()
    let due = [1000, 2500, 2501, 2799.9, 2800].map { cadence.isDue(at: $0) }
    return due == [false, true, false, false, true]
}

check("priority: the head gives both priorities, or says what couldn't be read") {
    let both = StallCPUReading(at: 1, mainCPU: nil, mainPriority: 4, watchdogPriority: 31, processCPU: nil)
    let neither = StallCPUReading(at: 1, mainCPU: nil, mainPriority: nil, watchdogPriority: nil, processCPU: nil)
    return StallPolicy.priorityHead(both) == "priority: main prio 4, watchdog prio 31"
        && StallPolicy.priorityHead(neither) == "priority: unreadable"
}

let cadenced = watch(
    for: 1.7, appState: { "app active=no, window visible=no" },
    busyState: { "busy activity held, 2 in a turn, 1 with only agents running" }, priorityEvery: 0.5,
    until: { recorder in recorder.lines.filter { $0.hasPrefix("priority: ") }.count >= 3 })
let priorityLines = cadenced.lines.filter { $0.hasPrefix("priority: ") }

check("priority: the watchdog logs one line per interval") {
    // Late ticks only space the lines further, so none may come early.
    let at = zip(cadenced.lines, cadenced.loggedAt).filter { $0.0.hasPrefix("priority: ") }.map { $0.1 }
    return at.count >= 3 && at.enumerated().allSatisfy { $0.element >= Double($0.offset + 1) * 0.5 }
        && cadenced.lines.allSatisfy { $0.hasPrefix("priority: ") || $0.hasPrefix("whole process paused ") }
}

check("priority: the line gives both priorities, app state, the busy activity and load") {
    guard let line = priorityLines.first else { return false }
    return plausiblePriorities(line)
        && line.contains(
            "; app active=no, window visible=no; busy activity held, 2 in a turn, 1 with only agents running; load ")
}

// MARK: - Busy activity

final class PendingRelease {
    let at: TimeInterval
    let work: () -> Void
    var cancelled = false

    init(at: TimeInterval, work: @escaping () -> Void) {
        self.at = at
        self.work = work
    }
}

/// Stands in for the process's activities and the main queue's timer, so no
/// check takes a real activity.
final class FakeActivities {
    var begun = 0
    var ended = 0
    var live: [NSObject] = []
    var lines: [String] = []
    var now: TimeInterval = 0
    var pending: [PendingRelease] = []
    var waiting: [PendingRelease] { pending.filter { !$0.cancelled } }

    func make() -> BusyActivity {
        BusyActivity(
            activities: BusyActivity.Activities(
                begin: { [self] in
                    begun += 1
                    let token = NSObject()
                    live.append(token)
                    return token
                },
                end: { [self] token in
                    ended += 1
                    live.removeAll { $0 === token }
                }),
            log: { [self] in lines.append($0) },
            schedule: { [self] delay, work in
                let item = PendingRelease(at: now + delay, work: work)
                pending.append(item)
                return { item.cancelled = true }
            },
            now: { [self] in now })
    }

    func advance(_ seconds: TimeInterval) {
        now += seconds
        let due = pending.filter { !$0.cancelled && $0.at <= now }
        pending.removeAll { $0.cancelled || $0.at <= now }
        for item in due { item.work() }
    }
}

let sessionIDs = (0..<4).map { _ in UUID() }

/// Session `n`, the same one from call to call. `live` counts its agents, the
/// `waiting` ones included, as the agents database does; `wrote` stands for
/// when a working one last wrote.
func session(
    _ n: Int, inTurn: Bool = false, live: Int = 0, waiting: Int = 0, wrote: Int? = nil,
    exited: Bool = false
) -> BusySessions.State {
    BusySessions.State(
        id: sessionIDs[n], inTurn: inTurn,
        agents: LiveAgents(live: live, waiting: waiting, tasks: []),
        lastAgentWrite: wrote, exited: exited)
}

extension BusyActivity {
    func update(_ states: BusySessions.State...) { update(sessions: states) }

    /// `count` sessions in a turn and nothing else.
    func update(turns count: Int) {
        update(sessions: (0..<count).map { session($0, inTurn: true) })
    }
}

check("busy: the process activity is user-initiated and lets the Mac sleep and the display dim") {
    let options = BusyActivity.options
    return options == .userInitiatedAllowingIdleSystemSleep
        && !options.contains(.idleSystemSleepDisabled)
        && !options.contains(.idleDisplaySleepDisabled)
        && options.contains(.automaticTerminationDisabled)
}

check("busy: no session busy takes nothing") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 0)
    fake.advance(60)
    return fake.begun == 0 && fake.lines.isEmpty
        && busy.status == "busy activity not held, 0 in a turn, 0 with only agents running"
}

check("busy: one session busy begins the activity once") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 1)
    busy.update(turns: 1)
    return fake.begun == 1 && fake.live.count == 1
        && fake.lines == ["busy activity began, 1 in a turn, 0 with only agents running"]
        && busy.status == "busy activity held, 1 in a turn, 0 with only agents running"
}

check("busy: two busy then one idle still holds it") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 1)
    busy.update(turns: 2)
    busy.update(turns: 1)
    fake.advance(60)
    return fake.begun == 1 && fake.ended == 0 && fake.lines.count == 1
        && busy.status == "busy activity held, 1 in a turn, 0 with only agents running"
}

check("busy: all idle ends it after the debounce, not before") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 1)
    busy.update(turns: 0)
    fake.advance(BusyActivity.releaseAfter - 0.1)
    let heldThrough = fake.ended == 0
        && busy.status == "busy activity held, 0 in a turn, 0 with only agents running"
    fake.advance(0.2)
    return heldThrough && fake.ended == 1 && fake.live.isEmpty
        && fake.lines == [
            "busy activity began, 1 in a turn, 0 with only agents running",
            "busy activity ended, no session busy for 5s",
        ]
        && busy.status == "busy activity not held, 0 in a turn, 0 with only agents running"
}

check("busy: busy again within the debounce keeps it, with no end or begin") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 1)
    busy.update(turns: 0)
    fake.advance(3)
    busy.update(turns: 1)
    fake.advance(30)
    let kept = fake.begun == 1 && fake.ended == 0 && fake.lines.count == 1
    busy.update(turns: 0)
    fake.advance(BusyActivity.releaseAfter - 0.1)
    let stillHeld = fake.ended == 0
    fake.advance(0.2)
    return kept && stillHeld && fake.begun == 1 && fake.ended == 1
}

check("busy: idle repeated during the debounce doesn't restart it") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 1)
    busy.update(turns: 0)
    fake.advance(3)
    busy.update(turns: 0)
    fake.advance(2.1)
    return fake.ended == 1 && fake.pending.isEmpty
}

check("busy: quitting ends it at once and takes no more") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 2)
    busy.terminate()
    busy.update(turns: 1)
    busy.terminate()
    return fake.begun == 1 && fake.ended == 1 && fake.live.isEmpty
        && fake.lines.last == "busy activity ended at quit, 2 in a turn, 0 with only agents running"
        && busy.status == "busy activity not held, 2 in a turn, 0 with only agents running"
}

check("busy: quitting during the debounce ends it once, and the release never fires") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 1)
    busy.update(turns: 0)
    fake.advance(1)
    busy.terminate()
    fake.advance(10)
    return fake.ended == 1
        && fake.lines.last == "busy activity ended at quit, 0 in a turn, 0 with only agents running"
}

check("busy: quitting with nothing held logs nothing") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(turns: 0)
    busy.terminate()
    return fake.ended == 0 && fake.lines.isEmpty
}

check("busy: a driver's message begins it off main while main is blocked, and main ends it") {
    let fake = FakeActivities()
    let busy = fake.make()
    let begun = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        busy.beginEarly()
        begun.signal()
    }
    let atOnce = begun.wait(timeout: .now() + 30) == .success
        && fake.begun == 1
        && busy.status == "busy activity held, 0 in a turn, 0 with only agents running"
    busy.update(turns: 1)
    busy.update(turns: 0)
    fake.advance(BusyActivity.releaseAfter + 0.1)
    return atOnce && fake.begun == 1 && fake.ended == 1 && fake.live.isEmpty
        && fake.lines == [
            "busy activity began early, a driver's message arrived",
            "busy activity ended, no session busy for 5s",
        ]
}

check("busy: agents working and no turn hold it") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 14))
    fake.advance(60)
    return fake.begun == 1 && fake.ended == 0
        && fake.lines == ["busy activity began, 0 in a turn, 1 with only agents running"]
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
}

check("busy: it ends 5s after the last agent finishes, a turn already over") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, inTurn: true, live: 2))
    busy.update(session(0, live: 2))
    fake.advance(60)
    busy.update(session(0, live: 1))
    fake.advance(60)
    let heldForAgents = fake.ended == 0
    busy.update(session(0))
    fake.advance(BusyActivity.releaseAfter - 0.1)
    let heldThrough = fake.ended == 0
    fake.advance(0.2)
    return heldForAgents && heldThrough && fake.begun == 1 && fake.ended == 1 && fake.waiting.isEmpty
        && fake.lines.last == "busy activity ended, no session busy for 5s"
}

check("busy: agents only waiting on background work don't hold it, a working one among them does") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 2, waiting: 2))
    let onlyWaiting = fake.begun == 0 && fake.waiting.isEmpty
    busy.update(session(0, live: 2, waiting: 1))
    let oneWorking = fake.begun == 1
    busy.update(session(0, live: 2, waiting: 2))
    fake.advance(BusyActivity.releaseAfter + 0.1)
    return onlyWaiting && oneWorking && fake.ended == 1
}

check("busy: quiet agents stop counting after an hour, and a change takes it again") {
    let limit = BusySessions.quietAgentsLimit
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 3))
    fake.advance(limit - 1)
    // The minute's reconcile reporting the same count is not a change.
    busy.update(session(0, live: 3))
    let heldToTheHour = fake.ended == 0
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
    fake.advance(1)
    let stoppedCounting = busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
        + "1 not counted, agents quiet for 60m"
    fake.advance(BusyActivity.releaseAfter)
    let letGo = fake.ended == 1 && fake.live.isEmpty && fake.waiting.isEmpty
    busy.update(session(0, live: 3))
    let stayedGone = fake.begun == 1
    busy.update(session(0, live: 2))
    return limit == 3600 && heldToTheHour && stoppedCounting && letGo && stayedGone
        && fake.begun == 2 && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
}

check("busy: an agent that keeps writing counts well past an hour, its count unchanged") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: 1))
    // Two and a half hours, with a write every 50 minutes.
    for wrote in 2...4 {
        fake.advance(50 * 60)
        busy.update(session(0, live: 1, wrote: wrote))
    }
    return fake.begun == 1 && fake.ended == 0 && fake.lines.count == 1
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
}

check("busy: an agent that stops writing lets go an hour after its last write") {
    let limit = BusySessions.quietAgentsLimit
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(50 * 60)
    busy.update(session(0, live: 1, wrote: 2))
    fake.advance(limit / 2)
    // The minute's reconcile reporting the same write is not a new one.
    busy.update(session(0, live: 1, wrote: 2))
    fake.advance(limit / 2 - 1)
    let held = fake.ended == 0
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
    fake.advance(1)
    let stoppedCounting = busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
        + "1 not counted, agents quiet for 60m"
    fake.advance(BusyActivity.releaseAfter)
    return held && stoppedCounting && fake.ended == 1 && fake.waiting.isEmpty
}

check("busy: a session given up on counts again once an agent writes") {
    let limit = BusySessions.quietAgentsLimit
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(limit)
    fake.advance(BusyActivity.releaseAfter)
    busy.update(session(0, live: 1, wrote: 1))
    let stayedGone = fake.begun == 1 && fake.ended == 1
    busy.update(session(0, live: 1, wrote: 2))
    let back = fake.begun == 2
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
    fake.advance(limit)
    return stayedGone && back && fake.lines.filter { $0.contains("stopped counting") }.count == 2
}

check("busy: writes are only compared, so an older one starts the hour over and none doesn't") {
    let limit = BusySessions.quietAgentsLimit
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: 2))
    fake.advance(limit - 1)
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(limit - 1)
    let olderStartedOver = fake.ended == 0
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
    busy.update(session(0, live: 1, wrote: nil))
    fake.advance(1)
    return olderStartedOver
        && busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
            + "1 not counted, agents quiet for 60m"
}

check("busy: a write reported, then none, then the same again, runs out an hour from the first") {
    let half = BusySessions.quietAgentsLimit / 2
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(half)
    busy.update(session(0, live: 1, wrote: nil))
    fake.advance(60)
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(half - 61)
    let held = busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
    fake.advance(1)
    return held && busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
        + "1 not counted, agents quiet for 60m"
}

check("busy: with no writes reported, agents stop counting an hour after their number last changed") {
    let half = BusySessions.quietAgentsLimit / 2
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: nil))
    fake.advance(half)
    busy.update(session(0, live: 1, wrote: nil))
    fake.advance(half)
    let stoppedCounting = busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
        + "1 not counted, agents quiet for 60m"
    busy.update(session(0, live: 2, wrote: nil))
    return stoppedCounting
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
}

check("busy: a turn alone doesn't start the hour over after a reported write") {
    let half = BusySessions.quietAgentsLimit / 2
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(half)
    busy.update(session(0, inTurn: true, live: 1, wrote: 1))
    fake.advance(60)
    busy.update(session(0, live: 1, wrote: 1))
    fake.advance(half - 60)
    return busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
        + "1 not counted, agents quiet for 60m"
}

check("busy: without a write, only a change in the number of working agents starts the hour over") {
    let limit = BusySessions.quietAgentsLimit
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 2))
    fake.advance(1000)
    // One of the two starts waiting, which leaves one working.
    busy.update(session(0, live: 2, waiting: 1))
    // Past the first hour, which the change replaced.
    fake.advance(limit - 1000)
    fake.advance(BusyActivity.releaseAfter)
    let restarted = fake.ended == 0
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
    // Neither a turn nor other totals with as many working starts it again.
    busy.update(session(0, inTurn: true, live: 2, waiting: 1))
    busy.update(session(0, live: 3, waiting: 2))
    fake.advance(1000 - BusyActivity.releaseAfter - 1)
    let held = fake.ended == 0
    fake.advance(1)
    fake.advance(BusyActivity.releaseAfter)
    return restarted && held && fake.begun == 1 && fake.ended == 1
}

check("busy: short turns don't bring back an agent that has been quiet for an hour") {
    let turnEvery: TimeInterval = 50 * 60
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1))
    // The first turn falls inside the hour.
    fake.advance(turnEvery)
    busy.update(session(0, inTurn: true, live: 1))
    fake.advance(60)
    busy.update(session(0, live: 1))
    fake.advance(BusySessions.quietAgentsLimit - fake.now)
    fake.advance(BusyActivity.releaseAfter)
    var onlyForTurns = fake.live.isEmpty
    for turn in 2...28 {
        fake.advance(TimeInterval(turn) * turnEvery - fake.now)
        let before = fake.live.isEmpty
        busy.update(session(0, inTurn: true, live: 1))
        fake.advance(60)
        let during = fake.live.count == 1
        busy.update(session(0, live: 1))
        fake.advance(BusyActivity.releaseAfter - 0.1)
        let justAfter = fake.live.count == 1
        fake.advance(0.2)
        onlyForTurns = onlyForTurns && before && during && justAfter && fake.live.isEmpty
    }
    return onlyForTurns
        && fake.lines.filter { $0.contains("stopped counting") }
            == ["busy activity stopped counting 1 session, agents quiet for 60m"]
}

check("busy: giving up on agents is logged once, and shown in status only when there are any") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1), session(1, live: 2))
    let quiet = busy.status == "busy activity held, 0 in a turn, 2 with only agents running"
    fake.advance(BusySessions.quietAgentsLimit)
    let shown = busy.status == "busy activity held, 0 in a turn, 0 with only agents running, "
        + "2 not counted, agents quiet for 60m"
    fake.advance(BusyActivity.releaseAfter)
    busy.update(session(0, inTurn: true, live: 1), session(1, live: 2))
    let besideATurn = busy.status == "busy activity held, 1 in a turn, 0 with only agents running, "
        + "1 not counted, agents quiet for 60m"
    busy.update(session(0, live: 1), session(1, live: 2))
    // Agents that finish are not given up on.
    busy.update(session(0), session(1))
    let gone = busy.status == "busy activity held, 0 in a turn, 0 with only agents running"
    return quiet && shown && besideATurn && gone && fake.lines == [
        "busy activity began, 0 in a turn, 2 with only agents running",
        "busy activity stopped counting 2 sessions, agents quiet for 60m",
        "busy activity ended, no session busy for 5s",
        "busy activity began, 1 in a turn, 0 with only agents running",
    ]
}

check("busy: an hour that runs out during a turn is logged when the turn ends") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, inTurn: true, live: 1))
    fake.advance(BusySessions.quietAgentsLimit)
    let quiet = fake.lines.count == 1
        && busy.status == "busy activity held, 1 in a turn, 0 with only agents running"
    busy.update(session(0, live: 1))
    fake.advance(BusyActivity.releaseAfter)
    return quiet && fake.lines == [
        "busy activity began, 1 in a turn, 0 with only agents running",
        "busy activity stopped counting 1 session, agents quiet for 60m",
        "busy activity ended, no session busy for 5s",
    ]
}

check("busy: a session gone from the list is forgotten, and comes back with a fresh hour") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1))
    fake.advance(BusySessions.quietAgentsLimit)
    fake.advance(BusyActivity.releaseAfter)
    busy.update(sessions: [])
    let gone = fake.waiting.isEmpty
        && busy.status == "busy activity not held, 0 in a turn, 0 with only agents running"
    busy.update(session(0, live: 1))
    return gone && fake.begun == 2
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running"
}

/// Held by a timer's work, so a weak reference shows whether the work is.
final class Captured {
    let one = 1
}

// These two are on the real main queue, not the fake's clock.
check("busy: cancelling the main queue's timer lets go of what its work held at once") {
    weak var captured: Captured?
    var runs = 0
    do {
        let held = Captured()
        captured = held
        let cancelLong = BusyActivity.mainQueue(3600) { runs += held.one }
        let cancelShort = BusyActivity.mainQueue(0.05) { runs += held.one }
        cancelLong()
        cancelShort()
    }
    pumpMain(for: 0.3)
    return captured == nil && runs == 0
}

check("busy: the main queue's timer runs work left alone once, and lets go of it after") {
    weak var captured: Captured?
    var runs = 0
    do {
        let held = Captured()
        captured = held
        // The cancel is dropped: the timer must outlast it.
        _ = BusyActivity.mainQueue(0.05) { runs += held.one }
    }
    pumpMain(for: 0.5, until: { runs == 1 && captured == nil })
    return runs == 1 && captured == nil
}

check("busy: a session whose process exited never counts, and lets go with agents running") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 4, exited: true), session(1, inTurn: true, exited: true))
    let neverTaken = fake.begun == 0 && fake.waiting.isEmpty
    busy.update(session(0, live: 4))
    busy.update(session(0, live: 4, exited: true))
    fake.advance(BusyActivity.releaseAfter - 0.1)
    let heldThrough = fake.ended == 0
    fake.advance(0.2)
    return neverTaken && heldThrough && fake.begun == 1 && fake.ended == 1 && fake.waiting.isEmpty
}

check("busy: a turn holds it however long it runs") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, inTurn: true))
    fake.advance(BusySessions.quietAgentsLimit * 24)
    busy.update(session(0, inTurn: true))
    fake.advance(60)
    return fake.ended == 0
        && busy.status == "busy activity held, 1 in a turn, 0 with only agents running"
}

check("busy: a session gone stale beside one still working holds it") {
    let half = BusySessions.quietAgentsLimit / 2
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1), session(1, live: 2))
    fake.advance(half)
    busy.update(session(0, live: 1), session(1, live: 1))
    fake.advance(half)
    let oneCounts = fake.ended == 0
        && busy.status == "busy activity held, 0 in a turn, 1 with only agents running, "
            + "1 not counted, agents quiet for 60m"
    busy.update(session(0, live: 1), session(1))
    fake.advance(BusyActivity.releaseAfter)
    return oneCounts && fake.begun == 1 && fake.ended == 1
}

check("busy: the lines say how many are in a turn and how many have only agents running") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, inTurn: true, live: 2), session(1, live: 1), session(2, live: 3))
    let held = busy.status == "busy activity held, 1 in a turn, 2 with only agents running"
    busy.terminate()
    return held && fake.lines == [
        "busy activity began, 1 in a turn, 2 with only agents running",
        "busy activity ended at quit, 1 in a turn, 2 with only agents running",
    ]
}

check("busy: nothing is scheduled to wake it unless a session counts through its agents") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0), session(1, inTurn: true, live: 2))
    let noneForATurn = fake.waiting.isEmpty
    busy.update(session(1, live: 2))
    busy.update(session(1, live: 2))
    let oneForAgents = fake.waiting.count == 1
    busy.update(session(1))
    let onlyTheRelease = fake.waiting.map(\.at) == [BusyActivity.releaseAfter]
    fake.advance(BusyActivity.releaseAfter)
    return noneForATurn && oneForAgents && onlyTheRelease && fake.waiting.isEmpty
}

check("busy: quitting cancels the wake for agents") {
    let fake = FakeActivities()
    let busy = fake.make()
    busy.update(session(0, live: 1))
    busy.terminate()
    return fake.waiting.isEmpty && fake.ended == 1
}

// The app's side of it needs a running app, so these parts of it are looked for
// in its source.
func appSource(_ path: String) throws -> String {
    let source = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("GalaxyApp/\(path)")
    return try String(contentsOf: source, encoding: .utf8)
}

func withoutComments(_ text: Substring) -> String {
    text.split(separator: "\n")
        .filter { !$0.drop(while: \.isWhitespace).hasPrefix("//") }
        .joined(separator: "\n")
}

check("busy: the app's source decodes reconcile's last write, empty from an older galaxy-agents") {
    let code = withoutComments(try appSource("Models/AgentsQueryService.swift")[...])
    return [
        "case lastWrite = \"last_write\"",
        "lastWrite = try container.decodeIfPresent([String: Int].self, forKey: .lastWrite) ?? [:]",
        "func lastWrite(for ledgerSessionId: Int64) -> Int? {",
        "lastWrite[String(ledgerSessionId)]\n",
    ].allSatisfy { code.contains($0) }
}

check("busy: the app's source keeps the last write unpublished, from reconcile until the process exits") {
    let session = withoutComments(try appSource("Models/Session.swift")[...])
    let coordinator = withoutComments(try appSource("Models/EventCoordinator.swift")[...])
    // Set before the guard that skips a session whose count is unchanged.
    guard let set = coordinator.range(of: "session.setLastAgentWrite(result.lastWrite(for: lsid))"),
          let skip = coordinator.range(of: "guard fresh"), set.upperBound <= skip.lowerBound
    else { return false }
    return [
        "\n    let lastAgentWrite = CurrentValueSubject<Int?, Never>(nil)\n",
        "if written != lastAgentWrite.value { lastAgentWrite.send(written) }",
        "self.setWaitingAgents(count: 0, on: [])\n            self.setLastAgentWrite(nil)\n",
    ].allSatisfy { session.contains($0) }
}

check("busy: GalaxyApp's source watches turns, exits and agents, and counts each once stored") {
    let text = try appSource("GalaxyApp.swift")
    guard let start = text.range(of: "func watchBusySessions("),
          let end = text.range(of: "// MARK: - File Access", range: start.upperBound..<text.endIndex)
    else { return false }
    let watch = withoutComments(text[start.lowerBound..<end.lowerBound])
    // @Published sends before the value is stored, so the count has to wait.
    guard let stored = watch.range(of: ".receive(on: DispatchQueue.main)"),
          let counted = watch.range(of: ".sink"), stored.upperBound <= counted.lowerBound
    else { return false }
    return [
        "session.$isInTurn", "session.$hasExited",
        "session.$runningAgentCount", "session.$waitingAgentCount",
        ".combineLatest(session.lastAgentWrite)",
        "id: session.id, inTurn: session.isInTurn,",
        "agents: session.liveAgents,",
        "lastAgentWrite: session.lastAgentWrite.value,",
        "exited: session.hasExited)",
    ].allSatisfy { watch.contains($0) }
}

// MARK: - Result

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
