import Combine
import Foundation

/// Carries (session id, time) from an agent lifecycle event to the views that
/// re-read agents. A subject, not a `@Published` on `SessionManager`: a
/// publish there re-runs every view holding the manager, one per agent event.
typealias AgentRefreshTrigger = PassthroughSubject<(UUID, Date), Never>
