import Foundation

/// Whether a send may show its turn before Claude Code's prompt hook does.
/// Nothing waits for that hook, and a busy Mac has held it back over a minute.
enum TranscriptTurn {
    static func mayOpen(
        text: String, transcriptConfirmed: Bool, running: Bool, inTurn: Bool,
        endsWhenTyped: Int, endsNow: Int
    ) -> Bool {
        // Some commands start no turn, so nothing would end one shown for them.
        !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
            && transcriptConfirmed && running && !inTurn && endsNow == endsWhenTyped
    }
}
