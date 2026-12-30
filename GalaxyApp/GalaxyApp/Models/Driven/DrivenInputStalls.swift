import Foundation

/// The owner's messages in a session's inbox, and which of them the inbox has
/// given up on. Its entries carry no origin, so the owner's are remembered
/// here; a person's message or Galaxy's own is never reported.
struct DrivenInputStalls {
    /// Unconfirmed, not failed: the agent may hold the message, with only its
    /// acceptance unseen.
    static let eventType = "session.input:unconfirmed"
    static let confirmedEventType = "session.input:confirmed"
    static let discardedEventType = "session.input:discarded"

    struct Input: Equatable {
        let inputID: String
        /// The `session.input:sent` row the message is kept on.
        let sentEventID: Int64

        var detail: [String: Any] {
            ["input_id": inputID, "sent_event_id": sentEventID]
        }
    }

    private var inputs: [UUID: Input] = [:]
    private var reported: Set<UUID> = []
    /// Reported and not yet seen taken, whatever became of the entry since.
    private var marked: [UUID: Input] = [:]
    private var taken: Set<String> = []

    /// Call before the entry is queued: one that has left the queue is forgotten.
    mutating func track(_ input: Input, entry: UUID) {
        inputs[entry] = input
    }

    /// The inputs that stalled since the last call, in queue order. One sent
    /// again by hand and stalled again counts again.
    mutating func newlyStalled(in queue: [(id: UUID, isStalled: Bool)]) -> [Input] {
        let queued = Set(queue.map(\.id))
        inputs = inputs.filter { queued.contains($0.key) }
        let stalled = queue.filter(\.isStalled).map(\.id).filter { inputs[$0] != nil }
        let fresh = stalled.filter { !reported.contains($0) }
        reported = Set(stalled)
        for entry in fresh { marked[entry] = inputs[entry] }
        return fresh.compactMap { inputs[$0] }
    }

    /// The inputs reported unconfirmed among entries that have left as
    /// delivered, each once.
    mutating func confirmed(_ delivered: [UUID]) -> [Input] {
        let found = delivered.compactMap { marked.removeValue(forKey: $0) }
        taken.formUnion(found.map(\.inputID))
        return found
    }

    /// The queue entry the owner may take out: a message of its own that the
    /// inbox has given up on. One still in line may yet go out, so it stays.
    func discardable(
        inputID: String, in queue: [(id: UUID, isStalled: Bool)]
    ) -> Result<(entry: UUID, input: Input), DrivenFailure> {
        guard !taken.contains(inputID) else {
            return .failure(
                .init(message: "input \(inputID) was already taken; there is nothing to discard"))
        }
        guard let queued = queue.first(where: { inputs[$0.id]?.inputID == inputID }),
            let input = inputs[queued.id]
        else {
            return .failure(
                .init(message: "no message you sent as \(inputID) is in the session's inbox"))
        }
        guard queued.isStalled else {
            return .failure(
                .init(
                    message: "input \(inputID) is still waiting to be delivered; "
                        + "only an unconfirmed message can be discarded"))
        }
        return .success((queued.id, input))
    }
}
