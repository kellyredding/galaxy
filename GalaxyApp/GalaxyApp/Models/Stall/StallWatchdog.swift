import Foundation

/// One agent request, timed from its decode on the socket queue to its reply.
final class RequestTrace: @unchecked Sendable {
    let event: String
    let receivedAt: TimeInterval

    private let lock = NSLock()
    private var ackAt: TimeInterval?
    private var mainAt: TimeInterval?
    private var offMain = false
    private var expired = false
    private var finishedAt: TimeInterval?

    init(event: String, at receivedAt: TimeInterval = StallClock.now()) {
        self.event = event
        self.receivedAt = receivedAt
    }

    /// When the acknowledgement of an acked request finished writing.
    func markAck(at time: TimeInterval = StallClock.now()) {
        lock.lock(); defer { lock.unlock() }
        if ackAt == nil { ackAt = time }
    }

    func markMainStart(at time: TimeInterval = StallClock.now()) {
        lock.lock(); defer { lock.unlock() }
        if mainAt == nil { mainAt = time }
    }

    /// Answered on the socket queue from a copy, so it never waits on main.
    func markOffMain() {
        lock.lock(); defer { lock.unlock() }
        offMain = true
    }

    /// Refused unrun, read or acknowledged past its deadline.
    func markExpired() {
        lock.lock(); defer { lock.unlock() }
        expired = true
    }

    /// Whether it was waiting to reach the main thread at some point between
    /// `start` and `end`.
    func waited(from start: TimeInterval, to end: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !offMain && receivedAt <= end && (mainAt ?? finishedAt ?? .infinity) >= start
    }

    func finished(before time: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return finishedAt.map { $0 < time } ?? false
    }

    /// The request's line for the log.
    func finish(clientGone: Bool, at time: TimeInterval = StallClock.now()) -> String {
        lock.lock(); defer { lock.unlock() }
        finishedAt = time
        return StallPolicy.requestLine(
            event: event, toAck: ackAt.map { $0 - receivedAt }, toMain: mainAt.map { $0 - receivedAt },
            expired: expired, total: time - receivedAt, clientGone: clientGone)
    }
}

/// The requests in flight and those finished in the last half minute, for a
/// stall's line to name the ones that waited on it.
final class RequestTraceBook: @unchecked Sendable {
    static let shared = RequestTraceBook()
    private static let keepFinished: TimeInterval = 30
    private static let cap = 500

    private let lock = NSLock()
    private var traces: [RequestTrace] = []

    func add(_ trace: RequestTrace) {
        lock.lock(); defer { lock.unlock() }
        let cutoff = trace.receivedAt - Self.keepFinished
        traces.removeAll { $0.finished(before: cutoff) }
        if traces.count >= Self.cap { traces.removeFirst(traces.count - Self.cap + 1) }
        traces.append(trace)
    }

    func events(waitingFrom start: TimeInterval, to end: TimeInterval) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return traces.filter { $0.waited(from: start, to: end) }.map(\.event)
    }
}

/// Pings the main thread, the socket listener's queue and the global pool from
/// a thread of its own, one ping each in flight. A queue that leaves its ping
/// unanswered past a second is blocked; the watchdog's own tick waking a second
/// late means the whole process was paused. Each stall is logged when it
/// starts and when it ends, and one still going at two seconds is sampled.
final class StallWatchdog: @unchecked Sendable {
    typealias Probe = (@escaping () -> Void) -> Void
    /// Starts a capture into the file, calling back with its exit status once
    /// it ends; throws when it can't start.
    typealias Capturer = (URL, @escaping (Int32) -> Void) throws -> Void

    static let folder = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".claude/galaxy/stalls")

    enum Watched: CaseIterable {
        case main, socket, pool

        var name: String {
            switch self {
            case .main: return "main thread"
            case .socket: return "socket queue"
            case .pool: return "pool"
            }
        }

        var fileKind: String {
            switch self {
            case .main: return "main"
            case .socket: return "socket"
            case .pool: return "pool"
            }
        }
    }

    private struct Ping {
        let sentAt: TimeInterval
        /// Time the whole process spent paused while this ping waited, which
        /// is no queue's fault.
        var paused: TimeInterval = 0

        func age(at time: TimeInterval) -> TimeInterval { max(0, time - sentAt - paused) }
    }

    private struct Episode {
        let kind: Watched
        let startedAt: TimeInterval
        var worst: [Watched: TimeInterval]
        var worstLateness: TimeInterval = 0
        var sampleDecided = false
        var outcome: String?
    }

    private struct Line {
        let head: String
        var tail: [String] = []
        var withAppState = false
    }

    private let folder: URL
    private let log: (String) -> Void
    private let capturer: Capturer
    private let freeBytes: () -> Int64?
    private let requests: RequestTraceBook
    private let mainProbe: Probe
    private let poolProbe: Probe
    private let appState: (() -> String)?

    private let lock = NSLock()
    private var socketProbe: Probe? // lock
    private var answered: [Watched: TimeInterval] = [:] // lock
    private var budget = StallCaptureBudget() // lock
    private var stopped = false // lock
    private var thread: Thread? // lock

    private var pings: [Watched: Ping] = [:] // watchdog thread
    private var episodes: [Watched: Episode] = [:] // watchdog thread
    private var pauseFold = StallPauseFold() // watchdog thread

    /// `appState` runs on the main thread when a stall ends.
    init(
        folder: URL,
        log: @escaping (String) -> Void,
        capturer: @escaping Capturer,
        freeBytes: @escaping () -> Int64?,
        requests: RequestTraceBook = .shared,
        mainProbe: @escaping Probe = { DispatchQueue.main.async(execute: $0) },
        poolProbe: @escaping Probe = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
        appState: (() -> String)? = nil
    ) {
        self.folder = folder
        self.log = log
        self.capturer = capturer
        self.freeBytes = freeBytes
        self.requests = requests
        self.mainProbe = mainProbe
        self.poolProbe = poolProbe
        self.appState = appState
    }

    /// The socket listener starts after the watchdog; until this is set its
    /// queue is not watched.
    func setSocketProbe(_ probe: @escaping Probe) {
        lock.lock(); defer { lock.unlock() }
        socketProbe = probe
    }

    func start() {
        lock.lock()
        guard thread == nil else { lock.unlock(); return }
        let thread = Thread { [self] in run() }
        thread.name = "galaxy.stall-watchdog"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        lock.unlock()
        thread.start()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
    }

    // MARK: - The real app's capture

    /// `sample` on this process alone, for 2 s at 10 ms. A run that overruns
    /// is left to finish: the budget holds the next one until it does.
    static func sampler(pid: Int32) -> Capturer {
        return { file, ended in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = [String(pid), "2", "10", "-file", file.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in
                let status = process.terminationStatus
                process.terminationHandler = nil
                ended(status)
            }
            try process.run()
        }
    }

    static func freeBytes(near folder: URL) -> Int64? {
        let fm = FileManager.default
        let target = fm.fileExists(atPath: folder.path) ? folder : folder.deletingLastPathComponent()
        guard let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let capacity = values.volumeAvailableCapacity
        else { return nil }
        return Int64(capacity)
    }

    // MARK: - The watchdog thread

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func run() {
        StallCaptureBudget.prune(folder: folder)
        var due = StallClock.now()
        while !isStopped {
            let now = StallClock.now()
            tick(now: now, lateness: max(0, now - due))
            due = now + StallPolicy.tick
            let wait = due - StallClock.now()
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
    }

    private func answer(_ kind: Watched) {
        let time = StallClock.now()
        lock.lock(); defer { lock.unlock() }
        answered[kind] = time
    }

    private func tick(now: TimeInterval, lateness: TimeInterval) {
        lock.lock()
        let answers = answered
        answered = [:]
        let socketProbe = socketProbe
        lock.unlock()

        var lines: [Line] = []
        var watched: [Watched] = [.main, .pool]
        if socketProbe != nil { watched.insert(.socket, at: 1) }

        let wasPaused = lateness >= StallPolicy.pausedAfter
        if wasPaused {
            for kind in pings.keys where answers[kind] == nil { pings[kind]?.paused += lateness }
        }
        if let head = pauseFold.tick(lateness: lateness, now: now) {
            lines.append(Line(head: head, tail: loadClause(), withAppState: true))
        }
        for (kind, episode) in episodes {
            episodes[kind]?.worstLateness = max(episode.worstLateness, lateness)
        }

        for kind in Watched.allCases {
            guard let answeredAt = answers[kind], let ping = pings.removeValue(forKey: kind) else { continue }
            let age = ping.age(at: answeredAt)
            note(kind, age: age)
            if let episode = episodes.removeValue(forKey: kind) {
                lines.append(endLine(episode, duration: age, end: answeredAt))
            } else if kind != .pool, !wasPaused, age >= StallPolicy.blockedAfter,
                      kind == .main || (pings[.main]?.age(at: now) ?? 0) < StallPolicy.blockedAfter
            {
                // Answered between two ticks, so it was never seen starting.
                let episode = opened(kind, startedAt: ping.sentAt, watched: watched, now: now)
                lines.append(endLine(episode, duration: age, end: answeredAt))
            }
        }

        var ages: [Watched: TimeInterval] = [:]
        for (kind, ping) in pings { ages[kind] = ping.age(at: now) }
        for (kind, age) in ages { note(kind, age: age) }

        let blocked: Watched?
        switch StallPolicy.verdict(lateness: lateness, mainAge: ages[.main], socketAge: ages[.socket]) {
        case .mainBlocked: blocked = .main
        case .socketBlocked: blocked = .socket
        case .fine, .paused: blocked = nil
        }
        if let blocked, episodes[blocked] == nil, let ping = pings[blocked] {
            episodes[blocked] = opened(blocked, startedAt: ping.sentAt, watched: watched, now: now)
            lines.append(Line(
                head: "\(blocked.name) blocked, no answer for \(StallPolicy.seconds(ages[blocked] ?? 0))"))
        }

        for kind in [Watched.main, .socket] {
            guard var episode = episodes[kind], !episode.sampleDecided,
                  let age = ages[kind], age >= StallPolicy.sampleAfter
            else { continue }
            episode.sampleDecided = true
            episode.outcome = sample(kind, now: now)
            episodes[kind] = episode
        }

        for kind in watched where pings[kind] == nil {
            pings[kind] = Ping(sentAt: now)
            let reply: () -> Void = { [weak self] in self?.answer(kind) }
            switch kind {
            case .main: mainProbe(reply)
            case .socket: socketProbe?(reply)
            case .pool: poolProbe(reply)
            }
        }

        emit(lines)
    }

    private func opened(
        _ kind: Watched, startedAt: TimeInterval, watched: [Watched], now: TimeInterval
    ) -> Episode {
        var worst: [Watched: TimeInterval] = [:]
        for other in watched where other != kind {
            worst[other] = pings[other]?.age(at: now) ?? 0
        }
        return Episode(kind: kind, startedAt: startedAt, worst: worst)
    }

    private func note(_ kind: Watched, age: TimeInterval) {
        for (other, episode) in episodes where other != kind {
            episodes[other]?.worst[kind] = max(episode.worst[kind] ?? 0, age)
        }
    }

    /// What the stall's line says about its sample.
    private func sample(_ kind: Watched, now: TimeInterval) -> String {
        let free = freeBytes()
        lock.lock()
        let decision = budget.decide(now: now, freeBytes: free)
        if decision == .sample { budget.started(at: now) }
        lock.unlock()

        if case .skip(let skip) = decision { return "no sample: \(skip.reason)" }

        let name = StallCaptureBudget.fileName(kind: kind.fileKind, at: Date())
        let file = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try capturer(file) { [weak self] status in self?.captureEnded(file, status: status) }
        } catch {
            lock.lock()
            budget.finished()
            lock.unlock()
            return "no sample: it didn't start (\(error.localizedDescription))"
        }
        return "sample → \(display(file))"
    }

    private func captureEnded(_ file: URL, status: Int32) {
        lock.lock()
        budget.finished()
        lock.unlock()
        if status != 0 { log("sample exited \(status) for \(display(file))") }
        StallCaptureBudget.prune(folder: folder)
    }

    private func display(_ file: URL) -> String {
        "\(folder.lastPathComponent)/\(file.lastPathComponent)"
    }

    private func endLine(_ episode: Episode, duration: TimeInterval, end: TimeInterval) -> Line {
        let others = Watched.allCases
            .filter { $0 != episode.kind }
            .compactMap { StallPolicy.status(of: $0.name, worstAge: episode.worst[$0]) }
        let context = (others + [StallPolicy.watchdogStatus(worstLateness: episode.worstLateness)])
            .joined(separator: ", ")
        var line = Line(
            head: "\(episode.kind.name) blocked \(StallPolicy.seconds(duration)) (\(context))",
            tail: loadClause(), withAppState: true)
        let waited = requests.events(waitingFrom: episode.startedAt, to: end)
        if let clause = StallPolicy.requestsClause(waited) { line.tail.append(clause) }
        if let outcome = episode.outcome { line.tail.append(outcome) }
        return line
    }

    private func loadClause() -> [String] {
        var load = [Double](repeating: 0, count: 1)
        guard getloadavg(&load, 1) == 1 else { return [] }
        return [String(format: "load %.1f", load[0])]
    }

    /// Lines that carry app state are written from the main thread, which
    /// answered moments ago.
    private func emit(_ lines: [Line]) {
        for line in lines where !(line.withAppState && appState != nil) {
            log(([line.head] + line.tail).joined(separator: "; "))
        }
        guard let appState else { return }
        let later = lines.filter(\.withAppState)
        guard !later.isEmpty else { return }
        let log = log
        DispatchQueue.main.async {
            let state = appState()
            for line in later {
                log(([line.head, state] + line.tail).joined(separator: "; "))
            }
        }
    }
}
