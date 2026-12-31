import Foundation

/// Codable representation of a session marker for disk persistence.
/// Lightweight — markers are pure metadata. Every field after `name` is
/// optional, so a marker written before it existed decodes with nil: `emoji`
/// resolves to empty, and a marker with no `createdBy` or `tokenDigest` is the
/// user's. No schema version bump needed — `decodeIfPresent` is the migration.
struct PersistedSessionMarker: Codable, Equatable {
    let id: UUID
    let name: String
    let emoji: String?
    /// The `--as` name of the agent that made it with `galaxy marker new`.
    let createdBy: String?
    /// The digest of the token that agent was given; the token itself is
    /// never kept.
    let tokenDigest: String?

    init(
        id: UUID, name: String, emoji: String?, createdBy: String? = nil,
        tokenDigest: String? = nil
    ) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.createdBy = createdBy
        self.tokenDigest = tokenDigest
    }

    var entry: SidebarEntry {
        .marker(id, name: name, emoji: emoji ?? "", createdBy: createdBy, tokenDigest: tokenDigest)
    }
}
