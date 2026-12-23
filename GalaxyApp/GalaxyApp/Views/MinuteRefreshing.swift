import SwiftUI

/// Hands its content the time, refreshed as each minute turns, on screen only:
/// every session's list stays mounted while hidden.
struct MinuteRefreshing<Content: View>: View {
    let isOnScreen: Bool
    var sleep: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    @ViewBuilder let content: (Date) -> Content

    @State private var now = Date()

    var body: some View {
        content(now)
            .task(id: isOnScreen) {
                guard isOnScreen else { return }
                while !Task.isCancelled {
                    now = Date()
                    do {
                        try await sleep(secondsToNextMinute(after: now))
                    } catch {
                        return
                    }
                }
            }
    }
}

func secondsToNextMinute(after date: Date) -> TimeInterval {
    60 - date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60)
}
