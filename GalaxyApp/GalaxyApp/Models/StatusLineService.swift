import Foundation
import Combine
import Galactic

/// Service that fetches git status for sessions on demand.
/// Triggered by EventCoordinator after enrichment completes — no polling timer.
class StatusLineService: ObservableObject {
    static let shared = StatusLineService()

    // Published status info keyed by session ID
    @Published var statusInfo: [UUID: SessionStatusInfo] = [:]

    /// Results publish at most this often. The longest window a burst of
    /// session events folds into, while a branch or dirty marker still
    /// follows within half a second.
    private static let publishInterval: TimeInterval = 0.5

    // Pause publishing during drag operations and while the window is hidden
    private lazy var coalescer = StatusInfoCoalescer<SessionStatusInfo>(
        interval: Self.publishInterval,
        schedule: { delay, block in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
        },
        publish: { [weak self] in self?.statusInfo = $0 }
    )

    private var isWindowHidden = false

    struct SessionStatusInfo: Equatable {
        let gitBranch: String?
        let isDirty: Bool
        let hasStaged: Bool
        let hasStashed: Bool
        let aheadCount: Int
        let behindCount: Int
    }

    private init() {}

    /// Refresh git status for all sessions. Called by ExpandedSessionSidebar
    /// on appear and session count changes.
    func refreshSessions(_ sessions: [Session]) {
        guard !isWindowHidden else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var newStatusInfo: [UUID: SessionStatusInfo] = [:]

            for session in sessions {
                let info = self?.fetchGitStatus(for: session.ledgerCwd ?? session.workingDirectory)
                newStatusInfo[session.id] = info
            }

            DispatchQueue.main.async {
                self?.coalescer.replaceAll(newStatusInfo)
            }
        }
    }

    /// Refresh git status for a single session. Called by
    /// EventCoordinator after enrichment completes — only the
    /// session that matched the event gets refreshed.
    func refreshSession(_ session: Session) {
        guard !isWindowHidden else { return }
        let sessionId = session.id
        let directory = session.ledgerCwd ?? session.workingDirectory

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let info = self?.fetchGitStatus(for: directory)

            DispatchQueue.main.async {
                self?.coalescer.update(sessionId, info)
            }
        }
    }

    /// Pause publishing updates during drag operations for performance
    func pauseUpdates() {
        coalescer.pause()
    }

    /// Resume publishing updates after drag operations complete. Does
    /// nothing while the window is hidden: a drag's end must not undo that
    /// pause.
    func resumeUpdates() {
        guard !isWindowHidden else { return }
        coalescer.resume()
    }

    /// A fully occluded window shows nothing, so its status lines stop
    /// refreshing; the first visible moment brings every session up to date.
    func windowVisibilityChanged(isVisible: Bool, sessions: [Session]) {
        guard isVisible == isWindowHidden else { return }
        isWindowHidden = !isVisible
        if isVisible {
            coalescer.resume()
            refreshSessions(sessions)
        } else {
            coalescer.pause()
        }
    }

    private func fetchGitStatus(for directory: String) -> SessionStatusInfo {
        // Get branch name
        let branch = runGitCommand(["rev-parse", "--abbrev-ref", "HEAD"], in: directory)

        // Get porcelain status for dirty/staged detection
        let porcelainStatus = runGitCommand(["status", "--porcelain"], in: directory)
        let statusLines = porcelainStatus?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? []

        var isDirty = false
        var hasStaged = false

        for line in statusLines {
            if line.count >= 2 {
                let index = line.index(line.startIndex, offsetBy: 0)
                let workTree = line.index(line.startIndex, offsetBy: 1)
                let indexStatus = line[index]
                let workTreeStatus = line[workTree]

                // Staged changes (index has status)
                if indexStatus != " " && indexStatus != "?" {
                    hasStaged = true
                }

                // Unstaged changes (work tree has status)
                if workTreeStatus != " " && workTreeStatus != "?" {
                    isDirty = true
                }

                // Untracked files count as dirty
                if indexStatus == "?" {
                    isDirty = true
                }
            }
        }

        // Check for stashed changes (matches statusline: git rev-parse --verify refs/stash)
        let hasStashed = runGitCommand(["rev-parse", "--verify", "refs/stash"], in: directory) != nil

        // Get ahead/behind counts
        var aheadCount = 0
        var behindCount = 0

        if let revList = runGitCommand(["rev-list", "--left-right", "--count", "@{upstream}...HEAD"], in: directory) {
            let counts = revList.components(separatedBy: CharacterSet.whitespacesAndNewlines).compactMap { Int($0) }
            if counts.count == 2 {
                behindCount = counts[0]
                aheadCount = counts[1]
            }
        }

        return SessionStatusInfo(
            gitBranch: branch?.trimmingCharacters(in: .whitespacesAndNewlines),
            isDirty: isDirty,
            hasStaged: hasStaged,
            hasStashed: hasStashed,
            aheadCount: aheadCount,
            behindCount: behindCount
        )
    }

    private func runGitCommand(_ args: [String], in directory: String) -> String? {
        // Bounded so a slow or locked repo can't block statusline
        // rendering indefinitely. A non-zero exit (e.g. not a git repo)
        // or timeout throws and falls through to nil, matching the
        // previous behavior.
        //
        // --no-optional-locks makes status/rev-parse/rev-list skip the
        // opportunistic index.lock they take to refresh the stat cache.
        // These queries fire while an agent may be mid-write (commit,
        // rebase, reset); without the flag they race for index.lock and
        // fail with "another git process is running", and a query killed
        // by the timeout could strand a stale lock.
        guard let data = try? ProcessRunner.runSync(
            executableURL: URL(fileURLWithPath: GitLocator.gitPath),
            arguments: ["--no-optional-locks"] + args,
            currentDirectory: URL(fileURLWithPath: directory),
            timeout: 5
        ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
