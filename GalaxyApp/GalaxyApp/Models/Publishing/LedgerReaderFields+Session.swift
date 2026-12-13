import Foundation

extension LedgerReaderFields {
    init(_ session: Session) {
        self.init(
            ledgerSessionId: session.ledgerSessionId,
            suggestedName: session.ledgerSuggestedName,
            suggestedNameData: session.ledgerSuggestedNameData,
            cwd: session.ledgerCwd,
            projectDir: session.ledgerProjectDir,
            gitBranch: session.ledgerGitBranch,
            modelDisplayName: session.ledgerModelDisplayName,
            claudeVersion: session.ledgerClaudeVersion,
            startedAt: session.ledgerStartedAt,
            contextPercentage: session.ledgerContextPercentage,
            tokensUsed: session.ledgerTokensUsed,
            tokensMax: session.ledgerTokensMax,
            costUsd: session.ledgerCostUsd,
            linesAdded: session.ledgerLinesAdded,
            linesRemoved: session.ledgerLinesRemoved
        )
    }
}
