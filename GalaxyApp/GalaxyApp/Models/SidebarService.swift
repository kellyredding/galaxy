import Foundation

/// What a program may do to the sidebar: read it, make and change markers,
/// and move sessions. Each change is decided by `SidebarRequest` against a
/// snapshot and applied in the same main-actor turn, so nothing can land
/// between the decision and the change; a drag of Kelly's in progress is
/// waited out first (`SidebarDragGate`).
@MainActor
final class SidebarService {
    static let shared = SidebarService()

    let dragGate = SidebarDragGate()

    private var manager: SessionManager { SessionManager.shared }

    /// The sidebar as it stood when Kelly's drag began, for its net move.
    private var beforeDrag: [SidebarEntry]?

    func answer(event: String, detail: [String: Any]) async -> DrivenReply {
        if event == "sidebar.layout" {
            return .success(SidebarPlanner.layout(manager.sidebarEntries(), as: detail["as"] as? String))
        }
        guard await dragGate.waitUntilIdle() else { return .failure(SidebarDragGate.refusal) }
        return SidebarRequest.change(event, detail: detail, rows: manager.sidebarEntries())
            .flatMap { change in manager.applySidebar(change).map { change.reply } }
    }

    // MARK: - Kelly's drags

    func dragBegan() {
        dragGate.begin()
        beforeDrag = manager.sidebarEntries()
    }

    /// Records the drag's net move once, however many rows it crossed.
    func dragEnded(itemID: UUID?) {
        let before = beforeDrag
        beforeDrag = nil
        defer { dragGate.end() }
        guard let before, let itemID else { return }
        manager.recordSidebar(
            SidebarPlanner.dragged(itemID, before: before, after: manager.sidebarEntries()))
    }
}
