import AppKit
import Combine
import Galactic

/// Main entry point for the application.
/// Uses AppKit for the shell (menus, window management) and SwiftUI for content views.
class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: MainWindowController?
    private var mainMenu: MainMenu?
    private var cancellables = Set<AnyCancellable>()
    private var eventCoordinator: EventCoordinator?
    private var stallWatchdog: StallWatchdog?
    private var busyActivity: BusyActivity?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Give the engine somewhere to log before anything it owns can run.
        // It discards by default, and the submission trail is the one record
        // that distinguishes "sent the wrong bytes" from "sent the right bytes
        // too early" — both of which look identical from the outside.
        GalacticLog.sink = GalacticLog.Sink(
            submit: { GalaxyLog.submit($0) },
            debug: { GalaxyLog.galactic($0, $1) }
        )

        // The find bar scales with the chrome-font setting like the rest of
        // this app's chrome. Read per presentation rather than captured, so a
        // size changed while the app is running takes effect on the next bar.
        FindBarPanelController.shared.metricsProvider = {
            let scale = ChromeFontSize(
                SettingsManager.shared.settings.chromeFontSize
            )
            return FindBarView.Metrics(
                icon: scale.iconSmall,
                field: scale.caption,
                matchCount: scale.caption2
            )
        }

        // The cheat sheet's rows, supplied rather than captured. The
        // presenter invokes this once per present, so each ⌘/ reads the
        // surface it opened over — see KeystrokeSheetModel for why a
        // snapshot cannot be read live. Registered here, next to the find
        // bar's metrics provider, because both are the same shape: state
        // this app owns, handed to shared code at the moment it is needed.
        CheatSheetPresenter.shared.sectionsProvider = {
            KeystrokeSheetModel.sections()
        }

        // Which queue ⇧⌘I shows. Resolved per present rather than captured,
        // because the answer moves: the modal is about whichever session the
        // reader is looking at, and a session selected after launch is the
        // usual case rather than the exception. Nil is a real answer — with no
        // session the modal says so, instead of showing an empty queue that
        // would read as "your message went".
        AgentInboxPresenter.shared.inboxProvider = {
            SessionManager.shared.activeSession?.inbox
        }
        // Resolved from the same session as the queue above, so a row's Send
        // Now cannot reach a consumer belonging to a session the reader is not
        // looking at.
        AgentInboxPresenter.shared.consumerProvider = {
            SessionManager.shared.activeSession?.inboxConsumer
        }

        // Where this app's source reader takes its colours from. Asked per
        // document rather than read once, so a stylesheet edited while the app
        // runs shows on the next file opened. Answering nil is the ordinary
        // case and leaves the stock GitHub themes in place.
        let sourceThemes = SourceThemeLoader(
            directory: GalaxyPaths.sourceThemeDir
        )
        SourceTheme.provider = { isDark in
            sourceThemes.theme(isDark: isDark)
                ?? SourceTheme.stock(isDark: isDark)
        }

        // Disable macOS press-and-hold accent popover app-wide so held keys
        // produce normal key repeats. Without this, holding j/k in less (or
        // any pager/vim-style UI inside the shell pane) registers once and
        // then stops, while less rings BEL on the swallowed repeats. Routing
        // through SwiftTerm's interpretKeyEvents path is what exposes us to
        // the system default — Ghostty registers this same override at
        // launch for the same reason, so the workaround stays valid after
        // the eventual emulator swap. register(defaults:) writes to the
        // lowest-priority domain (no on-disk persistence), and Will-finish
        // is early enough to run before any window or text input context
        // initializes.
        //
        // The text-input keys below disable AppKit's auto-features
        // (spell-check, autocorrect, smart quotes/dashes, capitalization,
        // grammar, link/data detection) on every NSTextView field editor
        // in the app. Each of those features triggers a synchronous
        // XPC roundtrip into a system service the first time a field
        // editor with the feature enabled gets focus, and Galaxy is
        // terminal-first — none of these features are useful anywhere
        // we accept text input (find bar, session rename, marker name,
        // new-session sheet, settings fields), so we kill them globally
        // for our app. The two-step write below covers
        // the priority chain: `register` lays down a fallback for any
        // key the user hasn't customized, and `set(forKey:)` writes to
        // our app's domain so it overrides any value the user has
        // previously set in NSGlobalDomain via System Settings →
        // Keyboard. Defaults persist in
        // ~/Library/Preferences/com.kellyredding.GalaxyApp.plist; if
        // we ever revert, `defaults delete com.kellyredding.GalaxyApp
        // <key>` cleans them up.
        let textInputDefaults: [String: Any] = [
            "ApplePressAndHoldEnabled": false,
            "NSAutomaticSpellingCorrectionEnabled": false,
            "NSAutomaticTextReplacementEnabled": false,
            "NSAutomaticQuoteSubstitutionEnabled": false,
            "NSAutomaticDashSubstitutionEnabled": false,
            "NSAutomaticPeriodSubstitutionEnabled": false,
            "NSAutomaticCapitalizationEnabled": false,
            "NSContinuousSpellCheckingEnabled": false,
            "NSGrammarCheckingEnabled": false,
            "NSAutomaticLinkDetectionEnabled": false,
            "NSAutomaticDataDetectionEnabled": false,
        ]
        UserDefaults.standard.register(defaults: textInputDefaults)
        for (key, value) in textInputDefaults
        where key != "ApplePressAndHoldEnabled" {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSView.enableClickThrough()

        // Probe the file system to trigger the macOS TCC permission dialog
        // before any session tries to access the working directory. Without
        // this, the first session launch fails because claude can't access
        // files on disk — the TCC prompt appears too late and the process
        // has already exited. This call blocks until the user responds.
        requestFileAccessIfNeeded()

        // Set up the main menu
        mainMenu = MainMenu()
        NSApp.mainMenu = mainMenu?.createMainMenu()

        // Two items sharing a key equivalent leave one of them silently
        // unbound — no build error, no runtime warning, and a menu that
        // still looks right. ⌘K spent a day dead that way. This says so
        // at launch instead.
        if let menu = NSApp.mainMenu {
            MenuKeyEquivalentAudit.report(menu) {
                GalaxyLog.menuAudit($0)
            }
        }

        // Eager-init the Terminal-tab command hub so its
        // Cmd+W local monitor is installed at launch rather
        // than lazily on first SwiftUI body evaluation. The
        // monitor needs to be in place before the user can
        // possibly press Cmd+W in a focused shell pane.
        _ = ShellCloseKeyMonitor.shared

        // Resume the file index without waiting to be asked for a root.
        // Indexing used to start only when a picker or a search opened one,
        // and the file-system cursor advances only while the watcher runs —
        // so an app could run for days with neither happening. One gap ran
        // two days, and settling it meant accounting for 2.9M paths at the
        // moment someone finally typed a query.
        FileCorpusStore.shared.resumeKnownRoots()
        watchActiveFolders()

        // Create and show the main window
        mainWindowController = MainWindowController()
        mainWindowController?.showWindow(nil)
        mainWindowController?.window?.makeKeyAndOrderFront(nil)

        // Pre-warm AppKit's lazy text-input infrastructure
        // (TextKit, NSSpellChecker, NSTextInputContext, Touch
        // Bar / IME bundles) at launch so the cold-start cost
        // is paid alongside the rest of app boot rather than
        // surfacing as a stall on the user's first Cmd+F or
        // session-rename. Deferred to the next runloop tick so
        // the window paints first.
        if let window = mainWindowController?.window {
            TextInputWarmup.run(in: window)
        }

        // Observe preferences notification
        NotificationCenter.default.addObserver(
            forName: .showPreferences,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showPreferences()
        }

        // Observe new session notification
        NotificationCenter.default.addObserver(
            forName: .showNewSession,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showNewSession()
        }

        // Observe new marker notification
        NotificationCenter.default.addObserver(
            forName: .showNewMarker,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showNewMarker()
        }

        // Observe restore session notification
        NotificationCenter.default.addObserver(
            forName: .showRestoreSession,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showRestoreSession()
        }

        // Observe window focus changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: nil
        )
        // App reactivation (returning from another app) — re-derive focus
        // from the real key window in case no per-window key notification
        // fires on the way back in.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )

        // Observe theme preference changes — apply via window.appearance
        // so SwiftUI's colorScheme updates without recreating the view tree
        SettingsManager.shared.$settings
            .map(\.themePreference)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] theme in
                self?.mainWindowController?.applyTheme(theme)
            }
            .store(in: &cancellables)

        let busy = BusyActivity(log: { GalaxyLog.stall($0) })
        busyActivity = busy
        watchBusySessions(busy)

        let folder = StallWatchdog.folder
        let watchdog = StallWatchdog(
            folder: folder,
            log: { GalaxyLog.stall($0) },
            capturer: StallWatchdog.sampler(pid: ProcessInfo.processInfo.processIdentifier),
            freeBytes: { StallWatchdog.freeBytes(near: folder) },
            appState: { [weak self] in
                MainActor.assumeIsolated {
                    let window = self?.mainWindowController?.window
                    let visible = window?.occlusionState.contains(.visible) ?? false
                    return "app active=\(NSApp.isActive ? "yes" : "no"), "
                        + "window visible=\(visible ? "yes" : "no")"
                }
            },
            busyState: { busy.status }
        )
        watchdog.start()
        stallWatchdog = watchdog

        // Start the event system (socket listener + enrichment pipeline)
        let coordinator = EventCoordinator(sessionManager: SessionManager.shared, busyActivity: busy)
        eventCoordinator = coordinator
        coordinator.start()
        watchdog.setSocketProbe { [weak coordinator] answer in
            guard let coordinator else { return answer() }
            coordinator.probeSocketQueue(answer)
        }

        // Wire session close → event coordinator cache cleanup
        SessionManager.shared.onSessionClosed = { [weak self] sessionId in
            self?.eventCoordinator?.sessionClosed(sessionId)
        }

        // Initialize notification service
        // (sets UNUserNotificationCenter delegate)
        _ = NotificationService.shared

        // Observe show-main-window notification (from notification clicks)
        NotificationCenter.default.addObserver(
            forName: .showMainWindow,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.mainWindowController?.showWindow(nil)
        }

        // Request notification authorization if any notification feature
        // is enabled (dock badge or session notifications)
        let appSettings = SettingsManager.shared.settings
        if appSettings.showDockBadge
            || appSettings.notifySessionIdle
            || appSettings.notifySessionExitedUnexpectedly
            || appSettings.notifyHighContext
            || appSettings.notifyAutoClearOccurred
        {
            Task {
                await SettingsManager.shared
                    .requestNotificationAuthorization()
            }
        }

        // Badge starts at nil (no sessions have unread state on fresh launch)
        NSApp.dockTile.badgeLabel = nil

        GalaxyLog.app("Application launched")
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        let sm = SessionManager.shared
        // Every set of every session, closed ones included: a closed session
        // keeps its sets, and their notes, until the app quits.
        let notes = MainActor.assumeIsolated {
            GalaxyFilesModel.shared.pendingNoteTally
        }
        let filesReason = FileConfirmations.quitReason(
            count: notes.notes, fileCount: notes.files
        )

        sm.quitWarnings { warnings in
            guard !warnings.isEmpty || filesReason != nil else {
                sender.reply(
                    toApplicationShouldTerminate: true
                )
                return
            }

            let message = warnings.isEmpty
                ? "Quit and discard unsent notes?"
                : "Quit with active sessions?"
            var lines = warnings.map {
                session, reason in
                let reasonText: String
                switch reason {
                case .unsavedScrollback:
                    reasonText =
                        "has unsaved scrollback notes"
                case .undeliveredInbox(let count):
                    reasonText =
                        "\(count) message(s) waiting to send"
                case .inTurn:
                    reasonText =
                        "Claude is responding"
                case .liveAgents(let agents):
                    reasonText = agents.quitLine
                }
                return "• \(session.displayName): "
                    + reasonText
            }
            if let filesReason { lines.append("• " + filesReason) }
            let details = lines.joined(separator: "\n")

            guard let window =
                NSApp.keyWindow ?? NSApp.mainWindow
            else {
                sender.reply(
                    toApplicationShouldTerminate: true
                )
                return
            }

            SheetAlert.confirm(
                in: window,
                message: message,
                detail: details,
                confirm: "Quit",
                onConfirm: {
                    sender.reply(
                        toApplicationShouldTerminate:
                            true
                    )
                },
                onCancel: {
                    sender.reply(
                        toApplicationShouldTerminate:
                            false
                    )
                }
            )
        }

        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        GalaxyLog.app("Application will terminate")
        NSApp.dockTile.badgeLabel = nil
        // Every debounced store, or the ones left out lose up to their cap.
        // Adding a store means adding it here too — the omission is silent,
        // and the third of these was written with a doc comment saying it was
        // called from this method while nothing called it at all.
        SessionPersistence.shared.flushSync()
        WindowStatePersistence.shared.flushSync()
        ViewedFilesPersistence.shared.flushSync()
        FilesStatePersistence.shared.flushSync()
        eventCoordinator?.stop()
        busyActivity?.terminate()
        stallWatchdog?.stop()
        GalaxyLog.flush()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep app running even when window is closed
        // User must explicitly quit with ⌘Q
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Show the main window when clicking dock icon
        if !flag {
            mainWindowController?.showWindow(nil)
        }
        return true
    }

    // MARK: - URL Handling

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            handleGalaxyURL(url)
        }

        // Bring app to front when receiving URL
        NSApp.activate(ignoringOtherApps: true)

        // Show window if hidden
        mainWindowController?.showWindow(nil)
    }

    private func handleGalaxyURL(_ url: URL) {
        guard url.scheme == "galaxy" else { return }

        GalaxyLog.url("received \(url.absoluteString)")

        switch url.host {
        case "new-session":
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let pathItem = components.queryItems?.first(where: { $0.name == "path" }),
                  let path = pathItem.value else {
                GalaxyLog.url("new-session link has no path; ignored")
                return
            }

            // Parse optional persona parameters
            let persona = components.queryItems?.first(where: { $0.name == "persona" })?.value
            let vibe = components.queryItems?.first(where: { $0.name == "vibe" })?.value == "true"
            let resume = components.queryItems?.first(where: { $0.name == "resume" })?.value

            GalaxyLog.url(
                "creating a session in \(path) (persona: \(persona ?? "none"), vibe: \(vibe), resume: \(resume ?? "none"))")

            SessionManager.shared.createSession(
                workingDirectory: path,
                personaName: persona,
                isVibe: vibe,
                resumeSessionId: resume
            )
        case SessionLink.host:
            openLinkedSession(url)
        default:
            GalaxyLog.url("unknown galaxy link action \(url.host ?? "none"); ignored")
        }
    }

    /// Selects the session, as clicking its sidebar row does. A link to a
    /// dismissed or unknown session only logs: restoring one stays a choice
    /// made in Galaxy, never a side effect of following a link.
    private func openLinkedSession(_ url: URL) {
        let manager = SessionManager.shared
        switch SessionLink.target(of: url) {
        case .invalid(let reason):
            GalaxyLog.url("session link ignored: \(reason)")
        case .session(let id):
            if manager.sessions.contains(where: { $0.id == id }) {
                manager.switchTo(sessionId: id)
                GalaxyLog.url("session link opened \(id.uuidString)")
            } else if manager.closedSessions.contains(where: { $0.session.id == id }) {
                GalaxyLog.url("session link ignored: \(id.uuidString) is dismissed")
            } else {
                GalaxyLog.url("session link ignored: no session \(id.uuidString)")
            }
        }
    }

    // MARK: - Window Focus

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        refreshWindowFocused()
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        refreshWindowFocused()
    }

    @objc private func appDidBecomeActive(_ notification: Notification) {
        refreshWindowFocused()
    }

    /// Re-derive window focus from the actual key-window state instead of
    /// trusting per-window become/resign notifications. Those are registered
    /// for every window (object: nil), and their delivery order on a key
    /// transfer between two of the app's own windows (a sheet, Preferences)
    /// is not guaranteed — a blind toggle can land on false while a window is
    /// still key, stranding the unread-dot clear gate (which requires
    /// isWindowFocused). Asking the main window whether it is key is always
    /// correct regardless of notification order.
    private func refreshWindowFocused() {
        let mainWindow = mainWindowController?.window
        SessionManager.shared.isWindowFocused =
            mainWindow?.isKeyWindow ?? false
    }

    // MARK: - Busy Activity

    /// Recounts the sessions in a turn whenever one starts or ends, or the
    /// sidebar's sessions change.
    private func watchBusySessions(_ busy: BusyActivity) {
        let manager = SessionManager.shared
        manager.$sidebarItems
            .map { items in
                Publishers.MergeMany(items.compactMap { $0.session?.$isInTurn.map { _ in () } })
                    .prepend(())
            }
            .switchToLatest()
            // @Published sends before the value is stored, so count after.
            .receive(on: DispatchQueue.main)
            .sink { [weak manager] in
                guard let manager else { return }
                busy.update(busySessions: manager.sessions.filter(\.isInTurn).count)
            }
            .store(in: &cancellables)
    }

    // MARK: - Active Folders

    /// Tells the file index where the running sessions work whenever a session
    /// opens, closes, starts, stops or changes folder.
    private func watchActiveFolders() {
        let manager = SessionManager.shared
        let feed = ActiveFolders { FileCorpusStore.shared.setActiveFolders($0) }
        manager.$sidebarItems
            .map { items in
                Publishers.MergeMany(
                    items.compactMap { item in
                        item.session.map { session in
                            session.$isRunning.map { _ in () }
                                .merge(with: session.$ledgerCwd.map { _ in () })
                        }
                    }
                )
                .prepend(())
            }
            .switchToLatest()
            // @Published sends before the value is stored, so read after.
            .receive(on: DispatchQueue.main)
            .sink { [weak manager] in
                guard let manager else { return }
                feed.update(
                    manager.sessions.map {
                        ActiveFolders.Session(
                            isRunning: $0.isRunning, cwd: $0.ledgerCwd,
                            workingDirectory: $0.workingDirectory)
                    })
            }
            .store(in: &cancellables)
    }

    // MARK: - File Access

    /// Trigger macOS TCC permission dialogs on first launch before any
    /// session starts.
    ///
    /// macOS requires explicit user consent before an app (or its child
    /// processes) can access certain file system resources. The TCC prompt
    /// is triggered by the first actual access, but if that access comes
    /// from a spawned child process (like claude), the process may exit
    /// before the user can respond to the dialog.
    ///
    /// This method probes file system paths at launch to surface any
    /// permission dialogs early. Specifically:
    /// - Network volume mountpoints in the home directory (e.g., OrbStack
    ///   NFS mounts) trigger the "access files on a network volume" dialog.
    /// - The home directory itself is probed for general file access.
    private func requestFileAccessIfNeeded() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        // Probe the home directory for general file access
        _ = try? fm.contentsOfDirectory(atPath: home.path)

        // Find and probe network volume mountpoints in the home directory.
        // This triggers the kTCCServiceSystemPolicyNetworkVolumes dialog
        // (e.g., "Galaxy.app would like to access files on a network
        // volume") before any child process hits the gate.
        let keys: Set<URLResourceKey> = [.isVolumeKey, .volumeIsLocalKey]
        if let entries = try? fm.contentsOfDirectory(
            at: home,
            includingPropertiesForKeys: Array(keys)
        ) {
            for entry in entries {
                guard let values = try? entry.resourceValues(forKeys: keys),
                      values.isVolume == true,
                      values.volumeIsLocal == false else { continue }

                _ = try? fm.contentsOfDirectory(atPath: entry.path)
            }
        }
    }

    // MARK: - Preferences

    private func showPreferences() {
        PreferencesWindowController.showPreferences()
    }

    // MARK: - New Session

    private func showNewSession() {
        guard let window = mainWindowController?.window else { return }
        NewSessionSheetController.present(on: window)
    }

    // MARK: - New Marker

    private func showNewMarker() {
        guard let window = mainWindowController?.window else { return }
        NewMarkerSheetController.present(on: window)
    }

    // MARK: - Restore Session

    private func showRestoreSession() {
        guard let window = mainWindowController?.window else { return }
        RestoreSessionSheetController.present(on: window)
    }
}
