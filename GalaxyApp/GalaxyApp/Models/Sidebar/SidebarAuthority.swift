import CryptoKit
import Foundation

/// A marker's token: handed once to the agent that made the marker, and kept
/// only as a digest, so the sessions file can't hand it to anyone else.
enum MarkerToken {
    static func digest(of token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Who is changing the sidebar.
enum SidebarActor {
    /// The user, in Galaxy's window. Everything there is theirs to change.
    case user
    /// A program, holding perhaps a token. `force` is its word that the user
    /// agreed to a change of something not its own; `by` is the name it
    /// gives for the record.
    case driver(token: String?, force: Bool, by: String?)

    var initiatedBy: String {
        switch self {
        case .user: return "user"
        case .driver: return "driver"
        }
    }
}

/// Open access with a speed bump: an agent changes what it made or drives
/// with its token, and anything else only with `--force`, which it is told
/// to use only once the user has said yes.
enum SidebarAuthority {
    /// The `error_type` of a change refused for want of `--force`.
    static let notYours = "not_yours"

    /// Whether the change may go ahead, and if so whether `--force` was what
    /// allowed it.
    static func authorize(_ entry: SidebarEntry, by actor: SidebarActor) -> Result<Bool, DrivenFailure> {
        switch actor {
        case .user:
            return .success(false)
        case .driver(let token, let force, _):
            if entry.key.opens(with: token) { return .success(false) }
            return force ? .success(true) : .failure(refusal(for: entry))
        }
    }

    static func refusal(for entry: SidebarEntry) -> DrivenFailure {
        .init(
            message: "\(entry.kind.rawValue) \"\(entry.label)\" (\(entry.shortID), \(whose(entry)))"
                + " isn't yours: ask the user first, then run it again with --force",
            errorType: notYours)
    }

    /// The name a change is recorded under: the one the caller gave, or the
    /// owner its token proved it to be.
    static func recordedName(of actor: SidebarActor, for entry: SidebarEntry, forced: Bool) -> String? {
        guard case .driver(_, _, let by) = actor else { return nil }
        if let by, !by.isEmpty { return by }
        return forced ? nil : entry.owner
    }

    private static func whose(_ entry: SidebarEntry) -> String {
        guard let owner = entry.owner else { return "the user's" }
        return entry.kind == .session ? "driven by \(owner)" : "made by \(owner)"
    }
}
