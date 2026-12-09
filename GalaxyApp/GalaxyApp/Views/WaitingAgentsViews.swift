import SwiftUI

/// One leftover background task: a yellow dot, what the agent called it, and
/// how long ago it launched.
struct WaitingTaskLine: View {
    let task: WaitingTask
    let now: Date
    let size: CGFloat
    let ageSize: CGFloat

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(Color.yellow)
                .frame(width: 6, height: 6)
            Text(WaitingAgentsText.label(task))
                .chromeFont(size: size)
                .lineLimit(1)
            if let age = WaitingAgentsText.age(of: task, now: now) {
                Text(age)
                    .chromeFontMono(size: ageSize)
                    .foregroundColor(.secondary)
            }
        }
    }
}

/// The expanded sidebar row's hover panel, shown only while an agent waits:
/// the green count leaves waiting agents out, so this is where the row says
/// something is still alive.
struct WaitingAgentsTooltip: View {
    @ObservedObject var session: Session

    @Environment(\.chromeFontSize) private var chromeFontSize
    @Environment(\.colorScheme) private var colorScheme

    private var fontSize: ChromeFontSize { ChromeFontSize(chromeFontSize) }

    private var strokeColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.15) : Color.black.opacity(0.2)
    }

    var body: some View {
        let agents = session.liveAgents
        let groups = agents.tasksByAgent
        let now = Date()
        VStack(alignment: .leading, spacing: 3) {
            Text(agents.hoverHeader)
                .chromeFont(size: fontSize.caption2, weight: .semibold)
            ForEach(groups, id: \.agentId) { group in
                if groups.count > 1 {
                    Text(WaitingAgentsText.clipped(
                        session.agentTitle(for: group.agentId)
                            ?? "Agent \(group.agentId.prefix(8))",
                        to: 60))
                        .chromeFont(size: fontSize.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .padding(.top, 2)
                }
                ForEach(group.tasks, id: \.taskId) { task in
                    WaitingTaskLine(
                        task: task, now: now,
                        size: fontSize.caption2, ageSize: fontSize.caption)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(NSColor.windowBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(strokeColor, lineWidth: 0.5)
                )
        )
        .fixedSize()
    }
}

/// The collapsed sidebar hover panel's extra line, under a rule.
struct WaitingAgentsCollapsedLine: View {
    let agents: LiveAgents
    let size: CGFloat
    let ageSize: CGFloat

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(Color.yellow)
                .frame(width: 6, height: 6)
            Text(agents.collapsedLine)
                .chromeFont(size: size)
                .lineLimit(1)
            if let age = agents.oldestAge(now: Date()) {
                Text(age)
                    .chromeFontMono(size: ageSize)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.top, 3)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.primary.opacity(0.15))
                .frame(height: 0.5)
        }
    }
}
