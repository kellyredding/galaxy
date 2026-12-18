import Foundation

// MARK: - Persistence Manager

/// Manages debounced persistence of session state to disk.
/// All public methods must be called on the main thread.
final class SessionPersistence {
    static let shared = SessionPersistence()

    /// Trailing debounce: write after 1s of no changes.
    private static let trailingDebounce: TimeInterval = 1.0

    /// Max delay cap: force write after 3s of sustained changes.
    private static let maxDelayCap: TimeInterval = 3.0

    private let fileURL: URL
    private var isDirty = false
    private var trailingTimer: Timer?
    private var maxCapTimer: Timer?

    private init() {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let galaxyDir = appSupport.appendingPathComponent(
            "Galaxy",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(
            at: galaxyDir,
            withIntermediateDirectories: true
        )
        self.fileURL = galaxyDir.appendingPathComponent("sessions.json")
    }

    // MARK: - Public API

    /// Mark session state as dirty. Starts/resets the debounce
    /// timers. Called from any code that mutates persisted state.
    func markDirty() {
        isDirty = true

        // Reset trailing timer (1s after last change)
        trailingTimer?.invalidate()
        trailingTimer = Timer.scheduledTimer(
            withTimeInterval: Self.trailingDebounce,
            repeats: false
        ) { [weak self] _ in
            self?.flush()
        }

        // Start max cap timer if not already running (3s ceiling)
        if maxCapTimer == nil {
            maxCapTimer = Timer.scheduledTimer(
                withTimeInterval: Self.maxDelayCap,
                repeats: false
            ) { [weak self] _ in
                self?.flush()
            }
        }
    }

    /// Flush pending state to disk asynchronously.
    /// Snapshots on main thread, writes on background queue.
    func flush() {
        guard isDirty else { return }
        isDirty = false
        cancelTimers()

        let state = captureState()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.writeToDisk(state)
        }
    }

    /// Flush synchronously — blocks until write completes.
    /// Used in applicationWillTerminate for clean quit.
    func flushSync() {
        guard isDirty else { return }
        isDirty = false
        cancelTimers()

        let state = captureState()
        writeToDisk(state)
    }

    /// Load persisted state from disk. Returns nil on first
    /// launch, missing file, or corrupt data.
    ///
    /// A decode failure costs everything — every session and every marker —
    /// because there is one file and one decode. Nil then reads to the caller
    /// as "first launch", the sidebar comes up empty, and the next write
    /// replaces the file that could have been read by hand. So an unreadable
    /// file is moved aside rather than left in place to be overwritten: the
    /// launch is no better, but the loss stops being permanent.
    func load() -> PersistedSidebarState? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                PersistedSidebarState.self,
                from: data
            )
        } catch {
            GalaxyLog.events(
                "Failed to load persisted sessions: \(error)"
            )
            quarantineUnreadableFile()
            return nil
        }
    }

    /// Move an unreadable state file out of the way, keeping its contents.
    ///
    /// Best-effort by design: if this cannot rename the file, the launch
    /// proceeds exactly as it did before, which is the behaviour being
    /// improved on rather than one being relied upon.
    private func quarantineUnreadableFile() {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let saved = fileURL.deletingLastPathComponent()
            .appendingPathComponent(
                "\(fileURL.lastPathComponent).corrupt-\(stamp)"
            )
        do {
            try FileManager.default.moveItem(at: fileURL, to: saved)
            GalaxyLog.events(
                "Kept the unreadable session file at \(saved.lastPathComponent)"
            )
        } catch {
            GalaxyLog.events(
                "Could not set aside the unreadable session file: \(error)"
            )
        }
    }

    // MARK: - Private

    private func cancelTimers() {
        trailingTimer?.invalidate()
        trailingTimer = nil
        maxCapTimer?.invalidate()
        maxCapTimer = nil
    }

    /// Snapshot current session state on the main thread.
    /// Walks sidebarItems so sessions and markers are persisted in
    /// their interleaved sidebar order.
    private func captureState() -> PersistedSidebarState {
        let manager = SessionManager.shared
        let items: [PersistedSidebarItem] = manager.sidebarItems.map { item in
            switch item {
            case .session(let s):
                return .session(s.toPersistedState())
            case .marker(let m):
                return .marker(m.toPersistedState())
            }
        }
        return PersistedSidebarState(
            version: 3,
            activeSessionId: manager.activeSessionId,
            sidebarItems: items,
            closedSessions: manager.closedSessions
        )
    }

    /// Write state to disk atomically (temp file + rename).
    private func writeToDisk(_ state: PersistedSidebarState) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(state)
            try data.write(to: fileURL, options: .atomic)
            let markerCount = state.sidebarItems.filter {
                if case .marker = $0 { return true }
                return false
            }.count
            GalaxyLog.events(
                "Session state persisted"
                + " (\(state.sessions.count) session(s)"
                + ", \(markerCount) marker(s)"
                + ", \(state.closedSessions.count) closed)"
            )
        } catch {
            GalaxyLog.events(
                "Failed to persist session state: \(error)"
            )
        }
    }
}
