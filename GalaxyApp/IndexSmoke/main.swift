import Foundation

// What Galaxy hands the file index, recorded by a closure so nothing reaches
// Galactic's store. Run via `make smoke`; exits non-zero if any check fails.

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

/// An envelope as the ledger's hook writes it.
func envelope(_ event: String, ref: String? = nil) throws -> EventEnvelope {
    var object: [String: Any] = [
        "v": 1, "event": event, "ledger_session_id": 7, "session_identifiers": ["smoke"], "ts": 0,
    ]
    if let ref { object["ref"] = ref }
    let data = try JSONSerialization.data(withJSONObject: object)
    return try JSONDecoder().decode(EventEnvelope.self, from: data)
}

/// What a forward handed the index, call by call, and whether it claimed the envelope.
func forwarding(_ envelope: EventEnvelope) -> (claimed: Bool, calls: [[String]]) {
    var calls: [[String]] = []
    let claimed = WrittenPath.forward(envelope) { calls.append($0) }
    return (claimed, calls)
}

// MARK: - Written paths

check("a written file's absolute path reaches the index, alone, in one call") {
    let result = forwarding(try envelope(WrittenPath.event, ref: "/work/app/src/a.swift"))
    return result.claimed && result.calls == [["/work/app/src/a.swift"]]
}

check("a written file's relative path reaches nothing, though the event is claimed") {
    let result = forwarding(try envelope(WrittenPath.event, ref: "src/a.swift"))
    return result.claimed && result.calls.isEmpty
}

check("a written-file event with no path reaches nothing, though it is claimed") {
    let empty = forwarding(try envelope(WrittenPath.event, ref: ""))
    let missing = forwarding(try envelope(WrittenPath.event))
    return empty.claimed && empty.calls.isEmpty && missing.claimed && missing.calls.isEmpty
}

check("any other event is left to the router and reaches nothing") {
    let events = ["session.metrics", "timeline.turn:completed", "artifact.show", "session:ready"]
    return try events.allSatisfy { event in
        let result = forwarding(try envelope(event, ref: "/work/app/src/a.swift"))
        return !result.claimed && result.calls.isEmpty
    }
}

check("the event is the one the ledger's hook sends") {
    WrittenPath.event == "file.written"
}

// MARK: - Active folders

/// A feed whose index records each list it was sent.
final class FeedHarness {
    var sent: [[String]] = []
    lazy var feed = ActiveFolders { [unowned self] in self.sent.append($0) }
}

func running(_ cwd: String?, created: String = "/created") -> ActiveFolders.Session {
    ActiveFolders.Session(isRunning: true, cwd: cwd, workingDirectory: created)
}

func stopped(_ cwd: String?, created: String = "/created") -> ActiveFolders.Session {
    ActiveFolders.Session(isRunning: false, cwd: cwd, workingDirectory: created)
}

check("a session's folder is where its agent last was") {
    running("/work/app", created: "/work").folder == "/work/app"
}

check("a session with no folder reported yet falls back to where it was created") {
    running(nil, created: "/work").folder == "/work" && running("", created: "/work").folder == "/work"
}

check("a folder that is not absolute is no folder") {
    running("work/app", created: "/work").folder == nil && running(nil, created: "work").folder == nil
}

check("with no session running, nothing is sent") {
    let h = FeedHarness()
    h.feed.update([])
    h.feed.update([stopped("/work/app")])
    return h.sent.isEmpty
}

check("a session opening sends its folder") {
    let h = FeedHarness()
    h.feed.update([running("/work/app")])
    return h.sent == [["/work/app"]]
}

check("a second session opening sends both folders, the whole list") {
    let h = FeedHarness()
    h.feed.update([running("/work/b")])
    h.feed.update([running("/work/b"), running("/work/a")])
    return h.sent == [["/work/b"], ["/work/a", "/work/b"]]
}

check("two sessions in one folder send it once") {
    let h = FeedHarness()
    h.feed.update([running("/work/app"), running("/work/app")])
    return h.sent == [["/work/app"]]
}

check("a session changing folder sends the new list") {
    let h = FeedHarness()
    h.feed.update([running("/work/a"), running("/work/b")])
    h.feed.update([running("/work/a"), running("/work/c")])
    return h.sent == [["/work/a", "/work/b"], ["/work/a", "/work/c"]]
}

check("a session closing or stopping drops its folder") {
    let h = FeedHarness()
    h.feed.update([running("/work/a"), running("/work/b")])
    h.feed.update([running("/work/a")])
    h.feed.update([running("/work/a"), stopped("/work/b")])
    return h.sent == [["/work/a", "/work/b"], ["/work/a"]]
}

check("the last session closing sends an empty list, which stops the recheck") {
    let h = FeedHarness()
    h.feed.update([running("/work/a")])
    h.feed.update([])
    return h.sent == [["/work/a"], []]
}

check("nothing is sent when the folders are unchanged") {
    let h = FeedHarness()
    h.feed.update([running("/work/a"), running("/work/b")])
    // Sessions reordered, one opened in a folder already held, one not running.
    h.feed.update([running("/work/b"), running("/work/a")])
    h.feed.update([running("/work/b"), running("/work/a"), running("/work/a")])
    h.feed.update([running("/work/b"), running("/work/a"), stopped("/work/c")])
    return h.sent == [["/work/a", "/work/b"]] && h.feed.folders == ["/work/a", "/work/b"]
}

// MARK: - Result

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
