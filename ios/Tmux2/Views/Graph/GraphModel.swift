import GraphCore
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Agents as the Rust graph's nodes: stable numeric ids for agent keys and
/// project names, colours by state from the list's own rules (the row's dot
/// colour, `Roster.band` for importance), sizes and flags.
@MainActor
final class GraphModel {
    static let shared = GraphModel()

    private var agentIDs: [String: UInt64] = [:]
    private var clusterIDs: [String: UInt32] = [:]
    private(set) var agentsByID: [UInt64: Agent] = [:]
    private(set) var clusterNames: [UInt32: String] = [:]
    /// The agent the graph was entered from (a pinch on its chat): centred
    /// and highlighted.
    private(set) var focusKey: String?
    /// The input last sent, so an unchanged list sends nothing.
    private var last: [GraphInput] = []

    /// What a node depends on; a change in any of these updates the graph.
    private struct GraphInput: Equatable {
        var key: String
        var title: String
        var project: String
        var status: String?
        var ended: Bool
        var unread: Bool
        var focused: Bool
    }

    /// Centre the graph on `agent` and mark it; `nil` clears the mark.
    func focus(_ agent: Agent?, engine: GraphEngine, animate: Bool) {
        focusKey = agent?.key
        pendingFocus = agent != nil
        focusAnimates = animate
        last = []
        if !agentsByID.isEmpty { update(Array(agentsByID.values), engine: engine) }
    }

    private var pendingFocus = false
    private var focusAnimates = false

    /// The cluster an agent goes in: the list's project grouping
    /// (`Agent.group`: tag, `@project`, session, folder; "other" when it has
    /// none of them, shown as "no project").
    static func project(_ agent: Agent) -> String { agent.group }

    static func displayName(_ project: String) -> String {
        project == "other" ? "no project" : project
    }

    func id(for agent: Agent) -> UInt64 {
        if let id = agentIDs[agent.key] { return id }
        let id = UInt64(agentIDs.count + 1)
        agentIDs[agent.key] = id
        return id
    }

    private func clusterID(_ name: String) -> UInt32 {
        if let id = clusterIDs[name] { return id }
        let id = UInt32(clusterIDs.count + 1)
        clusterIDs[name] = id
        return id
    }

    /// Send `agents` to the engine if anything a node shows changed.
    func update(_ agents: [Agent], engine: GraphEngine) {
        let input = agents.map {
            GraphInput(key: $0.key, title: $0.title, project: Self.project($0), status: $0.status, ended: $0.isEnded, unread: $0.unread,
                       focused: $0.key == focusKey)
        }
        agentsByID = Dictionary(agents.map { (id(for: $0), $0) }, uniquingKeysWith: { a, _ in a })
        guard input != last else { return }
        last = input

        // Projects with the most urgent agents first, as the list orders them.
        let groups = Roster.groups(agents, by: Self.project, order: [])
        var clusters: [GcCluster] = []
        clusterNames = [:]
        for group in groups {
            let cid = clusterID(group.name)
            clusterNames[cid] = Self.displayName(group.name)
            clusters.append(GcCluster(id: cid, color: GraphColors.cluster(group.name)))
        }
        let nodes = agents.map { agent -> GcNode in
            var flags: UInt32 = 0
            if agent.unread { flags |= UInt32(GC_UNREAD) }
            if agent.key == focusKey { flags |= UInt32(GC_HIGHLIGHT) }
            if !agent.isEnded {
                if agent.status == "needs_input" { flags |= UInt32(GC_NEEDS_INPUT) }
                if agent.status == "working" { flags |= UInt32(GC_WORKING) }
            } else {
                flags |= UInt32(GC_ENDED)
            }
            let radius: Float = agent.isEnded ? 5.5 : (Roster.band(agent) == 0 ? 10 : 8.5)
            let card = GraphCardText.layout(agent).size
            return GcNode(id: id(for: agent), cluster: clusterID(Self.project(agent)), flags: flags,
                          color: GraphColors.state(agent), radius: radius,
                          width: Float(card.width), height: Float(card.height))
        }
        engine.setNodes(clusters, nodes)
        if pendingFocus, let key = focusKey, let id = agentIDs[key] {
            pendingFocus = false
            engine.focus(id, animate: focusAnimates)
        }
    }
}

/// Theme.Palette's colours as the renderer's floats, always the dark
/// appearance: the graph is dark in both modes, like the code blocks.
enum GraphColors {
    private static var cache: [String: (Float, Float, Float)] = [:]

    static func rgb(_ color: Color) -> (Float, Float, Float) {
        #if os(iOS)
        let resolved = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Float(r), Float(g), Float(b))
        #else
        var out: (Float, Float, Float) = (0.5, 0.5, 0.5)
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            if let c = NSColor(color).usingColorSpace(.sRGB) {
                out = (Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
            }
        }
        return out
        #endif
    }

    private static func cached(_ name: String, _ color: Color) -> (Float, Float, Float) {
        if let hit = cache[name] { return hit }
        let value = rgb(color)
        cache[name] = value
        return value
    }

    /// The row's dot colour (AgentRow.color).
    static func stateColor(_ agent: Agent) -> (String, Color) {
        if agent.isEnded { return ("ended", Theme.Palette.ended) }
        return switch agent.status {
        case "needs_input": ("needs_input", Theme.Palette.needsInput)
        case "working": ("working", Theme.Palette.working)
        case "waiting": ("waiting", Theme.Palette.idle)
        default: ("ended", Theme.Palette.ended)
        }
    }

    static func state(_ agent: Agent) -> (Float, Float, Float, Float) {
        let (name, color) = stateColor(agent)
        let c = cached(name, color)
        return (c.0, c.1, c.2, 1)
    }

    /// A project's blob: one of a few cool hues, stable per name, away from
    /// the state colours so a blob never reads as a state.
    static func cluster(_ name: String) -> (Float, Float, Float, Float) {
        let hues: [UInt32] = [0x0BC5E6, 0xA78BFA, 0x818CF8, 0xF472B6, 0x2DD4BF, 0xC084FC, 0x38BDF8, 0xE879F9]
        var h: UInt32 = 2166136261
        for byte in name.utf8 { h = (h ^ UInt32(byte)) &* 16777619 }
        let hex = hues[Int(h % UInt32(hues.count))]
        return (Float((hex >> 16) & 0xFF) / 255, Float((hex >> 8) & 0xFF) / 255, Float(hex & 0xFF) / 255, 1)
    }
}
