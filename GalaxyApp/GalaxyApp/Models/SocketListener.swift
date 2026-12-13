import Foundation

/// Listens for event envelopes on a Unix domain socket.
///
/// Manages the socket lifecycle including stale socket cleanup via a companion
/// lock file. Events are decoded into `EventEnvelope` structs and forwarded
/// to the `onEvent` callback.
///
/// The listener buffers events during startup (before the event system is in
/// "live" mode). Callers should set `onEvent` before calling `start()`.
final class SocketListener {
    /// Default socket path: ~/.claude/galaxy/galaxy.sock
    static let defaultSocketPath: String = {
        if let override = ProcessInfo.processInfo.environment["GALAXY_SOCKET_PATH"] {
            return override
        }
        return NSHomeDirectory() + "/.claude/galaxy/galaxy.sock"
    }()

    /// Lock file path (companion to socket file)
    private var lockFilePath: String { socketPath + ".lock" }

    private let socketPath: String
    private var server: UnixStreamServer?
    private let queue = DispatchQueue(label: "com.kellyredding.galaxy.socket-listener")

    /// File descriptor for the lock file — kept open for process lifetime to hold flock
    private var lockFileDescriptor: Int32 = -1

    /// Callback invoked on the main queue for each decoded event envelope
    var onEvent: ((EventEnvelope) -> Void)?

    /// Answers an envelope at once, on this listener's queue; nil passes it
    /// on. Must never wait on the main thread: every hook event, request and
    /// new connection waits behind it.
    var onRequest: ((EventEnvelope, RequestTrace) -> Data?)?

    /// Claims an envelope whose reply comes later, returning false for one it
    /// does not answer. For requests that wait on the main thread or on
    /// something slow, such as a process exiting: answered synchronously, they
    /// would hold this queue, and with it every hook event behind them. The
    /// reply closure may be called from any thread, once.
    var onDeferredRequest: ((EventEnvelope, RequestTrace, @escaping (Data) -> Void) -> Bool)?

    fileprivate typealias Connection = UnixStreamServer.Connection

    /// Safety cap on per-connection buffer growth. The Crystal
    /// publisher always terminates with `\n`, so a buffer
    /// larger than this without a newline indicates a
    /// misbehaving sender (or memory-pressure attack); we drop
    /// the buffer and log rather than grow unbounded.
    private static let maxBufferBytes: Int = 10 * 1024 * 1024

    init(socketPath: String = SocketListener.defaultSocketPath) {
        self.socketPath = socketPath
    }

    deinit {
        // No hop onto `queue`, as in WatchSocketListener's deinit.
        server?.tearDown()
        try? FileManager.default.removeItem(atPath: socketPath)
        releaseLock()
    }

    // MARK: - Lifecycle

    /// Start listening on the Unix domain socket.
    ///
    /// 1. Acquires an exclusive flock on the companion .lock file
    /// 2. Removes any stale socket file
    /// 3. Binds and listens on the socket path
    ///
    /// Returns false if another Galaxy.app instance owns the lock.
    @discardableResult
    func start() -> Bool {
        GalaxyLog.socket("Starting listener on \(socketPath)")

        // Step 1: Acquire lock
        guard acquireLock() else {
            GalaxyLog.socket("Lock acquisition failed — another instance owns the socket")
            return false
        }

        // Step 2: Remove stale socket file
        removeStaleSocket()

        // Step 3: Bind and listen
        let server = UnixStreamServer(path: socketPath, queue: queue, maxRead: 65536)
        server.onData = { [weak self] connection, data in
            self?.processReceivedData(data, on: connection)
        }
        server.onClose = { connection in
            Self.reportUnconsumed(connection)
        }
        server.onFailure = { [weak self] in
            self?.restartAfterFailure()
        }
        guard server.start() else {
            releaseLock()
            return false
        }
        self.server = server
        GalaxyLog.socket("Listener started")
        return true
    }

    /// Stop the listener and clean up resources.
    func stop() {
        GalaxyLog.socket("Listener stopping")
        server?.stop()
        server = nil

        // Remove socket file
        try? FileManager.default.removeItem(atPath: socketPath)

        // Release lock
        releaseLock()
    }

    // MARK: - Lock File

    /// Acquire an exclusive flock on the companion lock file.
    /// Returns true if the lock was acquired, false if another instance holds it.
    private func acquireLock() -> Bool {
        let fm = FileManager.default

        // Ensure parent directory exists
        let parentDir = (lockFilePath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)

        // Open (or create) the lock file
        lockFileDescriptor = open(lockFilePath, O_CREAT | O_RDWR, 0o644)
        guard lockFileDescriptor >= 0 else {
            return false
        }

        // Try non-blocking exclusive lock
        let result = flock(lockFileDescriptor, LOCK_EX | LOCK_NB)
        if result != 0 {
            // Lock held by another process
            close(lockFileDescriptor)
            lockFileDescriptor = -1
            return false
        }

        return true
    }

    /// Release the flock and close the lock file descriptor.
    private func releaseLock() {
        guard lockFileDescriptor >= 0 else { return }
        flock(lockFileDescriptor, LOCK_UN)
        close(lockFileDescriptor)
        lockFileDescriptor = -1
        try? FileManager.default.removeItem(atPath: lockFilePath)
    }

    /// Remove a stale socket file left by a previous instance.
    private func removeStaleSocket() {
        if FileManager.default.fileExists(atPath: socketPath) {
            try? FileManager.default.removeItem(atPath: socketPath)
        }
    }

    // MARK: - Connection Handling

    /// Surface unconsumed bytes at close. The publisher
    /// always terminates with `\n`, so partial data here
    /// means truncation (publisher crash mid-write, or
    /// kernel buffer drop).
    private static func reportUnconsumed(_ connection: Connection) {
        let buffer = connection.buffer
        guard !buffer.isEmpty else { return }
        let preview = String(
            data: buffer.prefix(200),
            encoding: .utf8
        ) ?? "<binary>"
        GalaxyLog.socket(
            "Connection closed with \(buffer.count)B"
            + " unconsumed (no terminating newline)"
            + " — preview: \(preview)"
        )
    }

    /// Parse received data as newline-delimited JSON and decode
    /// event envelopes. A single envelope can arrive across
    /// several reads — `timeline.turn:completed` carries whole
    /// turns, 25 KB and more — so bytes accumulate in the
    /// connection's buffer until a newline arrives; any
    /// trailing partial line waits for the next read.
    private func processReceivedData(
        _ data: Data,
        on connection: Connection
    ) {
        var buffer = connection.buffer
        connection.buffer = Data()
        buffer.append(data)
        connection.chunks += 1

        // Sanity cap — drop runaway buffers rather than grow
        // unbounded. Publisher always terminates with `\n`, so
        // 10 MB without one means something upstream is broken.
        if buffer.count > Self.maxBufferBytes {
            GalaxyLog.socket(
                "Buffer for connection exceeded"
                + " \(Self.maxBufferBytes)B without newline"
                + " — dropping (\(buffer.count)B accumulated)"
            )
            connection.chunks = 0
            return
        }

        let newline: UInt8 = 0x0A
        var cursor = buffer.startIndex

        while let nlIdx = buffer[cursor...]
            .firstIndex(of: newline)
        {
            let lineRange = cursor..<nlIdx
            cursor = buffer.index(after: nlIdx)

            // Trim leading/trailing whitespace as before; an
            // empty line (lone `\n` or whitespace-only) is
            // skipped without resetting the chunk count.
            let lineData = buffer[lineRange]
            let trimmed = String(
                data: lineData, encoding: .utf8
            )?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ) ?? ""
            guard !trimmed.isEmpty,
                  let jsonData = trimmed.data(using: .utf8)
            else { continue }

            let chunks = connection.chunks

            do {
                let envelope = try JSONDecoder().decode(
                    EventEnvelope.self,
                    from: jsonData
                )
                if chunks > 1 {
                    // Loud, positive signal that the
                    // per-connection buffering reassembled a
                    // fragmented envelope. Confirms the fix
                    // is doing its job; not a problem.
                    GalaxyLog.socket(
                        "Reassembled envelope"
                        + " event=\(envelope.event)"
                        + " ledger_session_id="
                        + "\(envelope.ledgerSessionId)"
                        + " bytes=\(jsonData.count)"
                        + " chunks=\(chunks)"
                    )
                }
                let trace = RequestTrace(event: envelope.event)
                if envelope.ack == true {
                    RequestTraceBook.shared.add(trace)
                    admitAcknowledged(envelope, trace: trace, on: connection)
                } else if let reply = onRequest?(envelope, trace) {
                    RequestTraceBook.shared.add(trace)
                    sendReply(reply, on: connection, trace: trace)
                } else if onDeferredRequest?(envelope, trace, { [weak self] reply in
                    self?.queue.async { self?.sendReply(reply, on: connection, trace: trace, settles: true) }
                }) ?? false {
                    connection.repliesOwed += 1
                    RequestTraceBook.shared.add(trace)
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.onEvent?(envelope)
                    }
                }
            } catch {
                GalaxyLog.socket(
                    "Failed to decode envelope"
                    + " (\(jsonData.count)B,"
                    + " chunks=\(chunks)):"
                    + " \(error.localizedDescription)"
                    + " — preview: "
                    + "\(String(trimmed.prefix(200)))"
                )
            }

            // Reset chunk count after every complete line so
            // a subsequent line on the same connection starts
            // fresh. (Publisher writes one envelope per
            // connection in practice, but be defensive.)
            connection.chunks = 0
        }

        // Retain any trailing partial line for the next read.
        if cursor < buffer.endIndex {
            connection.buffer = Data(buffer[cursor...])
        }
    }

    /// Newline-framed so the CLI's line reader gets a whole record; the
    /// connection closes when the client does. `settles` marks the reply a
    /// deferred or acknowledged request owed.
    private func sendReply(
        _ data: Data, on connection: Connection, trace: RequestTrace, settles: Bool = false
    ) {
        guard let server else {
            GalaxyLog.request(trace.finish(clientGone: true))
            return
        }
        var framed = data
        framed.append(0x0A)
        server.send(framed, on: connection) { ok in
            GalaxyLog.request(trace.finish(clientGone: !ok))
        }
        if settles { server.settle(connection) }
    }

    /// Runs `answer` on this listener's queue, behind whatever it is doing:
    /// the stall watchdog's ping.
    func probe(_ answer: @escaping () -> Void) {
        queue.async(execute: answer)
    }

    // MARK: - Error Recovery

    private func restartAfterFailure() {
        GalaxyLog.socket("Attempting restart after failure")
        // Small delay before restart attempt
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            self.server?.tearDown()
            self.server = nil
            self.releaseLock()
            self.start()
        }
    }
}

// MARK: - Acknowledged requests

extension SocketListener {
    /// A request from a client that sends it again until Galaxy says it took
    /// it. Always answered on this connection.
    fileprivate func admitAcknowledged(
        _ envelope: EventEnvelope, trace: RequestTrace, on connection: Connection
    ) {
        let label = "\(envelope.event) request \(envelope.requestId ?? "-")"
        let readAt = RequestAdmission.nowMs()
        guard RequestAdmission.onRead(acceptByMs: envelope.acceptByMs, nowMs: readAt) == .admit else {
            GalaxyLog.socket(
                "refused \(label) unrun: read \(readAt - (envelope.acceptByMs ?? readAt)) ms after its deadline")
            trace.markExpired()
            sendReply(RequestAdmission.expiredReply(event: envelope.event), on: connection, trace: trace)
            return
        }
        guard let server else { return }
        connection.repliesOwed += 1
        server.send(RequestAdmission.ackLine, on: connection) { [weak self] ok in
            guard let self else { return }
            let writtenAt = RequestAdmission.nowMs()
            if ok { trace.markAck() }
            guard ok,
                RequestAdmission.mayRun(acceptByMs: envelope.acceptByMs, ackWrittenAtMs: writtenAt)
            else {
                GalaxyLog.socket(
                    "refused \(label) unrun: its acknowledgement "
                        + (ok ? "went out \(writtenAt - readAt) ms after reading it" : "failed"))
                trace.markExpired()
                self.sendReply(
                    RequestAdmission.expiredReply(event: envelope.event), on: connection, trace: trace,
                    settles: true)
                return
            }
            if let reply = self.onRequest?(envelope, trace) {
                self.sendReply(reply, on: connection, trace: trace, settles: true)
                return
            }
            let deferred = self.onDeferredRequest?(envelope, trace) { [weak self] reply in
                self?.queue.async { self?.sendReply(reply, on: connection, trace: trace, settles: true) }
            } ?? false
            guard !deferred else { return }
            self.sendReply(
                RequestAdmission.unknownReply(event: envelope.event), on: connection, trace: trace,
                settles: true)
        }
    }
}
