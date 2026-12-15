import Foundation

/// How the updater runs programs, so a spec can stand in for `gh` and `bash`.
public protocol UpdateRunner: Sendable {
    /// Runs argv to its end, stderr always the caller's, stdout captured or the caller's.
    /// A nil stdin leaves the caller's in place.
    func run(_ argv: [String], stdin: Data?, captureStdout: Bool) async throws -> (status: Int32, stdout: Data)
    /// Runs argv to its end as a question whose failure is itself the answer:
    /// no stdin, stdout captured, stderr discarded.
    func ask(_ argv: [String]) async throws -> (status: Int32, stdout: Data)
    /// The executable's path on PATH, or nil.
    func which(_ name: String) -> String?
}

extension UpdateRunner {
    /// A runner that defines no ask of its own answers through run, its
    /// stderr the caller's.
    public func ask(_ argv: [String]) async throws -> (status: Int32, stdout: Data) {
        try await run(argv, stdin: nil, captureStdout: true)
    }
}

/// Runs each program as a child process, found on PATH.
public struct ProcessUpdateRunner: UpdateRunner {
    public init() {}

    public func run(_ argv: [String], stdin: Data?, captureStdout: Bool) async throws -> (status: Int32, stdout: Data) {
        try await runAsync(argv, stdin: stdin, captureStdout: captureStdout, quiet: false)
    }

    public func ask(_ argv: [String]) async throws -> (status: Int32, stdout: Data) {
        try await runAsync(argv, stdin: nil, captureStdout: true, quiet: true)
    }

    private func runAsync(_ argv: [String], stdin: Data?, captureStdout: Bool,
                          quiet: Bool) async throws -> (status: Int32, stdout: Data) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    let result = try Self.runBlocking(argv, stdin: stdin, captureStdout: captureStdout, quiet: quiet)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func which(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in path.split(separator: ":") where !dir.isEmpty {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func runBlocking(_ argv: [String], stdin: Data?, captureStdout: Bool,
                                    quiet: Bool) throws -> (status: Int32, stdout: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = argv
        let input = Pipe()
        let output = Pipe()
        if stdin != nil { process.standardInput = input }
        if captureStdout { process.standardOutput = output }
        if quiet { process.standardError = FileHandle.nullDevice }
        try process.run()

        if let stdin {
            let writer = input.fileHandleForWriting
            // A child that exits before reading all of stdin would otherwise
            // raise SIGPIPE here and end the caller.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global().async {
                try? writer.write(contentsOf: stdin)
                try? writer.close()
            }
        }
        let data = captureStdout ? output.fileHandleForReading.readDataToEndOfFile() : Data()
        process.waitUntilExit()
        let status = process.terminationReason == .uncaughtSignal
            ? 128 + process.terminationStatus
            : process.terminationStatus
        return (status, data)
    }
}

/// Where the updater's own lines go, one line per call.
public struct UpdateConsole: Sendable {
    public var out: @Sendable (String) -> Void
    public var err: @Sendable (String) -> Void

    public init(out: @escaping @Sendable (String) -> Void, err: @escaping @Sendable (String) -> Void) {
        self.out = out
        self.err = err
    }

    public static let standard = UpdateConsole(
        out: { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) },
        err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    )
}
