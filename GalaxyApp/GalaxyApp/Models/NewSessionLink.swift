import Foundation

/// `galaxy://new-session`: the `galaxy` command's own link. Before opening one
/// the command leaves a one-use file named by the link's token, and the session
/// comes from that file alone. A link without one starts nothing.
enum NewSessionLink {
    static let host = "new-session"

    struct Request: Decodable, Equatable {
        let path: String
        let persona: String?
        let vibe: Bool
        let resume: String?
    }

    enum Outcome: Equatable {
        case start(Request)
        /// Why nothing starts, for the log: never any of the link's own text.
        case refused(String)
    }

    /// Takes the link's file, which is deleted before its session is used.
    static func take(_ url: URL, from directory: URL) -> Outcome {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let token = items.first(where: { $0.name == "token" })?.value else {
            return .refused("no token")
        }
        // Checked first, so a token only ever names a file in the folder.
        guard token.count == 32, token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return .refused("the token is not 32 hex characters")
        }
        let file = directory.appendingPathComponent(token)
        guard let data = try? Data(contentsOf: file) else {
            return .refused("no file for its token")
        }
        guard (try? FileManager.default.removeItem(at: file)) != nil else {
            return .refused("its file can't be deleted")
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: data) else {
            return .refused("its file can't be read")
        }
        return .start(request)
    }

    /// What the log says arrived. Only a session link is written out: any other
    /// may carry a token.
    static func arrival(of url: URL) -> String {
        "received "
            + (url.host == SessionLink.host ? url.absoluteString : "a link, action \(url.host ?? "none")")
    }
}
