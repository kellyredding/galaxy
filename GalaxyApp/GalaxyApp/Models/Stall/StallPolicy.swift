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
}

/// Folds the watchdog's late wake-ups into one line per pause episode, and
/// allows such a line at most once per `spacing`.
struct StallPauseFold {
    static let spacing: TimeInterval = 60

    private struct Episode {
        var total: TimeInterval = 0
        var wakes = 0
        var worst: TimeInterval = 0
    }

    private var episode: Episode?
    private var lastLoggedAt: TimeInterval?
    private var folded = 0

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
        if let lastLoggedAt, now - lastLoggedAt < Self.spacing {
            folded += 1
            return nil
        }
        lastLoggedAt = now
        let noun = ended.wakes == 1 ? "late tick" : "late ticks"
        var line = "whole process paused \(StallPolicy.seconds(ended.total)) "
            + "(\(ended.wakes) \(noun), worst \(StallPolicy.seconds(ended.worst)))"
        if folded > 0 {
            line += "; \(folded) earlier \(folded == 1 ? "pause" : "pauses") not logged"
            folded = 0
        }
        return line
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
