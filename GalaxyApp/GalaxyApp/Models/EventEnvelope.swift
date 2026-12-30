import Foundation

/// Decoded event envelope from the Galaxy Ledger Unix domain socket.
///
/// Wire format is newline-delimited JSON:
/// ```json
/// {"v":1,"event":"session.metrics","ledger_session_id":42,"session_identifiers":["abc-123"],"ts":1708444800}
/// ```
///
/// Event name is a raw String (not an enum) for extensibility — unknown events
/// are silently skipped by the router. Unknown JSON keys are silently ignored
/// (Swift Codable default).
struct EventEnvelope: Codable {
    let v: Int
    let event: String
    let ledgerSessionId: Int64
    let sessionIdentifiers: [String]
    let ts: Int64
    let ref: String?
    let detailData: [String: AnyCodable]?
    /// Which turn a turn event is about: `turn--<uuid>`.
    let durationIdentifier: String?
    /// Set by a client that retries until Galaxy acknowledges the request;
    /// see `RequestAdmission`.
    let ack: Bool?
    let acceptByMs: Int64?
    let requestId: String?

    enum CodingKeys: String, CodingKey {
        case v
        case event
        case ledgerSessionId = "ledger_session_id"
        case sessionIdentifiers = "session_identifiers"
        case ts
        case ref
        case detailData = "detail_data"
        case durationIdentifier = "duration_identifier"
        case ack
        case acceptByMs = "accept_by_ms"
        case requestId = "request_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(
            keyedBy: CodingKeys.self
        )
        v = try container.decode(
            Int.self, forKey: .v
        )
        event = try container.decode(
            String.self, forKey: .event
        )
        ledgerSessionId = try container.decode(
            Int64.self, forKey: .ledgerSessionId
        )
        sessionIdentifiers = try container.decode(
            [String].self, forKey: .sessionIdentifiers
        )
        ts = try container.decode(
            Int64.self, forKey: .ts
        )
        ref = try container.decodeIfPresent(
            String.self, forKey: .ref
        )
        detailData = try container.decodeIfPresent(
            [String: AnyCodable].self,
            forKey: .detailData
        )
        durationIdentifier = try? container.decodeIfPresent(String.self, forKey: .durationIdentifier)
        ack = try? container.decodeIfPresent(Bool.self, forKey: .ack)
        acceptByMs = try? container.decodeIfPresent(Int64.self, forKey: .acceptByMs)
        requestId = try? container.decodeIfPresent(String.self, forKey: .requestId)
    }

    /// Convenience to extract a typed value from detailData.
    func detailValue<T>(
        _ key: String, as type: T.Type
    ) -> T? {
        detailData?[key]?.value as? T
    }
}

/// Type-erased Codable wrapper for heterogeneous JSON values.
struct AnyCodable: Codable {
    let value: Any

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int64.self) {
            value = intVal
        } else if let intVal = try? container.decode(Int.self) {
            value = intVal
        } else if let doubleVal = try? container.decode(Double.self) {
            value = doubleVal
        } else if let boolVal = try? container.decode(Bool.self) {
            value = boolVal
        } else if let strVal = try? container.decode(String.self) {
            value = strVal
        } else if let arrVal = try? container.decode([AnyCodable].self) {
            value = arrVal.map(\.value)
        } else if let dictVal = try? container.decode([String: AnyCodable].self) {
            value = dictVal.mapValues(\.value)
        } else if container.decodeNil() {
            value = NSNull()
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON type"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case let v as Int64:
            try container.encode(v)
        case let v as Int:
            try container.encode(v)
        case let v as Double:
            try container.encode(v)
        case let v as Bool:
            try container.encode(v)
        case let v as String:
            try container.encode(v)
        case is NSNull:
            try container.encodeNil()
        default:
            throw EncodingError.invalidValue(
                value,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Unsupported type"
                )
            )
        }
    }
}
