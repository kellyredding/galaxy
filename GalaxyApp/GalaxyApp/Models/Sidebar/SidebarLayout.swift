import Foundation

/// One sidebar row as the sidebar's rules see it, with no view or process
/// behind it, so every move and its refusal can be decided and checked
/// without the app.
struct SidebarEntry {
    enum Kind: String {
        case session, marker
    }

    let kind: Kind
    let id: UUID
    var name: String
    /// A marker's emoji; empty for a session.
    var emoji: String
    /// A driven session's owner, or the name of the agent that made a marker.
    /// Nil is the user's own.
    var owner: String?
    /// What a caller's token is checked against.
    var key: SidebarKey

    static func session(
        _ id: UUID, name: String, owner: String? = nil, token: String? = nil
    ) -> SidebarEntry {
        SidebarEntry(
            kind: .session, id: id, name: name, emoji: "", owner: owner,
            key: token.map(SidebarKey.token) ?? .none)
    }

    static func marker(
        _ id: UUID, name: String, emoji: String = "", createdBy: String? = nil,
        tokenDigest: String? = nil
    ) -> SidebarEntry {
        SidebarEntry(
            kind: .marker, id: id, name: name, emoji: emoji, owner: createdBy,
            key: tokenDigest.map(SidebarKey.digest) ?? .none)
    }

    /// How a refusal or the layout names it: a marker by emoji and name.
    var label: String {
        guard kind == .marker else { return name }
        let text = [emoji, name].filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? "(unnamed)" : text
    }

    var shortID: String { String(id.uuidString.prefix(8)) }
}

/// What opens an item for a caller.
enum SidebarKey {
    /// The user's: no token opens it.
    case none
    /// A driven session's token, which the session keeps readable.
    case token(String)
    /// A marker's token, kept only as its digest.
    case digest(String)

    func opens(with candidate: String?) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        switch self {
        case .none: return false
        case .token(let token): return DrivenToken.matches(candidate, token)
        case .digest(let digest): return DrivenToken.matches(MarkerToken.digest(of: candidate), digest)
        }
    }
}

/// Where an item goes.
enum SidebarPlacement: Equatable {
    /// The top of the sidebar, above every marker.
    case first
    /// The bottom of the sidebar.
    case last
    /// Straight after a session or a marker.
    case after(UUID)
    /// In a marker's section: straight below it, or at the section's end.
    case under(UUID, atEnd: Bool)

    /// The wire form a request carries:
    /// `{"at":"first"|"last"}`, `{"after":"<id>"}` or
    /// `{"under":"<id>","at":"first"|"last"}` (`at` defaults to last).
    static func parse(_ raw: Any?) -> Result<SidebarPlacement, DrivenFailure> {
        guard let object = raw as? [String: Any] else {
            return .failure(.init(message: "a move needs a place: --under, --after, --first or --last"))
        }
        let at = object["at"] as? String
        if let at, at != "first", at != "last" {
            return .failure(.init(message: "unknown place \"\(at)\": use first or last"))
        }
        if let under = object["under"] {
            guard object["after"] == nil else {
                return .failure(.init(message: "give --under or --after, not both"))
            }
            return id(under, flag: "--under").map { .under($0, atEnd: at != "first") }
        }
        if let after = object["after"] {
            guard at == nil else {
                return .failure(.init(message: "--after places it already; drop --first/--last"))
            }
            return id(after, flag: "--after").map { .after($0) }
        }
        switch at {
        case "first": return .success(.first)
        case "last": return .success(.last)
        default:
            return .failure(.init(message: "a move needs a place: --under, --after, --first or --last"))
        }
    }

    private static func id(_ raw: Any, flag: String) -> Result<UUID, DrivenFailure> {
        guard let text = raw as? String, let id = UUID(uuidString: text) else {
            return .failure(.init(message: "\(flag) needs a full sidebar item id"))
        }
        return .success(id)
    }
}

/// The sidebar's order: where a placement lands, and which marker each
/// session sits under. A section is a marker and the sessions below it, up to
/// the next marker.
enum SidebarLayout {
    /// The index `placement` gives a row inserted into `rows`.
    static func insertionIndex(
        _ placement: SidebarPlacement, in rows: [SidebarEntry]
    ) -> Result<Int, DrivenFailure> {
        switch placement {
        case .first:
            return .success(0)
        case .last:
            return .success(rows.count)
        case .after(let id):
            return index(of: id, in: rows).map { $0 + 1 }
        case .under(let markerID, let atEnd):
            return index(of: markerID, in: rows).flatMap { (at: Int) -> Result<Int, DrivenFailure> in
                guard rows[at].kind == .marker else {
                    return .failure(
                        .init(message: "\(markerID.uuidString) is a session, not a marker: use --after to place it beside a session"))
                }
                guard atEnd else { return .success(at + 1) }
                let next = rows[(at + 1)...].firstIndex { $0.kind == .marker }
                return .success(next ?? rows.count)
            }
        }
    }

    /// `rows` with the item `id` taken out and put back at `placement`.
    static func moving(
        _ id: UUID, to placement: SidebarPlacement, in rows: [SidebarEntry]
    ) -> Result<[SidebarEntry], DrivenFailure> {
        index(of: id, in: rows).flatMap { (from: Int) -> Result<[SidebarEntry], DrivenFailure> in
            let entry = rows[from]
            switch placement {
            case .after(let target) where target == id,
                .under(let target, _) where target == id:
                return .failure(.init(message: "\(entry.kind.rawValue) \(entry.shortID) can't be placed beside itself"))
            case .under where entry.kind == .marker:
                return .failure(.init(message: "a marker can't go under a marker: use --after, --first or --last"))
            default:
                break
            }
            var rest = rows
            rest.remove(at: from)
            return insertionIndex(placement, in: rest).map { to in
                rest.insert(entry, at: to)
                return rest
            }
        }
    }

    /// The marker the row at `index` sits under, nil above every marker.
    static func marker(above index: Int, in rows: [SidebarEntry]) -> UUID? {
        guard index > 0 else { return nil }
        return rows[..<min(index, rows.count)].last { $0.kind == .marker }?.id
    }

    /// The marker an item sits under, nil above every marker or when it
    /// isn't in the sidebar.
    static func section(of id: UUID, in rows: [SidebarEntry]) -> UUID? {
        guard let at = rows.firstIndex(where: { $0.id == id }) else { return nil }
        return marker(above: at, in: rows)
    }

    /// The sessions in a marker's section, in order.
    static func sessions(under markerID: UUID, in rows: [SidebarEntry]) -> [UUID] {
        guard let at = rows.firstIndex(where: { $0.id == markerID }) else { return [] }
        return Array(rows[(at + 1)...].prefix { $0.kind == .session }.map(\.id))
    }

    /// The item right above `id`, nil when it is first.
    static func predecessor(of id: UUID, in rows: [SidebarEntry]) -> UUID? {
        guard let at = rows.firstIndex(where: { $0.id == id }), at > 0 else { return nil }
        return rows[at - 1].id
    }

    static func index(of id: UUID, in rows: [SidebarEntry]) -> Result<Int, DrivenFailure> {
        guard let at = rows.firstIndex(where: { $0.id == id }) else {
            return .failure(.init(message: "no item in the sidebar has id \(id.uuidString)"))
        }
        return .success(at)
    }
}
