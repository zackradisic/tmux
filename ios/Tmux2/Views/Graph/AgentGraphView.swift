import GraphCore
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Every agent as a force-directed graph: clusters by project, nodes by
/// state (ios/graphcore draws it). Tap a node to open its agent, drag one
/// to move it, tap a project's name to frame it; pinch and drag the
/// background to look around. Spreading the fingers past the closest zoom
/// goes back to the list.
struct AgentGraphView: View {
    let agents: [Agent]
    let open: (Agent) -> Void
    /// Back to the list (the pinch past the closest zoom).
    let exit: () -> Void
    var wide = false

    private let engine = GraphEngine.shared
    private let model = GraphModel.shared

    /// The gesture in progress: a node held, or the camera.
    @State private var dragging: UInt64?
    @State private var panning = false
    @State private var lastTranslation = CGSize.zero
    @State private var lastMagnification: CGFloat = 1
    @State private var pinchStartZoom: Float = 1
    /// How far past the closest zoom the fingers asked for (1 = not past).
    @State private var overshoot: CGFloat = 1
    /// Orbs or Cards, remembered on this device.
    @AppStorage("graphStyle") private var styleRaw = GraphStyle.orbs.rawValue
    private var style: GraphStyle { GraphStyle(rawValue: styleRaw) ?? .orbs }
    /// Working agents burn in the fire palette (on) or their status colour.
    @AppStorage("graphFire") private var fire = true

    /// Closest zoom the camera takes (graphcore's MAX_ZOOM).
    private static let maxZoom: CGFloat = 5
    /// Past the closest zoom by this much on release: back to the list.
    private static let exitOvershoot: CGFloat = 1.5

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if engine.available {
                    GraphMetalView(engine: engine) { delta in engine.pan(by: delta) }
                    if engine.style == .cards {
                        GraphCardText(engine: engine, model: model)
                            .clipped()
                            .allowsHitTesting(false)
                    }
                    GraphLabels(engine: engine, model: model, wide: wide) { cluster in
                        engine.fit(cluster: cluster)
                    }
                    .allowsHitTesting(false)
                    if overshoot > 1.02 {
                        backHint
                    }
                    styleSwitch
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPH"] != nil {
                        GraphDebugHUD(engine: engine)
                    }
                    #endif
                } else {
                    Notice(symbol: "exclamationmark.triangle", title: "No Metal device",
                           detail: "The graph needs Metal.")
                }
            }
            .contentShape(.rect)
            .gesture(tap)
            .simultaneousGesture(drag)
            .simultaneousGesture(magnify(in: geo.size))
            .onAppear {
                // Size first: the first layout is shaped to the view.
                resize(geo)
                #if DEBUG
                if let forced = ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPHSTYLE"] { styleRaw = forced }
                if let period = ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPH_CYCLE"].flatMap(Double.init) {
                    // Scripted: fake agents change state (flames, bursts).
                    Task {
                        while true {
                            try? await Task.sleep(for: .seconds(period / 2))
                            model.update(GraphFakeAgents.make(), engine: engine)
                        }
                    }
                }
                if let forced = ProcessInfo.processInfo.environment["TMUX2_TEST_FIRE"] { fire = forced != "0" }
                if ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPHSWITCH"] != nil {
                    // Scripted: switch style at 3 s, to shoot the layout moving.
                    Task {
                        try? await Task.sleep(for: .seconds(3))
                        styleRaw = style == .orbs ? GraphStyle.cards.rawValue : GraphStyle.orbs.rawValue
                    }
                }
                if let name = ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPHFIT"] {
                    // Scripted: frame one project (its name), for screenshots.
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        if let cid = model.clusterNames.first(where: { $0.value == name })?.key {
                            engine.fit(cluster: cid, animate: false)
                        }
                        // Or drift: a steady pan, to see if text keeps up with cards.
                        if ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPHDRIFT"] != nil {
                            for _ in 0..<600 {
                                engine.pan(by: CGSize(width: 2, height: 1))
                                try? await Task.sleep(for: .milliseconds(8))
                            }
                        }
                        // Then glide to a second one: text over moving cards.
                        if let next = ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPHFIT2"],
                           let cid = model.clusterNames.first(where: { $0.value == next })?.key {
                            try? await Task.sleep(for: .seconds(1))
                            engine.fit(cluster: cid, animate: true)
                        }
                    }
                }
                #endif
                engine.setStyle(style)
                engine.setFirePalette(fire)
                model.update(agents, engine: engine)
            }
            .onChange(of: geo.size) { resize(geo) }
        }
        .background(style.background)
        .onChange(of: agents) { model.update(agents, engine: engine) }
        .onChange(of: styleRaw) { engine.setStyle(style) }
        .onChange(of: fire) { engine.setFirePalette(fire) }
    }

    private func resize(_ geo: GeometryProxy) {
        #if os(iOS)
        let scale = UIScreen.main.scale
        #else
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        #endif
        engine.resize(geo.size, scale: scale)
    }

    /// Orbs or Cards: a small switch in the corner.
    private var styleSwitch: some View {
        HStack(spacing: 0) {
            ForEach(GraphStyle.allCases) { option in
                Button {
                    withAnimation(.snappy) { styleRaw = option.rawValue }
                } label: {
                    Image(systemName: option.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 34, height: 28)
                        .foregroundStyle(option == style ? Color.white : Color(white: 0.55))
                        .background(option == style ? Color.white.opacity(0.14) : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title)
                .help(option.title)
            }
            Divider().frame(height: 18).overlay(Color.white.opacity(0.15)).padding(.horizontal, 2)
            Button {
                fire.toggle()
            } label: {
                Image(systemName: fire ? "flame.fill" : "flame")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 34, height: 28)
                    .foregroundStyle(fire ? Color.orange : Color(white: 0.55))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(fire ? "Working agents burn in fire colours" : "Working agents burn in their status colour")
            .help(fire ? "Fire colours (tap for status colours)" : "Status colours (tap for fire colours)")
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.45)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.1)))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(12)
    }

    private var backHint: some View {
        let progress = min(1, (overshoot - 1) / (Self.exitOvershoot - 1))
        return VStack(spacing: 6) {
            Image(systemName: "list.bullet").font(.system(size: 22, weight: .semibold))
            Text(progress >= 1 ? "Release for the list" : "Keep spreading for the list")
                .font(.role(.ui).weight(.medium))
        }
        .foregroundStyle(Theme.Palette.heading)
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .opacity(Double(progress))
        .scaleEffect(0.9 + 0.1 * progress)
        .allowsHitTesting(false)
    }

    private var tap: some Gesture {
        SpatialTapGesture().onEnded { value in
            if let cluster = GraphLabels.cluster(at: value.location, engine: engine, model: model, wide: wide) {
                engine.fit(cluster: cluster)
            } else if let id = engine.hit(value.location), let agent = model.agentsByID[id] {
                open(agent)
            }
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                if dragging == nil, !panning {
                    // Decided once, where the finger came down.
                    engine.touching = true
                    if let id = engine.hit(value.startLocation, slop: 10), engine.dragBegin(id) {
                        dragging = id
                    } else {
                        panning = true
                    }
                    lastTranslation = .zero
                }
                if dragging != nil {
                    engine.dragMove(value.location)
                } else {
                    let delta = CGSize(width: value.translation.width - lastTranslation.width,
                                       height: value.translation.height - lastTranslation.height)
                    lastTranslation = value.translation
                    engine.pan(by: delta)
                }
            }
            .onEnded { _ in
                if dragging != nil { engine.dragEnd() }
                dragging = nil
                panning = false
                engine.touching = false
            }
    }

    private func magnify(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if lastMagnification == 1, overshoot == 1 {
                    pinchStartZoom = engine.camera.zoom
                    engine.touching = true
                }
                let step = value.magnification / lastMagnification
                lastMagnification = value.magnification
                engine.zoom(by: step, at: value.startLocation)
                let wanted = CGFloat(pinchStartZoom) * value.magnification
                overshoot = max(1, wanted / Self.maxZoom)
            }
            .onEnded { _ in
                let leave = overshoot >= Self.exitOvershoot
                lastMagnification = 1
                withAnimation(.easeOut(duration: 0.2)) { overshoot = 1 }
                engine.touching = false
                if leave { exit() }
            }
    }
}

/// Project names at every cluster, agent titles where they fit: the most
/// important first (needs input, unread, working, idle, ended), at most a
/// few when zoomed out, all that fit when zoomed in. Placed greedily; a
/// label that would overlap one already placed is left out.
struct GraphLabels: View {
    let engine: GraphEngine
    let model: GraphModel
    let wide: Bool
    let fitCluster: (UInt32) -> Void

    struct Placed: Identifiable {
        var id: String
        var text: String
        var rect: CGRect
        var cluster: UInt32?
        var count: Int
        var emphasis: Bool
    }

    static let clusterFont: CGFloat = 13
    static let agentFont: CGFloat = 11

    /// Text width in the app's face, measured once per string and size.
    @MainActor private static var widths: [String: CGFloat] = [:]

    @MainActor
    static func width(_ text: String, size base: CGFloat, semibold: Bool) -> CGFloat {
        // The labels' fonts scale with Dynamic Type (Font.sized); measure at
        // the scaled size or a larger text setting truncates them ("dyna…").
        #if os(iOS)
        let size = UIFontMetrics(forTextStyle: base == clusterFont ? .caption1 : .caption2).scaledValue(for: base)
        #else
        let size = base
        #endif
        let key = "\(size)\(semibold ? "b" : "r")\(Typeface.current.rawValue)\u{1}\(text)"
        if let hit = widths[key] { return hit }
        #if os(iOS)
        let weight: UIFont.Weight = semibold ? .semibold : .regular
        let font = Typeface.current == .system ? UIFont.systemFont(ofSize: size, weight: weight)
            : UIFont(name: Typeface.current.rawValue, size: size) ?? .systemFont(ofSize: size, weight: weight)
        #else
        let weight: NSFont.Weight = semibold ? .semibold : .regular
        let font = Typeface.current == .system ? NSFont.systemFont(ofSize: size, weight: weight)
            : NSFont(name: Typeface.current.rawValue, size: size) ?? .systemFont(ofSize: size, weight: weight)
        #endif
        let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 4
        if widths.count > 4000 { widths.removeAll() }
        widths[key] = measured
        return measured
    }

    @MainActor
    static func layout(engine: GraphEngine, model: GraphModel, wide: Bool) -> [Placed] {
        var placed: [Placed] = []
        var taken: [CGRect] = []
        func free(_ rect: CGRect) -> Bool { !taken.contains { $0.intersects(rect) } }

        // Inside the view, clear of the top and bottom bars' edges.
        let bounds = CGRect(origin: .zero, size: engine.size).insetBy(dx: 6, dy: 4)
        func clamp(_ r: CGRect) -> CGRect {
            var r = r
            r.origin.x = min(max(r.origin.x, bounds.minX), max(bounds.minX, bounds.maxX - r.width))
            r.origin.y = min(max(r.origin.y, bounds.minY), max(bounds.minY, bounds.maxY - r.height))
            return r
        }

        // Labels keep off the discs (cards), not only off each other.
        let cards = engine.style == .cards
        let cardText = cards && engine.pill < 0.5
        let pillShrink: CGFloat = 1
        for point in engine.nodes.values {
            let (hw, hh) = (CGFloat(point.half_w) + 2, CGFloat(point.half_h) * pillShrink + 2)
            // A card's caption sits above it.
            let above: CGFloat = cardText ? (GraphCardText.captionGap + GraphCardText.lineHeight) * CGFloat(engine.zoom) : 0
            taken.append(CGRect(x: CGFloat(point.x) - hw, y: CGFloat(point.y) - hh - above,
                                width: 2 * hw, height: 2 * hh + above))
        }

        // Project names first, biggest projects first: above the blob,
        // else below, beside. A one-agent project whose name finds no room
        // shows it once zoomed in; a bigger one always gets a place.
        let zoomed = CGFloat(engine.zoom)
        for point in engine.clusters.sorted(by: { $0.count > $1.count }) {
            let cid = UInt32(point.id)
            let text = model.clusterNames[cid] ?? "?"
            // name, gap, count, padding
            let w = min(width(text, size: clusterFont, semibold: true) + 5 + width("\(point.count)", size: agentFont, semibold: false) + 16, 240)
            let h: CGFloat = 22
            let (x, y) = (CGFloat(point.x), CGFloat(point.y))
            // The blob reaches past its outermost disc.
            let reach = CGFloat(point.radius) + (cards ? 8 : 22 * zoomed) + 4
            // Off screen: no name (clamping it in would pile names at the edge).
            guard bounds.contains(CGPoint(x: x, y: y)) else { continue }
            let spots = [
                CGRect(x: x - w / 2, y: y - reach - h, width: w, height: h),
                CGRect(x: x - w / 2, y: y + reach, width: w, height: h),
                CGRect(x: x + reach, y: y - h / 2, width: w, height: h),
                CGRect(x: x - reach - w, y: y - h / 2, width: w, height: h),
            ].map(clamp)
            var rect = spots.first(where: free)
            if rect == nil, point.count > 1 {
                // Nudge down from the first spot rather than drop it.
                var r = spots[0]
                for _ in 0..<8 where !free(r) { r.origin.y += h + 2 }
                rect = r
            }
            guard let rect else { continue }
            taken.append(rect)
            placed.append(Placed(id: "c\(cid)", text: text, rect: rect, cluster: cid, count: Int(point.count), emphasis: true))
        }

        // Agent titles by importance.
        let zoom = CGFloat(engine.zoom)
        // Few titles zoomed out (the ones that want you), more closer in.
        let cap = zoom >= 1.5 ? 400 : zoom >= 0.9 ? (wide ? 36 : 14) : zoom >= 0.6 ? (wide ? 14 : 6) : (wide ? 6 : 3)
        let ranked = model.agentsByID.compactMap { id, agent -> (UInt64, Agent, GcScreenPoint)? in
            engine.nodes[id].map { (id, agent, $0) }
        }
        .sorted { a, b in
            let ka = (Roster.band(a.1), a.1.unread ? 0 : 1, -(a.1.last_active_ms ?? 0))
            let kb = (Roster.band(b.1), b.1.unread ? 0 : 1, -(b.1.last_active_ms ?? 0))
            return ka < kb
        }
        var shown = 0
        // Full cards carry their own text (GraphCardText).
        for (id, agent, point) in ranked where shown < cap && !cardText {
            if agent.isEnded && zoom < 1.2 { continue }
            let text = agent.title
            let w = min(width(text, size: agentFont, semibold: false), wide ? 180 : 130)
            let h: CGFloat = 15
            let (x, y) = (CGFloat(point.x), CGFloat(point.y))
            let (rw, rh) = (CGFloat(point.half_w), CGFloat(point.half_h) * pillShrink)
            guard bounds.contains(CGPoint(x: x, y: y)) else { continue }
            // Below, above, right, left of the disc (pill): the first that is free.
            let spots = [
                CGRect(x: x - w / 2, y: y + rh + 3, width: w, height: h),
                CGRect(x: x - w / 2, y: y - rh - 3 - h, width: w, height: h),
                CGRect(x: x + rw + 4, y: y - h / 2, width: w, height: h),
                CGRect(x: x - rw - 4 - w, y: y - h / 2, width: w, height: h),
            ]
            guard let rect = spots.map(clamp).first(where: free) else { continue }
            taken.append(rect)
            placed.append(Placed(id: "a\(id)", text: text, rect: rect, cluster: nil, count: 0,
                                 emphasis: agent.unread || Roster.band(agent) == 0))
            shown += 1
        }
        return placed
    }

    @MainActor
    static func cluster(at point: CGPoint, engine: GraphEngine, model: GraphModel, wide: Bool) -> UInt32? {
        layout(engine: engine, model: model, wide: wide)
            .first { $0.cluster != nil && $0.rect.insetBy(dx: -6, dy: -8).contains(point) }?.cluster
    }

    var body: some View {
        let labels = Self.layout(engine: engine, model: model, wide: wide)
        ZStack(alignment: .topLeading) {
            ForEach(labels) { label in
                if label.cluster != nil {
                    HStack(spacing: 5) {
                        Text(label.text).font(.sized(Self.clusterFont, relativeTo: .caption).weight(.semibold))
                            .lineLimit(1).truncationMode(.tail)
                            .layoutPriority(1)
                        Text("\(label.count)").font(.sized(Self.agentFont, relativeTo: .caption2)).tabularDigits()
                            .foregroundStyle(Theme.Palette.faint)
                    }
                    .foregroundStyle(Color(white: 0.9))
                    .padding(.horizontal, 8)
                    .frame(width: label.rect.width, height: label.rect.height)
                    .background(Capsule().fill(Color.black.opacity(0.35)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.08)))
                    .position(x: label.rect.midX, y: label.rect.midY)
                } else {
                    Text(label.text)
                        .font(.sized(Self.agentFont, relativeTo: .caption2).weight(label.emphasis ? .semibold : .regular))
                        .foregroundStyle(label.emphasis ? Color(white: 0.95) : Color(white: 0.72))
                        .lineLimit(1).truncationMode(.tail)
                        .frame(width: label.rect.width, height: label.rect.height)
                        .shadow(color: .black.opacity(0.9), radius: 2)
                        .position(x: label.rect.midX, y: label.rect.midY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

#if DEBUG
/// TMUX2_TEST_GRAPH: node count, zoom and CPU time per frame, for timing.
private struct GraphDebugHUD: View {
    let engine: GraphEngine

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            Text(String(format: "%d nodes  zoom %.2f  %.2f ms/frame", engine.nodes.count, engine.zoom, engine.frameMs))
                .font(.code(.caption2)).foregroundStyle(.white.opacity(0.6))
                .padding(6).background(.black.opacity(0.4), in: .rect(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .padding(10)
        .allowsHitTesting(false)
    }
}
#endif
