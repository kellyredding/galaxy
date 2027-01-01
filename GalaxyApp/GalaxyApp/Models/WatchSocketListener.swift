import Foundation

/// The events Galaxy raises with no timeline row behind them, such as a
/// driver's input that could not be recorded. They reach a session's
/// subscribers the same way recorded events do, carrying their facts as
/// `detail` since there is nothing to read back.
enum DrivenWatch {
    /// Set by the event system once its watch socket exists.
    static var publisher: ((_ event: String, _ sessionID: UUID, _ detail: [String: String]) -> Void)?

    static func publish(_ event: String, sessionID: UUID, detail: [String: String]) {
        publisher?(event, sessionID, detail)
    }

    /// Set alongside `publisher`: sends a session's last line and hangs up.
    static var finisher: ((_ event: String, _ sessionID: UUID, _ detail: [String: String]) -> Void)?

    static func finish(_ event: String, sessionID: UUID, detail: [String: String]) {
        finisher?(event, sessionID, detail)
    }

    /// Set alongside `publisher`: hands one sidebar change to the sidebar's
    /// subscribers.
    static var sidebarPublisher: ((_ event: String, _ detail: [String: Any]) -> Void)?

    static func publishSidebar(_ event: String, detail: [String: Any]) {
        sidebarPublisher?(event, detail)
    }
}

/// Streams a session's events to whoever subscribes, on galaxy-watch.sock.
///
/// A separate socket from galaxy.sock on purpose: that one carries every
/// hook's event, and nothing a subscriber does (reconnecting in a loop,
/// reading slowly, not reading at all) may compete with it. Each subscriber
/// sends one subscribe line and is write-only after that; one that falls too
/// far behind is disconnected rather than buffered without limit, which loses
/// it nothing, since it fills the gap from the timeline when it reconnects.
///
/// All subscriber state lives on `queue`. `publish` is called from the main
/// queue and hops there.
final class WatchSocketListener {
    static let defaultSocketPath: String = {
        if let override = ProcessInfo.processInfo.environment["GALAXY_WATCH_SOCKET_PATH"] {
            return override
        }
        return NSHomeDirectory() + "/.claude/galaxy/galaxy-watch.sock"
    }()

    private final class Subscriber {
        let connection: UnixStreamServer.Connection
        var handshake = Data()
        /// Set once subscribed: the id as the subscriber wrote it, echoed in
        /// every line, and the session it names.
        var requestedID: String?
        var sessionID: UUID?
        /// Followed in place of a session.
        var stream: WatchStream?
        var backpressure = WatchBackpressure()

        init(connection: UnixStreamServer.Connection) { self.connection = connection }
    }

    private let socketPath: String
    private var lockFilePath: String { socketPath + ".lock" }
    private var lockFileDescriptor: Int32 = -1
    private var server: UnixStreamServer?
    private let queue = DispatchQueue(label: "com.kellyredding.galaxy.watch-listener")
    private var subscribers: [ObjectIdentifier: Subscriber] = [:]

    /// Whether a subscribe request names a session this app has open. Asked
    /// on this listener's queue, so it must not wait on the main thread.
    var isKnownSession: ((UUID) -> Bool)?

    /// Whether it names one the person or its owner dismissed, so the
    /// refusal can say so and a watcher stops instead of retrying.
    var isDismissedSession: ((UUID) -> Bool)?

    /// How long a connection may sit without sending its subscribe line
    /// before its slot is taken back; another is for tests.
    let handshakeDeadline: TimeInterval

    init(
        socketPath: String = WatchSocketListener.defaultSocketPath,
        handshakeDeadline: TimeInterval = 5
    ) {
        self.socketPath = socketPath
        self.handshakeDeadline = handshakeDeadline
    }

    deinit {
        // No hop onto `queue`: nothing else can reach this object now, and a
        // sync onto `queue` traps when the last release happens on it.
        server?.tearDown()
        closeListener()
    }

    // MARK: - Lifecycle

    @discardableResult
    func start() -> Bool {
        guard acquireLock() else {
            GalaxyLog.socket("watch: another instance owns \(socketPath)")
            return false
        }
        try? FileManager.default.removeItem(atPath: socketPath)

        // Owner-only, like the timeline it signals about.
        let server = UnixStreamServer(
            path: socketPath, queue: queue, mode: 0o600, maxRead: 4096, logPrefix: "watch: ")
        server.onAccept = { [weak self] connection in
            self?.accept(connection)
        }
        server.onData = { [weak self] connection, data in
            guard let self, let subscriber = self.subscribers[ObjectIdentifier(connection)],
                subscriber.requestedID == nil
            else { return }
            self.readHandshake(data, from: subscriber)
        }
        server.onClose = { [weak self] connection in
            self?.subscribers.removeValue(forKey: ObjectIdentifier(connection))
        }
        server.onFailure = { [weak self] in
            self?.restartAfterFailure()
        }
        guard server.start() else {
            releaseLock()
            return false
        }
        self.server = server
        GalaxyLog.socket("watch: listening on \(socketPath)")
        return true
    }

    func stop() {
        server?.stop()
        server = nil
        closeListener()
    }

    private func closeListener() {
        try? FileManager.default.removeItem(atPath: socketPath)
        releaseLock()
    }

    // MARK: - Publishing

    /// Hands one event to the subscribers of the session it belongs to.
    func publish(
        event: String, ref: String?, ts: Int64, sessionID: UUID, detail: [String: String]? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            for subscriber in self.subscribers.values where subscriber.sessionID == sessionID {
                guard let requestedID = subscriber.requestedID else { continue }
                self.send(
                    WatchLine.encode(
                        event: event, ref: ref, ts: ts, sessionID: requestedID, detail: detail),
                    to: subscriber)
            }
        }
    }

    /// Hands one sidebar change to the sidebar's subscribers.
    func publishSidebar(event: String, ts: Int64, detail: [String: Any]) {
        publish(event, ts: ts, detail: detail, to: .sidebar)
    }

    /// Tells the layout's subscribers to read it again.
    func publishLayoutChange(ts: Int64) {
        publish("layout:changed", ts: ts, detail: nil, to: .layout)
    }

    /// Encoded here, on the caller's queue, so only bytes cross to `queue`.
    private func publish(_ event: String, ts: Int64, detail: [String: Any]?, to stream: WatchStream) {
        let line = WatchLine.encode(
            event: event, ref: nil, ts: ts, sessionID: stream.rawValue, detail: detail)
        guard !line.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            for subscriber in self.subscribers.values where subscriber.stream == stream {
                self.send(line, to: subscriber)
            }
        }
    }

    /// Sends a session's last event to its subscribers, then hangs up on
    /// them: nothing more will come for a session that left the sidebar.
    func finish(event: String, ts: Int64, sessionID: UUID, detail: [String: String]) {
        queue.async { [weak self] in
            guard let self else { return }
            for subscriber in self.subscribers.values where subscriber.sessionID == sessionID {
                guard let requestedID = subscriber.requestedID else { continue }
                subscriber.sessionID = nil
                self.sendThenHangUp(
                    WatchLine.encode(
                        event: event, ref: nil, ts: ts, sessionID: requestedID, detail: detail),
                    on: subscriber.connection)
            }
        }
    }

    // MARK: - Connections

    /// After the subscribe line, the server keeps reading only to notice the
    /// subscriber hanging up; anything else it sends is ignored.
    private func accept(_ connection: UnixStreamServer.Connection) {
        guard subscribers.count < WatchBackpressure.maxSubscribers else {
            GalaxyLog.socket("watch: refusing a subscriber, \(subscribers.count) already connected")
            sendThenHangUp(WatchLine.error("too many subscribers"), on: connection)
            return
        }
        let subscriber = Subscriber(connection: connection)
        subscribers[ObjectIdentifier(connection)] = subscriber

        queue.asyncAfter(deadline: .now() + handshakeDeadline) {
            [weak self, weak subscriber] in
            guard let self, let subscriber, subscriber.requestedID == nil else { return }
            self.refuse(subscriber, "no subscribe line within \(Int(self.handshakeDeadline))s")
        }
    }

    private func sendThenHangUp(_ line: Data, on connection: UnixStreamServer.Connection) {
        server?.send(framed(line), on: connection) { [weak self] _ in
            self?.server?.hangUp(connection)
        }
    }

    private func readHandshake(_ data: Data, from subscriber: Subscriber) {
        subscriber.handshake.append(data)
        guard let newline = subscriber.handshake.firstIndex(of: 0x0A) else {
            if subscriber.handshake.count > WatchSubscribeRequest.maxBytes {
                refuse(subscriber, "subscribe line too long")
            }
            return
        }
        let line = subscriber.handshake[..<newline]
        if let stream = WatchSubscribeRequest.stream(from: Data(line)) {
            subscriber.requestedID = stream.rawValue
            subscriber.stream = stream
            send(WatchLine.subscribed(stream.rawValue), to: subscriber)
            return
        }
        guard let requestedID = WatchSubscribeRequest.sessionID(from: Data(line)),
            let sessionID = UUID(uuidString: requestedID)
        else {
            refuse(subscriber, #"expected {"v":1,"subscribe":"<session id>"}"#)
            return
        }
        subscriber.requestedID = requestedID

        guard isKnownSession?(sessionID) ?? false else {
            let dismissed = isDismissedSession?(sessionID) ?? false
            refuse(
                subscriber,
                dismissed ? "session dismissed \(requestedID)" : "no open session \(requestedID)")
            return
        }
        subscriber.sessionID = sessionID
        send(WatchLine.subscribed(requestedID), to: subscriber)
    }

    private func refuse(_ subscriber: Subscriber, _ message: String) {
        subscriber.requestedID = subscriber.requestedID ?? ""
        sendThenHangUp(WatchLine.error(message), on: subscriber.connection)
    }

    private func send(_ line: Data, to subscriber: Subscriber) {
        guard subscriber.backpressure.sent() else {
            GalaxyLog.socket(
                "watch: dropping a subscriber to \(subscriber.requestedID ?? "?"),"
                    + " \(WatchBackpressure.capacity) lines behind")
            server?.hangUp(subscriber.connection)
            return
        }
        server?.send(framed(line), on: subscriber.connection) { [weak subscriber] _ in
            subscriber?.backpressure.delivered()
        }
    }

    private func framed(_ line: Data) -> Data {
        var data = line
        data.append(0x0A)
        return data
    }

    // MARK: - Lock file

    private func acquireLock() -> Bool {
        let parent = (lockFilePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        lockFileDescriptor = open(lockFilePath, O_CREAT | O_RDWR, 0o600)
        guard lockFileDescriptor >= 0 else { return false }
        guard flock(lockFileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(lockFileDescriptor)
            lockFileDescriptor = -1
            return false
        }
        return true
    }

    private func releaseLock() {
        guard lockFileDescriptor >= 0 else { return }
        flock(lockFileDescriptor, LOCK_UN)
        close(lockFileDescriptor)
        lockFileDescriptor = -1
        try? FileManager.default.removeItem(atPath: lockFilePath)
    }

    private func restartAfterFailure() {
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.server?.tearDown()
            self.server = nil
            self.closeListener()
            self.start()
        }
    }
}
