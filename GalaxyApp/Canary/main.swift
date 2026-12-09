import Foundation

// A known Swift miscompile, kept to notice when the toolchain changes. Built
// with -O, a task closure that returns a tuple whose later element is a
// throwing await, inside do/catch, loses the tuple's first element.
// MEASURED (Swift 6.4.2, Xcode 27.2): prints 0 at -O and 42 at -Onone.
// Prints the first element as the task returned it.

@inline(never) func pause() async throws -> Bool {
    try await Task.sleep(nanoseconds: 5_000_000)
    return true
}

let done = DispatchSemaphore(value: 0)
Task.detached {
    let pair = await Task.detached { () async -> (Int, Bool) in
        do { return (42, try await pause()) } catch { return (42, false) }
    }.value
    print(pair.0)
    done.signal()
}
done.wait()
