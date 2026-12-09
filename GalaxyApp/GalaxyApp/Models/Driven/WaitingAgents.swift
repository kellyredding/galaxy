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

/// A session's live agents as the window shows them. The green count is only
/// the working ones; waiting ones are named wherever they are shown at all,
/// since stopping the session or restarting Galaxy kills their tasks too.
struct LiveAgents: Equatable {
    /// Running and waiting together, as the agents database counts them.
    let live: Int
    let waiting: Int
    let tasks: [WaitingTask]

    var working: Int { max(0, live - waiting) }

    /// Every agent's tasks, in the order reconcile reported them, grouped by
    /// agent in the order each agent first appears.
    var tasksByAgent: [(agentId: String, tasks: [WaitingTask])] {
        var order: [String] = []
        var grouped: [String: [WaitingTask]] = [:]
        for task in tasks {
            if grouped[task.agentId] == nil { order.append(task.agentId) }
            grouped[task.agentId, default: []].append(task)
        }
        return order.map { (agentId: $0, tasks: grouped[$0] ?? []) }
    }

    /// Heads the sidebar row's hover list of waiting work.
    var hoverHeader: String {
        let lead = working == 0
            ? "No agents working."
            : "\(WaitingAgentsText.count(working, "agent")) working."
        return tasks.isEmpty
            ? "\(lead) \(waiting) waiting on background tasks."
            : "\(lead) \(waiting) waiting on:"
    }

    /// The collapsed sidebar's hover line, beside the oldest task's age.
    var collapsedLine: String {
        let who = waiting == 1 ? "Waiting" : "\(waiting) waiting"
        guard !tasks.isEmpty else { return "\(who) on background tasks" }
        return WaitingAgentsText.clipped(
            "\(who): " + tasks.map(WaitingAgentsText.label).joined(separator: ", "), to: 80)
    }

    func oldestAge(now: Date) -> String? {
        tasks.compactMap(\.launchedAt).min().map {
            WaitingAgentsText.age(seconds: Int(now.timeIntervalSince($0)))
        }
    }

    // MARK: Stop and Quit

    var stopMessage: String {
        if working > 0 { return "Stop session with running agents?" }
        return waiting == 1
            ? "Stop session with an agent waiting on background tasks?"
            : "Stop session with agents waiting on background tasks?"
    }

    var stopDetail: String {
        var sentences: [String] = []
        if working > 0 {
            sentences.append(
                "\(WaitingAgentsText.count(working, "running agent")) will be terminated.")
        }
        if waiting > 0 {
            let verb = waiting == 1 ? "is" : "are"
            let names = WaitingAgentsText.nameList(tasks.map(WaitingAgentsText.label))
            let work = tasks.isEmpty
                ? "background tasks"
                : "\(WaitingAgentsText.count(tasks.count, "background task")) (\(names))"
            sentences.append(
                "\(WaitingAgentsText.count(waiting, "agent")) finished but \(verb)"
                    + " waiting on \(work). They will be killed.")
        }
        return sentences.joined(separator: " ")
    }

    /// One session's line in the Quit dialog.
    var quitLine: String {
        let work = tasks.isEmpty
            ? "background tasks"
            : WaitingAgentsText.count(tasks.count, "background task")
        switch (working > 0, waiting > 0) {
        case (true, true):
            return "\(WaitingAgentsText.count(working, "agent")) running,"
                + " \(waiting) waiting on \(work)"
        case (false, true):
            return "\(WaitingAgentsText.count(waiting, "agent")) waiting on \(work)"
        default:
            return "\(WaitingAgentsText.count(working, "agent")) running"
        }
    }
}

enum WaitingAgentsText {
    /// Capped, because the hover panels size themselves to their text.
    static func label(_ task: WaitingTask) -> String {
        clipped(task.description ?? task.taskId, to: 60)
    }

    static func clipped(_ text: String, to limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    /// Minutes under an hour, so a row redrawn once a minute is never stale.
    static func age(seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "<1m" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(rest)m"
    }

    static func age(of task: WaitingTask, now: Date) -> String? {
        task.launchedAt.map { age(seconds: Int(now.timeIntervalSince($0))) }
    }

    /// The Agents tab's line under a waiting row, after "Waiting on:".
    static func rowLine(_ tasks: [WaitingTask], now: Date) -> String {
        guard !tasks.isEmpty else { return "background tasks" }
        return tasks.map { task in
            age(of: task, now: now).map { "\(label(task)), \($0)" } ?? label(task)
        }.joined(separator: " · ")
    }

    static func count(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
    }

    /// Up to three names, then how many more.
    static func nameList(_ names: [String]) -> String {
        guard names.count > 3 else { return names.joined(separator: ", ") }
        return names.prefix(3).joined(separator: ", ") + ", and \(names.count - 3) more"
    }
}
