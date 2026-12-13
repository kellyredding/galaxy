import Foundation

/// A listening Unix stream socket on BSD sockets and dispatch sources, shared
/// by galaxy.sock and the watch socket. Everything runs on the owner's serial
/// queue: accepts, reads, writes, closes and every callback.
final class UnixStreamServer {
    final class Connection {
        fileprivate let fd: Int32

        /// Bytes read since the last newline, and how many reads they took.
        var buffer = Data()
        var chunks = 0

        /// Replies the owner still means to send. A client's EOF closes the
        /// connection only once none are owed and everything sent has gone.
        var repliesOwed = 0

        fileprivate var outbox: [(data: Data, completion: ((Bool) -> Void)?)] = []
        fileprivate var sentOfFirst = 0
        fileprivate var readSource: DispatchSourceRead?
        fileprivate var writeSource: DispatchSourceWrite?
        fileprivate var liveSources = 0
        fileprivate var closeWhenDone = false
        fileprivate(set) var isClosed = false

        fileprivate init(fd: Int32) { self.fd = fd }
    }

    /// Asked for; the kernel caps it at kern.ipc.somaxconn.
    static let backlog: Int32 = 1024
    private static let readsPerWakeup = 16

    private let path: String
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Void>()
    private let mode: mode_t?
    private let maxRead: Int
    private let logPrefix: String
    private var listenSource: DispatchSourceRead?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private var outOfDescriptors = false

    var onAccept: ((Connection) -> Void)?
    /// One call per read, with what that read returned.
    var onData: ((Connection, Data) -> Void)?
    var onClose: ((Connection) -> Void)?
    /// The listening socket broke; the owner restarts.
    var onFailure: (() -> Void)?

    /// `mode`, when given, is set on the socket file before it listens.
    init(path: String, queue: DispatchQueue, mode: mode_t? = nil, maxRead: Int, logPrefix: String = "") {
        self.path = path
        self.queue = queue
        self.mode = mode
        self.maxRead = maxRead
        self.logPrefix = logPrefix
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        tearDown()
    }

    // MARK: - Listening

    /// Binds and listens on `path`, which the owner has cleared.
    func start() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("socket() failed: \(Self.errorText())")
            return false
        }
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            log("\(path) is \(bytes.count) bytes; a socket path holds at most \(capacity - 1)")
            Darwin.close(fd)
            return false
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            log("bind \(path) failed: \(Self.errorText())")
            Darwin.close(fd)
            return false
        }
        if let mode { chmod(path, mode) }
        guard Darwin.listen(fd, Self.backlog) == 0 else {
            log("listen on \(path) failed: \(Self.errorText())")
            Darwin.close(fd)
            unlink(path)
            return false
        }
        Self.configure(fd)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(on: fd) }
        source.setCancelHandler { Darwin.close(fd) }
        listenSource = source
        source.resume()
        return true
    }

    /// Closes the listening socket and every connection. Safe from any thread
    /// but never waits on `queue` from `queue` itself.
    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            tearDown()
        } else {
            queue.sync { tearDown() }
        }
    }

    /// `stop()` without the hop, for an owner's deinit: nothing else can reach
    /// the server then, and a sync onto `queue` traps when the last release
    /// happens on it.
    func tearDown() {
        listenSource?.cancel()
        listenSource = nil
        for connection in Array(connections.values) { hangUp(connection) }
    }

    // OBSERVED (macOS 26.6.2, 25G83): NWListener drops a connection whose
    // client closed before it was accepted; accept(2) still returns it with its data.
    private func acceptAll(on listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd >= 0 {
                outOfDescriptors = false
                adopt(fd)
                continue
            }
            let error = errno
            if error == EINTR || error == ECONNABORTED { continue }
            if error == EAGAIN || error == EWOULDBLOCK { return }
            if error == EMFILE || error == ENFILE {
                if !outOfDescriptors {
                    log("accept: \(Self.errorText(error)); connections wait in the backlog")
                }
                outOfDescriptors = true
                return
            }
            log("accept failed: \(Self.errorText(error))")
            if error == EBADF || error == EINVAL {
                listenSource?.cancel()
                listenSource = nil
                onFailure?()
            }
            return
        }
    }

    private func adopt(_ fd: Int32) {
        Self.configure(fd)
        var on: Int32 = 1
        if setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            log("SO_NOSIGPIPE failed on a connection: \(Self.errorText())")
        }
        let connection = Connection(fd: fd)
        connections[ObjectIdentifier(connection)] = connection

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.readAll(from: connection)
        }
        source.setCancelHandler {
            connection.readSource = nil
            Self.sourceEnded(on: connection)
        }
        connection.readSource = source
        connection.liveSources += 1
        source.resume()
        onAccept?(connection)
    }

    // MARK: - Reading

    private func readAll(from connection: Connection) {
        var chunk = [UInt8](repeating: 0, count: maxRead)
        for _ in 0..<Self.readsPerWakeup {
            guard !connection.isClosed else { return }
            let count = read(connection.fd, &chunk, chunk.count)
            if count > 0 {
                onData?(connection, Data(chunk[0..<count]))
                continue
            }
            if count == 0 {
                peerFinished(connection)
                return
            }
            let error = errno
            if error == EINTR { continue }
            if error == EAGAIN || error == EWOULDBLOCK { return }
            hangUp(connection)
            return
        }
    }

    /// The client half-closed or left. Replies still owed go out first.
    private func peerFinished(_ connection: Connection) {
        connection.readSource?.cancel()
        if connection.outbox.isEmpty && connection.repliesOwed == 0 {
            hangUp(connection)
        } else {
            connection.closeWhenDone = true
        }
    }

    // MARK: - Writing

    /// Queues `data` behind anything unsent. `completion` runs on `queue`,
    /// never inside this call, with false if the connection closed first.
    func send(_ data: Data, on connection: Connection, completion: ((Bool) -> Void)? = nil) {
        guard !connection.isClosed else {
            if let completion { queue.async { completion(false) } }
            return
        }
        connection.outbox.append((data, completion))
        flush(connection)
    }

    /// Marks one owed reply as sent, closing a connection whose client has
    /// already finished once nothing is left.
    func settle(_ connection: Connection) {
        connection.repliesOwed = max(0, connection.repliesOwed - 1)
        closeIfDone(connection)
    }

    func hangUp(_ connection: Connection) {
        guard !connection.isClosed else { return }
        connection.isClosed = true
        connections.removeValue(forKey: ObjectIdentifier(connection))
        let unsent = connection.outbox
        connection.outbox.removeAll()
        for item in unsent {
            if let completion = item.completion { queue.async { completion(false) } }
        }
        connection.writeSource?.cancel()
        connection.writeSource = nil
        connection.readSource?.cancel()
        if connection.liveSources == 0 { Darwin.close(connection.fd) }
        onClose?(connection)
    }

    private func flush(_ connection: Connection) {
        while !connection.isClosed, let first = connection.outbox.first {
            let left = first.data.count - connection.sentOfFirst
            let count =
                left == 0
                ? 0
                : first.data.withUnsafeBytes { raw in
                    Darwin.send(connection.fd, raw.baseAddress! + connection.sentOfFirst, left, MSG_NOSIGNAL)
                }
            if count < 0 {
                let error = errno
                if error == EINTR { continue }
                if error == EAGAIN || error == EWOULDBLOCK {
                    awaitWritable(connection)
                    return
                }
                hangUp(connection)
                return
            }
            if count == 0 && left > 0 {
                awaitWritable(connection)
                return
            }
            connection.sentOfFirst += count
            guard connection.sentOfFirst == first.data.count else { continue }
            connection.outbox.removeFirst()
            connection.sentOfFirst = 0
            if let completion = first.completion { queue.async { completion(true) } }
        }
        guard !connection.isClosed else { return }
        if let source = connection.writeSource {
            connection.writeSource = nil
            source.cancel()
        }
        closeIfDone(connection)
    }

    private func awaitWritable(_ connection: Connection) {
        guard connection.writeSource == nil else { return }
        let source = DispatchSource.makeWriteSource(fileDescriptor: connection.fd, queue: queue)
        source.setEventHandler { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.flush(connection)
        }
        source.setCancelHandler { Self.sourceEnded(on: connection) }
        connection.writeSource = source
        connection.liveSources += 1
        source.resume()
    }

    private func closeIfDone(_ connection: Connection) {
        guard connection.closeWhenDone, connection.outbox.isEmpty, connection.repliesOwed == 0 else {
            return
        }
        hangUp(connection)
    }

    /// The descriptor closes only once every source on it has run its cancel
    /// handler: dispatch requires it open until then.
    private static func sourceEnded(on connection: Connection) {
        connection.liveSources -= 1
        if connection.isClosed && connection.liveSources == 0 { Darwin.close(connection.fd) }
    }

    // MARK: - Helpers

    private static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    private static func errorText(_ error: Int32 = errno) -> String {
        "\(String(cString: strerror(error))) (errno \(error))"
    }

    private func log(_ message: String) {
        GalaxyLog.socket(logPrefix + message)
    }
}
