import Foundation

/// Tells macOS Galaxy is doing user-initiated work while any session is in a
/// turn, so a hidden Galaxy isn't put in App Nap while an agent works, and
/// lets go once none has been for `releaseAfter`, so an idle Galaxy still naps.
/// `update` and `terminate` are for the main thread; `status`, any thread.
final class BusyActivity: @unchecked Sendable {
    /// Not `.userInitiated`, which also holds off idle system sleep: an agent
    /// mid-turn is no reason to keep the Mac awake.
    static let options: ProcessInfo.ActivityOptions = .userInitiatedAllowingIdleSystemSleep

    /// Long enough that a turn ending and the next starting straight after, as
    /// the inbox's next send or a driver's next prompt does, keeps the activity.
    static let releaseAfter: TimeInterval = 5

    struct Activities {
        let begin: () -> NSObjectProtocol
        let end: (NSObjectProtocol) -> Void

        static let process = Activities(
            begin: {
                ProcessInfo.processInfo.beginActivity(
                    options: BusyActivity.options, reason: "A Claude session is working")
            },
            end: { ProcessInfo.processInfo.endActivity($0) })
    }

    /// Runs the work after the delay, unless the returned cancel runs first.
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> () -> Void

    static let mainQueue: Schedule = { delay, work in
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    private let activities: Activities
    private let log: (String) -> Void
    private let schedule: Schedule
    private let releaseAfter: TimeInterval

    private var token: NSObjectProtocol? // main
    private var cancelRelease: (() -> Void)? // main
    private var terminated = false // main

    private let lock = NSLock()
    private var busy = 0 // lock
    private var held = false // lock

    init(
        activities: Activities = .process,
        log: @escaping (String) -> Void,
        schedule: @escaping Schedule = BusyActivity.mainQueue,
        releaseAfter: TimeInterval = BusyActivity.releaseAfter
    ) {
        self.activities = activities
        self.log = log
        self.schedule = schedule
        self.releaseAfter = releaseAfter
    }

    var status: String {
        lock.lock(); defer { lock.unlock() }
        return "busy activity \(held ? "held" : "not held"), \(Self.sessions(busy))"
    }

    func update(busySessions count: Int) {
        guard !terminated else { return }
        setState(busy: count, held: token != nil)
        if count > 0 {
            cancelRelease?()
            cancelRelease = nil
            guard token == nil else { return }
            token = activities.begin()
            setState(busy: count, held: true)
            log("busy activity began, \(Self.sessions(count))")
        } else if token != nil, cancelRelease == nil {
            cancelRelease = schedule(releaseAfter) { [weak self] in self?.release() }
        }
    }

    func terminate() {
        guard !terminated else { return }
        terminated = true
        cancelRelease?()
        cancelRelease = nil
        guard let token else { return }
        activities.end(token)
        self.token = nil
        let count = setHeld(false)
        log("busy activity ended at quit, \(Self.sessions(count))")
    }

    private func release() {
        cancelRelease = nil
        guard let token, currentBusy() == 0 else { return }
        activities.end(token)
        self.token = nil
        _ = setHeld(false)
        log("busy activity ended, no session busy for \(Int(releaseAfter))s")
    }

    private func setState(busy: Int, held: Bool) {
        lock.lock(); defer { lock.unlock() }
        self.busy = busy
        self.held = held
    }

    private func setHeld(_ value: Bool) -> Int {
        lock.lock(); defer { lock.unlock() }
        held = value
        return busy
    }

    private func currentBusy() -> Int {
        lock.lock(); defer { lock.unlock() }
        return busy
    }

    private static func sessions(_ count: Int) -> String {
        count == 1 ? "1 busy session" : "\(count) busy sessions"
    }
}
