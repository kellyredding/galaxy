import SwiftUI

/// Shared status dot used in both expanded and collapsed sidebar rows.
/// Renders a colored circle that pulses opacity when the session is busy.
///
/// Colors: green (alive), gray (stopped)
/// Pulse: 0.6s easeInOut, repeating with autoreverses when busy
struct SessionStatusDot: View {
    @ObservedObject var session: Session

    @Environment(\.colorScheme) private var colorScheme

    /// Theme-adaptive stroke to define the dot edge against light backgrounds
    private var strokeColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.25)
            : Color.black.opacity(0.3)
    }

    var body: some View {
        PulsingDot(
            fill: statusColor,
            stroke: strokeColor,
            isPulsing: session.isInTurn
        )
        .frame(width: 8, height: 8)
        .allowsHitTesting(false)
    }

    private var statusColor: Color {
        if session.hasExited {
            return .secondary
        } else {
            return .green
        }
    }
}

/// Lightweight superscript showing the working agent count, waiting ones left
/// out. Accepts a plain Int so it doesn't carry an @ObservedObject —
/// the parent view is responsible for observing session state.
struct AgentCountSuperscript: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(
                    .system(
                        size: 12,
                        weight: .bold,
                        design: .monospaced
                    )
                )
                .foregroundColor(.green)
                // Sized to the number, not to what the dot offers.
                //
                // Both sidebars hang this off an 8-point status dot as an
                // overlay, and an overlay is proposed its host's size — eight
                // points, which one bold monospaced digit fits and two do not.
                // So the count read correctly until a tenth agent started and
                // then became an ellipsis, which is the only thing that fits.
                //
                // The offset is what hides it: it draws the badge clear of the
                // dot, so nothing looks constrained, but an offset is applied
                // after layout and never widens what the text was offered.
                .fixedSize()
                .offset(x: 6, y: -12)
        }
    }
}
