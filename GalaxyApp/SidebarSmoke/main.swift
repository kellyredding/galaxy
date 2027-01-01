import Foundation

// Sandboxed smoke check for the sidebar's rules for programs: where a move
// lands, who may make it, what `--force` allows, what removing a marker leaves,
// what is recorded and answered, and how a drag holds a request back. Runs as
// its own process — no app, no SessionManager, no window. Run via `make smoke`.
// Exits non-zero if any check fails.
//
// What this does NOT check: that SessionManager applies a change to the views
// or that a recorded event reaches a subscriber, which need the app.

var failures = 0

func check(_ name: String, _ body: () throws -> Bool) {
    do {
        if try body() {
            print("PASS  \(name)")
        } else {
            print("FAIL  \(name)")
            failures += 1
        }
    } catch {
        print("FAIL  \(name) — threw: \(error)")
        failures += 1
    }
}

func id(_ n: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!
}

// The sidebar every check starts from:
//   0 s1        the user's, above every marker
//   1 m1 Fixes  made by the lead, its token "m1-token"
//   2 s2        driven by the lead, token "s2-token"
//   3 s3        the user's
//   4 m2 Later  the user's
//   5 s4        driven by another lead, token "s4-token"
let lead = "a-plus-lead:gx"
let rows: [SidebarEntry] = [
    .session(id(1), name: "s1"),
    .marker(id(11), name: "Fixes", emoji: "🔧", createdBy: lead, tokenDigest: MarkerToken.digest(of: "m1-token")),
    .session(id(2), name: "s2", owner: lead, token: "s2-token"),
    .session(id(3), name: "s3"),
    .marker(id(12), name: "Later"),
    .session(id(4), name: "s4", owner: "a-plus-lead:other", token: "s4-token"),
]

func order(_ rows: [SidebarEntry]) -> [UUID] { rows.map(\.id) }

func change(_ event: String, _ detail: [String: Any]) -> Result<SidebarChange, DrivenFailure> {
    SidebarRequest.change(event, detail: detail, rows: rows, newToken: { "new-token" })
}

func succeeded(_ result: Result<SidebarChange, DrivenFailure>) -> SidebarChange? {
    if case .success(let change) = result { return change }
    return nil
}

func failure(_ result: Result<SidebarChange, DrivenFailure>) -> DrivenFailure? {
    if case .failure(let failure) = result { return failure }
    return nil
}

func under(_ marker: UUID, first: Bool = false) -> [String: Any] {
    first ? ["under": marker.uuidString, "at": "first"] : ["under": marker.uuidString]
}

let refusalAdvice = "isn't yours: ask the user first, then run it again with --force"

// MARK: - Placement

check("a placement reads first, last, after and under, under defaulting to the end") {
    SidebarPlacement.parse(["at": "first"]) == .success(.first)
        && SidebarPlacement.parse(["at": "last"]) == .success(.last)
        && SidebarPlacement.parse(["after": id(3).uuidString]) == .success(.after(id(3)))
        && SidebarPlacement.parse(under(id(11))) == .success(.under(id(11), atEnd: true))
        && SidebarPlacement.parse(under(id(11), first: true)) == .success(.under(id(11), atEnd: false))
}

check("a placement refuses nothing, both, an unknown end, after with an end, and a short id") {
    let bad: [Any?] = [
        nil, [:] as [String: Any],
        ["under": id(11).uuidString, "after": id(3).uuidString],
        ["at": "middle"],
        ["after": id(3).uuidString, "at": "first"],
        ["after": "1A2B3C4D"],
    ]
    return bad.allSatisfy {
        if case .failure = SidebarPlacement.parse($0) { return true }
        return false
    }
}

check("under a marker lands at its section's end, or straight below it with first") {
    SidebarLayout.insertionIndex(.under(id(11), atEnd: true), in: rows) == .success(4)
        && SidebarLayout.insertionIndex(.under(id(11), atEnd: false), in: rows) == .success(2)
        && SidebarLayout.insertionIndex(.under(id(12), atEnd: true), in: rows) == .success(6)
}

check("under a session, or an id not in the sidebar, is refused") {
    guard case .failure(let session) = SidebarLayout.insertionIndex(.under(id(2), atEnd: true), in: rows),
        case .failure(let missing) = SidebarLayout.insertionIndex(.after(id(99)), in: rows)
    else { return false }
    return session.message.contains("is a session, not a marker")
        && missing.message.contains("no item in the sidebar has id")
}

check("a move is a remove and then an insert") {
    let moved = try SidebarLayout.moving(id(1), to: .after(id(3)), in: rows).get()
    return order(moved) == [id(11), id(2), id(3), id(1), id(12), id(4)]
}

check("nothing is placed beside itself, and no marker goes under a marker") {
    guard case .failure = SidebarLayout.moving(id(2), to: .after(id(2)), in: rows),
        case .failure(let nested) = SidebarLayout.moving(id(11), to: .under(id(12), atEnd: true), in: rows)
    else { return false }
    return nested.message.contains("a marker can't go under a marker")
}

check("a section is a marker and the sessions below it, up to the next marker") {
    SidebarLayout.sessions(under: id(11), in: rows) == [id(2), id(3)]
        && SidebarLayout.section(of: id(3), in: rows) == id(11)
        && SidebarLayout.section(of: id(1), in: rows) == nil
        && SidebarLayout.section(of: id(4), in: rows) == id(12)
}

// MARK: - Who may

check("a driven session's own token moves it, without force") {
    SidebarAuthority.authorize(rows[2], by: .driver(token: "s2-token", force: false, by: nil)) == .success(false)
}

check("another session is refused without --force, naming it and saying to ask the user first") {
    guard case .failure(let refusal) = SidebarAuthority.authorize(
        rows[5], by: .driver(token: "s2-token", force: false, by: nil))
    else { return false }
    return refusal.errorType == "not_yours"
        && refusal.message == "session \"s4\" (00000000, driven by a-plus-lead:other) \(refusalAdvice)"
}

check("the user's own session is refused without --force, and says it is theirs") {
    guard case .failure(let refusal) = SidebarAuthority.authorize(
        rows[0], by: .driver(token: nil, force: false, by: nil))
    else { return false }
    return refusal.message.contains("(00000000, the user's)") && refusal.message.hasSuffix(refusalAdvice)
}

check("--force allows what isn't the caller's, and says it was forced") {
    SidebarAuthority.authorize(rows[0], by: .driver(token: nil, force: true, by: "x")) == .success(true)
        && SidebarAuthority.authorize(rows[5], by: .driver(token: "s2-token", force: true, by: nil)) == .success(true)
}

check("--force with the caller's own token is not recorded as forced") {
    SidebarAuthority.authorize(rows[2], by: .driver(token: "s2-token", force: true, by: nil)) == .success(false)
}

check("a marker's token opens it through its digest; any other doesn't") {
    rows[1].key.opens(with: "m1-token") && !rows[1].key.opens(with: "s2-token")
        && !rows[1].key.opens(with: MarkerToken.digest(of: "m1-token"))
        && !rows[1].key.opens(with: nil) && !rows[1].key.opens(with: "")
}

check("a marker made in the window is the user's: no token opens it") {
    guard case .failure(let refusal) = SidebarAuthority.authorize(
        rows[4], by: .driver(token: "m1-token", force: false, by: nil))
    else { return false }
    return refusal.message == "marker \"Later\" (00000000, the user's) \(refusalAdvice)"
}

check("the user in the window may change anything") {
    rows.allSatisfy { SidebarAuthority.authorize($0, by: .user) == .success(false) }
}

// MARK: - Reading

/// The layout's items over `rows` alone, with no session's facts copied.
func layoutItems(as caller: String?) -> [[String: Any]] {
    let snapshot = SessionsSnapshot(live: [], dismissed: [], sidebar: rows)
    return SidebarPlanner.layout(snapshot, as: caller)["items"] as? [[String: Any]] ?? []
}

check("the layout lists every item in order, with each session's marker") {
    let items = layoutItems(as: lead)
    return items.count == 6
        && items.map { $0["kind"] as? String } == ["session", "marker", "session", "session", "marker", "session"]
        && items[0]["marker_id"] is NSNull
        && items[2]["marker_id"] as? String == id(11).uuidString
        && items[5]["marker_id"] as? String == id(12).uuidString
        && items[1]["emoji"] as? String == "🔧"
}

check("the layout names owners, with the user's as null, and yours by the name given") {
    let items = layoutItems(as: lead)
    let anonymous = layoutItems(as: nil)
    return items[1]["created_by"] as? String == lead && items[1]["yours"] as? Bool == true
        && items[2]["owner"] as? String == lead && items[2]["yours"] as? Bool == true
        && items[4]["created_by"] is NSNull && items[4]["yours"] as? Bool == false
        && items[0]["owner"] is NSNull && items[0]["yours"] as? Bool == false
        && anonymous.allSatisfy { $0["yours"] as? Bool == false }
}

check("the layout's items give exactly these kinds, ids, names, emoji and places") {
    let items = layoutItems(as: lead)
    func marker(_ n: Int, _ name: String, _ emoji: String, _ maker: Any, _ yours: Bool) -> [String: Any] {
        ["kind": "marker", "id": id(n).uuidString, "name": name, "emoji": emoji,
         "created_by": maker, "yours": yours]
    }
    func session(_ n: Int, _ owner: Any, under: Any, _ yours: Bool) -> [String: Any] {
        ["kind": "session", "id": id(n).uuidString, "name": "s\(n)", "owner": owner,
         "marker_id": under, "yours": yours]
    }
    let expected: [[String: Any]] = [
        session(1, NSNull(), under: NSNull(), false),
        marker(11, "Fixes", "🔧", lead, true),
        session(2, lead, under: id(11).uuidString, true),
        session(3, NSNull(), under: id(11).uuidString, false),
        marker(12, "Later", "", NSNull(), false),
        session(4, rows[5].owner ?? "", under: id(12).uuidString, false),
    ]
    return (items as NSArray).isEqual(to: expected)
}

// MARK: - Making a marker

check("a new marker goes last by default and answers its id, its token and its maker") {
    guard let made = succeeded(change("sidebar.marker.create", ["owner": lead, "name": "  Review ", "emoji": "🔍"]))
    else { return false }
    let entry = made.rows.last!
    return made.rows.count == 7 && entry.kind == .marker && entry.name == "Review"
        && entry.owner == lead
        && made.reply["token"] as? String == "new-token"
        && made.reply["created_by"] as? String == lead
        && made.reply["id"] as? String == entry.id.uuidString
        && made.reply["index"] as? Int == 6
        && made.reply["after_id"] as? String == id(4).uuidString
}

check("a new marker keeps only its token's digest") {
    guard let made = succeeded(change("sidebar.marker.create", ["owner": lead, "name": "Review"])),
        case .digest(let digest) = made.rows.last!.key
    else { return false }
    return digest == MarkerToken.digest(of: "new-token") && digest != "new-token"
}

check("a new marker can go first, or after any item") {
    guard let first = succeeded(change("sidebar.marker.create", ["owner": lead, "name": "A", "placement": ["at": "first"]])),
        let after = succeeded(change("sidebar.marker.create", ["owner": lead, "name": "B", "placement": ["after": id(2).uuidString]]))
    else { return false }
    return first.rows[0].name == "A" && after.rows[3].name == "B"
        && after.reply["after_id"] as? String == id(2).uuidString
}

check("a new marker needs an owner, and a name or an emoji, and only one emoji") {
    let owner = failure(change("sidebar.marker.create", ["name": "x"]))?.message ?? ""
    let blank = failure(change("sidebar.marker.create", ["owner": lead, "name": "  "]))?.message ?? ""
    let text = failure(change("sidebar.marker.create", ["owner": lead, "emoji": "ab"]))?.message ?? ""
    let two = failure(change("sidebar.marker.create", ["owner": lead, "emoji": "🔧🔍"]))?.message ?? ""
    return owner.contains("needs an owner") && blank.contains("needs a name or an emoji")
        && text.contains("not a single emoji") && two.contains("not a single emoji")
}

check("an emoji alone makes a marker, skin tones and flags included") {
    ["🔧", "👍🏽", "🇺🇸", "❤️"].allSatisfy {
        succeeded(change("sidebar.marker.create", ["owner": lead, "emoji": $0])) != nil
    }
}

check("making a marker records sidebar:marker-created, by its maker") {
    guard let made = succeeded(change("sidebar.marker.create", ["owner": lead, "name": "Review"])),
        let event = made.events.first
    else { return false }
    return made.events.count == 1 && event.type == "sidebar:marker-created" && event.sessionID == nil
        && event.detail["created_by"] as? String == lead && event.detail["by"] as? String == lead
        && event.detail["initiated_by"] as? String == "driver" && event.detail["forced"] as? Bool == false
        && event.detail["name"] as? String == "Review" && event.detail["index"] as? Int == 6
}

// MARK: - Renaming a marker

check("a marker's token renames it, recording the previous name") {
    guard let renamed = succeeded(change(
        "sidebar.marker.rename", ["id": id(11).uuidString, "token": "m1-token", "name": "Bugs"])),
        let event = renamed.events.first
    else { return false }
    return renamed.rows[1].name == "Bugs" && renamed.rows[1].emoji == "🔧"
        && renamed.reply["forced"] as? Bool == false
        && event.type == "sidebar:marker-renamed" && event.detail["previous_name"] as? String == "Fixes"
        && event.detail["previous_emoji"] as? String == "🔧" && event.detail["by"] as? String == lead
}

check("renaming the user's marker is refused without --force, and recorded as forced with it") {
    let refused = failure(change("sidebar.marker.rename", ["id": id(12).uuidString, "name": "Soon"]))
    guard let forced = succeeded(change(
        "sidebar.marker.rename",
        ["id": id(12).uuidString, "name": "Soon", "force": true, "as": lead]))
    else { return false }
    return refused?.errorType == "not_yours" && refused?.message.hasSuffix(refusalAdvice) == true
        && forced.rows[4].name == "Soon" && forced.reply["forced"] as? Bool == true
        && forced.events.first?.detail["forced"] as? Bool == true
        && forced.events.first?.detail["by"] as? String == lead
        && forced.events.first?.detail["created_by"] is NSNull
}

check("a rename can clear the emoji alone, and one that changes nothing records nothing") {
    guard let cleared = succeeded(change(
        "sidebar.marker.rename", ["id": id(11).uuidString, "token": "m1-token", "emoji": ""])),
        let same = succeeded(change(
            "sidebar.marker.rename", ["id": id(11).uuidString, "token": "m1-token", "name": "Fixes"]))
    else { return false }
    return cleared.rows[1].emoji == "" && cleared.rows[1].name == "Fixes" && same.events.isEmpty
}

check("a rename needs a name or an emoji, and a marker") {
    let empty = failure(change("sidebar.marker.rename", ["id": id(11).uuidString, "token": "m1-token"]))
    let session = failure(change("sidebar.marker.rename", ["id": id(2).uuidString, "name": "x"]))
    return empty?.message.contains("needs a name or an emoji") == true
        && session?.message.contains("is a session, not a marker: rename a session with galaxy session rename") == true
}

// MARK: - Moving a marker

check("a marker moves alone: the sessions below it stay where they sit") {
    guard let moved = succeeded(change(
        "sidebar.marker.move",
        ["id": id(11).uuidString, "token": "m1-token", "placement": ["after": id(3).uuidString]])),
        let event = moved.events.first
    else { return false }
    return order(moved.rows) == [id(1), id(2), id(3), id(11), id(12), id(4)]
        && moved.reply["moved"] as? Bool == true && moved.reply["index"] as? Int == 3
        && moved.reply["after_id"] as? String == id(3).uuidString
        && event.type == "sidebar:marker-moved" && event.detail["previous_index"] as? Int == 1
        && event.detail["index"] as? Int == 3
}

check("a marker moves first or last") {
    guard let first = succeeded(change(
        "sidebar.marker.move", ["id": id(12).uuidString, "force": true, "placement": ["at": "first"]])),
        let last = succeeded(change(
            "sidebar.marker.move", ["id": id(11).uuidString, "token": "m1-token", "placement": ["at": "last"]]))
    else { return false }
    return first.rows[0].id == id(12) && first.reply["after_id"] is NSNull
        && last.rows.last?.id == id(11)
}

check("a marker moved where it already is answers moved:false and records nothing") {
    guard let same = succeeded(change(
        "sidebar.marker.move",
        ["id": id(11).uuidString, "token": "m1-token", "placement": ["after": id(1).uuidString]]))
    else { return false }
    return same.reply["moved"] as? Bool == false && same.events.isEmpty && order(same.rows) == order(rows)
}

check("moving another's marker is refused without --force") {
    failure(change(
        "sidebar.marker.move", ["id": id(12).uuidString, "token": "m1-token", "placement": ["at": "first"]])
    )?.errorType == "not_yours"
}

// MARK: - Removing a marker

check("removing a marker falls through: its sessions stay, under the marker above") {
    guard let removed = succeeded(change(
        "sidebar.marker.remove", ["id": id(12).uuidString, "force": true, "as": lead])),
        let event = removed.events.first
    else { return false }
    return order(removed.rows) == [id(1), id(11), id(2), id(3), id(4)]
        && removed.reply["sessions"] as? [String] == [id(4).uuidString]
        && removed.reply["now_under"] as? String == id(11).uuidString
        && removed.reply["removed"] as? Bool == true && removed.reply["forced"] as? Bool == true
        && event.type == "sidebar:marker-removed" && event.detail["sessions"] as? [String] == [id(4).uuidString]
        && event.detail["now_under"] as? String == id(11).uuidString && event.detail["forced"] as? Bool == true
}

check("removing the top marker leaves its sessions above every marker") {
    guard let removed = succeeded(change("sidebar.marker.remove", ["id": id(11).uuidString, "token": "m1-token"]))
    else { return false }
    return removed.reply["sessions"] as? [String] == [id(2).uuidString, id(3).uuidString]
        && removed.reply["now_under"] is NSNull && removed.reply["forced"] as? Bool == false
}

check("removing the user's marker is refused without --force, and a session isn't a marker") {
    failure(change("sidebar.marker.remove", ["id": id(12).uuidString]))?.errorType == "not_yours"
        && failure(change("sidebar.marker.remove", ["id": id(3).uuidString, "force": true]))?
            .message.contains("move a session with galaxy session move") == true
}

// MARK: - Moving a session

check("a session moves under a marker, last or first in its section") {
    guard let last = succeeded(change(
        "sidebar.session.move",
        ["id": id(2).uuidString, "token": "s2-token", "placement": under(id(12))])),
        let first = succeeded(change(
            "sidebar.session.move",
            ["id": id(2).uuidString, "token": "s2-token", "placement": under(id(12), first: true)]))
    else { return false }
    return order(last.rows) == [id(1), id(11), id(3), id(12), id(4), id(2)]
        && order(first.rows) == [id(1), id(11), id(3), id(12), id(2), id(4)]
        && last.reply["marker_id"] as? String == id(12).uuidString
        && first.reply["after_id"] as? String == id(12).uuidString
}

check("a session moves after a session or a marker, or to the very top or bottom") {
    guard let afterSession = succeeded(change(
        "sidebar.session.move", ["id": id(2).uuidString, "token": "s2-token", "placement": ["after": id(4).uuidString]])),
        let top = succeeded(change(
            "sidebar.session.move", ["id": id(2).uuidString, "token": "s2-token", "placement": ["at": "first"]])),
        let bottom = succeeded(change(
            "sidebar.session.move", ["id": id(2).uuidString, "token": "s2-token", "placement": ["at": "last"]]))
    else { return false }
    return afterSession.rows.last?.id == id(2) && afterSession.reply["marker_id"] as? String == id(12).uuidString
        && top.rows.first?.id == id(2) && top.reply["marker_id"] is NSNull
        && bottom.rows.last?.id == id(2)
}

check("a session's move records session:moved on its own timeline, from where to where") {
    guard let moved = succeeded(change(
        "sidebar.session.move",
        ["id": id(2).uuidString, "token": "s2-token", "placement": under(id(12))])),
        let event = moved.events.first
    else { return false }
    return moved.events.count == 1 && event.type == "session:moved" && event.sessionID == id(2)
        && event.detail["session_id"] as? String == id(2).uuidString
        && event.detail["owner"] as? String == lead && event.detail["by"] as? String == lead
        && event.detail["marker_id"] as? String == id(12).uuidString
        && event.detail["previous_marker_id"] as? String == id(11).uuidString
        && event.detail["after_id"] as? String == id(4).uuidString
        && event.detail["index"] as? Int == 5 && event.detail["previous_index"] as? Int == 2
        && event.detail["initiated_by"] as? String == "driver" && event.detail["forced"] as? Bool == false
}

check("moving the user's session, or another driver's, is refused without --force") {
    let users = failure(change(
        "sidebar.session.move", ["id": id(3).uuidString, "token": "s2-token", "placement": ["at": "first"]]))
    let others = failure(change(
        "sidebar.session.move", ["id": id(4).uuidString, "token": "s2-token", "placement": ["at": "first"]]))
    return users?.errorType == "not_yours" && users?.message.contains("session \"s3\"") == true
        && others?.errorType == "not_yours"
}

check("a forced move of the user's session is recorded as forced, under the name given") {
    guard let moved = succeeded(change(
        "sidebar.session.move",
        ["id": id(3).uuidString, "force": true, "as": lead, "placement": ["at": "first"]])),
        let event = moved.events.first
    else { return false }
    return moved.reply["forced"] as? Bool == true && event.detail["forced"] as? Bool == true
        && event.detail["by"] as? String == lead && event.detail["owner"] is NSNull
}

check("a forced move with no name given is recorded with by null") {
    guard let moved = succeeded(change(
        "sidebar.session.move", ["id": id(3).uuidString, "force": true, "placement": ["at": "first"]]))
    else { return false }
    return moved.events.first?.detail["by"] is NSNull
}

check("a session move needs a session, a place, and a full id") {
    let marker = failure(change(
        "sidebar.session.move", ["id": id(11).uuidString, "force": true, "placement": ["at": "first"]]))
    let nowhere = failure(change("sidebar.session.move", ["id": id(2).uuidString, "token": "s2-token"]))
    let short = failure(change(
        "sidebar.session.move", ["id": "00000000", "token": "s2-token", "placement": ["at": "first"]]))
    return marker?.message.contains("is a marker: move it with galaxy marker move") == true
        && nowhere?.message.contains("needs a place") == true
        && short?.message.contains("full sidebar item id") == true
}

check("a session already in place answers moved:false and records nothing") {
    guard let same = succeeded(change(
        "sidebar.session.move",
        ["id": id(2).uuidString, "token": "s2-token", "placement": under(id(11), first: true)]))
    else { return false }
    return same.reply["moved"] as? Bool == false && same.events.isEmpty
}

// MARK: - A new session filed as it's made

check("a new session's place is checked before it is made") {
    guard case .success(let none) = SidebarRequest.newSessionPlacement(nil, rows: rows),
        case .success(let filed) = SidebarRequest.newSessionPlacement(under(id(12)), rows: rows),
        case .failure(let missing) = SidebarRequest.newSessionPlacement(under(id(99)), rows: rows),
        case .failure(let session) = SidebarRequest.newSessionPlacement(under(id(3)), rows: rows)
    else { return false }
    return none == nil && filed == .under(id(12), atEnd: true)
        && missing.message.contains("no item in the sidebar")
        && session.message.contains("is a session, not a marker")
}

// MARK: - The user's drags

check("a drag records its net move once, whatever it crossed on the way") {
    var dragged = rows
    dragged.swapAt(2, 3)
    dragged.swapAt(3, 4)
    dragged.swapAt(4, 5)
    let events = SidebarPlanner.dragged(id(2), before: rows, after: dragged)
    return events.count == 1 && events[0].type == "session:moved" && events[0].sessionID == id(2)
        && events[0].detail["initiated_by"] as? String == "user" && events[0].detail["by"] is NSNull
        && events[0].detail["previous_index"] as? Int == 2 && events[0].detail["index"] as? Int == 5
        && events[0].detail["marker_id"] as? String == id(12).uuidString
        && events[0].detail["previous_marker_id"] as? String == id(11).uuidString
}

check("a drag that ends where it began records nothing") {
    var there = rows
    there.swapAt(2, 3)
    there.swapAt(2, 3)
    return SidebarPlanner.dragged(id(2), before: rows, after: there).isEmpty
}

check("a marker's drag records sidebar:marker-moved as the user's") {
    var dragged = rows
    dragged.swapAt(4, 3)
    let events = SidebarPlanner.dragged(id(12), before: rows, after: dragged)
    return events.count == 1 && events[0].type == "sidebar:marker-moved" && events[0].sessionID == nil
        && events[0].detail["initiated_by"] as? String == "user"
}

check("the user's own renames and removals are recorded as theirs") {
    guard case .success(let renamed) = SidebarPlanner.renameMarker(
        id(11), name: "Bugs", emoji: nil, by: .user, in: rows),
        case .success(let removed) = SidebarPlanner.removeMarker(id(11), by: .user, in: rows),
        case .success(let made) = SidebarPlanner.createMarker(
            name: "New", emoji: "", at: .last, by: .user, createdBy: nil, token: nil, in: rows)
    else { return false }
    return [renamed, removed, made].allSatisfy {
        $0.events.first?.detail["initiated_by"] as? String == "user" && $0.events.first?.detail["by"] is NSNull
    }
        && made.reply["token"] == nil && made.rows.last?.owner == nil
}

// MARK: - Persistence

check("a marker written before ownership existed decodes as the user's") {
    let old = #"{"id":"00000000-0000-4000-8000-000000000011","name":"Fixes","emoji":"🔧"}"#
    let marker = try JSONDecoder().decode(PersistedSessionMarker.self, from: Data(old.utf8))
    let entry = marker.entry
    guard case .none = entry.key else { return false }
    return marker.createdBy == nil && marker.tokenDigest == nil && entry.owner == nil
}

check("a marker from before emoji decodes with none") {
    let old = #"{"id":"00000000-0000-4000-8000-000000000011","name":"Fixes"}"#
    return try JSONDecoder().decode(PersistedSessionMarker.self, from: Data(old.utf8)).entry.emoji == ""
}

check("an agent's marker round-trips with its maker and digest, and never its token") {
    let marker = PersistedSessionMarker(
        id: id(11), name: "Fixes", emoji: "🔧", createdBy: lead,
        tokenDigest: MarkerToken.digest(of: "m1-token"))
    let data = try JSONEncoder().encode(marker)
    let back = try JSONDecoder().decode(PersistedSessionMarker.self, from: data)
    return back == marker && back.entry.key.opens(with: "m1-token")
        && !String(decoding: data, as: UTF8.self).contains("m1-token")
}

func persistedSessionJSON(_ n: Int) -> String {
    """
    {"id":"\(id(n).uuidString)","sessionRef":"s\(n)","givenName":"Atlas","claudeSessionId":"c0ffee",\
    "workingDirectory":"/work/atlas","personaName":"lead","isVibe":false,"createdAt":"2026-03-01T10:00:00Z",\
    "driven":{"owner":"lead","token":"tok","settings":"{}","locked":false,\
    "lastLockedAt":"2026-03-01T10:00:00Z","lastReleasedAt":"2026-03-01T10:01:00Z","lastReleasedBy":"owner"},\
    "ledgerSessionId":7,"ledgerSessionIdentifiers":["c0ffee"],"ledgerSuggestedName":"Atlas work",\
    "ledgerCwd":"/work/atlas","ledgerProjectDir":"/work","ledgerGitBranch":"main",\
    "ledgerModelDisplayName":"Opus","ledgerContextPercentage":42.5,"ledgerTokensUsed":85000,\
    "ledgerTokensMax":200000,"ledgerCostUsd":1.25,"ledgerLinesAdded":10,"ledgerLinesRemoved":3,\
    "ledgerStartedAt":"2026-03-01T10:00:00Z","ledgerUpdatedAt":"2026-03-01T10:05:00Z",\
    "inboxDepth":2,"submitBlockReason":"awaiting-reset","lostReadyRecoverable":true}
    """
}

check("the sidebar file's current shape decodes and writes back as it was read") {
    let file = """
    {"version":1,"activeSessionId":"\(id(1).uuidString)","sidebarItems":[\
    {"kind":"session","session":\(persistedSessionJSON(1))},\
    {"kind":"marker","marker":{"id":"\(id(11).uuidString)","name":"Fixes","emoji":"🔧",\
    "createdBy":"a-plus-lead:gx","tokenDigest":"abc123"}}],\
    "closedSessions":[{"session":\(persistedSessionJSON(2)),"closedAt":"2026-03-02T09:00:00Z"}]}
    """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let state = try decoder.decode(PersistedSidebarState.self, from: Data(file.utf8))
    guard state.sessions.count == 1, state.closedSessions.count == 1, state.sidebarItems.count == 2 else {
        return false
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let written = try JSONSerialization.jsonObject(with: encoder.encode(state)) as? NSDictionary
    let read = try JSONSerialization.jsonObject(with: Data(file.utf8)) as? NSDictionary
    return written != nil && written == read
}

check("a digest is 64 hex characters and differs from its token") {
    let digest = MarkerToken.digest(of: "m1-token")
    return digest.count == 64 && digest.allSatisfy(\.isHexDigit) && digest == MarkerToken.digest(of: "m1-token")
}

// MARK: - Wire

check("a refusal carries a stable error_type beside its message") {
    let data = DrivenReplyCoding.encode(.failure(SidebarAuthority.refusal(for: rows[4])))
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    return object["ok"] as? Bool == false && object["error_type"] as? String == "not_yours"
        && (object["error"] as? String)?.hasSuffix(refusalAdvice) == true
}

check("a failure with no type sends none") {
    let data = DrivenReplyCoding.encode(.failure(.init(message: "x")))
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    return object["error_type"] == nil
}

check("the sidebar's requests are the CLI's") {
    ["sidebar.layout", "sidebar.session.move", "sidebar.marker.create", "sidebar.marker.rename",
     "sidebar.marker.move", "sidebar.marker.remove"].allSatisfy(DrivenReplyCoding.requests.contains)
}

check("an unknown sidebar request is refused") {
    failure(change("sidebar.marker.explode", [:]))?.message == "unknown request: sidebar.marker.explode"
}

check("a subscribe line names one stream, the sidebar or the layout, told apart from a session's") {
    func line(_ name: String) -> Data { Data(#"{"v":1,"subscribe":"\#(name)"}"#.utf8) }
    return WatchStream.allCases == [.sidebar, .layout]
        && WatchStream.allCases.allSatisfy {
            WatchSubscribeRequest.stream(from: line($0.rawValue)) == $0
                && WatchSubscribeRequest.sessionID(from: line($0.rawValue)) == nil
        }
        && ["windows", "Layout", "00000000-0000-4000-8000-000000000001", ""].allSatisfy {
            WatchSubscribeRequest.stream(from: line($0)) == nil
        }
}

check("a sidebar line echoes the subscription and carries its facts") {
    guard let moved = succeeded(change(
        "sidebar.session.move",
        ["id": id(2).uuidString, "token": "s2-token", "placement": under(id(12))])),
        let event = moved.events.first
    else { return false }
    let data = WatchLine.encode(
        event: event.type, ref: nil, ts: 1_800_000_000, sessionID: WatchStream.sidebar.rawValue,
        detail: event.detail)
    let line = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    let detail = line["detail"] as? [String: Any] ?? [:]
    return line["type"] as? String == "session:moved" && line["session_id"] as? String == "sidebar"
        && line["event_id"] is NSNull && detail["session_id"] as? String == id(2).uuidString
}

// MARK: - A drag holds requests back

let start = Date(timeIntervalSince1970: 1_800_000_000)
var clockNow = start
let gate = SidebarDragGate(now: { clockNow })

let idle = await gate.waitUntilIdle(timeout: 0.05)
check("with no drag under way a request goes straight through") { idle }

gate.begin()
let timedOut = await gate.waitUntilIdle(timeout: 0.05)
check("a request waits out a drag, and is refused as sidebar_busy if it doesn't end") {
    !timedOut && SidebarDragGate.refusal.errorType == "sidebar_busy" && gate.isDragging
}

Task { @MainActor in
    try? await Task.sleep(nanoseconds: 20_000_000)
    gate.end()
}
let released = await gate.waitUntilIdle(timeout: 30)
check("a request waiting on a drag goes ahead as the drag ends") { released && !gate.isDragging }

gate.begin()
clockNow = start.addingTimeInterval(SidebarDragGate.abandonedAfter + 1)
let abandoned = await gate.waitUntilIdle(timeout: 0.05)
check("a drag whose end never came stops holding requests back") { abandoned && !gate.isDragging }

if failures > 0 {
    print("\n\(failures) check(s) failed")
    exit(1)
}
print("\nAll checks passed")
