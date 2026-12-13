import Foundation

/// The timeline marker a session gets when its name changes, in the shape
/// `galaxy-timeline marker` writes, so the Timeline draws it like one made by
/// hand.
enum RenameMarker {
    struct Event {
        let eventType: String
        let source: String
        let detail: [String: Any]
    }

    /// Nil when the name on show stays the same, or when the rename clears the
    /// name: there is no name to mark.
    static func event(shown: String, renamedTo name: String) -> Event? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != shown else { return nil }
        return Event(
            eventType: "timeline:marker",
            source: "galaxy-app/rename",
            detail: ["title": title])
    }
}
