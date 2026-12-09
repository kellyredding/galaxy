import Foundation

// Both shapes of a Swift miscompile (swiftlang/swift#92698), built -O by
// scripts/canary.sh to notice when the toolchain changes. MEASURED (Swift
// 6.4.2): -O prints "tuple 0" and crashes the var probe; -Onone, 42 and 0.

@inline(never) func pause() async throws -> Bool {
    try await Task.sleep(nanoseconds: 5_000_000)
    return true
}

@inline(never) func name(_ n: Int) async -> String {
    n > 0 ? "item-\(n)" : ""
}

let done = DispatchSemaphore(value: 0)
Task.detached {
    let pair = await Task.detached { () async -> (Int, Bool) in
        do { return (42, try await pause()) } catch { return (42, false) }
    }.value
    print("tuple \(pair.0)")
    fflush(stdout)

    // The lost value is garbage the String then releases, so the miscompile
    // shows as a crash; an Int var was not affected. Reported, not left to crash.
    for fault in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT] {
        signal(fault) { _ in
            let line: StaticString = "var crashed\n"
            _ = write(STDOUT_FILENO, line.utf8Start, line.utf8CodeUnitCount)
            _exit(0)
        }
    }
    var wrong = 0
    for i in 1...200 {
        let got = await Task.detached { () async -> String in
            var label = await name(i)
            if label.isEmpty { label = "none" }
            return label
        }.value
        if got != "item-\(i)" { wrong += 1 }
    }
    print("var \(wrong)")
    done.signal()
}
done.wait()
