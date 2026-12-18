import Foundation

/// Tells macOS Galaxy is doing user-initiated work while any session is in a
/// turn, so a hidden Galaxy isn't put in App Nap while an agent works, and
/// lets go once none has been for `releaseAfter`, so an idle Galaxy still naps.
/// `update` and `terminate` are for the main thread; `beginEarly` and
/// `status`, any thread.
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

    private let lock = NSLock()
    private var token: NSObjectProtocol? // lock
    private var cancelRelease: (() -> Void)? // lock
    private var releaseID = 0 // lock
    private var terminated = false // lock
    private var busy = 0 // lock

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
        return "busy activity \(token != nil ? "held" : "not held"), \(Self.sessions(busy))"
    }

    /// A driver's message has arrived for a turn. A napped main thread starts
    /// the turn only once it wakes, so the activity is taken here instead.
    /// The release still runs on main, so a message that never becomes a turn
    /// lets go after `releaseAfter`, as an ended turn does.
    func beginEarly() {
        lock.lock()
        guard !terminated else { return lock.unlock() }
        let began = token == nil
        if began { token = activities.begin() }
        if busy == 0 { scheduleRelease() }
        lock.unlock()
        if began { log("busy activity began early, a driver's message arrived") }
    }

    func update(busySessions count: Int) {
        lock.lock()
        guard !terminated else { return lock.unlock() }
        busy = count
        var began = false
        if count > 0 {
            cancelRelease?()
            cancelRelease = nil
            if token == nil {
                token = activities.begin()
                began = true
            }
        } else if token != nil, cancelRelease == nil {
            scheduleRelease()
        }
        lock.unlock()
        if began { log("busy activity began, \(Self.sessions(count))") }
    }

    func terminate() {
        lock.lock()
        guard !terminated else { return lock.unlock() }
        terminated = true
        cancelRelease?()
        cancelRelease = nil
        let ended = token
        if let ended { activities.end(ended) }
        token = nil
        let count = busy
        lock.unlock()
        if ended != nil { log("busy activity ended at quit, \(Self.sessions(count))") }
    }

    /// Restarts the countdown when one is already running; a release already
    /// under way on main when it's restarted stands down. The caller holds
    /// the lock.
    private func scheduleRelease() {
        cancelRelease?()
        releaseID += 1
        let id = releaseID
        cancelRelease = schedule(releaseAfter) { [weak self] in self?.release(id) }
    }

    private func release(_ id: Int) {
        lock.lock()
        guard id == releaseID else { return lock.unlock() }
        cancelRelease = nil
        let ended = busy == 0 ? token : nil
        if let ended {
            activities.end(ended)
            token = nil
        }
        lock.unlock()
        if ended != nil { log("busy activity ended, no session busy for \(Int(releaseAfter))s") }
    }

    private static func sessions(_ count: Int) -> String {
        count == 1 ? "1 busy session" : "\(count) busy sessions"
    }
}
