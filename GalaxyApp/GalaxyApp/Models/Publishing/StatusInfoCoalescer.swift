import Foundation

/// Decides when git status results reach the sidebar. Results fold into one
/// snapshot, published at most once per `interval`, and never when the
/// snapshot equals the one already out: every publish re-runs layout for the
/// whole window, and most results change nothing.
///
/// Main thread only.
final class StatusInfoCoalescer<Info: Equatable> {
    typealias Snapshot = [UUID: Info]

    private let interval: TimeInterval
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let publish: (Snapshot) -> Void

    private(set) var published: Snapshot = [:]
    private var desired: Snapshot = [:]
    private var flushScheduled = false
    private var isPaused = false

    init(
        interval: TimeInterval,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void,
        publish: @escaping (Snapshot) -> Void
    ) {
        self.interval = interval
        self.schedule = schedule
        self.publish = publish
    }

    func replaceAll(_ snapshot: Snapshot) {
        desired = snapshot
        changed()
    }

    /// A nil `info` drops the session's entry.
    func update(_ sessionId: UUID, _ info: Info?) {
        desired[sessionId] = info
        changed()
    }

    func pause() {
        isPaused = true
    }

    /// Publishes what accumulated while paused, now.
    func resume() {
        isPaused = false
        flush()
    }

    private func changed() {
        guard !isPaused, !flushScheduled, desired != published else { return }
        flushScheduled = true
        schedule(interval) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            if !self.isPaused { self.flush() }
        }
    }

    private func flush() {
        guard desired != published else { return }
        published = desired
        publish(published)
    }
}
