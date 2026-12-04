import Foundation

/// `galaxy://session?id=<id>`: opens a session that already exists, as a
/// click on its sidebar row does. The id is the one `galaxy session new`
/// returns, so a program that started a session can link to it.
enum SessionLink {
    static let host = "session"

    enum Target: Equatable {
        case session(UUID)
        /// Why the link names no session, for the log.
        case invalid(String)
    }

    static func target(of url: URL) -> Target {
        guard url.scheme == "galaxy", url.host == host else {
            return .invalid("not a galaxy://\(host) link")
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let raw = items.first(where: { $0.name == "id" })?.value, !raw.isEmpty else {
            return .invalid("no id")
        }
        guard let id = UUID(uuidString: raw) else {
            return .invalid("id is not a session id: \(raw)")
        }
        return .session(id)
    }

    static func url(for id: UUID) -> URL {
        URL(string: "galaxy://\(host)?id=\(id.uuidString)")!
    }
}
