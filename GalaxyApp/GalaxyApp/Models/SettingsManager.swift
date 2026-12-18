import Foundation
import SwiftUI
import Combine
import AVFoundation
import UserNotifications
import Galactic

/// Conformance to the engine bridge's configuration seam. The
/// `GalacticConfiguration` protocol's member set is a strict
/// subset of `AppSettings` with identical names and types, so
/// the conformance is empty. See `GalacticConfiguration.swift`
/// for the protocol surface and the reasoning behind matching
/// `AppSettings`'s naming verbatim.
extension AppSettings: GalacticConfiguration { }

/// Manages app settings with persistence to disk
class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    @Published var settings: AppSettings {
        didSet {
            save()
            // Only on an actual change: the file is global and shared with
            // assist-ant, so rewriting it because someone picked a theme would
            // stomp that app's bindings for no reason.
            if oldValue.textEntry != settings.textEntry {
                syncClaudeKeybindings()
            }
        }
    }

    /// Push the text-entry keystrokes into Claude Code's keybindings file.
    ///
    /// Failure is logged and swallowed. The file lives outside Galaxy, may be
    /// read-only or owned by something else, and a settings change that a user
    /// can see succeed in the card must not fail because a file elsewhere could
    /// not be written. The Settings pane reports sync state separately.
    func syncClaudeKeybindings() {
        do {
            let result = try ClaudeKeybindingsWriter.sync(settings.textEntry)
            if result.alreadyInSync {
                GalaxyLog.keybindings("already in sync")
            } else {
                GalaxyLog.keybindings(
                    "wrote \(result.written.count) binding(s) to "
                        + ClaudeKeybindingsWriter.fileURL.path
                )
            }
            for keystroke in result.unsupported {
                GalaxyLog.keybindings(
                    "\(keystroke.displayLabel) has no Claude Code spelling — "
                        + "it works in the composers but not the session pane"
                )
            }
        } catch {
            GalaxyLog.keybindings("sync failed — \(error)")
        }
    }

    /// Replace the text-entry keystrokes with the ones the keybindings file
    /// carries. The file wins, wholesale.
    ///
    /// Adopting deliberately writes the file back, by way of the settings
    /// `didSet` — which reads oddly until you look at what the alternative
    /// leaves behind. The adopted keystrokes come from the file, so the two
    /// already agree on those; what the file may still be missing is an
    /// explicit unbind on a key Claude Code binds by default. Without the
    /// write-back the card would report a difference the instant after
    /// adopting, over a key the user never touched. Writing converges both
    /// sides instead of leaving that dangling.
    ///
    /// Refuses when the file holds a binding the settings model cannot
    /// represent, rather than adopting the rest and dropping it silently.
    @discardableResult
    func adoptClaudeKeybindings() -> Bool {
        let state = ClaudeKeybindingsWriter.fileState(for: settings.textEntry)
        guard state.adoptable, let adopted = state.adopted else {
            GalaxyLog.keybindings(
                "adopt refused — \(state.adoptRefusal ?? "nothing to adopt")"
            )
            return false
        }
        settings.textEntry = TextEntryBindings(
            submit: Self.merging(
                into: settings.textEntry.submit, adopted.submit),
            newline: Self.merging(
                into: settings.textEntry.newline, adopted.newline)
        ).coercingEmptyLists()

        // Written explicitly rather than left to the settings `didSet`, which
        // only fires when the lists actually change. Adopting can legitimately
        // leave them identical — a default already listed above, but not yet
        // spelled out in the file — and in that case the file still needs the
        // binding written or the card would go on reporting a difference that
        // pressing the button appeared to ignore.
        syncClaudeKeybindings()
        GalaxyLog.keybindings("adopted the session pane's keystrokes")
        return true
    }

    /// Fold adopted keystrokes into an existing list, keeping the order that is
    /// already there and appending only what is new.
    ///
    /// Rebuilding the list outright would reorder keystrokes that did not
    /// change, because the adopted set arrives in the file's alphabetical order
    /// rather than the user's. Cosmetic on its own — order within a list does
    /// not affect matching — but these lists compare element-wise, so a
    /// reshuffle reads as a real edit, and adopting a file that already agreed
    /// would stop being the no-op it ought to be.
    private static func merging(
        into current: [Keystroke], _ adopted: [Keystroke]
    ) -> [Keystroke] {
        let incoming = Set(adopted)
        return current.filter(incoming.contains)
            + adopted.filter { !current.contains($0) }
    }

    private let settingsURL: URL
    private var audioPlayer: AVAudioPlayer?

    private init() {
        // Set up settings directory and file path
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let galaxyDir = appSupport.appendingPathComponent("Galaxy", isDirectory: true)

        // Create directory if needed
        try? FileManager.default.createDirectory(at: galaxyDir, withIntermediateDirectories: true)

        self.settingsURL = galaxyDir.appendingPathComponent("settings.json")

        // Load existing settings or use defaults
        self.settings = SettingsManager.load(from: settingsURL) ?? AppSettings.default

        GalaxyLog.settings("Settings loaded from \(settingsURL.path)")

        // Guarantee the reserved machine-submit chord before anything can send
        // a prompt. Only that one binding — never the user's keystrokes — so a
        // launch cannot stomp what assist-ant last wrote to this shared file.
        do {
            if try ClaudeKeybindingsWriter.ensureReservedBinding() {
                GalaxyLog.keybindings("added the reserved machine-submit binding")
            }
        } catch {
            GalaxyLog.keybindings(
                "could not ensure the reserved binding — \(error)"
            )
        }
    }

    private static func load(from url: URL) -> AppSettings? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: url)

            // Merge approach: read existing as dictionary, merge with defaults, then decode
            // This ensures existing settings are never lost when adding new fields
            guard var existingDict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                GalaxyLog.settings("Settings file is not a valid JSON object")
                return nil
            }

            // Get defaults as dictionary
            let defaultSettings = AppSettings.default
            let defaultData = try JSONEncoder().encode(defaultSettings)
            guard let defaultDict = try JSONSerialization.jsonObject(with: defaultData) as? [String: Any] else {
                return nil
            }

            // Merge: only add keys from defaults that don't exist in saved settings
            for (key, value) in defaultDict {
                if existingDict[key] == nil {
                    existingDict[key] = value
                    GalaxyLog.settings("Added missing setting '\(key)' with default value")
                }
            }

            // Convert merged dictionary back to data and decode
            let mergedData = try JSONSerialization.data(withJSONObject: existingDict)
            let settings = try JSONDecoder().decode(AppSettings.self, from: mergedData)
            return settings
        } catch {
            GalaxyLog.settings("Failed to load settings: \(error.localizedDescription)")
            return nil
        }
    }

    /// Background-queue serializer for narrow disk-only
    /// writes that bypass the fat `@Published var settings`
    /// publisher. Keeps the in-memory model untouched while
    /// still patching the on-disk JSON.
    private static let narrowPersistQueue = DispatchQueue(
        label: "com.galaxy.SettingsManager.narrowPersist"
    )

    /// Patch one field of the on-disk settings.json
    /// without mutating `settings` in memory. Used by
    /// `SidebarPreferences` so a sidebar toggle never
    /// fires the fat `objectWillChange` cascade. Read-
    /// modify-write on a serial background queue so
    /// concurrent narrow writes are ordered and never
    /// race the main-thread `save()` path.
    func persistSidebarVisibility(_ value: Bool) {
        let url = settingsURL
        Self.narrowPersistQueue.async {
            // Read current JSON dict, patch the one
            // field, encode back. Skips the @Published
            // wrapper entirely — the fat publisher does
            // NOT fire, no observer of SettingsManager
            // re-evaluates.
            guard
                let data = try? Data(contentsOf: url),
                var dict = try? JSONSerialization
                    .jsonObject(with: data)
                    as? [String: Any]
            else { return }
            dict["isSidebarVisible"] = value
            guard
                let merged = try? JSONSerialization
                    .data(withJSONObject: dict)
            else { return }
            do {
                try merged.write(
                    to: url, options: .atomic
                )
            } catch {
                GalaxyLog.settings(
                    "narrow persist "
                    + "failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func save() {
        // Mirror narrow publishers' values into the
        // serialized struct so a save triggered by an
        // unrelated field change (e.g., font size step)
        // doesn't clobber the freshly-patched on-disk
        // sidebar value. The in-memory `settings.isSidebarVisible`
        // is intentionally not kept in sync with
        // `SidebarPreferences` to keep toggles off the fat
        // publisher; this snapshot is the rendezvous point.
        //
        // `preferredVisible`, not `isVisible`: a collapse
        // condition holding the panel shut must never reach
        // disk, or an unrelated save during a diff would
        // persist an override the reader never chose.
        var settingsToSave = settings
        settingsToSave.isSidebarVisible =
            SidebarPreferences.shared.preferredVisible
        do {
            let data = try JSONEncoder().encode(settingsToSave)
            try data.write(to: settingsURL, options: .atomic)
            GalaxyLog.settings("Settings saved")
        } catch {
            GalaxyLog.settings("Failed to save settings: \(error.localizedDescription)")
        }
    }

    // MARK: - Notification Authorization

    /// Check current notification authorization status without prompting.
    func checkNotificationAuthorization() async -> UNAuthorizationStatus {
        let settings = await UNUserNotificationCenter.current()
            .notificationSettings()
        return settings.authorizationStatus
    }

    /// Request notification authorization from the system. Shows the
    /// permission dialog only if status is .notDetermined (first time).
    /// Requests alert, sound, and badge — a single grant covers all
    /// notification features (dock badge, session notifications, etc.).
    func requestNotificationAuthorization() async -> Bool {
        let status = await checkNotificationAuthorization()

        switch status {
        case .authorized:
            return true
        case .denied:
            return false
        case .notDetermined:
            do {
                let granted = try await UNUserNotificationCenter.current()
                    .requestAuthorization(
                        options: [.alert, .sound, .badge]
                    )
                return granted
            } catch {
                GalaxyLog.settings(
                    "Authorization request failed: \(error.localizedDescription)"
                )
                return false
            }
        default:
            return false
        }
    }

    /// Open System Settings to Galaxy's notification preferences.
    func openNotificationSettings() {
        let base = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        let bundleId = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "\(base)?id=\(bundleId)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// A session's sound: silent for a driven session. `isDriven` is what the
    /// caller read while it still had the session; a nil flag falls back to
    /// the session, and a session Galaxy can't place plays as it always has.
    func playSound(
        _ preference: SoundPreference, for session: Session?, isDriven: Bool?
    ) {
        guard SessionAlerts.mayAlert(
            captured: isDriven, lookedUp: session?.isDriven
        ) else { return }
        playSound(preference)
    }

    /// Play a sound based on the given preference.
    /// Reusable for terminal bell, permission request, etc.
    func playSound(_ preference: SoundPreference) {
        switch preference {
        case .system:
            NSSound.beep()
        case .none:
            break
        default:
            // Play named macOS system sound
            let soundPath = "/System/Library/Sounds/"
                + "\(preference.rawValue).aiff"
            let url = URL(fileURLWithPath: soundPath)
            do {
                audioPlayer = try AVAudioPlayer(
                    contentsOf: url
                )
                audioPlayer?.play()
            } catch {
                GalaxyLog.settings(
                    "Failed to play"
                    + " sound: \(error.localizedDescription)"
                )
                NSSound.beep()  // Fallback
            }
        }
    }
}

/// Where shared terminal code reads configuration and hears about changes.
///
/// The deduplication happens here rather than in the engine because it needs the
/// concrete `AppSettings`, which is `Equatable`; the protocol the engine sees
/// cannot be. `dropFirst` because a published property replays its current value
/// to each new subscriber, and this contract promises changes only — the current
/// value is available synchronously and does not need announcing.
extension SettingsManager: GalacticConfigurationSource {
    var configuration: GalacticConfiguration { settings }

    var configurationChanges: AnyPublisher<GalacticConfiguration, Never> {
        $settings
            .removeDuplicates()
            .dropFirst()
            .map { $0 as GalacticConfiguration }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }
}
