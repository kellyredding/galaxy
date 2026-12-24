import Foundation

/// A refusal of the update helper's own, said in one line.
public struct UpdateHelperError: Error, Equatable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// An install record whose `update` settings are damaged, so no update can
/// start, in the words the update's refusal and the doctor's line share.
struct UpdateSettingsDamage: Error, Equatable, CustomStringConvertible {
    var what: String

    var line: String { "\(what); \(UpdateHelper.installAgainForced)" }
    var description: String { "Error: \(line)." }
}

/// ReleaseKit's update helper, `releasekit-update`: the `update` command of
/// every app, whatever its program is written in, which only forwards to it.
/// bin/package builds it from the vendored source when the app names it in
/// `RK_HELPERS`, and writes its settings into
/// the archive's manifest as the `update` field, from the app's own settings.
/// It is installed in the app's bin folder, never linked onto PATH, and reads
/// them from the install record beside that folder, the manifest's copy.
/// `--doctor` checks that install instead, for the app's own doctor (`Doctor`).
public enum UpdateHelper {
    /// The helper's name, in bin/ and in RK_HELPERS.
    public static let name = "releasekit-update"
    /// The install record every installer writes beside its bin folder.
    public static let recordName = "installed-manifest.json"
    /// The one word the forwarder runs the helper with first, to learn that
    /// the system starts it: alone, the helper answers `startedToken` and
    /// does nothing else. ReleaseKit's own, between its forwarder and its
    /// helper; no app passes it.
    public static let startCheck = "--start-check"
    /// The helper's whole answer to `startCheck`, on stdout.
    public static let startedToken = "releasekit-update starts"

    /// The install record for a helper at `executable`: in the folder above
    /// the one it is in, links resolved.
    public static func record(besideExecutable executable: URL) -> URL {
        executable.resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(recordName)
    }

    /// What mends a record that gives the update no settings: only the app's
    /// install.sh knows them without it.
    static let installAgain = installAgain(with: "install.sh")
    /// The same for a record damaged in its settings alone, which a plain
    /// install.sh never looks at and calls up to date.
    static let installAgainForced = installAgain(with: "install.sh --force")

    private static func installAgain(with script: String) -> String {
        "install the app again with its \(script), as its update needs that record"
    }

    /// Whether something other than a record that can be read is at `path`, a
    /// link to nothing included.
    static func unreadable(at path: String) -> Bool {
        FileManager.default.contents(atPath: path) == nil
            && (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// The settings in an install record's `update` field. Settings that are
    /// damaged throw `UpdateSettingsDamage`; anything else that gives none
    /// throws `UpdateHelperError`.
    public static func settings(fromRecord data: Data, at path: String) throws -> UpdateSettings {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UpdateHelperError("Error: the install record at \(path) isn't JSON; \(installAgain).")
        }
        func unreadable(_ key: String, _ what: String) -> UpdateSettingsDamage {
            UpdateSettingsDamage(what: "the install record at \(path) holds update settings \(name)"
                + " can't read: its \(key) is not \(what)")
        }
        guard let field = record["update"] else {
            // bin/package writes the settings whenever it ships the helper, so
            // a record that names the helper has lost them.
            guard !Doctor.binarySums(record).contains(where: { $0.0 == name }) else {
                throw UpdateSettingsDamage(what: "the install record at \(path) holds no update settings,"
                    + " though its release ships \(name)")
            }
            throw UpdateHelperError("Error: the install record at \(path) holds no update settings;"
                + " install a release that ships \(name).")
        }
        guard let update = field as? [String: Any] else { throw unreadable("update", "an object") }
        func text(_ key: String) throws -> String {
            guard let value = update[key] as? String, !value.isEmpty else { throw unreadable(key, "text") }
            return value
        }
        func list(_ key: String) throws -> [String] {
            guard let words = update[key] as? [String], !words.isEmpty else { throw unreadable(key, "a list of text") }
            return words
        }
        var fetch = UpdateFetch.gh
        if let value = update["fetch"] {
            guard let word = value as? String, let known = UpdateFetch(rawValue: word) else {
                throw unreadable("fetch", "gh or curl")
            }
            fetch = known
        }
        var displayName: String?
        if update["display_name"] != nil { displayName = try text("display_name") }
        return UpdateSettings(command: try text("command"), repository: try text("repository"),
                              assetName: try text("asset"), checkoutMarkers: try list("checkout_markers"),
                              installs: try text("installs"), fetch: fetch, displayName: displayName)
    }

    /// The whole helper, given where it runs from and the words after it:
    /// its settings from the install record, then `Updater.run(arguments:)`.
    /// 1, said in one line on stderr, when the record can't give them, or when
    /// `TestUpdateGuard` refuses the update as a test's.
    /// `--doctor` first runs ReleaseKit's install check instead (`Doctor`),
    /// and `startCheck` alone answers `startedToken`, 0, reading nothing.
    /// `accountHome` (this account's own home, from the password database)
    /// and `testMarker` (`RK_SANDBOX` set) are given only by specs.
    public static func run(executable: URL, arguments: [String], runner: UpdateRunner = ProcessUpdateRunner(),
                           console: UpdateConsole = .standard,
                           home: String = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory(),
                           accountHome: String? = TestUpdateGuard.accountHome(),
                           testMarker: Bool = !(ProcessInfo.processInfo.environment["RK_SANDBOX"] ?? "").isEmpty) async -> Int32 {
        if arguments == [startCheck] {
            console.out(startedToken)
            return 0
        }
        if arguments.first == "--doctor" {
            return await Doctor.run(executable: executable, arguments: Array(arguments.dropFirst()), home: home,
                                    runner: runner, console: console)
        }
        let record = record(besideExecutable: executable)
        let settings: UpdateSettings
        do {
            guard let data = FileManager.default.contents(atPath: record.path) else {
                if unreadable(at: record.path) {
                    throw UpdateHelperError("Error: the install record at \(record.path) can't be read; \(installAgain).")
                }
                throw UpdateHelperError("Error: there is no install record at \(record.path), where \(name)"
                    + " reads its settings: it runs from an app's installed bin folder; \(installAgain).")
            }
            settings = try Self.settings(fromRecord: data, at: record.path)
        } catch {
            console.err("\(error)")
            return 1
        }
        // Words it doesn't take are the updater's to refuse, and help changes
        // nothing; anything else reaches the installer, so it is asked first.
        if let options = try? UpdateArguments.parse(arguments), !options.help,
           let refusal = TestUpdateGuard.refusal(executable: executable, settings: settings, home: home,
                                                 accountHome: accountHome, testMarker: testMarker) {
            console.err(refusal)
            return 1
        }
        return await Updater(settings: settings, runner: runner, console: console).run(arguments: arguments)
    }
}

/// The guard on a test's update: no update a test runs replaces the app
/// installed in this account's own home, which every running copy uses. A
/// test is known two ways, neither needing more of it than it does already:
/// the kit's marker, `RK_SANDBOX`, which every harness of the kit's sets; and
/// a helper that isn't the installed one, as a test's copy of a build is,
/// since a person's or an agent's `APP update` always runs the installed
/// copy's. Either, with `HOME` this account's own, refuses before anything is
/// fetched or run; a sandboxed `HOME` always goes on.
public enum TestUpdateGuard {
    /// This account's own home, from the password database, never `HOME`;
    /// nil when it has none that is a path.
    public static func accountHome() -> String? {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return nil }
        let path = String(cString: dir)
        return path.hasPrefix("/") ? path : nil
    }

    /// A path as the filesystem sees it, links resolved.
    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The installed app's root in `home`: the folder above the one its
    /// command's link in `.local/bin` reaches, when an install record is
    /// there. Nil when the app isn't installed that way.
    static func installedRoot(command: String, home: String) -> String? {
        guard let tool = command.split(separator: " ").first.map(String.init),
              !tool.isEmpty, !tool.contains("/") else { return nil }
        let link = URL(fileURLWithPath: home).appendingPathComponent(".local/bin").appendingPathComponent(tool)
        guard FileManager.default.fileExists(atPath: link.path) else { return nil }
        let root = link.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(UpdateHelper.recordName).path) else {
            return nil
        }
        return resolved(root.path)
    }

    /// Nil to go on, else the refusal's one line. `home` is `HOME`,
    /// `accountHome` this account's own (nil when it can't tell), and
    /// `testMarker` whether `RK_SANDBOX` is set.
    public static func refusal(executable: URL, settings: UpdateSettings, home: String, accountHome: String?,
                               testMarker: Bool) -> String? {
        let ownHome = accountHome.map { resolved($0) == resolved(home) }
        if testMarker && ownHome != false {
            return "Error: RK_SANDBOX is set, so this is a test's update, but HOME (\(home)) is this account's own"
                + " home, or it can't tell; nothing was updated. A test updates only in a sandboxed HOME."
        }
        guard ownHome == true, let installed = installedRoot(command: settings.command, home: home) else { return nil }
        let own = resolved(executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().path)
        guard own != installed else { return nil }
        let tool = settings.command.split(separator: " ").first.map(String.init) ?? settings.command
        let app = settings.displayName ?? tool
        return "Error: this copy of \(app), at \(own), isn't the install at \(installed) its update would replace,"
            + " and HOME is this account's own, as when a test runs a build's update; nothing was updated."
            + " A test updates only in a sandboxed HOME; to update \(app), run \(settings.command)."
    }
}
