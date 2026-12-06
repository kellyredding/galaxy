import AppKit
import ObjectiveC
import WebKit

/// Click-through: a click on Galaxy while another app is in front brings Galaxy
/// forward and reaches whatever was clicked, in one click rather than two.
///
/// AppKit asks the view under the click `acceptsFirstMouse(for:)`, and NSView
/// says no. SwiftUI's views can't be subclassed, so NSView's answer is replaced
/// at launch. A class that overrides the method keeps its own answer, though,
/// so the ones in Galaxy's windows that say no are replaced as well: the web
/// view the file reader and the artifacts draw in, and the text view a text
/// field edits through.
extension NSView {
    /// MEASURED (macOS 26.6, a window that isn't key): with only NSView's
    /// answer replaced, a web view and a text view still said no, while
    /// SwiftUI's scroll views and text fields said yes.
    static let clickThroughClasses: [AnyClass] = [
        NSView.self, WKWebView.self, NSTextView.self,
    ]

    /// Replaces rather than exchanges, so it reaches a subclass's own
    /// override, and a second call can't swap NSView's answer back.
    static func enableClickThrough() {
        let selector = #selector(acceptsFirstMouse(for:))
        let yes = class_getInstanceMethod(NSView.self, #selector(galaxy_acceptsFirstMouse(for:)))!
        for cls in clickThroughClasses {
            class_replaceMethod(
                cls, selector, method_getImplementation(yes), method_getTypeEncoding(yes)
            )
        }
    }

    @objc private func galaxy_acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}
