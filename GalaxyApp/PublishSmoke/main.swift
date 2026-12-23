import Combine
import Foundation

// Sandboxed smoke check for what reaches the main thread's views: the status
// coalescer's publishes, the ledger version's bumps, the agent refresh
// subject, and the guard that keeps two agent sweeps from overlapping. Runs as
// its own process — no app, no window, no clock (the coalescer's timer is a
// closure this file fires by hand). Run via `make smoke`. Exits non-zero if
// any check fails.
//
// What this does NOT check: that a skipped publish saves layout time, which
// only a sample of the running app shows; or that `LedgerReaderFields(Session)`
// reads every field it should, which the compiler checks against the struct
// but nothing here reads back from a Session.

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

// MARK: - Status coalescer

/// A coalescer whose timer waits for `fire()`, and whose publishes are counted.
final class Harness {
    var scheduled: [() -> Void] = []
    var delays: [TimeInterval] = []
    var published: [[UUID: Int]] = []
    lazy var coalescer = StatusInfoCoalescer<Int>(
        interval: 0.5,
        schedule: { [unowned self] delay, block in
            self.delays.append(delay)
            self.scheduled.append(block)
        },
        publish: { [unowned self] in self.published.append($0) }
    )

    func fire() {
        let blocks = scheduled
        scheduled.removeAll()
        blocks.forEach { $0() }
    }
}

let a = UUID()
let b = UUID()

check("an update for a value already published publishes nothing") {
    let h = Harness()
    h.coalescer.update(a, 1)
    h.fire()
    h.coalescer.update(a, 1)
    h.fire()
    return h.published.count == 1 && h.scheduled.isEmpty
}

check("a whole snapshot equal to the published one publishes nothing") {
    let h = Harness()
    h.coalescer.replaceAll([a: 1, b: 2])
    h.fire()
    h.coalescer.replaceAll([a: 1, b: 2])
    h.fire()
    return h.published.count == 1
}

check("a burst of updates publishes once, with all of them") {
    let h = Harness()
    for i in 1...20 { h.coalescer.update(a, i) }
    h.coalescer.update(b, 7)
    h.fire()
    return h.published.count == 1 && h.published[0] == [a: 20, b: 7]
}

check("a burst schedules one timer, at the interval") {
    let h = Harness()
    for i in 1...20 { h.coalescer.update(a, i) }
    return h.scheduled.count == 1 && h.delays == [0.5]
}

check("nothing is published before the timer fires") {
    let h = Harness()
    h.coalescer.update(a, 1)
    return h.published.isEmpty && h.coalescer.published.isEmpty
}

check("a change after a publish waits for a window of its own") {
    let h = Harness()
    h.coalescer.update(a, 1)
    h.fire()
    h.coalescer.update(a, 2)
    return h.published.count == 1 && h.scheduled.count == 1
}

check("a value that changed and changed back publishes nothing") {
    let h = Harness()
    h.coalescer.update(a, 1)
    h.fire()
    h.coalescer.update(a, 2)
    h.coalescer.update(a, 1)
    h.fire()
    return h.published.count == 1
}

check("a nil update drops the session") {
    let h = Harness()
    h.coalescer.replaceAll([a: 1, b: 2])
    h.fire()
    h.coalescer.update(b, nil)
    h.fire()
    return h.published.last == [a: 1]
}

check("while paused nothing publishes or schedules") {
    let h = Harness()
    h.coalescer.pause()
    h.coalescer.update(a, 1)
    h.coalescer.replaceAll([a: 2, b: 3])
    h.fire()
    return h.published.isEmpty && h.scheduled.isEmpty
}

check("resuming publishes what built up, once and at once") {
    let h = Harness()
    h.coalescer.pause()
    h.coalescer.update(a, 1)
    h.coalescer.update(b, 2)
    h.coalescer.resume()
    return h.published == [[a: 1, b: 2]]
}

check("resuming with nothing new publishes nothing") {
    let h = Harness()
    h.coalescer.update(a, 1)
    h.fire()
    h.coalescer.pause()
    h.coalescer.resume()
    return h.published.count == 1
}

check("a timer that fires into a pause publishes nothing, and resume does") {
    let h = Harness()
    h.coalescer.update(a, 1)
    h.coalescer.pause()
    h.fire()
    let heldBack = h.published.isEmpty
    h.coalescer.resume()
    return heldBack && h.published == [[a: 1]]
}

check("a resume before the timer leaves the timer nothing to publish") {
    let h = Harness()
    h.coalescer.update(a, 1)
    h.coalescer.pause()
    h.coalescer.resume()
    h.fire()
    return h.published.count == 1
}

// MARK: - Ledger version

let base = LedgerReaderFields(
    ledgerSessionId: 12,
    suggestedName: "name",
    suggestedNameData: "{}",
    cwd: "/work",
    projectDir: "/work",
    gitBranch: "main",
    modelDisplayName: "Sonnet",
    claudeVersion: "1.0",
    startedAt: "2026-01-01T00:00:00Z",
    contextPercentage: 10,
    tokensUsed: 100,
    tokensMax: 200_000,
    costUsd: 0.5,
    linesAdded: 3,
    linesRemoved: 1
)

check("an enrichment that changes nothing a reader draws does not bump a background session") {
    !LedgerVersionBump.isNeeded(before: base, after: base, sessionIsActive: false)
}

check("an enrichment that changes nothing still bumps the active session") {
    LedgerVersionBump.isNeeded(before: base, after: base, sessionIsActive: true)
}

/// One mutation per field a reader draws or acts on.
let changes: [(String, (inout LedgerReaderFields) -> Void)] = [
    ("ledgerSessionId", { $0.ledgerSessionId = 13 }),
    ("suggestedName", { $0.suggestedName = "other" }),
    ("suggestedNameData", { $0.suggestedNameData = "{\"attempts\":1}" }),
    ("cwd", { $0.cwd = "/elsewhere" }),
    ("projectDir", { $0.projectDir = "/elsewhere" }),
    ("gitBranch", { $0.gitBranch = "topic" }),
    ("modelDisplayName", { $0.modelDisplayName = "Opus" }),
    ("claudeVersion", { $0.claudeVersion = "1.1" }),
    ("startedAt", { $0.startedAt = "2026-01-02T00:00:00Z" }),
    ("contextPercentage", { $0.contextPercentage = 11 }),
    ("tokensUsed", { $0.tokensUsed = 101 }),
    ("tokensMax", { $0.tokensMax = 1_000_000 }),
    ("costUsd", { $0.costUsd = 0.6 }),
    ("linesAdded", { $0.linesAdded = 4 }),
    ("linesRemoved", { $0.linesRemoved = 2 }),
]

for (field, change) in changes {
    check("a changed \(field) bumps a background session") {
        var after = base
        change(&after)
        return LedgerVersionBump.isNeeded(before: base, after: after, sessionIsActive: false)
    }
}

check("a field going from absent to present bumps") {
    var before = base
    before.ledgerSessionId = nil
    return LedgerVersionBump.isNeeded(before: before, after: base, sessionIsActive: false)
}

// MARK: - Agent refresh

check("a send reaches a subscriber with its session and time") {
    let trigger = AgentRefreshTrigger()
    let id = UUID()
    let when = Date(timeIntervalSince1970: 1_800_000_000)
    var received: [(UUID, Date)] = []
    let sub = trigger.sink { received.append($0) }
    trigger.send((id, when))
    sub.cancel()
    return received.count == 1 && received[0].0 == id && received[0].1 == when
}

check("a send to no subscriber is dropped, and a late one sees nothing") {
    let trigger = AgentRefreshTrigger()
    trigger.send((UUID(), Date()))
    var received = 0
    let sub = trigger.sink { _ in received += 1 }
    sub.cancel()
    return received == 0
}

/// Counts how often an observable object announces a change.
final class Announcements {
    var count = 0
    var cancellable: AnyCancellable?
}

final class HolderOfSubject: ObservableObject {
    let trigger = AgentRefreshTrigger()
}

final class HolderOfPublished: ObservableObject {
    @Published var trigger: (UUID, Date)?
}

check("a send does not make the object holding the subject announce a change") {
    let holder = HolderOfSubject()
    let seen = Announcements()
    seen.cancellable = holder.objectWillChange.sink { seen.count += 1 }
    holder.trigger.send((UUID(), Date()))
    return seen.count == 0
}

check("control: assigning a @Published does announce a change") {
    let holder = HolderOfPublished()
    let seen = Announcements()
    seen.cancellable = holder.objectWillChange.sink { seen.count += 1 }
    holder.trigger = (UUID(), Date())
    return seen.count == 1
}

// MARK: - One sweep at a time

/// Runs async work to its end from this file's synchronous checks.
func finish(_ work: @escaping @Sendable () async -> Bool) -> Bool {
    let done = DispatchSemaphore(value: 0)
    var passed = false
    Task.detached {
        passed = await work()
        done.signal()
    }
    done.wait()
    return passed
}

check("work asked for while other work runs is refused, and never starts") {
    finish {
        let sweeps = OneAtATime()
        var secondRan = false
        let first = await sweeps.run {
            await sweeps.run { secondRan = true } == nil
        }
        return first == true && !secondRan
    }
}

check("work runs again once the last has ended, or thrown") {
    finish {
        struct TimedOut: Error {}
        let sweeps = OneAtATime()
        let first = await sweeps.run { 1 }
        let failed: Int?? = try? await sweeps.run { throw TimedOut() }
        let third = await sweeps.run { 3 }
        return first == 1 && failed == nil && third == 3
    }
}

// MARK: - Result

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
