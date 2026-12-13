import Foundation

/// The enrichment fields that the Ledger tab and the stopped-session panel
/// draw or act on. `ledgerUpdatedAt`, the identifier and pid lists, the raw
/// model id and the Claude session id are absent on purpose: no reader draws
/// them.
struct LedgerReaderFields: Equatable {
    var ledgerSessionId: Int64?
    var suggestedName: String?
    var suggestedNameData: String?
    var cwd: String?
    var projectDir: String?
    var gitBranch: String?
    var modelDisplayName: String?
    var claudeVersion: String?
    var startedAt: String?
    var contextPercentage: Double?
    var tokensUsed: Int?
    var tokensMax: Int?
    var costUsd: Double?
    var linesAdded: Int?
    var linesRemoved: Int?
}

enum LedgerVersionBump {
    /// The Ledger tab's files, turn events and identifier detail come from
    /// ledger queries, not from the enrichment fields, and are re-read only
    /// when the version moves. That tab exists only for the active session,
    /// so an enrichment for it always bumps; for any other session the
    /// tab's caches are already empty and only a changed field matters.
    static func isNeeded(
        before: LedgerReaderFields,
        after: LedgerReaderFields,
        sessionIsActive: Bool
    ) -> Bool {
        sessionIsActive || before != after
    }
}
