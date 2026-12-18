import Foundation

/// A refusal of the update helper's own, said in one line.
public struct UpdateHelperError: Error, Equatable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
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

    /// The settings in an install record's `update` field.
    public static func settings(fromRecord data: Data, at path: String) throws -> UpdateSettings {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UpdateHelperError("Error: the install record at \(path) isn't JSON.")
        }
        guard let update = record["update"] as? [String: Any] else {
            throw UpdateHelperError("Error: the install record at \(path) holds no update settings;"
                + " install a release that ships \(name).")
        }
        func unreadable(_ key: String, _ what: String) -> UpdateHelperError {
            UpdateHelperError("Error: the install record at \(path) holds update settings \(name)"
                + " can't read: its \(key) is not \(what).")
        }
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
    /// 1, said in one line on stderr, when the record can't give them.
    /// `--doctor` first runs ReleaseKit's install check instead (`Doctor`),
    /// and `startCheck` alone answers `startedToken`, 0, reading nothing.
    public static func run(executable: URL, arguments: [String], runner: UpdateRunner = ProcessUpdateRunner(),
                           console: UpdateConsole = .standard,
                           home: String = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) async -> Int32 {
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
                throw UpdateHelperError("Error: there is no install record at \(record.path), where \(name)"
                    + " reads its settings: it runs from an app's installed bin folder.")
            }
            settings = try Self.settings(fromRecord: data, at: record.path)
        } catch {
            console.err("\(error)")
            return 1
        }
        return await Updater(settings: settings, runner: runner, console: console).run(arguments: arguments)
    }
}
