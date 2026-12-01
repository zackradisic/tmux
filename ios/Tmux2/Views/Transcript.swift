import SwiftUI

/// A conversation as turns (Model/Folds.swift): what was asked (by the
/// user, through a frontend, or by another agent), then the work and the
/// answer. A finished turn with tools gets a dim "Worked for 1m 5s · 12
/// tools" header; its work stays in sight, only runs of tool calls fold.

/// One turn: its prompt, a header once it is over, then the work with
/// runs of tool calls folded. The agent's own words are never hidden.
struct TurnView: View {
    let turn: Turn
    /// The last turn while the agent works: no header yet.
    let live: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.itemGap) {
            if let compaction = turn.compaction {
                CompactionMarker(item: compaction)
            }
            if let prompt = turn.prompt {
                PromptView(item: prompt)
                    .padding(.bottom, Theme.Space.xs)
            }
            if turn.hasHeader(live: live) {
                header
            }
            WorkView(items: turn.work)
            // What the agent read, opened or made this turn, though its
            // reply may name no path ("I've opened the picture").
            TurnMedia(turn: turn)
        }
        .padding(.bottom, Theme.Metrics.turnGap)
    }

    /// "Worked for 1m 5s · 12 tools": a dim line that hides nothing.
    private var header: some View {
        HStack(spacing: Theme.Space.sm) {
            Text(turn.label)
                .font(.role(.ui).weight(.medium))
                .tabularDigits()
                .foregroundStyle(Theme.Palette.muted)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.xs)
        .frame(minHeight: Theme.Metrics.foldRow)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.Palette.border).frame(height: 1)
        }
    }
}

/// The work of a turn: runs of two or more calls folded into one line,
/// everything else (the agent's prose first) as it is.
struct WorkView: View {
    let items: [Item]

    var body: some View {
        ForEach(Folds.split(items)) { row in
            switch row {
            case .one(let item): ItemView(item: item)
            case .run(let run): ToolRun(items: run)
            }
        }
    }
}

/// What starts a turn: the user's bubble (with "via z3" when it came
/// through a frontend), or another agent's message, set apart.
struct PromptView: View {
    let item: Item

    var body: some View {
        if !item.parts.isEmpty {
            // A message the harness assembled: a card per agent message or
            // report, the owner's own words as a bubble.
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                ForEach(item.parts) { PromptView(item: $0) }
            }
        } else {
            switch item.sender.kind {
            case .peer: PeerMessage(item: item)
            default: UserBubble(item: item)
            }
        }
    }
}

extension EnvironmentValues {
    /// The transcript's subagents by agent id (`Item.agentNames`), for the
    /// sender line of an `<agent-message>`.
    @Entry var agentNames: [String: String] = [:]
}

struct UserBubble: View {
    let item: Item
    @Environment(\.media) private var media
    @State private var open = false

    /// Past about 12 lines a bubble is clamped, with "Show more".
    static let clamp = 12
    private var long: Bool { Transcript.isLong(item.text ?? "", lines: Self.clamp) }

    var body: some View {
        if Theme.Metrics.userBlock { block } else { bubble }
    }

    /// The Mac: a full-width block, a tinted ground and a left rule under a
    /// small "you" label, as a log or an editor shows it; not a bubble.
    private var block: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            // The label in a gutter of its own, as a log's prefix.
            Text("you")
                .font(.role(.small).weight(.semibold))
                .foregroundStyle(Theme.Palette.input)
                .frame(width: 26, alignment: .leading)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if !(item.text ?? "").isEmpty { words }
                files(alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Theme.Space.xs) { meta }
                .font(.role(.small))
                .foregroundStyle(Theme.Palette.faint)
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs + 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.bubble.opacity(0.6))
        .overlay(alignment: .leading) {
            Rectangle().fill(Theme.Palette.input.opacity(0.7)).frame(width: 2)
        }
    }

    /// The phone: T3's bubble on the right.
    private var bubble: some View {
        VStack(alignment: .trailing, spacing: Theme.Space.xs) {
            if !(item.text ?? "").isEmpty {
            HStack(spacing: 0) {
                Spacer(minLength: Theme.Space.section * 1.5)
                words
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Theme.Palette.bubble, in: .rect(cornerRadius: Theme.Radius.bubble, style: .continuous))
                .frame(maxWidth: Theme.Measure.bubbleMax, alignment: .trailing)
            }
            }
            files(alignment: .trailing)
            if item.sender.kind == .frontend || item.at != nil {
                HStack(spacing: Theme.Space.xs) { meta }
                .font(.role(.small))
                .foregroundStyle(Theme.Palette.faint)
                .padding(.trailing, Theme.Space.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// The message's text, clamped past `clamp` lines with "Show more".
    private var words: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(item.text ?? "")
                .type(.prose)
                .foregroundStyle(Theme.Palette.text)
                .textSelection(.enabled)
                .lineLimit(long && !open ? Self.clamp : nil)
                .modifier(NotebookMenu(text: item.text ?? "", message: item.key))
            if long {
                Button(open ? "Show less" : "Show more") {
                    withAnimation(.snappy(duration: 0.2)) { open.toggle() }
                }
                .buttonStyle(.plain)
                .font(.role(.meta).weight(.semibold))
                .foregroundStyle(Theme.Palette.link)
            }
        }
    }

    /// "via z3 · 14:02".
    @ViewBuilder private var meta: some View {
        if item.sender.kind == .frontend {
            Text("via \(item.sender.name ?? "z3")")
        }
        if item.sender.kind == .frontend, item.at != nil { Text("·") }
        if let at = item.at {
            Text(at.formatted(date: .omitted, time: .shortened)).tabularDigits()
        }
    }

    /// Pictures sent with it, as thumbnails read back from the node; other
    /// files by name (the bytes stay on the node).
    @ViewBuilder private func files(alignment: Alignment) -> some View {
        let pictures = media == nil ? [] : item.files.compactMap(\.mediaKey)
        if !pictures.isEmpty {
            MediaStrip(paths: pictures)
                .environment(\.mediaPaths, pictures)
                .frame(maxWidth: Theme.Measure.bubbleMax, alignment: alignment)
        }
        let others = item.files.filter { media == nil || $0.mediaKey == nil }
        if !others.isEmpty {
            HStack(spacing: Theme.Space.xs) {
                ForEach(Array(others.enumerated()), id: \.offset) { _, file in
                    Label(file.name ?? (file.type == "image" ? "image" : "file"),
                          systemImage: file.type == "image" ? "photo" : "doc")
                        .font(.role(.meta))
                        .foregroundStyle(Theme.Palette.muted)
                        .padding(.horizontal, Theme.Space.sm)
                        .padding(.vertical, Theme.Space.xs)
                        .background(Theme.Palette.raised, in: Theme.pill)
                }
            }
        }
    }
}

/// Another agent's (or a program's) message: on the left like the work,
/// in its own colour, the relay's note to the agent behind a disclosure.
struct PeerMessage: View {
    let item: Item
    /// Folded by default, in every transcript: a small card with who sent
    /// it (at most two lines) and the message's first words (two lines).
    /// A tap anywhere opens it; another folds it.
    #if DEBUG
    @State private var open = ProcessInfo.processInfo.environment["TMUX2_TEST_PEER_OPEN"] != nil
    #else
    @State private var open = false
    #endif
    @State private var note = false
    @Environment(\.agentNames) private var agentNames

    /// "From agent a60b2d86", "From <the subagent's description>", or a
    /// report's own line.
    private var header: String {
        if let title = item.sender.title { return title }
        let name = item.sender.agent ? Wrappers.agentLabel(item.sender.name, names: agentNames) : item.sender.name
        return "From \(name ?? "another agent")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: open ? Theme.Space.sm : Theme.Space.hair) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs + 2) {
                Image(systemName: item.sender.icon ?? "person.2.wave.2")
                    .font(.system(size: 11, weight: .semibold))
                Text(header)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let at = item.at {
                    Text(at.formatted(date: .omitted, time: .shortened)).tabularDigits()
                        .fontWeight(.regular)
                        .foregroundStyle(Theme.Palette.faint)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.Palette.faint)
                    .rotationEffect(.degrees(open ? 0 : -90))
            }
            .font(.role(.small).weight(.semibold))
            .foregroundStyle(Theme.Palette.linked)
            if open {
                expanded
            } else if !(item.text ?? "").isEmpty {
                Text(Transcript.preview(item.text ?? ""))
                    .font(.role(.ui))
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: Theme.Measure.prose + 2 * Theme.Space.lg, alignment: .leading)
        .background(Theme.Palette.peer, in: .rect(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .stroke(Theme.Palette.peerEdge, lineWidth: 1))
        .contentShape(.rect)
        .onTapGesture { withAnimation(.snappy(duration: 0.2)) { open.toggle() } }
        .accessibilityElement(children: open ? .contain : .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(open ? "Folds the message" : "Shows the whole message")
        #if DEBUG
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if ProcessInfo.processInfo.environment["TMUX2_MEASURE"] != nil {
                FileHandle.standardError.write(Data("peer-card \(item.id) open=\(open) \(Int(size.width))x\(Int(size.height))\n".utf8))
            }
        }
        #endif
    }

    @ViewBuilder private var expanded: some View {
            MarkdownView(text: item.text ?? "")
            if let caveat = item.sender.caveat, !caveat.isEmpty {
                DisclosureGroup(isExpanded: $note) {
                    Text(caveat)
                        .font(.role(.meta))
                        .foregroundStyle(Theme.Palette.muted)
                        .textSelection(.enabled)
                        .padding(.top, Theme.Space.xs)
                } label: {
                    Text("What the agent was told with it")
                        .font(.role(.meta))
                        .foregroundStyle(Theme.Palette.muted)
                }
                .tint(Theme.Palette.muted)
            }
    }
}

/// Helpers for clamped and previewed messages.
enum Transcript {
    /// More than `lines` lines at a phone's width (about 40 characters a
    /// line), counting hard breaks.
    static func isLong(_ text: String, lines: Int) -> Bool {
        let count = text.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + max(1, ($1.count + 39) / 40) }
        return count > lines
    }

    /// A preview's text: the markdown's words without its marks, lines
    /// joined.
    /// A folded peer card's text: the message itself, as words. Code
    /// blocks, tables and any envelope or reply-command line a wrapper left
    /// behind are dropped; a heading runs into what follows with a dash.
    static func preview(_ text: String) -> AttributedString {
        var kept: [String] = []
        var fenced = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced || line.isEmpty || line.hasPrefix("|") { continue }
            if line.hasPrefix("[agenthub message") || line.hasPrefix("Reply with:")
                || line.contains("agenthub msg send") || line.contains("plugin-command")
                || line.hasPrefix("<cross-session-message") || line.hasPrefix("</cross-session-message")
                || line.contains("via the tmux2 mailbox") { continue }
            if line.wholeMatch(of: #/#{1,6}\s+.*/#) != nil {
                let head = line.replacing(#/^#{1,6}\s+/#, with: "")
                kept.append(head.last.map { ".:!?".contains($0) } == true ? head : head + " —")
            } else {
                kept.append(line)
            }
        }
        return plain(kept.joined(separator: "\n"))
    }

    static func plain(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let flat = text.split(whereSeparator: \.isNewline).map { line in
            line.trimmingCharacters(in: .whitespaces)
                .replacing(#/^(#{1,6}|[-*+]|\d+[.)]|>)\s+/#, with: "")
        }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
        return (try? AttributedString(markdown: flat, options: options)) ?? AttributedString(flat)
    }
}

struct ItemView: View {
    let item: Item

    var body: some View {
        switch item.kind {
        case "user":
            PromptView(item: item)
        case "assistant":
            MarkdownView(text: item.text ?? "")
                .frame(maxWidth: Theme.Measure.prose, alignment: .leading)
                // Long press: Capture note, Define term (NotebookViews).
                .modifier(NotebookMenu(text: item.text ?? "", message: item.key))
                .frame(maxWidth: .infinity, alignment: .leading)
        case "reasoning":
            ThinkingRow(text: item.text ?? "")
        case "tool":
            ToolView(item: item)
        case "task":
            TaskCard(item: item)
        case "notice" where item.isCompaction:
            CompactionMarker(item: item)
        default:
            Text(item.text ?? "")
                .font(.role(.meta))
                .foregroundStyle(Theme.Palette.muted)
                .frame(maxWidth: .infinity)
        }
    }
}

/// A context compaction: a thin centred "Compacted" line between hairlines;
/// a tap shows the summary it left (muted markdown), another hides it.
struct CompactionMarker: View {
    let item: Item
    #if DEBUG
    @State private var open = ProcessInfo.processInfo.environment["TMUX2_TEST_COMPACT_OPEN"] != nil
    #else
    @State private var open = false
    #endif

    private var summary: String { item.detail ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: Theme.Space.sm) {
                    hairline
                    HStack(spacing: Theme.Space.xs) {
                        Text(item.text.flatMap { $0.isEmpty ? nil : $0 } ?? "Compacted")
                        if !summary.isEmpty {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(open ? 0 : -90))
                        }
                    }
                    .font(.role(.small).weight(.medium))
                    .foregroundStyle(Theme.Palette.muted)
                    .fixedSize()
                    hairline
                }
                .frame(minHeight: Theme.pick(28, mac: 18))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(summary.isEmpty)
            .accessibilityLabel("Context compacted")
            .accessibilityHint(open ? "Hides the summary" : "Shows the summary")
            if open {
                MarkdownView(text: summary, tone: Theme.Palette.muted)
                    .frame(maxWidth: Theme.Measure.prose, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var hairline: some View {
        Rectangle().fill(Theme.Palette.border).frame(height: 1).frame(maxWidth: .infinity)
    }
}

/// The model's reasoning: a brain line, its first lines muted, the rest on
/// a tap (T3: up to 4 lines at 14 muted).
private struct ThinkingRow: View {
    let text: String
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Image(systemName: "brain")
                    .font(.system(size: Theme.pick(13, mac: 11), weight: .medium))
                    .frame(width: Theme.Metrics.toolIcon)
                Text(text.isEmpty ? "Thinking" : text)
                    .font(.role(.ui))
                    .lineLimit(open ? nil : 4)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.Palette.muted)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: Theme.Measure.prose, alignment: .leading)
    }
}

/// A background task that finished: one line, its report behind it.
struct TaskCard: View {
    let item: Item

    private var failed: Bool { item.state == "error" }

    var body: some View {
        let line = Label(item.text ?? "Task finished", systemImage: failed ? "xmark.circle.fill" : "checkmark.circle.fill")
            .font(.role(.ui))
            .foregroundStyle(failed ? Theme.Palette.danger : Theme.Palette.muted)
        Group {
            if let report = item.output, !report.isEmpty {
                DisclosureGroup { MarkdownView(text: report).padding(.top, Theme.Space.sm) } label: { line }
            } else {
                line
            }
        }
        .padding(Theme.Space.md)
        .background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.card, style: .continuous))
        .frame(maxWidth: Theme.Measure.prose, alignment: .leading)
    }
}

/// A run of calls (and the thinking between them) as one work-log line
/// until opened: "4 calls  Bash ×3, Read · 1 running", with the one still
/// running kept in sight under it. Keyed by its first item (WorkRow), so
/// it stays open while the run grows.
struct ToolRun: View {
    let items: [Item]
    @State private var open = false

    var body: some View {
        let counts = Folds.counts(items)
        VStack(alignment: .leading, spacing: 1) {
            WorkLogLine(state: Folds.state(items), name: "\(counts.calls) calls", summary: Folds.text(items),
                        failed: counts.failed, open: open) { open.toggle() }
            if open {
                ForEach(items) { ItemView(item: $0) }
                    .padding(.leading, Theme.Space.xxl)
            } else if let running = Folds.runningTool(items) {
                ToolView(item: running).padding(.leading, Theme.Space.xxl)
            }
        }
        .frame(maxWidth: Theme.Measure.tool, alignment: .leading)
    }
}

/// T3's work-log row: a 20 pt icon slot, the tool in medium, what it was
/// given muted on one line, a chevron; 28 pt tall.
struct WorkLogLine: View {
    let state: String?
    let name: String
    let summary: String
    /// A fold line's failed calls, in red after the summary.
    var failed = 0
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.Space.xs + 2) {
                ToolIcon(state: state)
                Text(name)
                    .font(.role(.tool).weight(.semibold))
                    .foregroundStyle(Theme.Palette.text)
                Text(summary)
                    .font(.role(.tool))
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if failed > 0 {
                    Text("· \(failed) failed")
                        .font(.role(.tool))
                        .foregroundStyle(Theme.Palette.danger)
                        .lineLimit(1)
                        .fixedSize()
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: Theme.pick(11, mac: 9), weight: .semibold))
                    .foregroundStyle(Theme.Palette.faint)
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .frame(minHeight: Theme.Metrics.toolRow)
            .padding(.horizontal, 2)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct ToolIcon: View {
    let state: String?

    var body: some View {
        Group {
            switch state {
            case "running": ProgressView().controlSize(.mini)
            case "error": Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.Palette.danger)
            case "stopped": Image(systemName: "stop.circle.fill").foregroundStyle(Theme.Palette.muted)
            default: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.Palette.working)
            }
        }
        .font(.system(size: Theme.pick(13, mac: 11), weight: .medium))
        .frame(width: Theme.Metrics.toolIcon, height: Theme.Metrics.toolIcon)
    }
}

/// One call on one line, name then what it was given; tap for the full
/// input and output.
struct ToolView: View {
    let item: Item
    @State private var open = false

    var body: some View {
        // AskUserQuestion reads as the question it asked, not its JSON.
        let questions = item.isQuestion ? AskQuestion.list(json: item.input) : []
        if !questions.isEmpty {
            AskedQuestionsView(item: item, questions: questions)
        } else {
            call
        }
    }

    private var call: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            WorkLogLine(state: item.state, name: item.name ?? "Tool", summary: item.summary, open: open) { open.toggle() }
            if open {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if let input = item.input { block(input) }
                    if let output = item.output, !output.isEmpty { block(output) }
                }
                .padding(Theme.Space.md)
                .background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.small, style: .continuous))
                .padding(.leading, Theme.Space.xxl)
            }
        }
        .frame(maxWidth: Theme.Measure.tool, alignment: .leading)
    }

    private func block(_ text: String) -> some View {
        ScrollView(.horizontal) {
            Text(text).font(.role(.tool)).foregroundStyle(Theme.Palette.text).textSelection(.enabled)
        }
        .frame(maxHeight: 280)
    }
}
