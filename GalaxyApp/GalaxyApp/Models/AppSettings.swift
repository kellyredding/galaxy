import Foundation
import Galactic

/// Sidebar position preference
enum SidebarPosition: String, Codable, CaseIterable {
    case left = "left"
    case right = "right"

    var displayName: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        }
    }
}

/// Theme preference options
enum ThemePreference: String, Codable, CaseIterable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var displayName: String {
        switch self {
        case .system: return "Match system"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var iconName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }
}

/// Sound preference for terminal bell and permission request
enum SoundPreference: String, Codable, CaseIterable {
    case system = "system"
    case none = "none"
    // macOS system sounds
    case basso = "Basso"
    case blow = "Blow"
    case bottle = "Bottle"
    case frog = "Frog"
    case funk = "Funk"
    case glass = "Glass"
    case hero = "Hero"
    case morse = "Morse"
    case ping = "Ping"
    case pop = "Pop"
    case purr = "Purr"
    case sosumi = "Sosumi"
    case submarine = "Submarine"
    case tink = "Tink"

    var displayName: String {
        switch self {
        case .system: return "System Beep"
        case .none: return "None"
        default: return rawValue
        }
    }

    var isSound: Bool {
        switch self {
        case .system, .none:
            return false
        default:
            return true
        }
    }
}

/// Git status display style for sidebar session rows
enum GitStatusStyle: String, Codable, CaseIterable {
    case symbolic = "symbolic"
    case arrows = "arrows"
    case minimal = "minimal"

    var displayName: String {
        switch self {
        case .symbolic: return "Symbolic"
        case .arrows: return "Arrows"
        case .minimal: return "Minimal"
        }
    }
}

/// Persistent settings for the Galaxy app
struct AppSettings: Codable, Equatable {
    var sidebarPosition: SidebarPosition = .left
    var sidebarWidth: CGFloat = 220.0  // Width of sessions panel
    // The reader's choice, not what is on screen: a collapse condition
    // can hold the panel shut without ever reaching this field. See
    // `SessionsPanelModel`.
    var isSidebarVisible: Bool = true
    var themePreference: ThemePreference = .system
    var bellSound: SoundPreference = .system
    var bellVisualFlash: Bool = false
    var permissionRequestSound: SoundPreference = .none
    var showUnreadIndicator: Bool = true
    var showDockBadge: Bool = false

    // Font settings
    var terminalFontFamily: String = "SF Mono"  // Terminal font family (must be monospaced)
    var chromeFontSize: CGFloat = 13.0  // Base font size for app chrome (sidebar, labels, etc.)
    var defaultTerminalFontSize: CGFloat = 13.0  // Default font size for new terminal sessions

    // Terminal color settings
    var terminalColorThemeName: String = "galaxy-default"  // Active color theme

    // Terminal scrollback settings
    var terminalScrollbackLines: Int = 10_000  // Scrollback buffer size in lines

    /// Lines shown either side of a hit in cross-file search results, within
    /// `FileSearchQuery.contextLinesRange`.
    ///
    /// **The same key and default as Assist Ant's**, deliberately: this
    /// file is shared between the two applications, so two spellings of one
    /// setting would have each app overwrite the other's. It is a host setting:
    /// it decides how much of a file a reader is shown, so the two apps are
    /// allowed to hold different values of it.
    var fileSearchContextLines: Int = 2

    /// Active terminal engine. Global default; each pane
    /// pins to whichever engine was active at its construction
    /// time (D-pane). Flipping this never affects already-
    /// running panes — see `TerminalBackendFactory`.
    ///
    /// One engine exists today, so there is no UI for this and
    /// the value never varies. It is kept because bringing in a
    /// second backend stays a live possibility, and this is the
    /// setting that would carry the choice.
    ///
    /// SwiftTerm draws with CoreText, its default; keep it there. Its Metal
    /// path makes `.shared` textures, which Intel and AMD GPUs don't allow
    /// (INFERRED from Metal's docs; never exercised).
    var terminalEngine: TerminalEngine = .swiftTerm

    // Shell pane settings
    /// Default split ratio for a newly opened shell pane,
    /// expressed as the shell's fraction of total height
    /// (0.0–1.0). The top (session) pane gets `1 - ratio`.
    /// Clamped to `shellDefaultHeightRatioRange` on apply
    /// so the stored value can't drift outside the same
    /// window the drag indicator enforces. Applied at open
    /// time only — changing this while a shell is already
    /// open does NOT retroactively resize it (matches
    /// `defaultTerminalFontSize` semantics).
    var shellDefaultHeightRatio: Double = 0.5

    /// Cursor shape for the terminal panes — applies to both the
    /// session (Claude) pane and the shell pane. Default `.block`
    /// matches macOS Terminal.app's default. The session pane shows
    /// the engine's native caret as Claude's prompt cursor, so this
    /// governs it too.
    var terminalCursorStyle: ShellCursorStyle = .block
    /// Whether the terminal cursor blinks. Default off for a steady,
    /// less-distracting cursor — matches Terminal/Ghostty's typical
    /// defaults and avoids the engine's blinking-block default.
    var terminalCursorBlink: Bool = false

    /// Whether a second Escape in quick succession is dropped, so Claude Code's
    /// rewind picker cannot open. Driven sessions block it regardless.
    var blockRewind: Bool = false

    /// Which keystrokes commit text and which insert a newline. Governs the
    /// note and annotation forms directly, and reaches the Claude session pane
    /// by being written into Claude Code's own keybindings file. The default
    /// reproduces today's behaviour, so this is inert until someone changes it.
    var textEntry: TextEntryBindings = .default

    /// Whether the Shell pane plays a sound on BEL.
    /// Default off — routine shell events (e.g.
    /// backspace at line start) should not nag the user
    /// by default.
    var shellBellAudible: Bool = false
    /// Sound played when `shellBellAudible` is on.
    /// Defaults to `.system` so users who flip the
    /// audible toggle on get something immediately
    /// audible without having to pick.
    var shellBellSound: SoundPreference = .system
    /// Whether the Shell pane briefly flashes an overlay
    /// on BEL. Default on — silent-but-noticeable feedback
    /// is the sweet spot for a secondary pane.
    var shellBellVisualFlash: Bool = true

    // Session sidebar settings
    var gitStatusStyle: GitStatusStyle = .symbolic  // Git status display style

    // Scrollback behavior settings
    var scrollToEnterScrollback: Bool = false  // Scroll-up enters scrollback view

    // Session behavior settings
    var autoClearEnabled: Bool = true  // Auto-clear when context exceeds threshold
    var autoClearThreshold: Int = 97   // Context percentage (0-100) that triggers auto-clear

    // Session notification settings
    var notifySessionIdle: Bool = false
    var notifySessionIdleMinBusy: Int = 1  // seconds
    var notifySessionIdleMinIdle: Int = 3  // seconds
    var notifySessionIdleSound: SoundPreference = .none
    var notifySessionExitedUnexpectedly: Bool = false
    var notifyHighContext: Bool = false
    var notifyHighContextThreshold: Int = 90
    var notifyAutoClearOccurred: Bool = false
    var notifyTerminalBell: Bool = false
    var notifyPermissionRequest: Bool = false

    // Sidebar width constraints
    static let sidebarWidthRange: ClosedRange<CGFloat> = 150...500

    // Font size constraints
    static let chromeFontSizeRange: ClosedRange<CGFloat> = 8...24
    static let chromeFontSizeStep: CGFloat = 2
    // The zoom window every terminal surface shares, derived from it rather
    // than restated so a pane and the settings that bound it cannot disagree.
    static let terminalFontSizeRange: ClosedRange<CGFloat> =
        TerminalFontSizeBounds.standard.range
    static let terminalFontSizeStep: CGFloat =
        TerminalFontSizeBounds.standard.step

    // Auto-clear threshold constraints. Mirrors Galactic's
    // `AutoClearPolicy.thresholdRange`, which assist-ant reads directly.
    static let autoClearThresholdRange: ClosedRange<Int> = 50...99

    // Notification constraints
    static let notifySessionIdleMinBusyRange: ClosedRange<Int> = 1...60
    static let notifySessionIdleMinIdleRange: ClosedRange<Int> = 1...60
    static let notifyHighContextThresholdRange: ClosedRange<Int> = 50...99

    // Scrollback constraints
    static let terminalScrollbackRange: ClosedRange<Int> = 500...100_000

    // Shell pane default height constraints — the same window the drag
    // enforces, derived from it rather than restated, so the setting cannot be
    // configured outside what a drag allows.
    //
    // Derived and not copied because the two are only the same numbers while
    // the window is symmetric: this one bounds the *shell* pane's share, the
    // drag bounds the pane above it.
    static let shellDefaultHeightRatioRange: ClosedRange<Double> =
        PaneSplitBounds.standard.bottomRange
    /// Stepper increment for the Settings UI. 1% nudges
    /// give fine-grained control; text field accepts any
    /// integer percent inside the range.
    static let shellDefaultHeightRatioStep: Double = 0.01

    /// Estimated memory usage for a given scrollback line count.
    /// Assumes 200-column terminal width at 16 bytes per cell (3,200 bytes/line).
    /// Always rounds up to the nearest whole MB.
    static func estimatedScrollbackMemory(lines: Int) -> String {
        let megabytes = ceil(Double(lines) * 3_200.0 / 1_000_000.0)
        return "~\(Int(megabytes)) MB"
    }

    // Restore session modal column widths
    var restoreColNameWidth: CGFloat = 250
    var restoreColPersonaWidth: CGFloat = 100
    var restoreColDirectoryWidth: CGFloat = 100
    var restoreColClosedWidth: CGFloat = 110

    // Restore session modal column width constraints (per-column minimums
    // sized to fit the header label at 11pt medium weight)
    static let restoreColNameMinWidth: CGFloat = 50
    static let restoreColPersonaMinWidth: CGFloat = 65
    static let restoreColDirectoryMinWidth: CGFloat = 75
    static let restoreColClosedMinWidth: CGFloat = 60
    static let restoreColMaxWidth: CGFloat = 500

    // New session defaults (scoped to in-app session creation)
    var newSessionDefaultDir: String = "~/"       // Default start directory for new sessions
    var newSessionLastPersona: String? = nil      // Last-used persona name

    static let `default` = AppSettings()

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sidebarPosition = container.lenient(.sidebarPosition, default: .left)
        sidebarWidth = container.lenient(.sidebarWidth, default: 220.0)
        isSidebarVisible = container.lenient(.isSidebarVisible, default: true)
        themePreference = container.lenient(.themePreference, default: .system)
        bellSound = container.lenient(.bellSound, default: bellSound)
        bellVisualFlash = container.lenient(
            .bellVisualFlash, default: bellVisualFlash)
        permissionRequestSound = container.lenient(
            .permissionRequestSound, default: SoundPreference.none)
        showUnreadIndicator = container.lenient(.showUnreadIndicator, default: true)
        showDockBadge = container.lenient(.showDockBadge, default: false)
        terminalFontFamily = container.lenient(.terminalFontFamily, default: "SF Mono")
        chromeFontSize = container.lenient(.chromeFontSize, default: 13.0)
        defaultTerminalFontSize = container.lenient(.defaultTerminalFontSize, default: 13.0)
        terminalColorThemeName = container.lenient(.terminalColorThemeName, default: "galaxy-default")
        terminalScrollbackLines = container.lenient(.terminalScrollbackLines, default: 10_000)
        // Clamped on the way in: the file is hand-editable and shared with
        // another app, and a negative or absurd value would reach a renderer
        // that would honour it.
        fileSearchContextLines = min(
            FileSearchQuery.contextLinesRange.upperBound,
            max(
                FileSearchQuery.contextLinesRange.lowerBound,
                container.lenient(.fileSearchContextLines, default: 2)
            )
        )
        terminalEngine = container.lenient(.terminalEngine, default: .swiftTerm)
        gitStatusStyle = container.lenient(.gitStatusStyle, default: .symbolic)
        autoClearEnabled = container.lenient(.autoClearEnabled, default: true)
        autoClearThreshold = container.lenient(.autoClearThreshold, default: 97)
        scrollToEnterScrollback = container.lenient(
            .scrollToEnterScrollback, default: false)
        notifySessionIdle = container.lenient(.notifySessionIdle, default: false)
        notifySessionIdleMinBusy = container.lenient(
            .notifySessionIdleMinBusy, default: 1)
        notifySessionIdleMinIdle = container.lenient(
            .notifySessionIdleMinIdle, default: 3)
        notifySessionIdleSound = container.lenient(
            .notifySessionIdleSound, default: SoundPreference.none)
        notifySessionExitedUnexpectedly = container.lenient(
            .notifySessionExitedUnexpectedly, default: false)
        notifyHighContext = container.lenient(.notifyHighContext, default: false)
        notifyHighContextThreshold = container.lenient(
            .notifyHighContextThreshold, default: 90)
        notifyAutoClearOccurred = container.lenient(
            .notifyAutoClearOccurred, default: false)
        notifyTerminalBell = container.lenient(.notifyTerminalBell, default: false)
        notifyPermissionRequest = container.lenient(
            .notifyPermissionRequest, default: false)
        restoreColNameWidth = container.lenient(.restoreColNameWidth, default: 250)
        restoreColPersonaWidth = container.lenient(
            .restoreColPersonaWidth, default: 100)
        restoreColDirectoryWidth = container.lenient(
            .restoreColDirectoryWidth, default: 100)
        restoreColClosedWidth = container.lenient(
            .restoreColClosedWidth, default: 110)
        newSessionDefaultDir = container.lenient(.newSessionDefaultDir, default: "~/")
        newSessionLastPersona = container.lenient(
            .newSessionLastPersona, default: nil)
        shellDefaultHeightRatio = container.lenient(
            .shellDefaultHeightRatio, default: 0.5)
        terminalCursorStyle = container.lenient(
            .terminalCursorStyle, default: .block)
        terminalCursorBlink = container.lenient(
            .terminalCursorBlink, default: false)
        blockRewind = container.lenient(.blockRewind, default: false)
        textEntry = container.lenient(
            .textEntry, default: TextEntryBindings.default
        ).coercingEmptyLists()
        shellBellAudible = container.lenient(.shellBellAudible, default: false)
        shellBellSound = container.lenient(.shellBellSound, default: .system)
        shellBellVisualFlash = container.lenient(
            .shellBellVisualFlash, default: true)
    }

    init() {
        // Use defaults
    }

    /// What a save writes over `existing`: its unknown keys stay, and so does
    /// any value this build can't read, until that setting changes.
    func fileData(over existing: Data?) throws -> Data {
        let encoder = JSONEncoder()
        func object(_ data: Data) throws -> [String: Any]? {
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let plain = try encoder.encode(self)
        guard let existing,
              var file = try? object(existing),
              let held = try? JSONDecoder().decode(
                  AppSettings.self, from: existing),
              let old = try object(encoder.encode(held)),
              let new = try object(plain)
        else { return plain }

        for key in Set(old.keys).union(new.keys)
        where file[key] == nil || new[key] as? NSObject != old[key] as? NSObject {
            file[key] = new[key]
        }
        return try JSONSerialization.data(withJSONObject: file)
    }
}

private extension KeyedDecodingContainer {
    /// `decodeIfPresent` throws on a value it can't read, such as a newer
    /// build's enum case, and one throw would fail the whole settings file.
    func lenient<T: Decodable>(_ key: Key, default fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }
}
