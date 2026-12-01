import SwiftUI

/// Pinching the agent list in to reach the graph. `scale` is the list's
/// size under the fingers (1 = untouched); the graph's opacity follows
/// `progress`. Released past `enter`, the graph takes over; before it, the
/// list springs back.
struct GraphPinch {
    var scale: CGFloat = 1
    var anchor: UnitPoint = .center
    /// Under this the list stops scrolling, so the two fingers stay a pinch.
    static let lockScroll: CGFloat = 0.97
    /// Released under this: into the graph.
    static let enter: CGFloat = 0.8
    /// Where the transition is fully the graph.
    static let full: CGFloat = 0.55

    var active: Bool { scale < 0.999 }
    var progress: CGFloat { min(1, max(0, (1 - scale) / (1 - Self.full))) }

    func gesture(binding: Binding<GraphPinch>, begin: @escaping () -> Void = {},
                 enterGraph: @escaping () -> Void) -> some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.02)
            .onChanged { value in
                if !binding.wrappedValue.active, value.magnification < 1 { begin() }
                // Only inward: spreading the fingers on the list does nothing.
                var next = binding.wrappedValue
                next.scale = max(0.4, min(1, value.magnification))
                next.anchor = UnitPoint(x: value.startAnchor.x, y: value.startAnchor.y)
                binding.wrappedValue = next
            }
            .onEnded { value in
                if value.magnification < Self.enter {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        enterGraph()
                        binding.wrappedValue = GraphPinch()
                    }
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        binding.wrappedValue = GraphPinch()
                    }
                }
            }
    }
}

extension View {
    /// Pinch this view in to reach the graph: it shrinks and fades under the
    /// fingers over `behind` (the graph, drawn only while the pinch lasts);
    /// released far enough, `enter` runs. For the open chat, applied where
    /// AgentsView hosts it: the transcript's own views are not touched, and
    /// the media viewer is a separate full-screen presentation the gesture
    /// never reaches.
    func graphPinchOut<Behind: View>(_ pinch: Binding<GraphPinch>, @ViewBuilder behind: () -> Behind,
                                     begin: @escaping () -> Void, enter: @escaping () -> Void) -> some View {
        let state = pinch.wrappedValue
        return ZStack {
            if state.active {
                behind()
                    .opacity(state.progress)
                    .scaleEffect(1.25 - 0.25 * state.progress)
                    .allowsHitTesting(false)
            }
            self
                .scaleEffect(state.scale, anchor: state.anchor)
                .opacity(1 - 0.9 * state.progress)
                // Reaches the transcript's scroll view: two fingers stay a pinch.
                .scrollDisabled(state.scale < GraphPinch.lockScroll)
                .simultaneousGesture(state.gesture(binding: pinch, begin: begin, enterGraph: enter))
        }
    }
}
