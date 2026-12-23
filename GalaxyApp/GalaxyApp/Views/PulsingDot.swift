import AppKit
import SwiftUI

/// The status dot's drawing. A layer rather than a SwiftUI animation, so Core
/// Animation draws each frame of the pulse with no work in the app.
struct PulsingDot: NSViewRepresentable {
    let fill: Color
    let stroke: Color
    let isPulsing: Bool

    func makeNSView(context: Context) -> PulsingDotView {
        PulsingDotView()
    }

    func updateNSView(_ view: PulsingDotView, context: Context) {
        // Resolved in SwiftUI's environment, not the view's appearance: a
        // selected sidebar row forces dark without changing the latter.
        view.setColors(
            fill: fill.resolve(in: context.environment).cgColor,
            stroke: stroke.resolve(in: context.environment).cgColor)
        view.setPulsing(isPulsing)
    }
}

final class PulsingDotView: NSView {
    static let pulseKey = "pulse"
    static let settleKey = "settle"

    let dotLayer = CALayer()
    let fillLayer = CAShapeLayer()
    let strokeLayer = CAShapeLayer()
    private(set) var isPulsing = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Half of the stroke falls outside the circle.
        clipsToBounds = false
        strokeLayer.fillColor = nil
        strokeLayer.lineWidth = 0.5
        // Fill and stroke fade one by one, as SwiftUI's opacity does.
        dotLayer.allowsGroupOpacity = false
        dotLayer.addSublayer(fillLayer)
        dotLayer.addSublayer(strokeLayer)
        layer?.addSublayer(dotLayer)
        fitLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // Clicks, drags and hovers belong to the row underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Core Animation drops a layer's animations when it leaves a window.
        dotLayer.removeAllAnimations()
        fitScale()
        if isPulsing { startPulse() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fitScale()
    }

    func setColors(fill: CGColor, stroke: CGColor) {
        withoutImplicitAnimation {
            fillLayer.fillColor = fill
            strokeLayer.strokeColor = stroke
        }
    }

    func setPulsing(_ pulsing: Bool) {
        guard pulsing != isPulsing else { return }
        isPulsing = pulsing
        if pulsing {
            startPulse()
        } else {
            settle()
        }
    }

    private func startPulse() {
        guard window != nil else { return }
        let pulse = fade(from: 1.0, to: 0.3, duration: 0.6)
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        // A running settle finishes first; its beginTime is 0 until committed.
        if let settle = dotLayer.animation(forKey: Self.settleKey) {
            let now = dotLayer.convertTime(CACurrentMediaTime(), from: nil)
            let began = settle.beginTime > 0 ? settle.beginTime : now
            // A past beginTime would start the pulse partway through.
            if began + settle.duration > now {
                pulse.beginTime = began + settle.duration
            }
        }
        dotLayer.add(pulse, forKey: Self.pulseKey)
    }

    private func settle() {
        // Read before the pulse goes: what is on screen now.
        let shown = dotLayer.presentation()?.opacity
        dotLayer.removeAnimation(forKey: Self.pulseKey)
        guard window != nil, let shown else { return }
        dotLayer.add(
            fade(from: shown, to: 1.0, duration: 0.3), forKey: Self.settleKey)
    }

    private func fade(
        from: Float, to: Float, duration: CFTimeInterval
    ) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return fade
    }

    private func fitLayers() {
        withoutImplicitAnimation {
            dotLayer.frame = bounds
            for shape in [fillLayer, strokeLayer] {
                shape.frame = dotLayer.bounds
                shape.path = CGPath(ellipseIn: shape.bounds, transform: nil)
            }
        }
    }

    private func fitScale() {
        guard let scale = window?.backingScaleFactor else { return }
        withoutImplicitAnimation {
            fillLayer.contentsScale = scale
            strokeLayer.contentsScale = scale
        }
    }

    private func withoutImplicitAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
