import Foundation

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

    /// MEASURED (Claude Code 2.1.353): everything in the path but ASCII
    /// letters and digits becomes a dash.
    private static func folder(named path: String, home: String) -> URL {
        let name = path.replacingOccurrences(
            of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        return URL(fileURLWithPath: home)
            .appendingPathComponent(".claude/projects")
            .appendingPathComponent(name)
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
