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

// MARK: - Result

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
