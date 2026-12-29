import Foundation

/// Where each request on galaxy.sock is answered. A read is answered at once,
/// on the listener's queue, from the sessions snapshot; anything else runs on
/// the main thread and replies when it's done. The listener's queue never
/// waits on the main thread, so a stall there holds up no hook event, no new
/// connection and no read.
enum AgentRequestRoutes {
    /// `claims` names the requests `answer` takes, on the main thread.
    /// `sendArrived` runs on the listener's queue for each driver's send or clear.
    static func install(
        on listener: SocketListener,
        snapshots: SessionsSnapshotStore,
        claims: @escaping (String) -> Bool,
        answer: @escaping @MainActor (EventEnvelope) async -> Data,
        sendArrived: @escaping () -> Void = {}
    ) {
        listener.onRequest = { envelope, trace in
            guard DrivenReads.events.contains(envelope.event) else { return nil }
            trace.markOffMain()
            let detail = envelope.detailData?.mapValues(\.value) ?? [:]
            return DrivenReads.answer(
                event: envelope.event, detail: detail, in: snapshots.current, now: Date()
            ).map(DrivenReplyCoding.encode)
        }
        listener.onDeferredRequest = { envelope, trace, reply in
            guard claims(envelope.event) else { return false }
            if ["session.send", "session.clear"].contains(envelope.event) { sendArrived() }
            Task { @MainActor in
                trace.markMainStart()
                let data = await answer(envelope)
                reply(data)
            }
            return true
        }
    }
}
