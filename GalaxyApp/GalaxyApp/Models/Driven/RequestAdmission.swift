import Foundation

/// Whether Galaxy runs a request whose client sends it again until Galaxy
/// says it took it (`ack: true` with `accept_by_ms`, from `galaxy session`).
///
/// The client takes silence past the deadline as "not taken" and retries, so
/// Galaxy refuses unrun a request it reads after the deadline, and runs one
/// only if its acknowledgement went out in time for the client to see it: a
/// retry can never run a request twice.
enum RequestAdmission: Equatable {
    /// Read too late: answered with `error_type: "expired"`, never run.
    case expired
    /// Acknowledged at once, then run once the acknowledgement is written.
    case admit

    /// How late past the deadline an acknowledgement may still be written. The
    /// client waits 750 ms past it, so this leaves room for the line to arrive.
    static let ackGraceMs: Int64 = 500

    /// The first line on the connection when admitted.
    static let ackLine = Data(#"{"ack":true}"#.utf8) + Data([0x0A])

    static func onRead(acceptByMs: Int64?, nowMs: Int64) -> RequestAdmission {
        guard let acceptByMs else { return .admit }
        return nowMs > acceptByMs ? .expired : .admit
    }

    static func mayRun(acceptByMs: Int64?, ackWrittenAtMs: Int64) -> Bool {
        guard let acceptByMs else { return true }
        return ackWrittenAtMs <= acceptByMs + ackGraceMs
    }

    static func nowMs(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// The refusal for a request not run because it came too late.
    static func expiredReply(event: String) -> Data {
        let object: [String: Any] = [
            "ok": false,
            "error": "Galaxy read \(event) after its deadline and did not run it",
            "error_type": "expired",
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data(#"{"error_type":"expired","ok":false}"#.utf8)
    }

    /// The answer to a request this Galaxy has no handler for.
    static func unknownReply(event: String) -> Data {
        let object: [String: Any] = ["ok": false, "error": "unknown request: \(event)"]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data(#"{"ok":false}"#.utf8)
    }
}
