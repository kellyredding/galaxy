import Foundation

/// Centralized logging for the Galaxy event system.
///
/// Writes to ~/.claude/galaxy/galaxy.log — a file we can always read
/// regardless of how the app was launched. macOS unified logging
/// (os.Logger, NSLog) does not persist logs from ad-hoc signed builds
/// unless explicitly configured, so file-based logging is the only
/// reliable option for non-Xcode workflows.
///
/// All writes run on a private serial queue that owns a persistent
/// file handle, so logging never blocks the caller (notably the main
/// thread, which routes socket events) and the file is opened once
/// rather than per line. The log rotates past `maxBytes`, keeping
/// `keepRotated` older segments (galaxy.log.1 … galaxy.log.N) — recent
/// history may therefore span the active file and galaxy.log.1.
///
/// View live:  tail -f ~/.claude/galaxy/galaxy.log
/// Search:    grep "Galaxy/socket" ~/.claude/galaxy/galaxy.log
enum GalaxyLog {
    private static let logPath = NSHomeDirectory() + "/.claude/galaxy/galaxy.log"
    /// Dated, because one file spans days before it rotates, and a bare time
    /// of day reads lines from different days as simultaneous.
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// Serial queue that owns all file state below. Every write runs
    /// here — off the caller's thread — so the (non-thread-safe)
    /// `DateFormatter` and `FileHandle` are only ever touched serially.
    private static let queue = DispatchQueue(label: "galaxy.log")
    private static var handle: FileHandle? // queue-only
    private static var bytesWritten = 0 // queue-only

    /// Rotate once the active log passes this size; keep this many
    /// older segments.
    private static let maxBytes = 10 * 1024 * 1024
    private static let keepRotated = 3

    // MARK: - Public API

    static func socket(_ message: String) {
        write("[Galaxy/socket] \(message)")
    }

    static func events(_ message: String) {
        write("[Galaxy/events] \(message)")
    }

    static func enrichment(_ message: String) {
        write("[Galaxy/enrichment] \(message)")
    }

    static func circuit(_ message: String) {
        write("[Galaxy/circuit] \(message)")
    }

    /// `galaxy://` links: what arrived and what Galaxy did with it.
    static func url(_ message: String) {
        write("[Galaxy/url] \(message)")
    }

    /// Automated prompt submission — text Galaxy composed and sent itself.
    ///
    /// A standing channel rather than a `dbg` tag because this path is
    /// invisible from the outside: the bytes either land or vanish, with no
    /// echo and no error to distinguish the two. What it records is the only
    /// evidence that a submission happened at all, so it outlives any one
    /// investigation — which is precisely what `dbg` is not for.
    static func submit(_ message: String) {
        write("[Galaxy/submit] \(message)")
    }

    /// App launch, termination and the main window.
    static func app(_ message: String) {
        write("[Galaxy/app] \(message)")
    }

    /// Session processes: start, resume, stop, close and restore.
    static func session(_ message: String) {
        write("[Galaxy/session] \(message)")
    }

    /// Loading, migrating and saving settings.json, and what the settings
    /// turn on: notifications and sounds.
    static func settings(_ message: String) {
        write("[Galaxy/settings] \(message)")
    }

    /// Syncing Galaxy's keystrokes into Claude Code's keybindings file.
    static func keybindings(_ message: String) {
        write("[Galaxy/keybindings] \(message)")
    }

    /// `MenuKeyEquivalentAudit`'s findings at launch: a key equivalent two
    /// menu items claim. Silence means none.
    static func menuAudit(_ message: String) {
        write("[Galaxy/menu-audit] \(message)")
    }

    /// A periodic digest of each running session's turn state.
    static func heartbeat(_ message: String) {
        write("[Galaxy/heartbeat] \(message)")
    }

    /// The first event from each claude session Galaxy doesn't host.
    static func route(_ message: String) {
        write("[Galaxy/route] \(message)")
    }

    /// Timeline reads and writes.
    static func timeline(_ message: String) {
        write("[Galaxy/timeline] \(message)")
    }

    /// The Artifacts tab: loading, opening and saving artifacts.
    static func artifacts(_ message: String) {
        write("[Galaxy/artifacts] \(message)")
    }

    /// The Ledger tab's fetches.
    static func ledger(_ message: String) {
        write("[Galaxy/ledger] \(message)")
    }

    /// `StallWatchdog`: the main thread or the socket queue blocked past a
    /// second, or the whole process paused, and the sample each was given;
    /// its periodic priority line; and `BusyActivity` beginning and ending.
    static func stall(_ message: String) {
        write("[Galaxy/stall] \(message)")
    }

    /// Each agent request's wait to reach the main thread and to be answered.
    static func request(_ message: String) {
        write("[Galaxy/request] \(message)")
    }

    /// Galactic's own diagnostics, under the tag it gives them.
    static func galactic(_ tag: String, _ message: String) {
        write("[Galaxy/galactic/\(tag)] \(message)")
    }

    /// Diagnostic logging for one investigation. `make check` refuses a
    /// committed call (scripts/lint-log.sh): a finding worth keeping becomes
    /// a named channel above.
    ///
    /// By tag:     grep "Galaxy/dbg/resume" ~/.claude/galaxy/galaxy.log
    static func dbg(_ tag: String, _ message: String) {
        write("[Galaxy/dbg/\(tag)] \(message)")
    }

    /// Flush pending writes to disk. Call from applicationWillTerminate
    /// so a clean shutdown does not drop the last few async lines.
    static func flush() {
        queue.sync {
            try? handle?.synchronize()
        }
    }

    // MARK: - Writing

    private static func write(_ message: String) {
        // Capture the timestamp on the caller's thread so log order
        // reflects call time, then hand the line to the serial queue
        // for the actual file I/O.
        let now = Date()
        queue.async {
            appendOnQueue(now: now, message: message)
        }
    }

    /// Append one line. MUST run on `queue`.
    private static func appendOnQueue(now: Date, message: String) {
        let line = "[\(dateFormatter.string(from: now))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        guard let fh = openedHandle() else { return }

        do {
            try fh.write(contentsOf: data)
        } catch {
            // The handle went stale (file moved/deleted out from under
            // us). Drop it and retry once with a fresh handle.
            handle = nil
            guard let retry = openedHandle() else { return }
            try? retry.write(contentsOf: data)
        }

        bytesWritten += data.count
        if bytesWritten >= maxBytes { rotate() }
    }

    /// The active handle, opened (and the file created) once. MUST run on
    /// `queue`.
    private static func openedHandle() -> FileHandle? {
        if let handle { return handle }

        let dir = (logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true
        )

        // Append mode, so the old and new app writing during a restart
        // cannot write over each other's lines.
        let fd = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        bytesWritten = Int((try? fh.seekToEnd()) ?? 0)
        handle = fh
        return fh
    }

    /// Close the active log, shift galaxy.log.(N-1) → .N, move the
    /// active file to galaxy.log.1, and reopen a fresh log. MUST run
    /// on `queue`.
    private static func rotate() {
        let fm = FileManager.default
        try? handle?.close()
        handle = nil

        // Drop the oldest, shift the rest up by one, then archive the
        // active file as .1.
        try? fm.removeItem(atPath: "\(logPath).\(keepRotated)")
        var i = keepRotated - 1
        while i >= 1 {
            let src = "\(logPath).\(i)"
            if fm.fileExists(atPath: src) {
                try? fm.moveItem(atPath: src, toPath: "\(logPath).\(i + 1)")
            }
            i -= 1
        }
        try? fm.moveItem(atPath: logPath, toPath: "\(logPath).1")

        bytesWritten = 0
        _ = openedHandle() // reopen a fresh galaxy.log
    }
}
