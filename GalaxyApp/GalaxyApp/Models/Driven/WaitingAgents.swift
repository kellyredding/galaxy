import Foundation

/// Background work an agent launched and has not heard back from, keeping it
/// counted as running after its turn ended, as `galaxy-agents reconcile`
/// reports it.
struct WaitingTask: Equatable, Decodable {
    let agentId: String
    let taskId: String
    let description: String?
    let launchedAt: Date?

    init(agentId: String, taskId: String, description: String?, launchedAt: Date?) {
        self.agentId = agentId
        self.taskId = taskId
        self.description = description
        self.launchedAt = launchedAt
    }

    private enum CodingKeys: String, CodingKey {
        case agentId = "agent_id"
        case taskId = "task_id"
        case description
        case launchedAt = "launched_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agentId = try container.decode(String.self, forKey: .agentId)
        taskId = try container.decode(String.self, forKey: .taskId)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        let launched = try container.decodeIfPresent(String.self, forKey: .launchedAt)
        launchedAt = launched.flatMap { Self.iso8601.date(from: $0) }
    }

    private static let iso8601 = ISO8601DateFormatter()
}

/// `waiting_agents` and `waiting_on` as `galaxy session status` and `list`
/// report them.
enum WaitingAgentsReport {
    static func fields(count: Int, tasks: [WaitingTask], now: Date) -> [String: Any] {
        [
            "waiting_agents": count,
            "waiting_on": tasks.map { task -> [String: Any] in
                [
                    "agent": task.agentId,
                    "task": task.description ?? task.taskId,
                    "age_s": task.launchedAt.map {
                        NSNumber(value: max(0, Int(now.timeIntervalSince($0))))
                    } ?? NSNull(),
                ]
            },
        ]
    }

    /// The agents list says which agents wait but not on what, so between
    /// reconciles the tasks of agents no longer waiting are dropped.
    static func kept(_ tasks: [WaitingTask], waiting agentIds: Set<String>) -> [WaitingTask] {
        tasks.filter { agentIds.contains($0.agentId) }
    }
}
