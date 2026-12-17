import Foundation

/// A file an agent's Edit or Write just touched, named by the ledger's hook, for
/// the file index: its event stream can be seconds late or drop the change.
enum WrittenPath {
    /// Its `ref` is the absolute path; the hook resolves a relative one first.
    static let event = "file.written"

    static func path(of envelope: EventEnvelope) -> String? {
        guard envelope.event == event, let ref = envelope.ref, ref.hasPrefix("/")
        else { return nil }
        return ref
    }

    /// True for a written-file event, which goes no further than the index even
    /// when it names nothing usable.
    static func forward(_ envelope: EventEnvelope, to index: ([String]) -> Void) -> Bool {
        guard envelope.event == event else { return false }
        if let path = path(of: envelope) { index([path]) }
        return true
    }
}
