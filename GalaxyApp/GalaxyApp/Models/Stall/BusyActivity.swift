import Foundation

/// Tells macOS Galaxy is doing user-initiated work while any session is busy,
/// as `BusySessions` counts it, so a hidden Galaxy isn't put in App Nap while
/// an agent works, and lets go once none has been for `releaseAfter`, so an
/// idle Galaxy still naps. `update` and `terminate` are for the main thread;
/// `beginEarly` and `status`, any thread.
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

    /// A timer source, since a cancelled `DispatchWorkItem` stays queued, with
    /// all it captured, until its deadline.
    static let mainQueue: Schedule = { delay, work in
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay)
        // The handler holds its own timer, so it lasts until it fires or is
        // cancelled, whatever the caller keeps; cancelling lets both go.
        timer.setEventHandler {
            timer.cancel()
            work()
        }
        timer.resume()
        return { timer.cancel() }
    }

    private let activities: Activities
    private let log: (String) -> Void
    private let schedule: Schedule
    private let releaseAfter: TimeInterval
    private let now: () -> TimeInterval

    private let lock = NSLock()
    private var token: NSObjectProtocol? // lock
    private var cancelRelease: (() -> Void)? // lock
    private var releaseID = 0 // lock
    private var terminated = false // lock
    private var sessions = BusySessions() // lock
    private var busy = BusySessions.Count() // lock
    private var cancelExpiry: (() -> Void)? // lock

    /// `now` defaults to the clock `mainQueue`'s delays run on, which stops
    /// while the Mac sleeps.
    init(
        activities: Activities = .process,
        log: @escaping (String) -> Void,
        schedule: @escaping Schedule = BusyActivity.mainQueue,
        releaseAfter: TimeInterval = BusyActivity.releaseAfter,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.activities = activities
        self.log = log
        self.schedule = schedule
        self.releaseAfter = releaseAfter
        self.now = now
    }

    var status: String {
        lock.lock(); defer { lock.unlock() }
        let givenUp = busy.givenUp > 0 ? ", \(busy.givenUp) not counted, \(Self.unchanged)" : ""
        return "busy activity \(token != nil ? "held" : "not held"), \(Self.describe(busy))\(givenUp)"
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
        if busy.total == 0 { scheduleRelease() }
        lock.unlock()
        if began { log("busy activity began early, a driver's message arrived") }
    }

    /// Takes every session as it now stands.
    func update(sessions states: [BusySessions.State]) {
        lock.lock()
        guard !terminated else { return lock.unlock() }
        let at = now()
        busy = sessions.count(states, at: at)
        // Nothing announces that unchanged agents have stopped counting, so a
        // recount is scheduled, and only while some session counts that way.
        cancelExpiry?()
        cancelExpiry = busy.expiresAt.map { expiresAt in
            schedule(expiresAt - at) { [weak self] in self?.update(sessions: states) }
        }
        let count = busy
        var began = false
        if count.total > 0 {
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
        if count.newlyGivenUp > 0 {
            let sessions = count.newlyGivenUp == 1 ? "1 session" : "\(count.newlyGivenUp) sessions"
            log("busy activity stopped counting \(sessions), \(Self.unchanged)")
        }
        if began { log("busy activity began, \(Self.describe(count))") }
    }

    func terminate() {
        lock.lock()
        guard !terminated else { return lock.unlock() }
        terminated = true
        cancelRelease?()
        cancelRelease = nil
        cancelExpiry?()
        cancelExpiry = nil
        let ended = token
        if let ended { activities.end(ended) }
        token = nil
        let count = busy
        lock.unlock()
        if ended != nil { log("busy activity ended at quit, \(Self.describe(count))") }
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
        let ended = busy.total == 0 ? token : nil
        if let ended {
            activities.end(ended)
            token = nil
        }
        lock.unlock()
        if ended != nil { log("busy activity ended, no session busy for \(Int(releaseAfter))s") }
    }

    private static let unchanged =
        "agents unchanged for \(Int(BusySessions.unchangedAgentsLimit / 60))m"

    private static func describe(_ count: BusySessions.Count) -> String {
        "\(count.inTurn) in a turn, \(count.agentsOnly) with only agents running"
    }
}
