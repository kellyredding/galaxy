import Foundation

/// A session as `status`, `list` and `whoami` report it.
enum DrivenSessionReport {
    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    static func live(_ facts: LiveSessionFacts, now: Date) -> [String: Any] {
        var report = common(
            id: facts.id,
            name: facts.name,
            driven: facts.driven,
            directory: facts.directory,
            persona: facts.persona,
            ledgerSessionId: facts.ledgerSessionId,
            claudeSessionId: facts.claudeSessionId,
            contextPercentage: facts.contextPercentage
        )
        report["running"] = facts.running
        report["in_turn"] = facts.inTurn
        report["running_agents"] = facts.runningAgents
        report.merge(
            WaitingAgentsReport.fields(count: facts.waitingAgents, tasks: facts.waitingOn, now: now)
        ) { _, waiting in waiting }
        report["inbox_depth"] = facts.inboxDepth
        report["dismissed"] = false
        return report
    }

    static func dismissed(_ facts: DismissedSessionFacts, now: Date) -> [String: Any] {
        let name = (facts.givenName?.isEmpty == false ? facts.givenName : nil)
            ?? facts.suggestedName ?? facts.sessionRef
        var report = common(
            id: facts.id,
            name: name,
            driven: facts.driven,
            directory: facts.directory,
            persona: facts.persona,
            ledgerSessionId: facts.ledgerSessionId,
            claudeSessionId: facts.claudeSessionId,
            contextPercentage: facts.contextPercentage
        )
        report["running"] = false
        report["in_turn"] = false
        report["running_agents"] = 0
        report.merge(WaitingAgentsReport.fields(count: 0, tasks: [], now: now)) { _, waiting in waiting }
        report["inbox_depth"] = facts.inboxDepth ?? 0
        report["dismissed"] = true
        return report
    }

    private static func common(
        id: UUID,
        name: String,
        driven: DrivenState?,
        directory: String,
        persona: String?,
        ledgerSessionId: Int64?,
        claudeSessionId: String,
        contextPercentage: Double?
    ) -> [String: Any] {
        [
            "id": id.uuidString,
            "name": name,
            "owner": driven?.owner ?? NSNull(),
            "locked": driven?.locked ?? false,
            "last_locked_at": timestamp(driven?.lastLockedAt),
            "last_released_at": timestamp(driven?.lastReleasedAt),
            "last_released_by": driven?.lastReleasedBy?.rawValue ?? NSNull(),
            "directory": directory,
            "persona": persona ?? NSNull(),
            "ledger_session_id": ledgerSessionId.map { NSNumber(value: $0) } ?? NSNull(),
            "claude_session_id": claudeSessionId,
            "context_percentage": contextPercentage ?? NSNull(),
        ]
    }

    private static func timestamp(_ date: Date?) -> Any {
        date.map { iso8601.string(from: $0) } ?? NSNull()
    }
}
