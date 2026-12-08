/// What to do with a file Galaxy won't show itself.
enum ExternalOpen: Equatable {
    case open(String)
    /// Opening it anyway gets macOS's own "no application set to open" dialog.
    case noApp(String)
    case missing

    /// Only the first of `paths` that exists counts: the others are copies of
    /// it, and what can't open one can't open another.
    static func decide(
        paths: [String], exists: (String) -> Bool, hasApp: (String) -> Bool
    ) -> ExternalOpen {
        guard let path = paths.first(where: exists) else { return .missing }
        return hasApp(path) ? .open(path) : .noApp(path)
    }
}
