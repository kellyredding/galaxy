import Foundation
import Combine

/// A user-defined section delimiter in the sidebar. Pure metadata —
/// no terminal, no process, no ledger linkage. Persists alongside
/// sessions in sessions.json. Reorderable via the same drag handle
/// as Session rows; height matches a session row exactly so the
/// drag coordinator's uniform-height math stays valid.
class SessionMarker: Identifiable, ObservableObject {
    let id: UUID

    /// Free-form display text. Empty string is allowed and renders
    /// as just the flanking horizontal lines (no text). Trimmed at
    /// commit time in the inline editor.
    @Published var name: String

    /// User-assigned emoji. Empty string = no emoji (the marker
    /// renders without a leading glyph). Otherwise a single
    /// grapheme cluster (the picker only emits whole emoji
    /// graphemes; modifiers like skin tones come along as part
    /// of the cluster).
    @Published var emoji: String

    /// The agent that made it with `galaxy marker new`, and the digest of the
    /// token it was given. Both nil for a marker made in the window: the user's.
    let createdBy: String?
    let tokenDigest: String?

    init(
        id: UUID = UUID(), name: String = "", emoji: String = "",
        createdBy: String? = nil, tokenDigest: String? = nil
    ) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.createdBy = createdBy
        self.tokenDigest = tokenDigest
    }

    /// Restore from persisted state — preserves the existing UUID
    /// so sidebar order references remain valid across launches.
    convenience init(restoring state: PersistedSessionMarker) {
        self.init(
            id: state.id, name: state.name, emoji: state.emoji ?? "",
            createdBy: state.createdBy, tokenDigest: state.tokenDigest)
    }

    func toPersistedState() -> PersistedSessionMarker {
        PersistedSessionMarker(
            id: id, name: name, emoji: emoji, createdBy: createdBy, tokenDigest: tokenDigest)
    }
}
