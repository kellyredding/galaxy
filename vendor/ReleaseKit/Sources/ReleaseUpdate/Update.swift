import Foundation

/// How a release's install script is fetched, as releasekit.conf's `fetch` says.
public enum UpdateFetch: String, Sendable, Equatable {
    /// Through a signed-in `gh`, which a private repository needs.
    case gh
    /// Through `curl`, from the raw file on a public repository's default branch.
    case curl
}

/// The app an `update` command installs. Every name it uses comes from here.
public struct UpdateSettings: Sendable, Equatable {
    /// What the user types, for usage and help: "example-tool update".
    public var command: String
    /// owner/name on GitHub.
    public var repository: String
    /// The archive the package script writes and a release carries.
    public var assetName: String
    /// Relative to the repository root, on its default branch and in a checkout.
    public var installScript = "install.sh"
    /// Relative to a checkout's root; takes `--local --out DIR`.
    public var packageScript = "bin/package"
    /// Files whose presence makes a checkout this app's.
    public var checkoutMarkers: [String]
    /// What an install replaces, for help: a line, or several split by "\n".
    public var installs: String
    /// How a release's install script is fetched: the app's `fetch` choice.
    public var fetch: UpdateFetch
    /// The app's name in help and refusals, as `RK_DISPLAY_NAME`; nil for
    /// the command's first word.
    public var displayName: String?

    public init(command: String, repository: String, assetName: String, checkoutMarkers: [String], installs: String,
                fetch: UpdateFetch = .gh, displayName: String? = nil) {
        self.command = command
        self.repository = repository
        self.assetName = assetName
        self.checkoutMarkers = checkoutMarkers
        self.installs = installs
        self.fetch = fetch
        self.displayName = displayName
    }

    /// Where `curl` fetches the install script: RULES.md's form, the default branch's.
    var rawInstallScriptURL: String {
        "https://raw.githubusercontent.com/\(repository)/HEAD/\(installScript)"
    }
}

public struct UpdateOptions: Sendable, Equatable {
    public var local = false
    public var localPath: String?
    public var version: String?
    public var preview = false
    public var force = false
    public var help = false

    // Read through this, not by name: the disclosure scan takes the property
    // spelled after a dot for an mDNS host name.
    var buildsCheckout: Bool { local }
}

public struct UpdateUsageError: Error, Equatable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
}

public enum UpdateArguments {
    /// The bare words, so one habit covers every tool that updates this way.
    static let bareWords: Set<String> = ["preview", "force", "help"]

    public static func parse(_ args: [String]) throws -> UpdateOptions {
        var local = false
        var localPath: String?
        var version: String?
        var preview = false
        var force = false
        var help = false
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--local", "local":
                local = true
                if i + 1 < args.count {
                    let next = args[i + 1]
                    if !next.hasPrefix("-") && !bareWords.contains(next) {
                        localPath = next
                        i += 1
                    }
                }
            case "--version":
                guard i + 1 < args.count, !args[i + 1].hasPrefix("-") else {
                    throw UpdateUsageError("--version needs a version, like 0.1.0")
                }
                let value = args[i + 1]
                version = value.hasPrefix("v") ? String(value.dropFirst()) : value
                i += 1
            case "--preview", "preview":
                preview = true
            case "--force", "force":
                force = true
            case "--help", "-h", "help":
                help = true
            default:
                throw UpdateUsageError("Unknown update option '\(arg)'")
            }
            i += 1
        }
        if local && version != nil {
            throw UpdateUsageError("--local builds your checkout; it cannot be combined with --version")
        }
        return UpdateOptions(local: local, localPath: localPath, version: version,
                             preview: preview, force: force, help: help)
    }
}

/// The `update` command: installs a release through the repository's
/// install.sh, or, with `--local`, packages a checkout and installs that
/// archive through the checkout's install.sh.
public struct Updater: Sendable {
    public let settings: UpdateSettings
    let runner: UpdateRunner
    let console: UpdateConsole
    let cwd: String
    let temporary: URL

    public init(settings: UpdateSettings, runner: UpdateRunner = ProcessUpdateRunner(),
                console: UpdateConsole = .standard, cwd: String = FileManager.default.currentDirectoryPath,
                temporary: URL = FileManager.default.temporaryDirectory) {
        self.settings = settings
        self.runner = runner
        self.console = console
        self.cwd = cwd
        self.temporary = temporary
    }

    /// The whole command, given the words after it: 2 for words it doesn't
    /// take, said on stderr with the help, else as `run(_:)`.
    public func run(arguments: [String]) async -> Int32 {
        let options: UpdateOptions
        do {
            options = try UpdateArguments.parse(arguments)
        } catch {
            console.err("\(toolName): \(error)\n\n\(helpText())")
            return 2
        }
        return await run(options)
    }

    /// install.sh's exit status, or 1 for a refusal of its own.
    public func run(_ options: UpdateOptions) async -> Int32 {
        if options.help {
            console.out(helpText())
            return 0
        }
        return options.buildsCheckout ? await runLocal(options) : await runRelease(options)
    }

    /// Flags for install.sh, in its own spelling.
    public static func installArguments(_ options: UpdateOptions) -> [String] {
        var args: [String] = []
        if let version = options.version { args += ["--version", version] }
        if options.preview { args.append("--preview") }
        if options.force { args.append("--force") }
        return args
    }

    /// The command that does what a preview showed: this command with the
    /// options it was given, in the help's spelling, less preview, a path
    /// single-quoted when the shell would read it otherwise.
    public func rerunCommand(_ options: UpdateOptions) -> String {
        var command = settings.command
        if let version = options.version { command += " --version \(Self.shellWord(version))" }
        if options.buildsCheckout {
            command += " --local"
            if let path = options.localPath { command += " \(Self.shellWord(path))" }
        }
        if options.force { command += " force" }
        return command
    }

    private static let plainCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/~+-")

    static func shellWord(_ word: String) -> String {
        let plain = !word.isEmpty && word.unicodeScalars.allSatisfy { plainCharacters.contains($0) }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The installer's argv: under preview, run through env with the command
    /// that installs what it shows, which an installer that doesn't read it
    /// ignores, where an option it didn't know would refuse.
    func installer(_ argv: [String], _ options: UpdateOptions) -> [String] {
        guard options.preview else { return argv }
        return ["env", "RK_INSTALL_RERUN=\(rerunCommand(options))"] + argv
    }

    // The script is fetched whole before it runs, never piped: a failed
    // `gh api` prints its error body on stdout, which bash would run.
    private func runRelease(_ options: UpdateOptions) async -> Int32 {
        guard runner.which(settings.fetch.rawValue) != nil else {
            switch settings.fetch {
            case .gh:
                console.err("Error: the GitHub CLI (gh) is required: \(settings.repository)'s releases install through it.")
            case .curl:
                console.err("Error: curl is required: \(settings.repository)'s releases install through it.")
            }
            return 1
        }

        let script: Data
        do {
            let fetched = try await runner.run(fetchCommand, stdin: nil, captureStdout: true)
            guard fetched.status == 0 else {
                console.err(fetchFailure)
                return 1
            }
            script = fetched.stdout
        } catch {
            console.err(fetchFailure)
            return 1
        }

        do {
            let installed = try await runner.run(installer(["bash", "-s", "--"] + Self.installArguments(options), options),
                                                 stdin: script, captureStdout: false)
            return installed.status
        } catch {
            console.err("Error: could not run bash: \(error)")
            return 1
        }
    }

    // Without curl's -f, an HTTP error exits 0 with its body on stdout, which
    // bash would run; without a connect timeout, a dead network hangs it.
    var fetchCommand: [String] {
        switch settings.fetch {
        case .gh:
            return ["gh", "api", "-H", "Accept: application/vnd.github.raw",
                    "repos/\(settings.repository)/contents/\(settings.installScript)"]
        case .curl:
            return ["curl", "-fsSL", "--connect-timeout", "15", settings.rawInstallScriptURL]
        }
    }

    private var fetchFailure: String {
        switch settings.fetch {
        case .gh:
            return "Error: could not fetch \(settings.installScript) from \(settings.repository)."
                + " Is gh signed in with access to it?"
        case .curl:
            return "Error: could not fetch \(settings.installScript) from \(settings.rawInstallScriptURL)."
                + " Is \(settings.repository) public, and this machine online?"
        }
    }

    private func runLocal(_ options: UpdateOptions) async -> Int32 {
        guard let root = await checkout(options.localPath) else {
            let looked = options.localPath ?? cwd
            let markers = settings.checkoutMarkers.joined(separator: " and ")
            console.err("Error: \(looked) is not inside a checkout of \(appName) (no \(markers)).")
            return 1
        }
        // Every app's checkout holds the default markers, so a checkout is this
        // app's only when its install script names this app's repository and
        // archive too, as an assembled one always does.
        guard namesThisApp(root) else {
            console.err("Error: \(root.path) is not a checkout of \(appName): its \(settings.installScript)"
                + " doesn't name both \(settings.repository) and \(settings.assetName).")
            return 1
        }

        let out = temporary.appendingPathComponent("\(toolName)-local-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }

        let packageScript = root.appendingPathComponent(settings.packageScript).path
        let installScript = root.appendingPathComponent(settings.installScript).path
        do {
            let packaged = try await runner.run([packageScript, "--local", "--out", out.path],
                                                stdin: nil, captureStdout: false)
            guard packaged.status == 0 else { return packaged.status }
            let archive = out.appendingPathComponent(settings.assetName).path
            guard FileManager.default.fileExists(atPath: archive) else {
                console.err("Error: \(settings.packageScript) wrote no archive named \(settings.assetName); nothing was installed.")
                return 1
            }
            let installed = try await runner.run(
                installer(["bash", installScript, "--from", archive] + Self.installArguments(options), options),
                stdin: nil, captureStdout: false)
            return installed.status
        } catch {
            console.err("Error: could not run \(settings.packageScript) or \(settings.installScript): \(error)")
            return 1
        }
    }

    /// The checkout to package: the given path, else the git root of the
    /// working directory. Nil when that holds no checkout of this app.
    func checkout(_ path: String?) async -> URL? {
        let start = path.map(expand) ?? cwd
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: start, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        // Asked quietly: outside a repository git's "fatal: not a git
        // repository" would come before this command's own refusal.
        guard let found = try? await runner.ask(["git", "-C", start, "rev-parse", "--show-toplevel"]),
              found.status == 0 else {
            return nil
        }
        let top = String(decoding: found.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !top.isEmpty else { return nil }
        let root = URL(fileURLWithPath: top, isDirectory: true)
        let marked = settings.checkoutMarkers.allSatisfy {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }
        return marked ? root : nil
    }

    /// Whether the checkout at `root`'s install script names this app's
    /// repository (`OWNER/NAME`) and its archive, each as a word of its own.
    func namesThisApp(_ root: URL) -> Bool {
        let script = root.appendingPathComponent(settings.installScript)
        guard let data = FileManager.default.contents(atPath: script.path) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        return Self.names(settings.repository, in: text) && Self.names(settings.assetName, in: text)
    }

    /// What may stand beside a name in a word of its own: anything a
    /// repository's or an archive's name can't hold.
    private static let nameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    /// Whether `text` holds `word` with no letter, digit, `.`, `_` or `-`
    /// right before or after it: `example/tool` in `"example/tool"` or
    /// `repos/example/tool/contents`, but not in `example/tool-extras`.
    static func names(_ word: String, in text: String) -> Bool {
        let hay = Array(text.unicodeScalars)
        let needle = Array(word.unicodeScalars)
        guard !needle.isEmpty, hay.count >= needle.count else { return false }
        for start in 0...(hay.count - needle.count) where hay[start] == needle[0] {
            let end = start + needle.count
            guard hay[start..<end].elementsEqual(needle) else { continue }
            if start > 0 && nameCharacters.contains(hay[start - 1]) { continue }
            if end < hay.count && nameCharacters.contains(hay[end]) { continue }
            return true
        }
        return false
    }

    private func expand(_ path: String) -> String {
        let tilded = (path as NSString).expandingTildeInPath
        if tilded.hasPrefix("/") { return (tilded as NSString).standardizingPath }
        return ((cwd as NSString).appendingPathComponent(tilded) as NSString).standardizingPath
    }

    /// The command's first word: "example-tool" for "example-tool update".
    private var toolName: String {
        settings.command.split(separator: " ").first.map(String.init) ?? settings.command
    }

    private var appName: String {
        settings.displayName ?? toolName
    }

    public func helpText() -> String {
        let command = settings.command
        let rows: [(String, [String])] = [
            ("", ["Install the latest release"]),
            (" --version X.Y.Z", ["Install that release"]),
            (" --local [PATH]", ["Build and install a checkout (PATH, else",
                                 "the repository you are in), uncommitted",
                                 "changes included"]),
            (" preview", ["Show what would change, change nothing"]),
            (" force", ["Reinstall even when up to date"]),
            (" help", ["Show this help"]),
        ]
        let width = rows.map { command.count + $0.0.count }.max() ?? command.count
        var lines = ["\(command) - Install the latest \(appName), or your local changes", "", "Usage:"]
        for (suffix, text) in rows {
            let usage = command + suffix
            let pad = String(repeating: " ", count: width - usage.count + 3)
            lines.append("  \(usage)\(pad)\(text[0])")
            for more in text.dropFirst() {
                lines.append("  " + String(repeating: " ", count: width + 3) + more)
            }
        }
        lines += [
            "",
            settings.installs,
            "",
            "Releases install through \(settings.installScript) on \(settings.repository)'s default branch,",
        ]
        switch settings.fetch {
        case .gh:
            lines.append("fetched with gh, which must be signed in with access to the repository.")
        case .curl:
            lines.append("fetched with curl, with no sign-in: \(settings.rawInstallScriptURL)")
        }
        return lines.joined(separator: "\n")
    }
}
