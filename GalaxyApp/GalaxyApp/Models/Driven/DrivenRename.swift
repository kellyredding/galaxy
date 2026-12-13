import Foundation

/// What a driver's rename may set, and what it records.
///
/// The same rule the sidebar applies to a name typed by hand, minus clearing:
/// a driver names a session for what it is doing now, so an empty name is a
/// mistake rather than a request to fall back to the suggested one.
enum DrivenRename {
    static func name(from raw: Any?) -> Result<String, DrivenFailure> {
        guard let text = raw as? String else {
            return .failure(.init(message: "rename needs a name"))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.init(message: "rename needs a name"))
        }
        return .success(trimmed)
    }

    /// False for the name the session was already given, so a retried rename
    /// changes and records nothing.
    static func changes(_ given: String?, to name: String) -> Bool {
        given != name
    }

    /// The `session:renamed` row. The previous name is the one given by hand
    /// or by a driver, null when the session showed its suggested name.
    static func detail(name: String, previous: String?) -> [String: Any] {
        [
            "name": name,
            "previous_name": (previous?.isEmpty == false ? previous : nil) ?? NSNull(),
            "initiated_by": "driver",
        ]
    }
}
