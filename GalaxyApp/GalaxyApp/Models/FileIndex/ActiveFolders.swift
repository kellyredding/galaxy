import Foundation

/// The folders Galaxy's running sessions work in, for the file index to recheck
/// on a slow tick. Each change sends the whole list, which replaces the last.
final class ActiveFolders {
    /// A session as far as its folder goes.
    struct Session: Equatable {
        let isRunning: Bool
        let folder: String?

        /// Where the agent last was, else where the session was created.
        init(isRunning: Bool, cwd: String?, workingDirectory: String) {
            self.isRunning = isRunning
            let folder = cwd.flatMap { $0.isEmpty ? nil : $0 } ?? workingDirectory
            self.folder = folder.hasPrefix("/") ? folder : nil
        }
    }

    private let index: ([String]) -> Void
    private(set) var folders: [String] = []

    init(index: @escaping ([String]) -> Void) {
        self.index = index
    }

    static func folders(of sessions: [Session]) -> [String] {
        Set(sessions.filter(\.isRunning).compactMap(\.folder)).sorted()
    }

    func update(_ sessions: [Session]) {
        let next = Self.folders(of: sessions)
        guard next != folders else { return }
        folders = next
        index(next)
    }
}
