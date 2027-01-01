import AppKit
import SwiftUI

// Sandboxed smoke check for the status dot's pulse (a layer's animation) and
// the waiting line's clock. Views are hosted in a window that is never ordered
// in, so nothing shows. Run via `make smoke`. Exits non-zero if any check fails.

var failures = 0

func check(_ name: String, _ body: @MainActor () -> Bool) {
    if MainActor.assumeIsolated(body) {
        print("PASS  \(name)")
    } else {
        print("FAIL  \(name)")
        failures += 1
    }
}

MainActor.assumeIsolated {
    _ = NSApplication.shared.setActivationPolicy(.prohibited)
}

/// Lets SwiftUI update, run its tasks and commit its layers. Brief, so
/// whatever needs a state waits for it with `fx_wait`.
func fx_spin(_ seconds: Double = 0.01) {
    CATransaction.flush()
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
}

@MainActor
func fx_window(_ view: some View, size: NSSize) -> (NSWindow, NSView) {
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .aqua)
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(origin: .zero, size: size)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    fx_spin()
    return (window, host)
}

func fx_dot(in view: NSView) -> PulsingDotView? {
    if let dot = view as? PulsingDotView { return dot }
    return view.subviews.lazy.compactMap(fx_dot(in:)).first
}

/// A session's dot as a sidebar row holds it: on a tappable row, 40 points
/// square, with the dot in the middle.
@MainActor
func fx_row(
    _ session: Session, forceDark: Bool = false
) -> (window: NSWindow, host: NSView, dot: PulsingDotView) {
    let row = SessionStatusDot(session: session)
        .frame(width: 40, height: 40)
        .contentShape(Rectangle())
        .onTapGesture {}
        .environment(\.colorScheme, forceDark ? .dark : .light)
    let (window, host) = fx_window(row, size: NSSize(width: 40, height: 40))
    // Coloured and sized is SwiftUI done with it.
    fx_wait { fx_dot(in: host).map { $0.fillLayer.fillColor != nil && $0.frame.size != .zero } ?? false }
    return (window, host, fx_dot(in: host)!)
}

func fx_pulse(_ dot: PulsingDotView) -> CABasicAnimation? {
    dot.dotLayer.animation(forKey: PulsingDotView.pulseKey) as? CABasicAnimation
}

func fx_settle(_ dot: PulsingDotView) -> CABasicAnimation? {
    dot.dotLayer.animation(forKey: PulsingDotView.settleKey) as? CABasicAnimation
}

func fx_isThePulse(_ animation: CABasicAnimation?) -> Bool {
    guard let animation else { return false }
    return animation.keyPath == "opacity"
        && animation.fromValue as? Float == 1.0
        && animation.toValue as? Float == 0.3
        && animation.duration == 0.6
        && animation.autoreverses
        && animation.repeatCount == .infinity
        && animation.timingFunction == CAMediaTimingFunction(name: .easeInEaseOut)
}

/// Core Animation drops a finished animation at a later commit, which a window
/// that is never shown has to be nudged into.
func fx_still(_ dot: PulsingDotView) -> Bool {
    dot.layer?.setNeedsDisplay()
    fx_spin()
    return (dot.dotLayer.animationKeys() ?? []).isEmpty && dot.dotLayer.opacity == 1.0
}

/// Spins until it holds, so a loaded machine doesn't fail a check. False when
/// it never did.
@discardableResult
func fx_wait(_ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: 30)
    repeat {
        fx_spin()
        if condition() { return true }
    } while Date() < deadline
    return false
}

/// Whether the pulse has been committed, which gives it its beginTime and the
/// layer something on screen.
func fx_running(_ dot: PulsingDotView) -> Bool {
    (fx_pulse(dot)?.beginTime ?? 0) > 0 && dot.dotLayer.presentation() != nil
}

// MARK: The status dot

check("an idle session's dot has no animation") {
    let row = fx_row(Session())
    return fx_still(row.dot)
}

check("a turn starting pulses it: 1.0 to 0.3, 0.6s each way, for good") {
    let session = Session()
    let row = fx_row(session)
    session.isInTurn = true
    fx_wait { fx_pulse(row.dot) != nil }
    return fx_isThePulse(fx_pulse(row.dot))
}

check("a dot made during a turn pulses too") {
    let session = Session()
    session.isInTurn = true
    let row = fx_row(session)
    return fx_isThePulse(fx_pulse(row.dot))
}

check("another change to the session doesn't restart the pulse") {
    let session = Session()
    session.isInTurn = true
    let row = fx_row(session)
    let before = fx_pulse(row.dot)
    let alive = row.dot.fillLayer.fillColor
    session.hasExited = true
    guard fx_wait({ row.dot.fillLayer.fillColor != alive }) else { return false }
    // A publish that changes nothing, then one more that is seen to arrive.
    session.objectWillChange.send()
    fx_spin()
    session.hasExited = false
    guard fx_wait({ row.dot.fillLayer.fillColor == alive }) else { return false }
    return before != nil && fx_pulse(row.dot) === before
}

check("a turn ending settles from what is on screen to 1.0 over 0.3s") {
    let session = Session()
    session.isInTurn = true
    let row = fx_row(session)
    guard fx_wait({ fx_running(row.dot) }), let began = fx_pulse(row.dot)?.beginTime
    else { return false }
    // Held halfway down, so what is on screen is neither end.
    row.dot.dotLayer.speed = 0
    row.dot.dotLayer.timeOffset = began + 0.3
    var shown: Float = 1
    fx_wait {
        shown = row.dot.dotLayer.presentation()?.opacity ?? 1
        return shown < 0.75
    }
    session.isInTurn = false
    fx_wait { fx_settle(row.dot) != nil }
    guard let settle = fx_settle(row.dot),
          let from = settle.fromValue as? Float
    else { return false }
    return fx_pulse(row.dot) == nil
        && shown > 0.55 && shown < 0.75
        && abs(from - shown) < 0.001
        && settle.toValue as? Float == 1.0
        && settle.duration == 0.3
        && settle.repeatCount == 0 && !settle.autoreverses
}

/// A dot held halfway down its pulse, its layer's clock moved by hand, keeping
/// every opacity it showed.
@MainActor
final class Held {
    let session = Session()
    let dot: PulsingDotView
    private let window: NSWindow
    private(set) var time: CFTimeInterval = 0
    private(set) var seen: [Float] = []

    init() {
        session.isInTurn = true
        let row = fx_row(session)
        (window, dot) = (row.window, row.dot)
        fx_wait { fx_running(row.dot) }
        time = (fx_pulse(dot)?.beginTime ?? 0) + 0.3
        dot.dotLayer.speed = 0
        read()
    }

    @discardableResult
    func read() -> Float {
        dot.dotLayer.timeOffset = time
        fx_spin(0.01)
        seen.append(dot.dotLayer.presentation()?.opacity ?? -1)
        return seen.last!
    }

    func run(_ seconds: Double) {
        for _ in 0..<Int((seconds / 0.02).rounded()) {
            time += 0.02
            read()
        }
    }

    func turn(_ running: Bool) {
        session.isInTurn = running
        fx_wait { dot.isPulsing == running }
        read()
    }

    /// Neither fade moves more than this in 0.02s.
    var isSmooth: Bool {
        zip(seen, seen.dropFirst()).allSatisfy { abs($1 - $0) < 0.06 }
    }
}

check("turns restarting during the settle never jump, then pulse as usual") {
    let held = Held()
    // Twice over, each inside the settle before it.
    for _ in 0..<2 {
        held.turn(false)
        held.run(0.1)
        held.turn(true)
        held.run(0.1)
    }
    guard let pulse = fx_pulse(held.dot), let settle = fx_settle(held.dot)
    else { return false }
    let takeover = settle.beginTime + settle.duration
    let settling = held.seen.last!
    held.run(takeover - held.time)
    let full = held.read()
    held.run(0.3)
    let halfway = held.read()
    held.run(0.3)
    let bottom = held.read()
    return fx_isThePulse(pulse) && abs(pulse.beginTime - takeover) < 0.001
        && settling < 0.99 && abs(full - 1.0) < 0.01
        && abs(halfway - 0.65) < 0.05 && abs(bottom - 0.3) < 0.01
        && held.isSmooth
}

check("nor before the settle is committed, or after it has finished") {
    let held = Held()
    // Both in one pass, so the settle has no beginTime yet.
    held.dot.setPulsing(false)
    held.dot.setPulsing(true)
    let waits = (fx_pulse(held.dot)?.beginTime ?? 0) - held.time
    held.read()
    held.run(0.5)
    held.turn(false)
    held.run(0.4)
    held.turn(true)
    held.run(0.3)
    return abs(waits - 0.3) < 0.001
        && abs(held.seen.last! - 0.65) < 0.05
        && held.isSmooth
}

check("after the settle no animation is left") {
    let session = Session()
    session.isInTurn = true
    let row = fx_row(session)
    guard fx_wait({ fx_running(row.dot) }) else { return false }
    session.isInTurn = false
    return fx_wait { !row.dot.isPulsing && fx_still(row.dot) }
}

check("a dot that leaves its window and returns in a turn pulses again") {
    let session = Session()
    session.isInTurn = true
    let row = fx_row(session)
    row.window.contentView = NSView()
    fx_spin()
    let gone = row.dot.window == nil && fx_pulse(row.dot) == nil
    row.window.contentView = row.host
    fx_spin()
    return gone && fx_isThePulse(fx_pulse(row.dot))
}

check("a turn that ended while it was away leaves it still on return") {
    let session = Session()
    session.isInTurn = true
    let row = fx_row(session)
    row.window.contentView = NSView()
    session.isInTurn = false
    fx_spin()
    row.window.contentView = row.host
    // SwiftUI applies the change now, which may settle first.
    return fx_wait { !row.dot.isPulsing && fx_still(row.dot) }
}

check("the dot takes no click: the row under it does") {
    let row = fx_row(Session())
    let middle = NSPoint(x: 20, y: 20)
    let own = row.dot.hitTest(row.dot.superview!.convert(middle, from: nil))
    return own == nil && row.host.hitTest(middle) === row.host
}

check("layout sees 8x8, and the dot is drawn that size and unclipped") {
    let row = fx_row(Session())
    let alone = NSHostingView(rootView: SessionStatusDot(session: Session()))
    return alone.fittingSize == NSSize(width: 8, height: 8)
        && row.dot.frame.size == NSSize(width: 8, height: 8)
        && row.dot.dotLayer.frame.size == CGSize(width: 8, height: 8)
        && !row.dot.clipsToBounds
        && row.dot.strokeLayer.contentsScale == row.window.backingScaleFactor
}

check("colours follow the SwiftUI environment, a forced dark row included") {
    func fx_white(_ color: CGColor?) -> Bool {
        (color?.components?.first ?? 0) > 0.5
    }
    let light = fx_row(Session())
    let dark = fx_row(Session(), forceDark: true)
    let exited = Session()
    exited.hasExited = true
    let gray = fx_row(exited)
    return !fx_white(light.dot.strokeLayer.strokeColor)
        && fx_white(dark.dot.strokeLayer.strokeColor)
        && light.dot.fillLayer.fillColor != dark.dot.fillLayer.fillColor
        && light.dot.fillLayer.fillColor != gray.dot.fillLayer.fillColor
}

// MARK: The waiting line's clock

/// Records each sleep the clock asks for, and ends one when told to.
final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Void, Error>] = [:]
    private var asked: [TimeInterval] = []

    var count: Int { lock.withLock { asked.count } }
    var last: TimeInterval { lock.withLock { asked.last ?? 0 } }
    var pending: Int { lock.withLock { waiting.count } }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = lock.withLock {
            asked.append(seconds)
            return asked.count
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { waiting[id] = continuation }
                if Task.isCancelled { end(id, throwing: CancellationError()) }
            }
        } onCancel: {
            end(id, throwing: CancellationError())
        }
    }

    func wake() {
        for id in lock.withLock({ Array(waiting.keys) }) { end(id, throwing: nil) }
    }

    private func end(_ id: Int, throwing error: Error?) {
        let continuation = lock.withLock { waiting.removeValue(forKey: id) }
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }
}

final class Screen: ObservableObject {
    @Published var isOn = false
}

final class Seen {
    var dates: [Date] = []
}

struct Clocked: View {
    @ObservedObject var screen: Screen
    let sleeps: Sleeps
    let seen: Seen

    var body: some View {
        MinuteRefreshing(
            isOnScreen: screen.isOn,
            sleep: { [sleeps] in try await sleeps.sleep($0) }
        ) { now in
            let _ = seen.dates.append(now)
            Text(now.description)
        }
    }
}

@MainActor
func fx_clock() -> (screen: Screen, sleeps: Sleeps, seen: Seen, window: NSWindow) {
    let screen = Screen()
    let sleeps = Sleeps()
    let seen = Seen()
    let (window, _) = fx_window(
        Clocked(screen: screen, sleeps: sleeps, seen: seen),
        size: NSSize(width: 300, height: 40))
    fx_wait { !seen.dates.isEmpty }
    return (screen, sleeps, seen, window)
}

/// Whether a second clock, put on screen now, got as far as its wait. By then
/// any task an earlier clock had coming has run.
@MainActor
func fx_laterClockAsks() -> Bool {
    let clock = fx_clock()
    clock.screen.isOn = true
    return fx_wait { clock.sleeps.pending == 1 }
}

check("off screen, nothing is scheduled and the time stands") {
    let clock = fx_clock()
    guard fx_laterClockAsks() else { return false }
    return clock.sleeps.count == 0 && Set(clock.seen.dates).count == 1
}

check("coming on screen refreshes at once and waits for the next minute") {
    let clock = fx_clock()
    let shown = Date()
    clock.screen.isOn = true
    fx_wait { clock.sleeps.pending == 1 && (clock.seen.dates.last ?? shown) > shown }
    guard let now = clock.seen.dates.last else { return false }
    return now >= shown
        && clock.sleeps.count == 1 && clock.sleeps.pending == 1
        && clock.sleeps.last == secondsToNextMinute(after: now)
}

check("each minute refreshes it and schedules the next") {
    let clock = fx_clock()
    clock.screen.isOn = true
    fx_wait { clock.sleeps.pending == 1 }
    let woken = Date()
    clock.sleeps.wake()
    fx_wait {
        clock.sleeps.count == 2 && clock.sleeps.pending == 1 && (clock.seen.dates.last ?? woken) > woken
    }
    return (clock.seen.dates.last ?? .distantPast) >= woken
        && clock.sleeps.count == 2 && clock.sleeps.pending == 1
}

check("going off screen cancels the wait") {
    let clock = fx_clock()
    clock.screen.isOn = true
    fx_wait { clock.sleeps.pending == 1 }
    clock.screen.isOn = false
    fx_wait { clock.sleeps.pending == 0 }
    guard fx_laterClockAsks() else { return false }
    return clock.sleeps.count == 1 && clock.sleeps.pending == 0
}

check("the next minute is never more than 60s off, nor now") {
    let onTheMinute = Date(timeIntervalSinceReferenceDate: 600)
    return secondsToNextMinute(after: onTheMinute) == 60
        && secondsToNextMinute(after: onTheMinute.addingTimeInterval(45)) == 15
        && secondsToNextMinute(after: onTheMinute.addingTimeInterval(-0.5)) == 0.5
}

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
