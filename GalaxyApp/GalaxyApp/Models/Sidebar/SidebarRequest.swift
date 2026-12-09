import Foundation

/// A `galaxy marker` or `galaxy session move` request, from the detail it
/// arrives with to the change it makes. The wire fields:
///   sidebar.marker.create {owner, name?, emoji?, placement?}
///   sidebar.marker.rename {id, name?, emoji?, token?, force?, as?}
///   sidebar.marker.move   {id, placement, token?, force?, as?}
///   sidebar.marker.remove {id, token?, force?, as?}
///   sidebar.session.move  {id, placement, token?, force?, as?}
enum SidebarRequest {
    static func change(
        _ event: String,
        detail: [String: Any],
        rows: [SidebarEntry],
        newToken: () -> String = DrivenToken.generate
    ) -> Result<SidebarChange, DrivenFailure> {
        switch event {
        case "sidebar.marker.create":
            return create(detail, rows: rows, token: newToken())
        case "sidebar.marker.rename":
            return rename(detail, rows: rows)
        case "sidebar.marker.move":
            return target(detail).flatMap { id in
                placement(detail).flatMap {
                    SidebarPlanner.moveMarker(id, to: $0, by: actor(detail), in: rows)
                }
            }
        case "sidebar.marker.remove":
            return target(detail).flatMap {
                SidebarPlanner.removeMarker($0, by: actor(detail), in: rows)
            }
        case "sidebar.session.move":
            return target(detail).flatMap { id in
                placement(detail).flatMap {
                    SidebarPlanner.moveSession(id, to: $0, by: actor(detail), in: rows)
                }
            }
        default:
            return .failure(.init(message: "unknown request: \(event)"))
        }
    }

    /// Where `session.create`'s `placement` files a new session, checked
    /// before the session is made so a bad marker costs nothing.
    static func newSessionPlacement(_ raw: Any?, rows: [SidebarEntry]) -> Result<SidebarPlacement?, DrivenFailure> {
        guard let raw else { return .success(nil) }
        return SidebarPlacement.parse(raw).flatMap { placement in
            SidebarLayout.insertionIndex(placement, in: rows).map { _ in placement }
        }
    }

    // MARK: - Private

    private static func create(
        _ detail: [String: Any], rows: [SidebarEntry], token: String
    ) -> Result<SidebarChange, DrivenFailure> {
        guard let owner = trimmed(detail["owner"]), !owner.isEmpty else {
            return .failure(.init(message: "a new marker needs an owner (--as)"))
        }
        return SidebarPlanner.markerName(detail["name"]).flatMap { name in
            SidebarPlanner.markerEmoji(detail["emoji"]).flatMap {
                (emoji: String?) -> Result<SidebarChange, DrivenFailure> in
                guard !(name ?? "").isEmpty || !(emoji ?? "").isEmpty else {
                    return .failure(.init(message: "a new marker needs a name or an emoji"))
                }
                let at: Result<SidebarPlacement, DrivenFailure> =
                    detail["placement"] == nil ? .success(.last) : placement(detail)
                return at.flatMap {
                    SidebarPlanner.createMarker(
                        name: name ?? "", emoji: emoji ?? "", at: $0,
                        by: .driver(token: nil, force: false, by: owner),
                        createdBy: owner, token: token, in: rows)
                }
            }
        }
    }

    private static func rename(_ detail: [String: Any], rows: [SidebarEntry]) -> Result<SidebarChange, DrivenFailure> {
        target(detail).flatMap { id in
            SidebarPlanner.markerName(detail["name"]).flatMap { name in
                SidebarPlanner.markerEmoji(detail["emoji"]).flatMap {
                    (emoji: String?) -> Result<SidebarChange, DrivenFailure> in
                    guard name != nil || emoji != nil else {
                        return .failure(.init(message: "rename needs a name or an emoji"))
                    }
                    return SidebarPlanner.renameMarker(id, name: name, emoji: emoji, by: actor(detail), in: rows)
                }
            }
        }
    }

    private static func target(_ detail: [String: Any]) -> Result<UUID, DrivenFailure> {
        guard let raw = detail["id"] as? String, let id = UUID(uuidString: raw) else {
            return .failure(.init(message: "needs a full sidebar item id"))
        }
        return .success(id)
    }

    private static func placement(_ detail: [String: Any]) -> Result<SidebarPlacement, DrivenFailure> {
        SidebarPlacement.parse(detail["placement"])
    }

    private static func actor(_ detail: [String: Any]) -> SidebarActor {
        .driver(token: detail["token"] as? String, force: detail["force"] as? Bool ?? false, by: trimmed(detail["as"]))
    }

    private static func trimmed(_ raw: Any?) -> String? {
        (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
