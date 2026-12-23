import Foundation

/// Refuses work asked for while earlier work is still running, rather than
/// starting it alongside or queueing it.
final class OneAtATime: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    /// What `work` returned, or nil when it was refused.
    func run<T>(_ work: () async throws -> T) async rethrows -> T? {
        guard begin() else { return nil }
        defer { end() }
        return try await work()
    }

    private func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return false }
        running = true
        return true
    }

    private func end() {
        lock.lock()
        running = false
        lock.unlock()
    }
}
