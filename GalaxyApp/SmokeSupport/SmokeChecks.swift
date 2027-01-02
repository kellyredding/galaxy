import Foundation

// The one count and the one ending, compiled into every smoke program.

private var passed = 0
private var failed = 0

func check(_ name: String, _ body: () throws -> Bool) {
    do {
        if try body() {
            passed += 1
            print("PASS  \(name)")
        } else {
            failed += 1
            print("FAIL  \(name)")
        }
    } catch {
        failed += 1
        print("FAIL  \(name) — threw: \(error)")
    }
}

/// A check whose body asks for the main actor, made from the main thread.
func checkOnMain(_ name: String, _ body: @MainActor () -> Bool) {
    check(name) { MainActor.assumeIsolated(body) }
}

/// A program's last statement. Its line is matched whole, as the last one on
/// standard output, and a program that ran nothing fails.
func finishSmoke() -> Never {
    let program = ProcessInfo.processInfo.processName
    print("\n\(program): \(passed) passed, \(failed) failed")
    exit(passed > 0 && failed == 0 ? 0 : 1)
}
