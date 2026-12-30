import Foundation
import Galactic

/// Finds a conversation's transcript on a queue of its own: looking through
/// every project folder has held the main thread for half a minute.
final class ClaudeTranscriptFinder {
    struct Lookups {
        /// Where the conversation is filed under the session's own folder.
        var own: (_ sessionId: String, _ workingDirectory: String) -> URL
        var exists: (URL) -> Bool
        /// Looks in every project folder.
        var search: (_ sessionId: String) -> URL?

        static func disk(home: String = NSHomeDirectory()) -> Lookups {
            Lookups(
                own: {
                    ClaudeConversation.transcript(sessionId: $0, workingDirectory: $1, home: home)
                },
                exists: { FileManager.default.fileExists(atPath: $0.path) },
                search: {
                    ClaudeTranscriptReceipt.locate(
                        sessionId: $0, projectsRoot: ClaudeConversation.projects(home: home))
                })
        }
    }

    private let lookups: Lookups
    private let queue = DispatchQueue(label: "galaxy.transcript-finder", qos: .userInitiated)
    /// Only paths seen on disk, by conversation id. Touched only on `queue`.
    private var found: [String: URL] = [:]

    init(lookups: Lookups = .disk()) {
        self.lookups = lookups
    }

    /// Whether a turn starting counts as a send being taken. It may be another's
    /// (a background task's notice starts one), so an inbox message counts only
    /// its record wherever there is a transcript to read.
    static func turnStartCounts(inbox: Bool, transcript: URL?) -> Bool {
        guard inbox, let transcript else { return true }
        return !FileManager.default.fileExists(atPath: transcript.path)
    }

    /// Answers on the main queue with the transcript, or the path it will have
    /// when there is none, and how many seconds the lookup took.
    ///
    /// - Parameter resumed: Whether the conversation was opened with `--resume`,
    ///   the one way it can be filed under another folder.
    func find(
        sessionId: String,
        workingDirectory: String,
        resumed: Bool,
        then answer: @escaping (URL, TimeInterval) -> Void
    ) {
        queue.async { [self] in
            let started = DispatchTime.now().uptimeNanoseconds
            let transcript = lookUp(
                sessionId: sessionId, workingDirectory: workingDirectory, resumed: resumed)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
            DispatchQueue.main.async { answer(transcript, seconds) }
        }
    }

    /// A fresh session in a folder whose path is over 200 characters is filed
    /// under a hashed name, so its sends are confirmed by the prompt hook alone.
    private func lookUp(sessionId: String, workingDirectory: String, resumed: Bool) -> URL {
        if let known = found[sessionId] { return known }
        let own = lookups.own(sessionId, workingDirectory)
        if lookups.exists(own) {
            found[sessionId] = own
            return own
        }
        if resumed, let elsewhere = lookups.search(sessionId) {
            found[sessionId] = elsewhere
            return elsewhere
        }
        return own
    }
}
