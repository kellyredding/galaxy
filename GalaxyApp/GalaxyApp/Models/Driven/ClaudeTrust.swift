import Foundation

/// Whether Claude Code already trusts a folder: a locked session cannot answer
/// the trust dialog. MEASURED (Claude Code 2.1.269): a trusted `~/projects` did
/// not cover a repository inside it.
enum ClaudeTrust {
    enum Decision: Equatable {
        case trusted
        case untrusted
        /// The config could not be read or parsed; the reason, for the reply.
        case unreadable(String)
    }

    static var configPath: String { NSHomeDirectory() + "/.claude.json" }

    /// Runs `git`, bounded, so never on the main actor.
    static func decide(directory: String, git: String) -> Decision {
        guard let data = FileManager.default.contents(atPath: configPath) else {
            return .unreadable("could not read \(configPath)")
        }
        return decide(directory: directory, config: data, home: NSHomeDirectory()) {
            gitTopLevel(of: $0, git: git)
        }
    }

    /// A start folder is trusted by its own entry, or as an extra folder is,
    /// except a plain one holding `projectFiles`. INFERRED from Claude Code's
    /// docs, not tested: trust through a parent still asks about those files.
    /// `topLevel` is `gitTopLevel`, except in tests.
    static func decide(
        directory: String, config: Data, home: String, topLevel: (String) -> String?
    ) -> Decision {
        guard let projects = projects(in: config) else {
            return .unreadable("could not parse \(configPath)")
        }
        if accepted(directory, in: projects) { return .trusted }
        guard let real = realPath(directory) else { return .untrusted }
        let top = topLevel(real).map { realPath($0) ?? $0 }
        guard lineage(of: real, repoTop: top, home: home).contains(where: { accepted($0, in: projects) })
        else { return .untrusted }
        if top != nil { return .trusted }
        let fm = FileManager.default
        return projectFiles.contains { fm.fileExists(atPath: real + "/" + $0) } ? .untrusted : .trusted
    }

    static let projectFiles = [".mcp.json", ".claude/settings.json", ".claude/settings.local.json"]

    private static func projects(in config: Data) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: config) as? [String: Any] else {
            return nil
        }
        return root["projects"] as? [String: Any] ?? [:]
    }

    private static func accepted(_ directory: String, in projects: [String: Any]) -> Bool {
        candidates(for: directory).contains { candidate in
            (projects[candidate] as? [String: Any])?["hasTrustDialogAccepted"] as? Bool == true
        }
    }

    // MARK: - A persona's extra folders

    enum FoldersDecision: Equatable {
        case trusted
        /// The folders to open `claude` in, each once: a repository's top
        /// level for a folder inside one, otherwise the folder itself.
        case untrusted([String])
        case unreadable(String)
    }

    /// The `directories` of `claude-persona show <persona> --json`, or nil
    /// when the reply can't be read. A persona without any lists none.
    static func personaDirectories(personaJSON: Data) -> [String]? {
        guard let object = try? JSONSerialization.jsonObject(with: personaJSON) as? [String: Any],
            object["name"] is String
        else { return nil }
        return (object["directories"] as? [Any] ?? []).compactMap { $0 as? String }
    }

    /// Runs `git` once per folder, each bounded, so never on the main actor.
    static func decide(folders: [String], git: String) -> FoldersDecision {
        guard let data = FileManager.default.contents(atPath: configPath) else {
            return .unreadable("could not read \(configPath)")
        }
        return decide(folders: folders, config: data, home: NSHomeDirectory()) {
            gitTopLevel(of: $0, git: git)
        }
    }

    /// Each folder as Claude Code decides an `--add-dir`. MEASURED (Claude Code
    /// 2.1.341): inside a git repository only the top level and the folders
    /// below it count; outside one, an ancestor does.
    static func decide(
        folders: [String], config: Data, home: String, topLevel: (String) -> String?
    ) -> FoldersDecision {
        guard let projects = projects(in: config) else {
            return .unreadable("could not parse \(configPath)")
        }
        var toOpen: [String] = []
        for folder in folders {
            let expanded = expand(folder, home: home)
            guard let real = realPath(expanded) else { continue }
            let top = topLevel(real).map { realPath($0) ?? $0 }
            if lineage(of: real, repoTop: top, home: home).contains(where: { accepted($0, in: projects) }) {
                continue
            }
            let open = top ?? expanded
            if !toOpen.contains(open) { toOpen.append(open) }
        }
        return toOpen.isEmpty ? .trusted : .untrusted(toOpen)
    }

    static func expand(_ folder: String, home: String) -> String {
        if folder == "~" { return home }
        if folder.hasPrefix("~/") { return home + folder.dropFirst() }
        return (folder as NSString).expandingTildeInPath
    }

    /// The folder and the ancestors whose trust covers it, nearest first.
    /// INFERRED from Claude Code's docs, not tested: trust on `~` is never
    /// saved, so outside a repository neither it nor a folder above it counts.
    private static func lineage(of real: String, repoTop top: String?, home: String) -> [String] {
        if let top, top != "/", real != top, !real.hasPrefix(top + "/") {
            return [real, top]
        }
        let barred = top == nil ? homeAndAbove(home) : []
        var chain = [real]
        var path = real
        while path != top, path != "/", !path.isEmpty {
            path = (path as NSString).deletingLastPathComponent
            if !barred.contains(path) { chain.append(path) }
        }
        return chain
    }

    private static func homeAndAbove(_ home: String) -> Set<String> {
        var barred = Set<String>()
        for spelling in candidates(for: home) {
            var path = spelling
            while !path.isEmpty, barred.insert(path).inserted, path != "/" {
                path = (path as NSString).deletingLastPathComponent
            }
        }
        return barred
    }

    /// `git rev-parse --show-toplevel`, or nil when the folder is in no
    /// repository, or git fails or takes longer than `timeout`.
    static func gitTopLevel(of directory: String, git: String, timeout: TimeInterval = 3) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["-C", directory, "rev-parse", "--show-toplevel"]
        // A hook's GIT_DIR would answer for its own repository instead.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let top = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        return top.isEmpty ? nil : top
    }

    static func refusal(persona: String, decision: FoldersDecision) -> String? {
        switch decision {
        case .trusted:
            return nil
        case .untrusted(let folders):
            let what = folders.count == 1 ? "a folder" : "\(folders.count) folders"
            let steps = folders.map { "open claude in \($0) once and accept" }
            return "persona \(persona) adds \(what) Claude Code has not trusted, and a driven "
                + "session cannot answer its prompt: " + steps.joined(separator: "; ")
        case .unreadable(let reason):
            return "cannot tell whether Claude Code trusts persona \(persona)'s folders "
                + "(\(reason))"
        }
    }

    /// Claude Code keys trust by the folder's `realpath`, and Foundation's path
    /// helpers drop a leading `/private`, so every spelling is tried.
    static func candidates(for directory: String) -> [String] {
        var given = directory
        while given.count > 1 && given.hasSuffix("/") { given.removeLast() }
        let standardized = (given as NSString).standardizingPath
        let resolved = URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
        var spellings = [given, standardized, resolved]
        if let real = realPath(given) { spellings.append(real) }
        var seen = Set<String>()
        return spellings.filter { seen.insert($0).inserted }
    }

    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    static func refusal(for directory: String, decision: Decision) -> String? {
        switch decision {
        case .trusted:
            return nil
        case .untrusted:
            return "Claude Code has not trusted \(directory): trust it first (open claude there "
                + "once and accept the dialog) or use a folder it already trusts"
        case .unreadable(let reason):
            return "cannot tell whether Claude Code trusts \(directory) (\(reason)): "
                + "trust it first or use a folder it already trusts"
        }
    }
}
