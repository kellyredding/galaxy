import Foundation

/// Which sessions keep Galaxy awake: one in a turn, or one with agents
/// working. One whose process has exited never does.
struct BusySessions {
    /// How long a session's agents count with no turn while they're quiet: the
    /// number working stays the same and none writes. An agent that ended
    /// unheard stays on the books, and would otherwise keep Galaxy awake for
    /// good; a turn doesn't start the time over, or a session in use would
    /// renew it all day.
    static let quietAgentsLimit: TimeInterval = 60 * 60

    struct State {
        let id: UUID
        let inTurn: Bool
        let agents: LiveAgents
        /// Only compared, never aged: `now`'s clock stops while the Mac sleeps.
        let lastAgentWrite: Int?
        let exited: Bool
    }

    struct Count {
        var inTurn = 0
        var agentsOnly = 0
        /// Sessions left out, with no turn, for agents past the limit.
        var givenUp = 0
        /// Of `givenUp`, those this count is the first to leave out.
        var newlyGivenUp = 0
        /// When the first of `agentsOnly` stops counting, if it stays quiet.
        var expiresAt: TimeInterval?

        var total: Int { inTurn + agentsOnly }
    }

    private struct Seen {
        let working: Int
        let lastAgentWrite: Int?
        let since: TimeInterval
        var givenUp = false
    }

    private var seen: [UUID: Seen] = [:]

    mutating func count(_ states: [State], at now: TimeInterval) -> Count {
        var count = Count()
        var next: [UUID: Seen] = [:]
        for state in states where !state.exited {
            let last = seen[state.id]
            var latest = Seen(
                working: state.agents.working,
                lastAgentWrite: state.lastAgentWrite ?? last?.lastAgentWrite, since: now)
            if let last, last.working == latest.working,
               last.lastAgentWrite == latest.lastAgentWrite {
                latest = last
            }
            if state.inTurn {
                count.inTurn += 1
            } else if latest.working > 0 {
                let expiresAt = latest.since + Self.quietAgentsLimit
                if now < expiresAt {
                    count.agentsOnly += 1
                    count.expiresAt = min(count.expiresAt ?? expiresAt, expiresAt)
                } else {
                    count.givenUp += 1
                    if !latest.givenUp { count.newlyGivenUp += 1 }
                    latest.givenUp = true
                }
            }
            next[state.id] = latest
        }
        seen = next
        return count
    }
}
