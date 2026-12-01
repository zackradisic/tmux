import GraphCore
import MetalKit
import QuartzCore
import SwiftUI

/// The Rust graph (ios/graphcore) and the MTKView it draws into. The
/// simulation, renderer and camera live in Rust; this owns the handle, the
/// display link's pace, and the screen positions the labels read back.
///
/// Pace: every frame while something moves (the layout is hot, the camera
/// eases, a finger is down, a beam or burst runs), 60 fps while a working
/// agent's flame burns on screen, 30 fps while only pulses and ripples
/// animate, paused when nothing does. Any change wakes it.
@MainActor @Observable
final class GraphEngine {
    @ObservationIgnored let device: MTLDevice?
    @ObservationIgnored nonisolated(unsafe) private let handle: OpaquePointer?
    @ObservationIgnored weak var view: MTKView?
    @ObservationIgnored private(set) var size = CGSize.zero
    @ObservationIgnored private var scale: CGFloat = 1
    /// A finger or the pointer is on the graph: keep drawing.
    @ObservationIgnored var touching = false { didSet { wake() } }

    /// Read back after each moving frame, for the labels.
    private(set) var nodes: [UInt64: GcScreenPoint] = [:]
    private(set) var clusters: [GcScreenPoint] = []
    private(set) var zoom: Float = 1
    /// Cards style: how far the cards have shrunk to pills (0 card, 1 pill).
    private(set) var pill: Float = 0
    /// How agents are drawn (`@AppStorage("graphStyle")` in the view).
    private(set) var style: GraphStyle = .orbs
    /// Frame times, for the debug readout.
    @ObservationIgnored private(set) var frameMs: Double = 0
    @ObservationIgnored private var lastFrame: CFTimeInterval = 0
    /// Something changed since the last frame (a jump of the camera that
    /// is not motion): read the positions back after drawing it.
    @ObservationIgnored private var stale = true

    init() {
        device = MTLCreateSystemDefaultDevice()
        handle = device.map { gc_create(Unmanaged.passUnretained($0).toOpaque()) }
        // The graph is dark in both appearances: glow needs a dark ground.
        gc_set_background(handle, 0.055, 0.057, 0.082)
    }

    /// One for the app: the layout survives leaving and re-entering the
    /// graph, and sokol_gfx is one global context anyway.
    static let shared = GraphEngine()

    deinit {
        gc_destroy(handle)
    }

    var available: Bool { handle != nil }

    func setNodes(_ clusters: [GcCluster], _ nodes: [GcNode]) {
        guard let handle else { return }
        clusters.withUnsafeBufferPointer { c in
            nodes.withUnsafeBufferPointer { n in
                gc_set_nodes(handle, c.baseAddress, c.count, n.baseAddress, n.count)
            }
        }
        readBack()
        wake()
    }

    func resize(_ size: CGSize, scale: CGFloat) {
        guard size != self.size || scale != self.scale, size.width > 0, size.height > 0 else { return }
        self.size = size
        self.scale = scale
        gc_resize(handle, Float(size.width), Float(size.height), Float(scale))
        readBack()
        wake()
    }

    func pan(by delta: CGSize) {
        gc_pan(handle, Float(delta.width), Float(delta.height))
        readBack()
        wake()
    }

    func zoom(by factor: CGFloat, at point: CGPoint) {
        gc_zoom_at(handle, Float(factor), Float(point.x), Float(point.y))
        readBack()
        wake()
    }

    func fit(cluster: UInt32? = nil, animate: Bool = true) {
        gc_fit(handle, cluster.map { Int64($0) } ?? -1, animate)
        wake()
    }

    func focus(_ id: UInt64, animate: Bool) {
        gc_focus(handle, id, animate)
        readBack()
        wake()
    }

    func hit(_ point: CGPoint, slop: CGFloat = 14) -> UInt64? {
        var id: UInt64 = 0
        return gc_hit(handle, Float(point.x), Float(point.y), Float(slop), &id) ? id : nil
    }

    func dragBegin(_ id: UInt64) -> Bool {
        defer { wake() }
        return gc_drag_begin(handle, id)
    }

    func dragMove(_ point: CGPoint) {
        gc_drag_move(handle, Float(point.x), Float(point.y))
        wake()
    }

    func dragEnd() {
        gc_drag_end(handle)
        wake()
    }

    var camera: GcCamera { gc_get_camera(handle) }

    /// Flames in the reference fire palette rather than the status colour.
    func setFirePalette(_ fire: Bool) {
        gc_set_fire_palette(handle, fire)
        wake()
    }

    func setStyle(_ style: GraphStyle) {
        guard style != self.style else { return }
        self.style = style
        gc_set_style(handle, style == .cards ? UInt32(GC_STYLE_CARDS) : UInt32(GC_STYLE_ORBS))
        readBack()
        wake()
    }

    /// Hook for the mailbox: a comet along the edge from one agent to
    /// another when a message passes between them. Nothing calls it yet.
    func comet(from: UInt64, to: UInt64) {
        gc_comet(handle, from, to)
        wake()
    }

    /// Start drawing every frame again.
    func wake() {
        stale = true
        guard let view else { return }
        view.preferredFramesPerSecond = 120
        view.isPaused = false
    }

    /// One frame: step, draw into the view's drawable, choose the pace.
    func draw(in view: MTKView) {
        guard let handle, let drawable = view.currentDrawable else { return }
        let start = CACurrentMediaTime()
        let pixels = view.drawableSize
        let bits = gc_frame(handle, start, Unmanaged.passUnretained(drawable).toOpaque(),
                            Int32(pixels.width), Int32(pixels.height))
        let moving = bits & UInt32(GC_ANIM_MOTION) != 0
        if moving || touching || stale || nodes.isEmpty { readBack() }
        stale = false
        if moving || touching {
            view.preferredFramesPerSecond = 120
        } else if bits & UInt32(GC_ANIM_FLAME) != 0 {
            // Flames scroll steadily: 60 is smooth enough, half the GPU of 120.
            view.preferredFramesPerSecond = 60
        } else if bits & UInt32(GC_ANIM_AMBIENT) != 0 {
            view.preferredFramesPerSecond = 30
        } else {
            view.isPaused = true
        }
        let cost = (CACurrentMediaTime() - start) * 1000
        frameMs = frameMs * 0.9 + cost * 0.1
        lastFrame = start
    }

    private func readBack() {
        guard let handle else { return }
        let nodeCount = gc_node_points(handle, nil, 0)
        var points = [GcScreenPoint](repeating: GcScreenPoint(), count: nodeCount)
        points.withUnsafeMutableBufferPointer { _ = gc_node_points(handle, $0.baseAddress, nodeCount) }
        var byID: [UInt64: GcScreenPoint] = [:]
        byID.reserveCapacity(nodeCount)
        for point in points { byID[point.id] = point }
        let clusterCount = gc_cluster_points(handle, nil, 0)
        var groups = [GcScreenPoint](repeating: GcScreenPoint(), count: clusterCount)
        groups.withUnsafeMutableBufferPointer { _ = gc_cluster_points(handle, $0.baseAddress, clusterCount) }
        nodes = byID
        clusters = groups
        zoom = gc_get_camera(handle).zoom
        pill = gc_pill_amount(handle)
    }
}

/// The graph's two looks: glowing discs in project blobs, or the original
/// video's cards on plain edges. Remembered per device.
enum GraphStyle: String, CaseIterable, Identifiable {
    case orbs, cards
    var id: String { rawValue }
    var title: String { self == .orbs ? "Orbs" : "Cards" }
    var symbol: String { self == .orbs ? "circle.hexagongrid" : "rectangle.3.group" }
    /// The ground behind the Metal view (matches graphcore's clear colour).
    var background: Color {
        self == .orbs ? Color(red: 0.055, green: 0.057, blue: 0.082) : Color(red: 0.027, green: 0.027, blue: 0.035)
    }
}

#if os(iOS)
typealias PlatformViewRepresentable = UIViewRepresentable
#else
typealias PlatformViewRepresentable = NSViewRepresentable
#endif

/// The MTKView the Rust renderer draws into.
struct GraphMetalView: PlatformViewRepresentable {
    let engine: GraphEngine
    /// macOS: two-finger scroll pans (the trackpad's pinch is SwiftUI's).
    var onScroll: ((CGSize) -> Void)?

    final class Coordinator: NSObject, MTKViewDelegate {
        let engine: GraphEngine
        init(engine: GraphEngine) { self.engine = engine }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            MainActor.assumeIsolated { engine.wake() }
        }

        func draw(in view: MTKView) {
            MainActor.assumeIsolated { engine.draw(in: view) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(engine: engine) }

    private func make(_ context: Context) -> GraphMTKView {
        let view = GraphMTKView(frame: .zero, device: engine.device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 120
        view.delegate = context.coordinator
        view.onScroll = onScroll
        #if os(iOS)
        view.isOpaque = true
        view.backgroundColor = .black
        #endif
        engine.view = view
        return view
    }

    #if os(iOS)
    func makeUIView(context: Context) -> GraphMTKView { make(context) }
    func updateUIView(_ view: GraphMTKView, context: Context) { view.onScroll = onScroll }
    #else
    func makeNSView(context: Context) -> GraphMTKView { make(context) }
    func updateNSView(_ view: GraphMTKView, context: Context) { view.onScroll = onScroll }
    #endif
}

final class GraphMTKView: MTKView {
    var onScroll: ((CGSize) -> Void)?

    #if os(macOS)
    override var isFlipped: Bool { true }

    override func scrollWheel(with event: NSEvent) {
        guard let onScroll else { return super.scrollWheel(with: event) }
        let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
        onScroll(CGSize(width: event.scrollingDeltaX * k, height: event.scrollingDeltaY * k))
    }
    #endif
}
