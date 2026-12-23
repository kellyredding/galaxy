import Combine

// Stands in for the app's Session: just what the status dot reads.
final class Session: ObservableObject {
    @Published var isInTurn = false
    @Published var hasExited = false
}
