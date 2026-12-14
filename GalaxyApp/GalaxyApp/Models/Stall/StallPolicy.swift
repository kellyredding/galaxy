import Foundation

/// Seconds on the uptime clock, which stops while the Mac sleeps, so a sleep
/// never reads as a stall.
enum StallClock {
    static func now() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }
}

/// What the stall watchdog's readings mean, and the words its lines use.
enum StallPolicy {
    static let tick: TimeInterval = 0.25
    static let blockedAfter: TimeInterval = 1.0
    static let sampleAfter: TimeInterval = 2.0
    static let pausedAfter: TimeInterval = 1.0
    static let slowRequestAfter: TimeInterval = 1.0

    enum Verdict: Equatable {
        case fine
        /// The watchdog itself woke late, so every queue's age is suspect.
        case paused
        case mainBlocked
        /// The socket listener's queue, while main answers.
        case socketBlocked
    }

    /// Ages are those of the probe still waiting on each queue, nil when none
    /// waits.
    static func verdict(
        lateness: TimeInterval, mainAge: TimeInterval?, socketAge: TimeInterval?
    ) -> Verdict {
        if lateness >= pausedAfter { return .paused }
        if let mainAge, mainAge >= blockedAfter { return .mainBlocked }
        if let socketAge, socketAge >= blockedAfter { return .socketBlocked }
        return .fine
    }

    static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.2fs", value)
    }

    /// Nil for a queue that wasn't watched.
    static func status(of name: String, worstAge: TimeInterval?) -> String? {
        guard let worstAge else { return nil }
        return worstAge < blockedAfter ? "\(name) ok" : "\(name) blocked \(seconds(worstAge))"
    }

    static func watchdogStatus(worstLateness: TimeInterval) -> String {
        worstLateness < tick ? "watchdog on time" : "watchdog late \(seconds(worstLateness))"
    }

    /// Times are from when the request was decoded. Never the request's
    /// fields: a send carries message text and a lock carries a token.
    static func requestLine(
        event: String, toAck: TimeInterval? = nil, toMain: TimeInterval?, expired: Bool = false,
        total: TimeInterval, clientGone: Bool
    ) -> String {
        var line = total > slowRequestAfter ? "SLOW \(event): received" : "\(event): received"
        if let toAck { line += " → ack +\(seconds(toAck))" }
        if let toMain { line += " → main +\(seconds(toMain))" }
        if expired { line += " → expired" }
        line += clientGone ? " → client gone +\(seconds(total))" : " → reply +\(seconds(total))"
        return line
    }

    static func requestsClause(_ events: [String]) -> String? {
        guard !events.isEmpty else { return nil }
        let noun = events.count == 1 ? "request" : "requests"
        return "\(events.count) \(noun) waited: \(events.joined(separator: ", "))"
    }

    /// CPU spent between two readings, against the time between them, and the
    /// priorities at each. Main CPU near that time means main was working; near
    /// zero while blocked means it was waiting or never scheduled.
    static func cpuClause(from start: StallCPUReading, to end: StallCPUReading) -> String? {
        var parts: [String] = []
        if let before = start.mainCPU, let after = end.mainCPU {
            parts.append("main CPU \(seconds(max(0, after - before))) of \(seconds(max(0, end.at - start.at)))")
        }
        if let before = start.processCPU, let after = end.processCPU {
            parts.append("process CPU \(seconds(max(0, after - before)))")
        }
        if let main = priorities(start.mainPriority, end.mainPriority) { parts.append("main prio \(main)") }
        if let watchdog = priorities(start.watchdogPriority, end.watchdogPriority) {
            parts.append("watchdog prio \(watchdog)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// The head of the periodic priority line, from the tick's own reading.
    static func priorityHead(_ reading: StallCPUReading) -> String {
        let main = reading.mainPriority.map { "main prio \($0)" }
        let watchdog = reading.watchdogPriority.map { "watchdog prio \($0)" }
        let parts = [main, watchdog].compactMap { $0 }
        return "priority: " + (parts.isEmpty ? "unreadable" : parts.joined(separator: ", "))
    }

    private static func priorities(_ start: Int32?, _ end: Int32?) -> String? {
        switch (start, end) {
        case let (start?, end?): return start == end ? "\(end)" : "\(start)→\(end)"
        case let (start?, nil): return "\(start)"
        case let (nil, end?): return "\(end)"
        case (nil, nil): return nil
        }
    }
}

/// CPU time and scheduling priority at one moment, read on the watchdog
/// thread. Nil for what couldn't be read.
struct StallCPUReading {
    let at: TimeInterval
    let mainCPU: TimeInterval?
    let mainPriority: Int32?
    let watchdogPriority: Int32?
    let processCPU: TimeInterval?
}

/// When the watchdog logs its periodic priority line: one `every` after it
/// starts, then `every` after each line, so a late tick never brings a burst.
struct StallPriorityCadence {
    static let every: TimeInterval = 300

    let every: TimeInterval
    private var dueAt: TimeInterval?

    init(every: TimeInterval = Self.every) {
        self.every = every
    }

    mutating func isDue(at now: TimeInterval) -> Bool {
        guard let dueAt else {
            dueAt = now + every
            return false
        }
        guard now >= dueAt else { return false }
        self.dueAt = now + every
        return true
    }
}

/// Folds the watchdog's late wake-ups into one line per pause episode, and
/// allows such a line at most once per `spacing`, unless the pause is long.
struct StallPauseFold {
    static let spacing: TimeInterval = 60
    static let logAtOnceFrom: TimeInterval = 2.0

    private struct Episode {
        var total: TimeInterval = 0
        var wakes = 0
        var worst: TimeInterval = 0
    }

    private struct Folded {
        var count = 0
        var total: TimeInterval = 0
        var worst: TimeInterval = 0
    }

    private var episode: Episode?
    private var lastLoggedAt: TimeInterval?
    private var folded = Folded()

    /// Call on every tick. The line comes back on the first on-time tick
    /// after an episode, when the spacing allows one.
    mutating func tick(lateness: TimeInterval, now: TimeInterval) -> String? {
        if lateness >= StallPolicy.pausedAfter {
            var open = episode ?? Episode()
            open.total += lateness
            open.wakes += 1
            open.worst = max(open.worst, lateness)
            episode = open
            return nil
        }
        guard let ended = episode else { return nil }
        episode = nil
        if let lastLoggedAt, now - lastLoggedAt < Self.spacing, ended.total < Self.logAtOnceFrom {
            folded.count += 1
            folded.total += ended.total
            folded.worst = max(folded.worst, ended.worst)
            return nil
        }
        lastLoggedAt = now
        return Self.line(ended) + takeFoldedClause()
    }

    /// What stopping would otherwise lose: an episode with no on-time tick
    /// after it yet, and the pauses folded since the last line.
    mutating func flush() -> String? {
        if let open = episode {
            episode = nil
            return Self.line(open) + " until stop" + takeFoldedClause()
        }
        guard folded.count > 0 else { return nil }
        let noun = folded.count == 1 ? "pause" : "pauses"
        let line = "whole process paused \(StallPolicy.seconds(folded.total)) in \(folded.count) \(noun) "
            + "not logged till stop (worst \(StallPolicy.seconds(folded.worst)))"
        folded = Folded()
        return line
    }

    private static func line(_ episode: Episode) -> String {
        let noun = episode.wakes == 1 ? "late tick" : "late ticks"
        return "whole process paused \(StallPolicy.seconds(episode.total)) "
            + "(\(episode.wakes) \(noun), worst \(StallPolicy.seconds(episode.worst)))"
    }

    private mutating func takeFoldedClause() -> String {
        guard folded.count > 0 else { return "" }
        let noun = folded.count == 1 ? "pause" : "pauses"
        let clause = "; \(folded.count) earlier \(noun) not logged, \(StallPolicy.seconds(folded.total)) in all"
        folded = Folded()
        return clause
    }
}

/// When the watchdog may run `sample`, and which captures it keeps.
struct StallCaptureBudget {
    static let spacing: TimeInterval = 120
    static let perLaunch = 10
    static let keep = 20
    static let minFreeBytes: Int64 = 2_000_000_000

    enum Skip: Equatable {
        case inFlight
        case tooSoon(sinceLast: TimeInterval)
        case launchLimit
        case lowDisk(freeBytes: Int64)

        var reason: String {
            switch self {
            case .inFlight:
                return "another sample is still running"
            case .tooSoon(let sinceLast):
                return "last one \(Int(sinceLast))s ago, \(Int(StallCaptureBudget.spacing))s apart"
            case .launchLimit:
                return "\(StallCaptureBudget.perLaunch) taken this launch"
            case .lowDisk(let freeBytes):
                return String(format: "%.1f GB free, needs 2 GB", Double(freeBytes) / 1_000_000_000)
            }
        }
    }

    enum Decision: Equatable {
        case sample
        case skip(Skip)
    }

    private(set) var inFlight = false
    private(set) var taken = 0
    private(set) var lastStartedAt: TimeInterval?

    func decide(now: TimeInterval, freeBytes: Int64?) -> Decision {
        if inFlight { return .skip(.inFlight) }
        if taken >= Self.perLaunch { return .skip(.launchLimit) }
        if let lastStartedAt, now - lastStartedAt < Self.spacing {
            return .skip(.tooSoon(sinceLast: now - lastStartedAt))
        }
        if let freeBytes, freeBytes < Self.minFreeBytes { return .skip(.lowDisk(freeBytes: freeBytes)) }
        return .sample
    }

    mutating func started(at now: TimeInterval) {
        inFlight = true
        taken += 1
        lastStartedAt = now
    }

    mutating func finished() {
        inFlight = false
    }

    private static let prefix = "galaxy-stall-"
    private static let stampLength = "yyyyMMdd-HHmmss".count

    static func fileName(kind: String, at date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return "\(prefix)\(kind)-\(format.string(from: date)).txt"
    }

    /// The captures beyond the newest `keep`, by the time in their names, so
    /// one kind never crowds out another. Other files are never named.
    static func prunable(_ names: [String], keep: Int = keep) -> [String] {
        let captures = names.compactMap { name -> (stamp: String, name: String)? in
            guard name.hasPrefix(prefix), name.hasSuffix(".txt") else { return nil }
            let stamp = String(name.dropLast(4).suffix(stampLength))
            guard stamp.count == stampLength,
                  stamp.enumerated().allSatisfy({ $0.offset == 8 ? $0.element == "-" : $0.element.isNumber }),
                  name.dropLast(4).dropLast(stampLength).hasSuffix("-")
            else { return nil }
            return (stamp, name)
        }
        let newestFirst = captures.sorted { ($0.stamp, $0.name) > ($1.stamp, $1.name) }
        return newestFirst.dropFirst(keep).map(\.name)
    }

    static func prune(folder: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for name in prunable(names) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
