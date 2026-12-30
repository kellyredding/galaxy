import Foundation

// Sandboxed smoke check for turn pairing. Runs as its own process — no
// app, no window, no query service. Run via `make smoke`. Exits
// non-zero if any check fails.
//
// It exists because two surfaces render these pairs — the Ledger's Last
// activity sub-tab and a stopped session's history panel — and until
// this file there was nowhere either of them could be checked. The
// pairing lived inside a `View` struct, reachable only by the app.
//
// What is asserted here is what a reader of those views cannot check by
// reading: which half of a pair supplies the prompt when the other half
// is missing, that a payload the recorder truncated is reported rather
// than silently dropped, and which end of the returned list is the
// newest turn.
//
// What this does NOT check, stated plainly: anything with a pixel in
// it. Panel height, glyph choice and truncation width stay per-view.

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

// MARK: - Fixtures

/// A Gregorian UTC calendar, built rather than borrowed from the
/// environment so a check means the same thing on any machine.
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!

func at(
    _ year: Int, _ month: Int, _ day: Int,
    _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0
) -> Date {
    utc.date(
        from: DateComponents(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second))!
}

var nextId: Int64 = 0

func event(
    _ eventType: String,
    turn: String?,
    detail: String?,
    at when: Date = at(2026, 9, 8, 12)
) -> TimelineEvent {
    nextId += 1
    return TimelineEvent(
        id: nextId,
        eventType: eventType,
        occurredAt: when,
        source: "smoke",
        durationIdentifier: turn.map { "turn--\($0)" },
        detailData: detail,
        createdAt: "2026-09-08 12:00:00",
        updatedAt: "2026-09-08 12:00:00")
}

/// The CLI is always asked with `--reverse`, so a fixture list is
/// newest first. Built here in that order on purpose — a fixture that
/// reads oldest-first would let a reversed implementation pass.
func initiated(_ turn: String, _ message: String) -> TimelineEvent {
    event(
        "turn:initiated", turn: turn,
        detail: #"{"user_message":"\#(message)"}"#)
}

func completed(
    _ turn: String, _ message: String, _ response: String
) -> TimelineEvent {
    event(
        "turn:completed", turn: turn,
        detail: """
            {"user_message":"\(message)",\
            "assistant_response":"\(response)"}
            """)
}

// MARK: - Pairing

check("pairing: an initiated and its end become one pair") {
    let pairs = TurnPairing.pairs(
        from: [completed("a", "ask", "answer"), initiated("a", "ask")],
        limit: 5, order: .chronological)
    guard pairs.count == 1 else { return false }
    return pairs[0].userMessage == .text("ask")
        && pairs[0].assistantResponse == .text("answer")
        && pairs[0].initiatedEvent != nil
}

check("pairing: a pair is identified by its end event") {
    let end = completed("a", "ask", "answer")
    let pairs = TurnPairing.pairs(
        from: [end, initiated("a", "ask")],
        limit: 5, order: .chronological)
    return pairs.first?.id == end.id
}

// The reason the prompt is read from the end event first. Asking for
// the most recent N turns cuts the window at an arbitrary point, so the
// oldest pair in view routinely has no `turn:initiated` — and
// `turn:completed` carries the prompt too.
check("pairing: a pair with no initiated half still shows the prompt") {
    let pairs = TurnPairing.pairs(
        from: [completed("a", "ask", "answer")],
        limit: 5, order: .chronological)
    guard pairs.count == 1 else { return false }
    return pairs[0].initiatedEvent == nil
        && pairs[0].userMessage == .text("ask")
}

check("pairing: an initiated with no end is not a turn yet") {
    TurnPairing.pairs(
        from: [initiated("a", "ask")],
        limit: 5, order: .chronological
    ).isEmpty
}

check("pairing: an initiated carrying no turn id is dropped") {
    let orphan = event(
        "turn:initiated", turn: nil,
        detail: #"{"user_message":"ask"}"#)
    return TurnPairing.pairs(
        from: [orphan], limit: 5, order: .chronological
    ).isEmpty
}

// `turn:interrupted` is recorded by SessionManager when Esc lands
// mid-turn, and it carries no response. That is a different fact from a
// response the recorder truncated, and the panel says so differently.
check("pairing: an interrupted turn has an absent response") {
    let interrupted = event(
        "turn:interrupted", turn: "a",
        detail: #"{"user_message":"ask"}"#)
    let pairs = TurnPairing.pairs(
        from: [interrupted, initiated("a", "ask")],
        limit: 5, order: .chronological)
    guard pairs.count == 1 else { return false }
    return pairs[0].assistantResponse == .absent
        && pairs[0].userMessage == .text("ask")
}

// MARK: - Order

check("order: chronological puts the oldest pair first") {
    let pairs = TurnPairing.pairs(
        from: [
            completed("c", "third", "3"), initiated("c", "third"),
            completed("b", "second", "2"), initiated("b", "second"),
            completed("a", "first", "1"), initiated("a", "first"),
        ],
        limit: 5, order: .chronological)
    return pairs.map(\.userMessage)
        == [.text("first"), .text("second"), .text("third")]
}

check("order: reverse chronological puts the newest pair first") {
    let pairs = TurnPairing.pairs(
        from: [
            completed("c", "third", "3"), initiated("c", "third"),
            completed("b", "second", "2"), initiated("b", "second"),
            completed("a", "first", "1"), initiated("a", "first"),
        ],
        limit: 5, order: .reverseChronological)
    return pairs.map(\.userMessage)
        == [.text("third"), .text("second"), .text("first")]
}

// The limit has to bite before the reversal, or asking for the most
// recent two would hand back the oldest two.
check("order: the limit keeps the newest, whichever way the list reads") {
    let events = [
        completed("c", "third", "3"), initiated("c", "third"),
        completed("b", "second", "2"), initiated("b", "second"),
        completed("a", "first", "1"), initiated("a", "first"),
    ]
    let chrono = TurnPairing.pairs(
        from: events, limit: 2, order: .chronological)
    let reverse = TurnPairing.pairs(
        from: events, limit: 2, order: .reverseChronological)
    return chrono.map(\.userMessage)
        == [.text("second"), .text("third")]
        && reverse.map(\.userMessage)
        == [.text("third"), .text("second")]
}

// MARK: - Truncated records

// The defect this enum exists for. The ledger hooks spawn the timeline
// recorder without waiting, so a payload past the pipe buffer arrives
// cut mid-string. 19 such rows are in the live database. Read through
// `try?` into a nil, they render as blank space on the one screen whose
// whole job is to show what was said.
check("truncated: a payload cut mid-string is unreadable, not absent") {
    let cut = event(
        "turn:completed", turn: "a",
        detail: #"{"user_message":"ask","assistant_response":"answ"#)
    let pairs = TurnPairing.pairs(
        from: [cut], limit: 5, order: .chronological)
    guard pairs.count == 1 else { return false }
    return pairs[0].assistantResponse == .unreadable
        && pairs[0].userMessage == .unreadable
}

check("truncated: a readable half is preferred over a truncated one") {
    let cut = event(
        "turn:completed", turn: "a",
        detail: #"{"user_message":"ask","assistant_response":"answ"#)
    let pairs = TurnPairing.pairs(
        from: [cut, initiated("a", "ask")],
        limit: 5, order: .chronological)
    guard pairs.count == 1 else { return false }
    // The end event is read first and is truncated; the initiated half
    // still has the prompt, and that is what a reader should get.
    return pairs[0].userMessage == .text("ask")
        && pairs[0].assistantResponse == .unreadable
}

check("truncated: a field the payload never had is absent") {
    let noResponse = event(
        "turn:completed", turn: "a",
        detail: #"{"user_message":"ask"}"#)
    let pairs = TurnPairing.pairs(
        from: [noResponse], limit: 5, order: .chronological)
    return pairs.first?.assistantResponse == .absent
}

check("truncated: an empty string field is absent, not empty text") {
    let empty = event(
        "turn:completed", turn: "a",
        detail: #"{"user_message":"ask","assistant_response":""}"#)
    let pairs = TurnPairing.pairs(
        from: [empty], limit: 5, order: .chronological)
    return pairs.first?.assistantResponse == .absent
}

check("truncated: a missing payload is absent, not unreadable") {
    let pairs = TurnPairing.pairs(
        from: [event("turn:completed", turn: "a", detail: nil)],
        limit: 5, order: .chronological)
    guard pairs.count == 1 else { return false }
    return pairs[0].userMessage == .absent
        && pairs[0].assistantResponse == .absent
}

// A JSON document that parses but is not an object — the recorder
// writes objects, so anything else means the record is not what it
// claims to be, and reporting it as absent would hide that.
check("truncated: a payload that is not an object is unreadable") {
    let pairs = TurnPairing.pairs(
        from: [event("turn:completed", turn: "a", detail: "[1,2,3]")],
        limit: 5, order: .chronological)
    return pairs.first?.userMessage == .unreadable
}

// MARK: - Span matching

// The timeline's bars pair a turn's two halves by identifier. Time order
// is what it used before, and a turn the ledger closed as stale — stamped
// with its start time, from a different clock than the start event's own —
// then sorted ahead of its start and was drawn as ongoing for good.

func span(_ at: Date, _ type: String = "turn:completed") -> TimelineEvent {
    event(type, turn: "t", detail: nil, at: at)
}

check("spans: an end stamped after its start closes it at its own time") {
    let start = span(at(2026, 9, 23, 14, 56, 25), "turn:initiated")
    let end = span(at(2026, 9, 23, 14, 56, 55))
    let result = TurnSpanMatching.match(starts: [start], ends: [end])
    guard result.matched.count == 1 else { return false }
    return result.matched[0].end.occurredAt == end.occurredAt
}

// The row that prompted this, to the second.
check("spans: an end stamped before its start closes it at the start") {
    let start = span(at(2026, 9, 23, 14, 56, 25), "turn:initiated")
    let end = span(at(2026, 9, 23, 14, 56, 24), "turn:abandoned")
    let result = TurnSpanMatching.match(starts: [start], ends: [end])
    guard result.matched.count == 1 else { return false }
    let closed = result.matched[0].end
    return closed.occurredAt == start.occurredAt
        && closed.id == end.id
        && closed.eventType == "turn:abandoned"
}

// No tolerance: the identifier decides, so the size of the gap cannot.
check("spans: an end stamped an hour before its start still closes it") {
    let start = span(at(2026, 9, 23, 15), "turn:initiated")
    let end = span(at(2026, 9, 23, 14), "turn:abandoned")
    let result = TurnSpanMatching.match(starts: [start], ends: [end])
    return result.matched.count == 1
        && result.matched[0].end.occurredAt == start.occurredAt
}

check("spans: the earliest end closes the turn and a later one is dropped") {
    let start = span(at(2026, 9, 23, 14), "turn:initiated")
    let first = span(at(2026, 9, 23, 14, 0, 10))
    let second = span(at(2026, 9, 23, 14, 1, 10), "turn:abandoned")
    let result = TurnSpanMatching.match(starts: [start], ends: [second, first])
    guard result.matched.count == 1 else { return false }
    // Dropped, not handed back: returned, it could close another turn.
    return result.matched[0].end.id == first.id
        && result.unmatchedEnds.isEmpty
}

check("spans: a start with no end stays open") {
    let start = span(at(2026, 9, 23, 14), "turn:initiated")
    let result = TurnSpanMatching.match(starts: [start], ends: [])
    return result.matched.isEmpty && result.unmatchedStarts.map(\.id) == [start.id]
}

check("spans: an end whose start is out of view is handed back unmatched") {
    let end = span(at(2026, 9, 23, 14))
    let result = TurnSpanMatching.match(starts: [], ends: [end])
    return result.matched.isEmpty && result.unmatchedEnds.map(\.id) == [end.id]
}

check("spans: the result does not depend on the order events arrive in") {
    let start = span(at(2026, 9, 23, 14), "turn:initiated")
    let first = span(at(2026, 9, 23, 14, 0, 10))
    let second = span(at(2026, 9, 23, 14, 0, 10), "turn:abandoned")
    let a = TurnSpanMatching.match(starts: [start], ends: [first, second])
    let b = TurnSpanMatching.match(starts: [start], ends: [second, first])
    return a.matched.map(\.end.id) == b.matched.map(\.end.id)
        && a.matched.first?.end.id == first.id
}

// MARK: - The running turn

// A session's turn as `Session` drives it: every start is told to the rule,
// and an end closes the turn unless the rule says it is another's.
struct Turns {
    var running = RunningTurn()
    var inTurn = false

    mutating func start(_ id: String?) {
        running.started(id, whileRunning: inTurn)
        inTurn = true
    }

    mutating func end(_ type: String, _ id: String?) {
        if inTurn, !running.outlives("socket:timeline.\(type)", of: id) {
            inTurn = false
        }
    }
}

check("running: an older turn's abandonment leaves the newer one going") {
    var turns = Turns()
    turns.start("turn--a")
    turns.start("turn--b")
    turns.end("turn:abandoned", "turn--a")
    guard turns.inTurn else { return false }
    turns.end("turn:completed", "turn--b")
    return !turns.inTurn
}

check("running: the running turn's own abandonment ends it") {
    var turns = Turns()
    turns.start("turn--a")
    turns.end("turn:abandoned", "turn--a")
    return !turns.inTurn
}

// The start may have been lost, so holding these to the id would leave the
// session busy for good.
check("running: a completion, failure or interruption with another id ends it") {
    ["turn:completed", "turn:failed", "turn:interrupted"].allSatisfy { type in
        var turns = Turns()
        turns.start("turn--a")
        turns.end(type, "turn--other")
        return !turns.inTurn
    }
}

check("running: an abandonment with no id, or over a turn with none, ends it") {
    var unnamedEnd = Turns()
    unnamedEnd.start("turn--a")
    unnamedEnd.end("turn:abandoned", nil)
    var unnamedTurn = Turns()
    unnamedTurn.start(nil)
    unnamedTurn.end("turn:abandoned", "turn--a")
    return !unnamedEnd.inTurn && !unnamedTurn.inTurn
}

check("running: a start with no id keeps a running turn's, not a finished one's") {
    var turns = Turns()
    turns.start("turn--a")
    turns.start(nil)
    guard turns.running.id == "turn--a" else { return false }
    turns.end("turn:completed", nil)
    turns.start(nil)
    return turns.running.id == nil
}

check("running: the socket message's turn id is read, and may be missing") {
    func envelope(_ extra: String) throws -> EventEnvelope {
        let json = """
            {"v":1,"event":"timeline.turn:abandoned","ledger_session_id":1,\
            "session_identifiers":[],"ts":0\(extra)}
            """
        return try JSONDecoder().decode(EventEnvelope.self, from: Data(json.utf8))
    }
    return try envelope(#","duration_identifier":"turn--a""#).durationIdentifier == "turn--a"
        && envelope("").durationIdentifier == nil
}

// `Turns` above stands in for `Session`, so the real wiring is read as text.
func model(_ name: String) throws -> String {
    let file = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("GalaxyApp/Models/\(name)")
    return try String(contentsOf: file, encoding: .utf8)
}

check("running: Session tells the rule each start, and asks it before ending a turn") {
    var rest = try model("Session.swift")[...]
    return [
        "func startTurn(", "runningTurn.started(turnID, whileRunning: isInTurn)",
        "func endTurn(", "if runningTurn.outlives(source, of: turnID) {",
        "return\n        }", "isInTurn = false",
    ].allSatisfy { part in
        guard let found = rest.range(of: part) else { return false }
        rest = rest[found.upperBound...]
        return true
    }
}

check("running: EventCoordinator passes a turn's start and end their id") {
    try model("EventCoordinator.swift")
        .components(separatedBy: "turnID: envelope.durationIdentifier\n").count == 3
}

print(
    failures == 0
        ? "\n✅ all turn history checks passed"
        : "\n❌ \(failures) turn history check(s) failed")
exit(failures == 0 ? 0 : 1)
