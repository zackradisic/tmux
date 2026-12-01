import SwiftUI

/// How tall the composer's field is. It never grows on its own: one line
/// (scrolling with the caret) until the grab handle on its top edge is
/// dragged up to five lines or half the screen, and back down.
enum ComposerSize: Int {
    case one, five, half

    /// One line of `.prose` text in the field.
    static let line: CGFloat = Theme.Metrics.composerLine
    /// The bar's height at one line: the controls, 2 pt above and below.
    static let bar: CGFloat = Theme.Metrics.composerBar
    /// Controls row (hit areas of attach, mic, send).
    static let control: CGFloat = Theme.Metrics.composerControl

    /// Lines the field shows (and reserves) at this size.
    func lines(viewHeight: CGFloat) -> Int {
        switch self {
        case .one: 1
        case .five: 5
        case .half: max(6, Int((viewHeight * 0.5 - Self.bar) / Self.line))
        }
    }

    func height(viewHeight: CGFloat) -> CGFloat {
        Self.bar + CGFloat(lines(viewHeight: viewHeight) - 1) * Self.line
    }

    /// The size nearest to a dragged-to height.
    static func nearest(_ height: CGFloat, viewHeight: CGFloat) -> ComposerSize {
        [ComposerSize.one, .five, .half].min {
            abs($0.height(viewHeight: viewHeight) - height) < abs($1.height(viewHeight: viewHeight) - height)
        } ?? .one
    }

    /// Per draft, for as long as the app runs: kept while the draft lives,
    /// cleared when it is sent.
    @MainActor private static var sizes: [String: ComposerSize] = [:]
    @MainActor static func of(_ key: String) -> ComposerSize { sizes[key] ?? .one }
    @MainActor static func set(_ size: ComposerSize, for key: String) {
        sizes[key] = size == .one ? nil : size
    }
}

/// The composer's grab handle: a short bar on the top edge, dragged up to
/// enlarge the field and down to shrink it, snapping to `ComposerSize`.
struct ComposerHandle: View {
    @Binding var size: ComposerSize
    /// The live drag, so the bar can follow the finger before it snaps.
    @Binding var drag: CGFloat
    let viewHeight: CGFloat

    var body: some View {
        Theme.pill
            .fill(Theme.Palette.muted.opacity(0.55))
            .frame(width: 32, height: 4)
            .frame(width: 88, height: 22)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { drag = $0.translation.height }
                    .onEnded { value in
                        let from = size.height(viewHeight: viewHeight)
                        // The fling counts, so a short flick still moves a step.
                        let to = from - value.predictedEndTranslation.height
                        withAnimation(.snappy(duration: 0.25)) {
                            size = ComposerSize.nearest(to, viewHeight: viewHeight)
                            drag = 0
                        }
                    }
            )
            .accessibilityLabel("Resize the message box")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: size = ComposerSize(rawValue: min(size.rawValue + 1, 2)) ?? size
                case .decrement: size = ComposerSize(rawValue: max(size.rawValue - 1, 0)) ?? size
                @unknown default: break
                }
            }
            #if os(macOS)
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            #endif
            .help("Drag up for a taller message box, down for a shorter one")
    }
}
