import GraphCore
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Cards style's text over the cards graphcore draws, set like
/// optimizing-compilers' basic blocks (the value table is at the top of
/// graphcore's graph.rs): Iosevka Aile Bold, line height 1.25 em, half a
/// line of padding all round, the card sized to its text. The title is the
/// original's default text colour, the status line takes a syntax colour
/// for its state, and the caption above (host · model) is the original's
/// mono brace line: same size, colour and baseline gap.
///
/// Laid out at a quantized size and scaled the rest of the way, so a pinch
/// re-renders glyphs in steps, not every frame.
struct GraphCardText: View {
    let engine: GraphEngine
    let model: GraphModel

    /// One factor for every size (graphcore CARD_SCALE).
    static let scale: CGFloat = 0.75
    /// gui_main.rs FONT_SIZE at 1x; fontstash lineh (hhea 965/-215/70 = 1.25 em).
    static let fontSize: CGFloat = 16 * scale
    static let lineHeight: CGFloat = 20 * scale
    /// gui_main.rs `padding` 16 px at 2x.
    static let padding: CGFloat = 8 * scale
    /// dataflow_anim.rs DFA_GAP_ABOVE_NODE 24 px at 2x: caption baseline to card top.
    static let captionGap: CGFloat = 12 * scale
    /// The widest a line of a card gets before the title wraps (2 lines, then …).
    static let maxTextWidth: CGFloat = 190 * scale

    static let titleFace = "Iosevka-Aile-Bold"
    static let captionFace = "Iosevka"

    /// syntax_highlighter.rs:52-58.
    enum Ink {
        static let text = Color(red: 0xE9 / 255, green: 0xEC / 255, blue: 0xFF / 255)
        static let keyword = Color(red: 0x55 / 255, green: 0xB6 / 255, blue: 0xD4 / 255)
        static let number = Color(red: 0xF2 / 255, green: 0xA3 / 255, blue: 0x6F / 255)
        static let equality = Color(red: 0xB6 / 255, green: 0x9B / 255, blue: 0xF1 / 255)
        static let operator_ = Color(red: 0x9C / 255, green: 0xDA / 255, blue: 0xFA / 255)
        static let label = Color(red: 0x67 / 255, green: 0x67 / 255, blue: 0x85 / 255)
    }

    /// A card's text and size, in world units (zoom 1).
    struct Layout {
        var lines: [String]
        var size: CGSize
    }

    @MainActor private static var layouts: [String: Layout] = [:]

    @MainActor
    static func textWidth(_ text: String, face: String) -> CGFloat {
        #if os(iOS)
        let font = UIFont(name: face, size: fontSize) ?? .monospacedSystemFont(ofSize: fontSize, weight: .bold)
        #else
        let font = NSFont(name: face, size: fontSize) ?? .monospacedSystemFont(ofSize: fontSize, weight: .bold)
        #endif
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The title wrapped to at most two lines of `maxTextWidth`, the second
    /// cut with "…"; the card hugs the longest line and the status line.
    @MainActor
    static func layout(_ agent: Agent) -> Layout {
        let title = agent.title
        let word = statusWord(agent)
        let key = "\(title)\u{1}\(word)"
        if let hit = layouts[key] { return hit }
        var lines: [String] = []
        var line = ""
        var words = title.split(separator: " ").map(String.init)
        while !words.isEmpty, lines.count < 2 {
            let next = line.isEmpty ? words[0] : line + " " + words[0]
            if textWidth(next, face: titleFace) <= maxTextWidth || line.isEmpty {
                line = next
                words.removeFirst()
            } else {
                lines.append(line)
                line = ""
            }
        }
        if !line.isEmpty, lines.count < 2 { lines.append(line) }
        if !words.isEmpty || lines.contains(where: { textWidth($0, face: titleFace) > maxTextWidth }) {
            // Cut the last line to fit, with an ellipsis.
            var last = lines.removeLast() + (words.isEmpty ? "" : " " + words.joined(separator: " "))
            while last.count > 1, textWidth(last + "…", face: titleFace) > maxTextWidth { last.removeLast() }
            lines.append(last.trimmingCharacters(in: .whitespaces) + "…")
        }
        // The status line, with room for its age ("99m").
        let widest = max(lines.map { textWidth($0, face: titleFace) }.max() ?? 0, textWidth("\(word) 99m", face: titleFace))
        let count = CGFloat(lines.count + 1)
        let layout = Layout(lines: lines, size: CGSize(width: widest + 2 * padding,
                                                       height: count * lineHeight + 2 * padding))
        if layouts.count > 2000 { layouts.removeAll() }
        layouts[key] = layout
        return layout
    }

    struct Item: Identifiable {
        var id: UInt64
        var agent: Agent
        var center: CGPoint
    }

    @MainActor
    static func items(engine: GraphEngine, model: GraphModel) -> [Item] {
        let bounds = CGRect(origin: .zero, size: engine.size)
        return engine.nodes.compactMap { id, point in
            let (hw, hh) = (CGFloat(point.half_w), CGFloat(point.half_h))
            let center = CGPoint(x: CGFloat(point.x), y: CGFloat(point.y))
            let rect = CGRect(x: center.x - hw, y: center.y - hh * 2 - 30, width: 2 * hw, height: 4 * hh + 30)
            guard rect.intersects(bounds), let agent = model.agentsByID[id] else { return nil }
            return Item(id: id, agent: agent, center: center)
        }
    }

    var body: some View {
        let z = CGFloat(engine.zoom)
        // Quarter-octave steps: the glyphs re-render four times per doubling.
        let q = pow(2, (log2(max(z, 0.05)) * 4).rounded() / 4)
        let fade = 1 - CGFloat(engine.pill)
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ZStack(alignment: .topLeading) {
                if fade > 0 {
                    ForEach(Self.items(engine: engine, model: model)) { item in
                        card(item, q: q, z: z, now: context.date)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .opacity(fade)
        }
    }

    private func card(_ item: Item, q: CGFloat, z: CGFloat, now: Date) -> some View {
        let agent = item.agent
        let layout = Self.layout(agent)
        let size = layout.size
        let line = Self.lineHeight * q
        let title = Font.custom(Self.titleFace, fixedSize: Self.fontSize * q)
        let titleInk = agent.isEnded ? Ink.label : Ink.text
        // Caption: the line box's bottom sits `gap - (descent + half the line
        // gap)` = gap - 0.25 em above the card, putting its baseline `gap` up.
        let captionLift = Self.captionGap - 0.25 * Self.fontSize
        let total = Self.lineHeight + captionLift + size.height
        return VStack(spacing: 0) {
            Text(Self.caption(agent))
                .font(.custom(Self.captionFace, fixedSize: Self.fontSize * q))
                .foregroundStyle(Ink.text)
                .lineLimit(1).truncationMode(.middle)
                // Legible over a working card's flames, which rise behind it.
                .shadow(color: .black.opacity(0.95), radius: 1.5)
                .shadow(color: .black.opacity(0.7), radius: 4)
                .frame(maxWidth: size.width * 1.4 * q, minHeight: line, maxHeight: line)
                .fixedSize(horizontal: false, vertical: true)
            Color.clear.frame(height: captionLift * q)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(layout.lines.enumerated()), id: \.offset) { _, text in
                    Text(text).font(title).foregroundStyle(titleInk)
                        .lineLimit(1).fixedSize()
                        .frame(height: line)
                }
                Text(Self.status(agent, now: now)).font(title).foregroundStyle(Self.statusInk(agent))
                    .lineLimit(1).fixedSize()
                    .frame(height: line)
            }
            .padding(Self.padding * q)
            .frame(width: size.width * q, height: size.height * q, alignment: .topLeading)
        }
        .frame(width: size.width * 1.4 * q, height: total * q, alignment: .bottom)
        // Scaled about its bottom, so the laid-out bottom (at q) is where the
        // card's bottom edge is (at z).
        .scaleEffect(z / q, anchor: .bottom)
        .position(x: item.center.x, y: item.center.y + size.height * z / 2 - total * q / 2)
    }

    /// Above the card: the machine, then the model without "claude-".
    static func caption(_ agent: Agent) -> String {
        var parts: [String] = []
        let machine = agent.link ?? agent.serverName
        if !machine.isEmpty { parts.append(machine) }
        if let model = agent.model, !model.isEmpty {
            parts.append(model.hasPrefix("claude-") ? String(model.dropFirst(7)) : model)
        } else if let kind = agent.kind {
            parts.append(kind)
        }
        return parts.joined(separator: " · ")
    }

    static func statusWord(_ agent: Agent) -> String {
        if agent.isEnded { return "ended" }
        return switch agent.status {
        case "working": "working"
        case "needs_input": "needs input"
        case "waiting": agent.unread ? "done" : "idle"
        default: agent.statusLabel.lowercased()
        }
    }

    /// The original's syntax colours, one per state.
    static func statusInk(_ agent: Agent) -> Color {
        if agent.isEnded { return Ink.label }
        return switch agent.status {
        case "working": Ink.keyword
        case "needs_input": Ink.number
        case "waiting": agent.unread ? Ink.operator_ : Ink.equality
        default: Ink.label
        }
    }

    /// "working 3m", "needs input 12m", "idle 2h", "ended 3d".
    static func status(_ agent: Agent, now: Date) -> String {
        let word = statusWord(agent)
        let since: Int64? = if agent.isEnded {
            agent.ended_ms ?? agent.last_active_ms
        } else {
            switch agent.status {
            case "working": agent.turn_started_ms ?? agent.last_active_ms
            case "needs_input", "waiting": agent.waiting_ms ?? agent.last_active_ms
            default: agent.last_active_ms
            }
        }
        guard let since else { return word }
        return "\(word) \(AgentRow.ago(Date(ms: since), now: now))"
    }
}
