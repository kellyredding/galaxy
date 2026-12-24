import CryptoKit
import Foundation
import Security

/// What `releasekit-update --doctor` is told beyond what the install record
/// holds: where the app's bundles install, and a certificate to hold each
/// signer to in place of the record's pin.
public struct DoctorOptions: Equatable {
    /// RK_APPS_DIR, where each bundle installs; ~/Applications when nil.
    public var appsDirectory: String?
    /// A certificate's SHA-1 to hold each signer to; nil holds each to the
    /// pin the install record holds (`certificate_sha1`, which bin/package
    /// writes when it signs with the release identity), and with none there,
    /// as for an ad hoc build, reports each signer without holding it to one.
    public var certificateSHA1: String?

    public init(appsDirectory: String? = nil, certificateSHA1: String? = nil) {
        self.appsDirectory = appsDirectory
        self.certificateSHA1 = certificateSHA1
    }

    /// The words after `--doctor`: `--apps-dir DIR` and `--certificate-sha1 SHA1`.
    public static func parse(_ words: [String]) throws -> DoctorOptions {
        var options = DoctorOptions()
        var rest = words[...]
        while let word = rest.popFirst() {
            switch word {
            case "--apps-dir":
                guard let value = rest.popFirst(), !value.isEmpty else {
                    throw UpdateUsageError("--apps-dir needs a folder")
                }
                options.appsDirectory = value
            case "--certificate-sha1":
                guard let value = rest.popFirst(), Doctor.isSHA1(value) else {
                    throw UpdateUsageError("--certificate-sha1 needs a certificate's SHA-1, 40 hex digits")
                }
                options.certificateSHA1 = value.uppercased()
            default:
                throw UpdateUsageError("Unknown doctor option '\(word)'")
            }
        }
        return options
    }
}

/// One finding of the install check: ok, or off and why, in plain words.
public struct DoctorFinding: Equatable, CustomStringConvertible {
    public var ok: Bool
    public var text: String

    public var description: String { (ok ? "ok   " : "off  ") + text }

    static func ok(_ text: String) -> DoctorFinding { DoctorFinding(ok: true, text: text) }
    static func off(_ text: String) -> DoctorFinding { DoctorFinding(ok: false, text: text) }
}

/// `releasekit-update --doctor`: ReleaseKit's install check, the same in every
/// app, which an app's own doctor runs before its own checks, on demand only:
/// no app runs it after an install, whose installer checks that moment. It reads the
/// install record beside the helper's bin folder and reports, one line each:
/// the record, and its update settings when they are damaged; each binary
/// against the record's checksum; each binary's
/// `--version` against the record's version for it; each bundle's stamp
/// against the record's version and commit; each signature, and its signer
/// against the record's pin (`--certificate-sha1` in its place); each
/// privacy grant the record says the bundles hold, against the privacy log;
/// and, for each bundle, its registration with Launch Services at its
/// installed path, unless the record says the installer registers none, and,
/// only when it is registered there, every other copy Launch Services knows
/// by its identifier, unregistering each an Xcode build left. It changes
/// nothing else, and prints ~ for HOME (`said`).
/// Exit 0 when all are ok, 1 when one is off, 2 for words it doesn't take.
public enum Doctor {
    static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
        + "LaunchServices.framework/Support/lsregister"

    public static func run(executable: URL, arguments: [String], home: String,
                           runner: UpdateRunner = ProcessUpdateRunner(),
                           console: UpdateConsole = .standard) async -> Int32 {
        let options: DoctorOptions
        do {
            options = try DoctorOptions.parse(arguments)
        } catch {
            console.err(said("\(UpdateHelper.name): \(error)", home: home))
            console.err("usage: \(UpdateHelper.name) --doctor [--apps-dir DIR] [--certificate-sha1 SHA1]")
            return 2
        }
        let findings = await check(executable: executable, options: options, home: home, runner: runner)
        // A finding holds each path in full; only what is printed is shortened.
        let command = FileManager.default.contents(atPath: UpdateHelper.record(besideExecutable: executable).path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }.flatMap(updateCommand)
        for finding in findings { console.out(said("\(finding)", home: home, keeping: command)) }
        let off = findings.filter { !$0.ok }.count
        console.out(off == 0 ? "All \(findings.count) checks are ok." : "\(off) of \(findings.count) checks are off.")
        return off == 0 ? 0 : 1
    }

    /// Every finding, in order. The record's own finding is first; when it is
    /// off, it is the only one.
    public static func check(executable: URL, options: DoctorOptions, home: String,
                             runner: UpdateRunner, privacyLog: String = Doctor.privacyLog(),
                             installOwnsPrivacy: Bool = Doctor.installOwnsPrivacy()) async -> [DoctorFinding] {
        let recordURL = UpdateHelper.record(besideExecutable: executable)
        let bin = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        guard let data = FileManager.default.contents(atPath: recordURL.path) else {
            let what = UpdateHelper.unreadable(at: recordURL.path)
                ? "the install record at \(recordURL.path) can't be read" : "the install record: there is none at \(recordURL.path)"
            return [.off("\(what); \(UpdateHelper.installAgain)")]
        }
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = record["version"] as? String, let commit = record["commit"] as? String else {
            // One that still gives the update its settings, the update mends.
            let settings = try? UpdateHelper.settings(fromRecord: data, at: recordURL.path)
            return [.off("the install record at \(recordURL.path) isn't one ReleaseKit wrote;"
                + " \(settings == nil ? UpdateHelper.installAgain : "install the app again")")]
        }
        let dirty = (record["dirty"] as? Bool) == true
        var findings: [DoctorFinding] = [
            .ok("the install record: \(recordURL.path), \(version) (\(commit)\(dirty ? ", uncommitted changes" : ""))"),
        ]
        // What a plain update puts back, and what it calls up to date; with
        // the settings damaged no update starts, so neither may name one.
        var putBack = "install the app again", again = installAgain(record)
        do {
            _ = try UpdateHelper.settings(fromRecord: data, at: recordURL.path)
        } catch let damage as UpdateSettingsDamage {
            findings.append(.off(damage.line))
            putBack = UpdateHelper.installAgainForced
            again = putBack
        } catch {}
        // The pin each signer is held to: the option's, else the record's.
        // A record of a build signed with the release identity, written before
        // bin/package recorded the pin (ReleaseKit 0.4), holds none: its pin
        // is unknown, which is never ok. Only an ad hoc build has no pin.
        var pin = Pin.none
        if let given = options.certificateSHA1 {
            pin = .pinned(given)
        } else if let recorded = record["certificate_sha1"] {
            if let text = recorded as? String, isSHA1(text) {
                pin = .pinned(text.uppercased())
            } else {
                findings.append(.off("the install record's certificate_sha1 isn't a certificate's SHA-1,"
                    + " so no signer can be held to it; \(again)"))
            }
        } else if (record["signing"] as? String) != "adhoc" {
            pin = .unknown
        }
        let sums = binarySums(record)
        for (name, sum) in sums {
            findings.append(binaryFinding(name: name, sum: sum, at: bin.appendingPathComponent(name),
                                          putBack: putBack, again: again))
        }
        let versions = (record["binary_versions"] as? [String: String]) ?? [:]
        for name in versions.keys.sorted() {
            findings.append(await versionFinding(name: name, version: versions[name] ?? "",
                                                 at: bin.appendingPathComponent(name), runner: runner))
        }
        let apps = URL(fileURLWithPath: options.appsDirectory ?? "\(home)/Applications")
        let bundles = (record["bundles"] as? [[String: Any]]) ?? []
        var installedBundles: [(name: String, identifier: String, url: URL)] = []
        for bundle in bundles {
            guard let name = bundle["name"] as? String, let identifier = bundle["identifier"] as? String else { continue }
            let url = apps.appendingPathComponent(name)
            let finding = bundleFinding(name: name, identifier: identifier, at: url, version: version, commit: commit,
                                        putBack: putBack, again: again)
            findings.append(finding)
            if finding.ok { installedBundles.append((name, identifier, url)) }
        }
        // Only a file has a signature to read: codesign never returns from a pipe.
        for (name, _) in sums where isFile(bin.appendingPathComponent(name)) {
            findings.append(await signerFinding(name: "bin/\(name)", at: bin.appendingPathComponent(name),
                                                bundle: false, pin: pin, again: again, runner: runner))
        }
        for bundle in installedBundles {
            findings.append(await signerFinding(name: bundle.name, at: bundle.url, bundle: true,
                                                pin: pin, again: again, runner: runner))
        }
        // Run from an install's own hook, the install says any stale grant
        // itself, once its hooks are done: one line, one read of the log.
        let grants = installOwnsPrivacy ? []
            : ((record["privacy_grants"] as? String) ?? "").split(separator: " ").map(String.init)
        let installedAt = (try? FileManager.default.attributesOfItem(atPath: recordURL.path))?[.modificationDate] as? Date
        // The app's name as the installer says it, RK_DISPLAY_NAME, which
        // bin/package writes into the record's update settings; a record
        // from before it did holds none, and each bundle goes by its own name.
        let displayName = ((record["update"] as? [String: Any])?["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        findings += await privacyFindings(grants: grants, bundles: installedBundles, bundleCount: bundles.count,
                                          displayName: displayName, home: home, installedAt: installedAt,
                                          log: privacyLog, again: again, runner: runner)
        // Whether the installer registers the bundles (RK_LAUNCH_SERVICES), so
        // one it doesn't is never off for that; a record from before
        // bin/package wrote it holds each to being registered, as ever.
        let registers = (record["launch_services"] as? Bool) != false
        if !installedBundles.isEmpty {
            let tool = runner.which("lsregister") ?? lsregister
            let dump = try? await runner.ask([tool, "-dump"])
            if let dump, dump.status == 0 {
                let registered = registeredBundles(String(decoding: dump.stdout, as: UTF8.self))
                for bundle in installedBundles {
                    let registration = registrationFinding(name: bundle.name, installed: bundle.url,
                                                           registered: registered)
                    if registers { findings.append(registration) }
                    // Launch Services is the user's, not HOME's: an install it
                    // doesn't know at its own path, as in a sandboxed HOME, isn't
                    // the one it opens, so no copy is unregistered or named.
                    guard registration.ok else { continue }
                    // An Xcode build's copy shares the identifier, and Spotlight
                    // and open -a can pick it: it is unregistered, and said.
                    let here = bundle.url.resolvingSymlinksInPath().path
                    let builds = Set(registered
                        .filter { $0.identifier == bundle.identifier && isXcodeBuild($0.path)
                            && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path != here }
                        .map(\.path)).sorted()
                    for path in builds {
                        let done = try? await runner.ask([tool, "-u", path])
                        if done?.status == 0 {
                            findings.append(.ok("Launch Services: unregistered \(path), an Xcode build's copy of"
                                + " \(bundle.identifier)"))
                        } else if !FileManager.default.fileExists(atPath: path) {
                            // A copy gone from disk can't open in the app's
                            // place, and lsregister -u may never take it off
                            // the list: off for it would be off on every run.
                            findings.append(.ok("Launch Services: \(path), an Xcode build's copy of"
                                + " \(bundle.identifier), is gone from disk, so it can't open in its place"))
                        } else {
                            findings.append(.off("Launch Services: \(path), an Xcode build's copy of"
                                + " \(bundle.identifier), couldn't be unregistered; remove it, or run lsregister -u on it"))
                        }
                    }
                    findings.append(launchServicesFinding(identifier: bundle.identifier, installed: bundle.url,
                                                          registered: registered.filter { !builds.contains($0.path) }))
                }
            } else {
                findings.append(.off("Launch Services: lsregister -dump failed, so other copies of the app can't be looked for"))
            }
        }
        return findings
    }

    /// How to install the app again over damage a plain update doesn't look for
    /// (install-core.sh's rki_needs_repair) and calls up to date. Only a
    /// checkout's build has uncommitted changes or an ad hoc signature; a clean,
    /// signed one's record is the same as a release's, so both ways are named.
    static func installAgain(_ record: [String: Any]) -> String {
        guard let command = updateCommand(record) else { return "install the app again" }
        if (record["dirty"] as? Bool) == true || (record["signing"] as? String) == "adhoc" {
            return "run \(command) --local in the checkout it was installed from to install the app again"
        }
        return "run \(command) --force to install the app again (\(command) --local in the checkout,"
            + " if it was installed from one)"
    }

    /// The record's update command, RK_UPDATE_COMMAND, which a line gives to
    /// paste; nil with none to give.
    static func updateCommand(_ record: [String: Any]) -> String? {
        ((record["update"] as? [String: Any])?["command"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The record's binary checksums, name and SHA-256, in its order.
    static func binarySums(_ record: [String: Any]) -> [(String, String)] {
        if let all = record["binaries_sha256"] as? String {
            return all.split(separator: " ").compactMap { pair in
                let parts = pair.split(separator: ":", maxSplits: 1)
                return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            }
        }
        if let one = record["binary_sha256"] as? String,
           let versions = record["binary_versions"] as? [String: String], versions.count == 1, let name = versions.keys.first {
            return [(name, one)]
        }
        return []
    }

    /// A certificate's SHA-1: 40 hex digits, either case.
    static func isSHA1(_ text: String) -> Bool {
        text.count == 40 && text.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func sha256(of url: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether what is at URL is a file itself, not a link, a folder or a pipe.
    static func isFile(_ url: URL) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        return type == .typeRegular
    }

    static func binaryFinding(name: String, sum: String, at url: URL, putBack: String, again: String) -> DoctorFinding {
        let there = FileManager.default.fileExists(atPath: url.path)
        if there {
            guard isFile(url) else {
                return .off("bin/\(name): something else is at \(url.path), not the file installed there; \(putBack)")
            }
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                return .off("bin/\(name): can't be run, as it has lost its execute permission; \(putBack)")
            }
        }
        guard let have = sha256(of: url) else {
            return .off("bin/\(name): not installed at \(url.path); \(there ? again : putBack)")
        }
        guard have == sum else {
            return .off("bin/\(name): changed since it was installed (its SHA-256 isn't the record's); \(again)")
        }
        return .ok("bin/\(name): the build the record names")
    }

    static func versionFinding(name: String, version: String, at url: URL,
                               runner: UpdateRunner) async -> DoctorFinding {
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            return .off("bin/\(name) --version: no program to ask at \(url.path)")
        }
        guard let answer = try? await runner.ask([url.path, "--version"]) else {
            return .off("bin/\(name) --version: it couldn't be run")
        }
        let said = String(decoding: answer.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let words = said.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        guard answer.status == 0, words.contains(version) else {
            return .off("bin/\(name) --version says '\(said)', not the record's \(version)")
        }
        return .ok("bin/\(name) --version: \(version), as the record says")
    }

    static func bundleFinding(name: String, identifier: String, at url: URL,
                              version: String, commit: String, putBack: String, again: String) -> DoctorFinding {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = FileManager.default.contents(atPath: plistURL.path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            var folder: ObjCBool = false
            let there = FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
            return .off("\(name): not installed at \(url.path); \(there ? again : putBack)")
        }
        let have = ["CFBundleShortVersionString", "CFBundleVersion", "RKBuildCommit"]
            .map { (plist[$0] as? String) ?? "none" }
        guard (plist["CFBundleIdentifier"] as? String) == identifier else {
            return .off("\(name) at \(url.path) isn't the record's \(identifier); \(again)")
        }
        guard have == [version, version, commit] else {
            return .off("\(name) is stamped \(have[0]), \(have[1]) (\(have[2])), not the record's \(version) (\(commit));"
                + " \(again)")
        }
        return .ok("\(name): stamped \(version) (\(commit)), as the record says")
    }

    /// What each signer is held to: a pinned certificate's SHA-1; nothing, for
    /// an ad hoc build, whose record holds no pin; or a pin that is unknown,
    /// for a build signed with the release identity whose record, from before
    /// bin/package recorded one, holds none.
    enum Pin: Equatable {
        case pinned(String)
        case none
        case unknown
    }

    /// Why an unknown pin is unknown, after what signed the code.
    static let unknownPin = "the pin is unknown: the install record, from a release built before ReleaseKit"
        + " recorded pins, holds none, so this signer can't be held to it; update to a release that records one"

    static func signerFinding(name: String, at url: URL, bundle: Bool, pin: Pin, again: String,
                              runner: UpdateRunner) async -> DoctorFinding {
        let verify = ["codesign", "--verify", "--strict"] + (bundle ? ["--deep"] : []) + [url.path]
        guard let verified = try? await runner.ask(verify), verified.status == 0 else {
            return .off("\(name): its signature doesn't verify; \(again)")
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("releasekit-doctor-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try? await runner.ask(["codesign", "-d", "--extract-certificates=\(folder.path)/cert", url.path])
        guard let certificate = FileManager.default.contents(atPath: folder.appendingPathComponent("cert0").path) else {
            switch pin {
            case .pinned(let pin): return .off("\(name): signed ad hoc, not with the pinned certificate \(pin)")
            case .unknown: return .off("\(name): signed ad hoc, and \(unknownPin)")
            case .none: return .ok("\(name): signed ad hoc; no pinned certificate to hold it to")
            }
        }
        let sha1 = Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
        var signer = "certificate \(sha1)"
        if let parsed = SecCertificateCreateWithData(nil, certificate as CFData),
           let summary = SecCertificateCopySubjectSummary(parsed) as String? {
            signer = "\(summary) (certificate \(sha1))"
        }
        switch pin {
        case .none: return .ok("\(name): signed by \(signer); no pinned certificate to hold it to")
        case .unknown: return .off("\(name): signed by \(signer), but \(unknownPin)")
        case .pinned(let pin):
            guard sha1 == pin else { return .off("\(name): signed by \(signer), not the pinned certificate \(pin)") }
            return .ok("\(name): signed by \(signer), the pinned certificate")
        }
    }

    /// What reads the privacy log: /usr/bin/log, or RK_PRIVACY_LOG in its
    /// place, for ReleaseKit's own tests alone, as the installer reads it.
    public static func privacyLog() -> String {
        let stand = ProcessInfo.processInfo.environment["RK_PRIVACY_LOG"] ?? ""
        return stand.isEmpty ? "/usr/bin/log" : stand
    }

    /// Whether an install runs this doctor from one of its hooks, and says any
    /// stale privacy grant itself once they are done: the installer sets
    /// RK_INSTALL_OWNS_PRIVACY to true for its hooks alone.
    public static func installOwnsPrivacy() -> Bool {
        ProcessInfo.processInfo.environment["RK_INSTALL_OWNS_PRIVACY"] == "true"
    }

    /// The privacy grants the doctor knows, as `RK_PRIVACY_GRANTS` words: the
    /// privacy service macOS logs a failed match for, and its pane's name.
    static let privacyGrants = ["full-disk-access": (service: "kTCCServiceSystemPolicyAllFiles", pane: "Full Disk Access")]

    /// Each grant the record says the bundles hold, for each installed bundle,
    /// read as the installer reads it: macOS's privacy service, tccd, logs
    /// each failed match of a grant to a bundle's signature, in a log read
    /// without any prompt. Off when the last half hour shows one, saying where
    /// to renew it; the grant itself is never touched. The log is read once
    /// for them all, whatever their number: each read costs seconds. Only a
    /// failure newer than the install (the record's time, INSTALLEDAT) counts:
    /// an older one was about another signature. A stale
    /// grant's line is the installer's, word for word: the app's name,
    /// DISPLAYNAME, when the record lists one bundle (BUNDLECOUNT), else the
    /// bundle's own, and its path with ~ for HOME.
    static func privacyFindings(grants: [String], bundles: [(name: String, identifier: String, url: URL)],
                                bundleCount: Int, displayName: String?, home: String,
                                installedAt: Date?, log: String, again: String,
                                runner: UpdateRunner) async -> [DoctorFinding] {
        struct Asked {
            var shown: String
            var pane: String
            var path: String
            var failed: String
        }
        // In order: a finding known without the log, or one the log answers.
        enum Either {
            case known(DoctorFinding)
            case asked(Asked)
        }
        var order: [Either] = []
        for bundle in bundles {
            for grant in grants {
                guard let known = privacyGrants[grant] else {
                    order.append(.known(.off("the install record names a privacy grant ReleaseKit doesn't know,"
                        + " \(grant); \(again)")))
                    continue
                }
                let own = bundle.name.hasSuffix(".app") ? String(bundle.name.dropLast(4)) : bundle.name
                let shown = bundleCount == 1 ? displayName ?? own : own
                let identifier = bundle.identifier
                guard identifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
                    order.append(.known(.off("\(known.pane) for \(shown): its identifier, \(identifier), can't be looked"
                        + " for in the privacy log")))
                    continue
                }
                order.append(.asked(Asked(shown: shown, pane: known.pane, path: said(bundle.url.path, home: home),
                    failed: "Failed to match existing code requirement for subject \(identifier)"
                        + " and service \(known.service)")))
            }
        }
        var wanted: [String] = []
        for case .asked(let asked) in order where !wanted.contains(asked.failed) { wanted.append(asked.failed) }
        var shown: [Substring]?
        if !wanted.isEmpty {
            let predicate = "process == \"tccd\" AND ("
                + wanted.map { "eventMessage CONTAINS \"\($0)\"" }.joined(separator: " OR ") + ")"
            if let answer = try? await runner.ask([log, "show", "--last", "30m", "--style", "compact",
                                                   "--predicate", predicate]), answer.status == 0 {
                shown = String(decoding: answer.stdout, as: UTF8.self).split(separator: "\n")
            }
        }
        let since = installedAt.map { logTime.string(from: $0) } ?? ""
        return order.map { item in
            switch item {
            case .known(let finding):
                return finding
            case .asked(let asked):
                guard let shown else {
                    return .off("\(asked.pane) for \(asked.shown): the privacy log couldn't be read, so a stale grant"
                        + " can't be looked for")
                }
                let failed = shown.filter { $0.contains(asked.failed) }.map(timeOf).max()
                guard let failed, failed > since else {
                    let cut = since.isEmpty ? "" : " since it was installed,"
                    return .ok("\(asked.pane) for \(asked.shown): no failed match\(cut) in the privacy log's last half hour")
                }
                return .off("\(asked.pane) for \(asked.shown) is stale: macOS no longer matches it to"
                    + " \(asked.shown)'s signature. Renew it in System Settings › Privacy & Security › \(asked.pane):"
                    + " remove \(asked.shown), add \(asked.path) back, and switch it on.")
            }
        }
    }

    /// A path, or a line holding some, as a person reads it: ~ for HOME, itself
    /// or the start of a path inside it, as the installer says one
    /// (rki_said_path), since a doctor's output is pasted where anyone reads
    /// it. COMMAND, the app's own, which a line gives to paste, stays as it is:
    /// a shell expands no ~ in quotes or within a word.
    static func said(_ text: String, home: String, keeping command: String? = nil) -> String {
        let homes = homePaths(home)
        guard !homes.isEmpty else { return text }
        if let command, homes.contains(where: { command.contains($0) }) {
            return text.components(separatedBy: command).map { said($0, home: home) }.joined(separator: command)
        }
        // Not after what may end a folder's name: a backup's copy of HOME isn't HOME.
        let pattern = "(?<![\\p{L}\\p{M}\\p{N}._~/)-])(?:"
            + homes.map(NSRegularExpression.escapedPattern).joined(separator: "|") + ")(?=/|$|[\\n,;:)'\"])"
        return text.replacingOccurrences(of: pattern, with: "~", options: .regularExpression)
    }

    /// HOME's path each way a line may hold it, the longest first: as given,
    /// and with its links resolved, as the record's path is, with and without
    /// the /private that resolvingSymlinksInPath leaves out and Launch
    /// Services may not.
    static func homePaths(_ home: String) -> [String] {
        guard home.hasPrefix("/") else { return [] }
        var paths: Set = [URL(fileURLWithPath: home).path, URL(fileURLWithPath: home).resolvingSymlinksInPath().path]
        if let real = realpath(home, nil) {
            paths.insert(String(cString: real))
            free(real)
        }
        return paths.subtracting(["/"]).sorted { ($0.count, $0) > ($1.count, $1) }
    }

    /// A time as the privacy log's compact style shows one, local, to the
    /// millisecond, as digits alone: 17 of them, so they compare as text.
    static let logTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMddHHmmssSSS"
        return formatter
    }()

    /// A log line's time, from its first 23 characters (2026-12-15
    /// 10:00:00.000), as `logTime` gives one; a line without one is newest.
    static func timeOf(_ line: Substring) -> String {
        let digits = line.prefix(23).filter(\.isNumber)
        return digits.count == 17 && digits.allSatisfy(\.isASCII) ? String(digits) : String(repeating: "9", count: 17)
    }

    /// Each bundle Launch Services knows from `lsregister -dump`: its path
    /// and identifier.
    static func registeredBundles(_ dump: String) -> [(path: String, identifier: String)] {
        var found: [(path: String, identifier: String)] = []
        var path: String?
        var identifier: String?
        var inBundle = false
        func value(_ line: Substring, after key: String) -> String {
            let text = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            guard let open = text.range(of: " (0x", options: .backwards), text.hasSuffix(")") else { return text }
            return String(text[..<open.lowerBound])
        }
        func close() {
            if inBundle, let path, let identifier { found.append((path, identifier)) }
        }
        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("----") {
                close()
                path = nil
                identifier = nil
                inBundle = false
            } else if line.hasPrefix("bundle id:") {
                inBundle = true
            } else if line.hasPrefix("path:"), path == nil {
                path = value(line, after: "path:")
            } else if line.hasPrefix("identifier:"), identifier == nil {
                identifier = value(line, after: "identifier:")
            }
        }
        close()
        return found
    }

    /// A copy an Xcode development build left registered: under DerivedData,
    /// or in a build folder's products.
    static func isXcodeBuild(_ path: String) -> Bool {
        path.contains("/DerivedData/") || path.contains("/Build/Products/")
    }

    /// Whether Launch Services knows the installed bundle at its own path:
    /// without that, Spotlight and open -a find no copy, or another.
    static func registrationFinding(name: String, installed: URL,
                                    registered: [(path: String, identifier: String)]) -> DoctorFinding {
        let here = installed.resolvingSymlinksInPath().path
        guard registered.contains(where: { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == here }) else {
            return .off("Launch Services: \(name) isn't registered at \(installed.path), so Spotlight and open -a"
                + " may not find it, and no other copy is unregistered or named; open it once, or run lsregister -f"
                + " on it")
        }
        return .ok("Launch Services: \(name) is registered at \(installed.path)")
    }

    static func launchServicesFinding(identifier: String, installed: URL,
                                      registered: [(path: String, identifier: String)]) -> DoctorFinding {
        let here = installed.resolvingSymlinksInPath().path
        let others = registered
            .filter { $0.identifier == identifier && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path != here }
            .map(\.path)
        let unique = Array(Set(others)).sorted()
        guard unique.isEmpty else {
            return .off("Launch Services knows other copies of \(identifier), which open in its place:"
                + " \(unique.joined(separator: ", ")); remove each, or unregister it with lsregister -u")
        }
        return .ok("Launch Services: no other copy of \(identifier)")
    }
}
