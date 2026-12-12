import Foundation

/// What a held resume kept back, once its lock is released.
///
/// Whoever took the lock off can answer the prompt that swallowed the resume,
/// so the hold lifts, but nothing queued for the driver may be typed into the
/// prompt they are reading. So every entry still waiting is paused, and so is a
/// driver's message that lands afterwards, until the driver locks the session
/// again. A person's own entries are the lock's to hold, never this.
struct HeldInputPause: Equatable {
    private(set) var isActive = false
    private(set) var pausedIDs: Set<UUID> = []

    /// The lock was released. Returns the entries to pause: every one still
    /// waiting, when the release finds the resume held, and none otherwise.
    mutating func lockReleased(resumeHeld: Bool, waiting: [UUID]) -> [UUID] {
        guard resumeHeld, !isActive else { return [] }
        isActive = true
        pausedIDs.formUnion(waiting)
        return waiting
    }

    /// Whether a driver's message queued now waits paused: one accepted while
    /// the session was locked can reach the inbox after the release.
    mutating func driverQueued(_ id: UUID) -> Bool {
        guard isActive else { return false }
        pausedIDs.insert(id)
        return true
    }

    /// The lock was taken again. Returns the entries to send: those this
    /// paused that are still queued and still paused, since a person may have
    /// sent, deleted or un-paused some meanwhile.
    mutating func lockTaken(paused: [UUID]) -> [UUID] {
        guard isActive else { return [] }
        let resumed = paused.filter(pausedIDs.contains)
        self = HeldInputPause()
        return resumed
    }
}
