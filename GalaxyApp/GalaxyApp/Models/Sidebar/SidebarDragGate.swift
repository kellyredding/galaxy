import Foundation

/// Keeps a program's change to the sidebar out of the middle of the user's drag.
///
/// A drag reorders by index, one swap per row crossed, against the order it
/// saw when it began; a move landing between two swaps would shift the rows
/// under it and the next swap would move the wrong one. So a request waits
/// for the drag to end, briefly, and is refused as `sidebar_busy` if it
/// doesn't.
@MainActor
final class SidebarDragGate {
    static let busy = "sidebar_busy"

    /// Short of the CLI's five-second wait for a reply.
    static let defaultWait: TimeInterval = 2

    /// A drag whose end never arrived, such as one whose row was taken out
    /// from under the mouse, stops holding requests back after this long.
    static let abandonedAfter: TimeInterval = 60

    private var beganAt: Date?
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private let now: () -> Date

    nonisolated init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    var isDragging: Bool {
        guard let beganAt else { return false }
        return now().timeIntervalSince(beganAt) < Self.abandonedAfter
    }

    func begin() {
        beganAt = now()
    }

    func end() {
        beganAt = nil
        let ready = waiters
        waiters.removeAll()
        for waiter in ready.values { waiter.resume(returning: true) }
    }

    /// True once no drag is under way, false if one still is after `timeout`.
    func waitUntilIdle(timeout: TimeInterval = defaultWait) async -> Bool {
        guard isDragging else { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.waiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    static var refusal: DrivenFailure {
        .init(message: "The user is dragging in the sidebar; try again in a moment", errorType: busy)
    }
}
