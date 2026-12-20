import Foundation
import Galactic

/// Where Claude Code files a conversation, and the arguments that open one.
enum ClaudeConversation {
    /// Filed under the folder's real path. The path as given comes second: a
    /// folder since replaced by a symlink has its older conversations there.
    static func transcript(
        sessionId: String, workingDirectory: String, home: String = NSHomeDirectory()
    ) -> URL {
        let given = folder(named: workingDirectory, home: home)
            .appendingPathComponent("\(sessionId).jsonl")
        guard let path = ClaudeTrust.realPath(workingDirectory) else { return given }
        let real = folder(named: path, home: home).appendingPathComponent("\(sessionId).jsonl")
        let fm = FileManager.default
        return !fm.fileExists(atPath: real.path) && fm.fileExists(atPath: given.path) ? given : real
    }

    /// The conversation's transcript where it is filed: under the session's own
    /// folder, else under any project folder. Nil when no folder has one.
    ///
    /// MEASURED (Claude Code 2.1.353): `--resume` finds a conversation by id
    /// from any folder, and files its new messages in that same transcript,
    /// including one filed under the shortened, hashed name a path over 200
    /// characters gets, which neither lookup above can compute.
    static func found(
        sessionId: String, workingDirectory: String, home: String = NSHomeDirectory()
    ) -> URL? {
        let own = transcript(sessionId: sessionId, workingDirectory: workingDirectory, home: home)
        if FileManager.default.fileExists(atPath: own.path) { return own }
        return ClaudeTranscriptReceipt.locate(
            sessionId: sessionId, projectsRoot: projects(home: home))
    }

    /// MEASURED (Claude Code 2.1.353): everything in the path but ASCII
    /// letters and digits becomes a dash.
    private static func folder(named path: String, home: String) -> URL {
        let name = path.replacingOccurrences(
            of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        return projects(home: home).appendingPathComponent(name)
    }

    private static func projects(home: String) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".claude/projects")
    }

    /// `claude` and claude-persona differ only in the persona and the vibe flag.
    static func launchArguments(
        sessionId: String, persona: String?, resume: Bool, vibe: Bool
    ) -> [String] {
        let conversation = [resume ? "--resume" : "--session-id", sessionId]
        if let persona {
            return [persona] + conversation + (vibe ? ["--vibe"] : [])
        }
        return conversation + (vibe ? ["--dangerously-skip-permissions"] : [])
    }
}
