import AppKit
import Galactic
import ObjectiveC
import WebKit

// Sandboxed smoke check for click-through (ClickThrough.swift). No click can be
// made here, so it checks the answer AppKit gets when it asks a view in a
// window that isn't key whether a click may reach it. Run via `make smoke`.
// Exits non-zero if any check fails. Enabled twice on purpose: an exchange, as
// it once was, undoes itself the second time.

var failures = 0

func check(_ name: String, _ body: () -> Bool) {
    if body() {
        print("PASS  \(name)")
    } else {
        print("FAIL  \(name)")
        failures += 1
    }
}

MainActor.assumeIsolated {
    NSView.enableClickThrough()
    NSView.enableClickThrough()
}
let selector = #selector(NSView.acceptsFirstMouse(for:))
let answer = class_getMethodImplementation(NSView.self, selector)

func fx_takesFirstClick(_ cls: AnyClass) -> Bool {
    class_getMethodImplementation(cls, selector) == answer
}

check("a plain view takes the first click") {
    MainActor.assumeIsolated { NSView(frame: .zero).acceptsFirstMouse(for: nil) }
}

check("a text view, which edits every text field, takes it") {
    MainActor.assumeIsolated { NSTextView(frame: .zero).acceptsFirstMouse(for: nil) }
}

check("a web view takes it") {
    MainActor.assumeIsolated { WKWebView(frame: .zero).acceptsFirstMouse(for: nil) }
}

check("every replaced class gives the one answer") {
    NSView.clickThroughClasses.allSatisfy(fx_takesFirstClick)
}

check("the file reader's web view takes it") {
    fx_takesFirstClick(ReaderWebView.self)
}

check("the scrollback's web view takes it") {
    fx_takesFirstClick(ScrollbackDropWebView.self)
}

if failures == 0 {
    print("\nAll checks passed.")
    exit(0)
} else {
    print("\n\(failures) check(s) failed.")
    exit(1)
}
