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

/// Reads threads' CPU time and priority by port, and the process's CPU time,
/// without waiting on any thread.
struct StallCPUReader {
    /// From `pthread_mach_thread_np`, which lends libpthread's own port for
    /// the thread's life and adds no send right (StallSmoke measures it), so
    /// there is none to release. Zero when unknown.
    var mainPort: mach_port_t = 0
    var watchdogPort: mach_port_t = 0

    func read(at time: TimeInterval) -> StallCPUReading {
        let main = Self.thread(mainPort)
        return StallCPUReading(
            at: time, mainCPU: main.cpu, mainPriority: main.priority,
            watchdogPriority: Self.thread(watchdogPort).priority, processCPU: Self.processCPU())
    }

    static func thread(_ port: mach_port_t) -> (cpu: TimeInterval?, priority: Int32?) {
        guard port != 0 else { return (nil, nil) }
        var basic = thread_basic_info_data_t()
        var cpu: TimeInterval?
        if info(port, THREAD_BASIC_INFO, into: &basic) {
            cpu = seconds(basic.user_time) + seconds(basic.system_time)
        }
        var extended = thread_extended_info_data_t()
        let priority = info(port, THREAD_EXTENDED_INFO, into: &extended) ? extended.pth_curpri : nil
        return (cpu, priority)
    }

    static func processCPU() -> TimeInterval? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func info<Info>(_ port: mach_port_t, _ flavor: Int32, into value: inout Info) -> Bool {
        var count = mach_msg_type_number_t(MemoryLayout<Info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &value) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(port, thread_flavor_t(flavor), $0, &count)
            }
        }
        return result == KERN_SUCCESS
    }

    private static func seconds(_ time: time_value_t) -> TimeInterval {
        TimeInterval(time.seconds) + TimeInterval(time.microseconds) / 1_000_000
    }

    private static func seconds(_ time: timeval) -> TimeInterval {
        TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000
    }
}

/// Pings the main thread, the socket listener's queue and the global pool from
/// a thread of its own, one ping each in flight. A queue that leaves its ping
/// unanswered past a second is blocked; the watchdog's own tick waking a second
/// late means the whole process was paused. Each stall is logged when it
/// starts and when it ends, and one still going at two seconds is sampled.
/// Every five minutes it also logs both threads' priorities, the baseline the
/// stall lines' priorities are read against.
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
        let cpu: StallCPUReading
        /// Time the whole process spent paused while this ping waited, which
        /// is no queue's fault.
        var paused: TimeInterval = 0

        func age(at time: TimeInterval) -> TimeInterval { max(0, time - sentAt - paused) }
    }

    private struct Episode {
        let kind: Watched
        let startedAt: TimeInterval
        let startCPU: StallCPUReading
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
    private let busyState: (() -> String)?
    private let clock: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void

    private let lock = NSLock()
    private var socketProbe: Probe? // lock
    private var answered: [Watched: TimeInterval] = [:] // lock
    private var latestAppState: String? // lock
    private var budget = StallCaptureBudget() // lock
    private var pauseFold = StallPauseFold() // lock
    private var stopped = false // lock
    private var thread: Thread? // lock
    private var mainPort: mach_port_t = 0 // lock

    private var pings: [Watched: Ping] = [:] // watchdog thread
    private var episodes: [Watched: Episode] = [:] // watchdog thread
    private var cpu = StallCPUReader() // watchdog thread
    private var lastCPU: StallCPUReading? // watchdog thread
    private var pauseStartCPU: StallCPUReading? // watchdog thread
    private var priorityCadence: StallPriorityCadence // watchdog thread

    /// `appState` runs on the main thread each time main answers its ping, so
    /// a line is written when its stall is seen, not when main next frees up.
    /// `busyState` runs on the watchdog thread, once per priority line.
    /// Requests are timed on `StallClock`; another `clock` is for tests, as is
    /// another `sleep` between ticks.
    init(
        folder: URL,
        log: @escaping (String) -> Void,
        capturer: @escaping Capturer,
        freeBytes: @escaping () -> Int64?,
        requests: RequestTraceBook = .shared,
        mainProbe: @escaping Probe = { DispatchQueue.main.async(execute: $0) },
        poolProbe: @escaping Probe = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
        appState: (() -> String)? = nil,
        busyState: (() -> String)? = nil,
        priorityEvery: TimeInterval = StallPriorityCadence.every,
        clock: @escaping () -> TimeInterval = StallClock.now,
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.folder = folder
        self.log = log
        self.capturer = capturer
        self.freeBytes = freeBytes
        self.requests = requests
        self.mainProbe = mainProbe
        self.poolProbe = poolProbe
        self.appState = appState
        self.busyState = busyState
        self.priorityCadence = StallPriorityCadence(every: priorityEvery)
        self.clock = clock
        self.sleep = sleep
    }

    /// The socket listener starts after the watchdog; until this is set its
    /// queue is not watched.
    func setSocketProbe(_ probe: @escaping Probe) {
        lock.lock(); defer { lock.unlock() }
        socketProbe = probe
    }

    /// Call on the main thread, or the lines say nothing of main's CPU.
    func start() {
        lock.lock()
        guard thread == nil else { lock.unlock(); return }
        if pthread_main_np() != 0 { mainPort = pthread_mach_thread_np(pthread_self()) }
        let thread = Thread { [self] in run() }
        thread.name = "galaxy.stall-watchdog"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        lock.unlock()
        thread.start()
    }

    /// Logs on the caller's thread, before returning, any pause that would
    /// otherwise go unlogged, since the app may exit right after.
    func stop() {
        lock.lock()
        stopped = true
        let pending = pauseFold.flush()
        let state = latestAppState
        lock.unlock()
        guard let pending else { return }
        log(([pending] + [state].compactMap { $0 } + loadClause()).joined(separator: "; "))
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
        lock.lock()
        cpu = StallCPUReader(mainPort: mainPort, watchdogPort: pthread_mach_thread_np(pthread_self()))
        lock.unlock()
        StallCaptureBudget.prune(folder: folder)
        var due = clock()
        while !isStopped {
            let now = clock()
            tick(now: now, lateness: max(0, now - due))
            due = now + StallPolicy.tick
            let wait = due - clock()
            if wait > 0 { sleep(wait) }
        }
    }

    private func answer(_ kind: Watched) {
        let time = clock()
        let state = kind == .main ? appState?() : nil
        lock.lock(); defer { lock.unlock() }
        answered[kind] = time
        if let state { latestAppState = state }
    }

    private func tick(now: TimeInterval, lateness: TimeInterval) {
        let reading = cpu.read(at: now)
        defer { lastCPU = reading }
        lock.lock()
        let answers = answered
        answered = [:]
        let socketProbe = socketProbe
        let state = latestAppState
        let pauseHead = stopped ? nil : pauseFold.tick(lateness: lateness, now: now)
        lock.unlock()

        var lines: [Line] = []
        var watched: [Watched] = [.main, .pool]
        if socketProbe != nil { watched.insert(.socket, at: 1) }

        let wasPaused = lateness >= StallPolicy.pausedAfter
        if wasPaused {
            for kind in pings.keys where answers[kind] == nil { pings[kind]?.paused += lateness }
            if pauseStartCPU == nil { pauseStartCPU = lastCPU ?? reading }
        }
        if let pauseHead {
            var line = Line(head: pauseHead, tail: loadClause(), withAppState: true)
            if let start = pauseStartCPU, let clause = StallPolicy.cpuClause(from: start, to: reading) {
                line.tail.append(clause)
            }
            lines.append(line)
        }
        if !wasPaused { pauseStartCPU = nil }
        for (kind, episode) in episodes {
            episodes[kind]?.worstLateness = max(episode.worstLateness, lateness)
        }

        for kind in Watched.allCases {
            guard let answeredAt = answers[kind], let ping = pings.removeValue(forKey: kind) else { continue }
            let age = ping.age(at: answeredAt)
            note(kind, age: age)
            if let episode = episodes.removeValue(forKey: kind) {
                lines.append(endLine(episode, duration: age, end: answeredAt, reading: reading))
            } else if kind != .pool, !wasPaused, age >= StallPolicy.blockedAfter,
                      kind == .main || (pings[.main]?.age(at: now) ?? 0) < StallPolicy.blockedAfter
            {
                // Answered between two ticks, so it was never seen starting.
                let episode = opened(kind, ping: ping, watched: watched, now: now)
                lines.append(endLine(episode, duration: age, end: answeredAt, reading: reading))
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
            episodes[blocked] = opened(blocked, ping: ping, watched: watched, now: now)
            lines.append(Line(
                head: "\(blocked.name) blocked, no answer for \(StallPolicy.seconds(ages[blocked] ?? 0))",
                tail: [StallPolicy.cpuClause(from: ping.cpu, to: reading)].compactMap { $0 }))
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
            pings[kind] = Ping(sentAt: now, cpu: reading)
            let reply: () -> Void = { [weak self] in self?.answer(kind) }
            switch kind {
            case .main: mainProbe(reply)
            case .socket: socketProbe?(reply)
            case .pool: poolProbe(reply)
            }
        }

        if priorityCadence.isDue(at: now) {
            let busy = [busyState?()].compactMap { $0 }
            lines.append(Line(
                head: StallPolicy.priorityHead(reading), tail: busy + loadClause(), withAppState: true))
        }

        for line in lines {
            let withState = line.withAppState ? [state].compactMap { $0 } : []
            log(([line.head] + withState + line.tail).joined(separator: "; "))
        }
    }

    private func opened(_ kind: Watched, ping: Ping, watched: [Watched], now: TimeInterval) -> Episode {
        var worst: [Watched: TimeInterval] = [:]
        for other in watched where other != kind {
            worst[other] = pings[other]?.age(at: now) ?? 0
        }
        return Episode(kind: kind, startedAt: ping.sentAt, startCPU: ping.cpu, worst: worst)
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

    private func endLine(
        _ episode: Episode, duration: TimeInterval, end: TimeInterval, reading: StallCPUReading
    ) -> Line {
        let others = Watched.allCases
            .filter { $0 != episode.kind }
            .compactMap { StallPolicy.status(of: $0.name, worstAge: episode.worst[$0]) }
        let context = (others + [StallPolicy.watchdogStatus(worstLateness: episode.worstLateness)])
            .joined(separator: ", ")
        var line = Line(
            head: "\(episode.kind.name) blocked \(StallPolicy.seconds(duration)) (\(context))",
            tail: loadClause(), withAppState: true)
        if let clause = StallPolicy.cpuClause(from: episode.startCPU, to: reading) { line.tail.append(clause) }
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
}
