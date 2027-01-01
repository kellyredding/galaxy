import Foundation

/// One sidebar change as watchers and the timeline see it.
struct SidebarEvent {
    let type: String
    /// The session that moved, whose timeline gets a row; nil for a marker's
    /// event, which has no timeline and reaches only the sidebar's watchers.
    let sessionID: UUID?
    let detail: [String: Any]
}

/// A decided change: the sidebar as it will stand, what to record, and the
/// reply. Applying it is one assignment of the whole order.
struct SidebarChange {
    var rows: [SidebarEntry]
    var events: [SidebarEvent]
    var reply: [String: Any]
}

enum SidebarEvents {
    static let markerCreated = "sidebar:marker-created"
    static let markerRenamed = "sidebar:marker-renamed"
    static let markerMoved = "sidebar:marker-moved"
    static let markerRemoved = "sidebar:marker-removed"
    static let sessionMoved = "session:moved"
}

/// Every sidebar request decided against a snapshot of the sidebar, with no
/// app behind it: who may, where it lands, what is recorded and answered.
enum SidebarPlanner {
    // MARK: - Reading

    /// `{"items": [...]}` in sidebar order. `yours` compares each item's owner
    /// with the name the caller gave; it is a hint, and only a token decides.
    static func layout(_ snapshot: SessionsSnapshot, as caller: String?) -> [String: Any] {
        let rows = snapshot.sidebar
        let live = Dictionary(
            snapshot.live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let items: [[String: Any]] = rows.enumerated().map { index, entry in
            let yours = caller.map { !$0.isEmpty && $0 == entry.owner } ?? false
            switch entry.kind {
            case .marker:
                return [
                    "kind": "marker", "id": entry.id.uuidString, "name": entry.name,
                    "emoji": entry.emoji, "created_by": nullable(entry.owner), "yours": yours,
                ]
            case .session:
                let item: [String: Any] = [
                    "kind": "session", "id": entry.id.uuidString, "name": entry.name,
                    "owner": nullable(entry.owner),
                    "marker_id": nullable(SidebarLayout.marker(above: index, in: rows)?.uuidString),
                    "yours": yours,
                ]
                guard let facts = live[entry.id] else { return item }
                return item.merging(DrivenSessionReport.sidebarRow(facts)) { own, _ in own }
            }
        }
        return ["items": items]
    }

    // MARK: - Markers

    /// A new marker at `placement`. A driver's gets `token`, whose digest is
    /// all the sidebar keeps; the user's, made in the window, gets none.
    static func createMarker(
        name: String,
        emoji: String,
        at placement: SidebarPlacement,
        by actor: SidebarActor,
        createdBy: String?,
        token: String?,
        in rows: [SidebarEntry],
        id: UUID = UUID()
    ) -> Result<SidebarChange, DrivenFailure> {
        let entry = SidebarEntry.marker(
            id, name: name, emoji: emoji, createdBy: createdBy,
            tokenDigest: token.map(MarkerToken.digest(of:)))
        return SidebarLayout.insertionIndex(placement, in: rows).map { (at: Int) -> SidebarChange in
            var after = rows
            after.insert(entry, at: at)
            let afterID = SidebarLayout.predecessor(of: id, in: after)
            var detail = markerDetail(entry, actor: actor, forced: false)
            detail["index"] = at
            detail["after_id"] = nullable(afterID?.uuidString)
            var reply: [String: Any] = [
                "id": id.uuidString, "name": entry.name, "emoji": entry.emoji,
                "created_by": nullable(createdBy), "index": at,
                "after_id": nullable(afterID?.uuidString),
            ]
            if let token { reply["token"] = token }
            return SidebarChange(
                rows: after,
                events: [SidebarEvent(type: SidebarEvents.markerCreated, sessionID: nil, detail: detail)],
                reply: reply)
        }
    }

    /// Either or both of a marker's name and emoji; nil leaves one as it is.
    static func renameMarker(
        _ id: UUID, name: String?, emoji: String?, by actor: SidebarActor, in rows: [SidebarEntry]
    ) -> Result<SidebarChange, DrivenFailure> {
        marker(id, in: rows, renaming: true).flatMap { (at: Int) -> Result<SidebarChange, DrivenFailure> in
            let previous = rows[at]
            return SidebarAuthority.authorize(previous, by: actor).map { (forced: Bool) -> SidebarChange in
                var entry = previous
                if let name { entry.name = name }
                if let emoji { entry.emoji = emoji }
                var after = rows
                after[at] = entry
                var events: [SidebarEvent] = []
                if entry.name != previous.name || entry.emoji != previous.emoji {
                    var detail = markerDetail(entry, actor: actor, forced: forced, recordedFor: previous)
                    detail["previous_name"] = previous.name
                    detail["previous_emoji"] = previous.emoji
                    events.append(SidebarEvent(type: SidebarEvents.markerRenamed, sessionID: nil, detail: detail))
                }
                return SidebarChange(
                    rows: after, events: events,
                    reply: [
                        "id": id.uuidString, "name": entry.name, "emoji": entry.emoji, "forced": forced,
                    ])
            }
        }
    }

    /// The marker row alone: the sessions below it stay where they are.
    static func moveMarker(
        _ id: UUID, to placement: SidebarPlacement, by actor: SidebarActor, in rows: [SidebarEntry]
    ) -> Result<SidebarChange, DrivenFailure> {
        marker(id, in: rows, renaming: false).flatMap { at in
            SidebarAuthority.authorize(rows[at], by: actor).flatMap { forced in
                SidebarLayout.moving(id, to: placement, in: rows).map { (after: [SidebarEntry]) -> SidebarChange in
                    let to = after.firstIndex { $0.id == id } ?? at
                    let afterID = SidebarLayout.predecessor(of: id, in: after)
                    var events: [SidebarEvent] = []
                    if to != at {
                        var detail = markerDetail(rows[at], actor: actor, forced: forced)
                        detail["index"] = to
                        detail["previous_index"] = at
                        detail["after_id"] = nullable(afterID?.uuidString)
                        events.append(SidebarEvent(type: SidebarEvents.markerMoved, sessionID: nil, detail: detail))
                    }
                    return SidebarChange(
                        rows: after, events: events,
                        reply: [
                            "id": id.uuidString, "moved": to != at, "index": to,
                            "after_id": nullable(afterID?.uuidString), "forced": forced,
                        ])
                }
            }
        }
    }

    /// Falls through: the marker's sessions stay where they sit, now under
    /// the marker above it, and the reply names them.
    static func removeMarker(
        _ id: UUID, by actor: SidebarActor, in rows: [SidebarEntry]
    ) -> Result<SidebarChange, DrivenFailure> {
        marker(id, in: rows, renaming: false).flatMap { at in
            SidebarAuthority.authorize(rows[at], by: actor).map { (forced: Bool) -> SidebarChange in
                let sessions = SidebarLayout.sessions(under: id, in: rows).map(\.uuidString)
                let nowUnder = nullable(SidebarLayout.marker(above: at, in: rows)?.uuidString)
                var after = rows
                after.remove(at: at)
                var detail = markerDetail(rows[at], actor: actor, forced: forced)
                detail["sessions"] = sessions
                detail["now_under"] = nowUnder
                return SidebarChange(
                    rows: after,
                    events: [SidebarEvent(type: SidebarEvents.markerRemoved, sessionID: nil, detail: detail)],
                    reply: [
                        "id": id.uuidString, "removed": true, "sessions": sessions,
                        "now_under": nowUnder, "forced": forced,
                    ])
            }
        }
    }

    // MARK: - Sessions

    static func moveSession(
        _ id: UUID, to placement: SidebarPlacement, by actor: SidebarActor, in rows: [SidebarEntry]
    ) -> Result<SidebarChange, DrivenFailure> {
        SidebarLayout.index(of: id, in: rows).flatMap { (at: Int) -> Result<SidebarChange, DrivenFailure> in
            guard rows[at].kind == .session else {
                return .failure(
                    .init(message: "\(id.uuidString) is a marker: move it with galaxy marker move"))
            }
            return SidebarAuthority.authorize(rows[at], by: actor).flatMap { forced in
                SidebarLayout.moving(id, to: placement, in: rows).map { (after: [SidebarEntry]) -> SidebarChange in
                    let events = sessionMoved(id, before: rows, after: after, actor: actor, forced: forced)
                    let to = after.firstIndex { $0.id == id } ?? at
                    return SidebarChange(
                        rows: after, events: events,
                        reply: [
                            "id": id.uuidString, "moved": to != at, "index": to,
                            "marker_id": nullable(SidebarLayout.marker(above: to, in: after)?.uuidString),
                            "after_id": nullable(SidebarLayout.predecessor(of: id, in: after)?.uuidString),
                            "forced": forced,
                        ])
                }
            }
        }
    }

    // MARK: - The user's drags

    /// The net move of one drag, from the sidebar as it stood when the drag
    /// began: nothing when the item ended where it started.
    static func dragged(_ id: UUID, before: [SidebarEntry], after: [SidebarEntry]) -> [SidebarEvent] {
        guard let from = before.firstIndex(where: { $0.id == id }),
            let to = after.firstIndex(where: { $0.id == id }), from != to
        else { return [] }
        switch before[from].kind {
        case .session:
            return sessionMoved(id, before: before, after: after, actor: .user, forced: false)
        case .marker:
            var detail = markerDetail(before[from], actor: .user, forced: false)
            detail["index"] = to
            detail["previous_index"] = from
            detail["after_id"] = nullable(SidebarLayout.predecessor(of: id, in: after)?.uuidString)
            return [SidebarEvent(type: SidebarEvents.markerMoved, sessionID: nil, detail: detail)]
        }
    }

    // MARK: - Text

    /// A marker's name as a request gives it: trimmed; empty is allowed, as
    /// it is in the window, where it leaves only the emoji and the lines.
    static func markerName(_ raw: Any?) -> Result<String?, DrivenFailure> {
        guard let raw else { return .success(nil) }
        guard let text = raw as? String else { return .failure(.init(message: "a marker's name must be text")) }
        return .success(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// One emoji, as the window's picker gives, or empty for none.
    static func markerEmoji(_ raw: Any?) -> Result<String?, DrivenFailure> {
        guard let raw else { return .success(nil) }
        guard let text = raw as? String else { return .failure(.init(message: "an emoji must be text")) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || isOneEmoji(trimmed) else {
            return .failure(.init(message: "\"\(trimmed)\" is not a single emoji"))
        }
        return .success(trimmed)
    }

    private static func isOneEmoji(_ text: String) -> Bool {
        guard text.count == 1, let scalars = text.first?.unicodeScalars else { return false }
        return scalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
            || scalars.contains { $0.properties.isEmoji && !$0.isASCII }
    }

    // MARK: - Private

    private static func marker(_ id: UUID, in rows: [SidebarEntry], renaming: Bool) -> Result<Int, DrivenFailure> {
        SidebarLayout.index(of: id, in: rows).flatMap { (at: Int) -> Result<Int, DrivenFailure> in
            guard rows[at].kind == .marker else {
                let hint = renaming
                    ? "rename a session with galaxy session rename"
                    : "move a session with galaxy session move"
                return .failure(.init(message: "\(id.uuidString) is a session, not a marker: \(hint)"))
            }
            return .success(at)
        }
    }

    private static func sessionMoved(
        _ id: UUID, before: [SidebarEntry], after: [SidebarEntry], actor: SidebarActor, forced: Bool
    ) -> [SidebarEvent] {
        guard let from = before.firstIndex(where: { $0.id == id }),
            let to = after.firstIndex(where: { $0.id == id }), from != to
        else { return [] }
        let entry = before[from]
        var detail = actorDetail(actor, forced: forced, entry: entry)
        detail["session_id"] = id.uuidString
        detail["name"] = entry.name
        detail["owner"] = nullable(entry.owner)
        detail["marker_id"] = nullable(SidebarLayout.marker(above: to, in: after)?.uuidString)
        detail["previous_marker_id"] = nullable(SidebarLayout.marker(above: from, in: before)?.uuidString)
        detail["after_id"] = nullable(SidebarLayout.predecessor(of: id, in: after)?.uuidString)
        detail["index"] = to
        detail["previous_index"] = from
        return [SidebarEvent(type: SidebarEvents.sessionMoved, sessionID: id, detail: detail)]
    }

    private static func markerDetail(
        _ entry: SidebarEntry, actor: SidebarActor, forced: Bool, recordedFor: SidebarEntry? = nil
    ) -> [String: Any] {
        var detail = actorDetail(actor, forced: forced, entry: recordedFor ?? entry)
        detail["marker_id"] = entry.id.uuidString
        detail["name"] = entry.name
        detail["emoji"] = entry.emoji
        detail["created_by"] = nullable(entry.owner)
        return detail
    }

    private static func actorDetail(_ actor: SidebarActor, forced: Bool, entry: SidebarEntry) -> [String: Any] {
        [
            "initiated_by": actor.initiatedBy,
            "forced": forced,
            "by": nullable(SidebarAuthority.recordedName(of: actor, for: entry, forced: forced)),
        ]
    }

    static func nullable(_ value: Any?) -> Any { value ?? NSNull() }
}
