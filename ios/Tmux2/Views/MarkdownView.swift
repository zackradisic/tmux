import SwiftUI

/// An agent's reply, set as an article on zackoverflow.dev is
/// (`src/styles/global.css`): the body at 16 pt, line height 1.5, 1em
/// between paragraphs, headings at the browser's 2 / 1.5 / 1.17 / 1 /
/// .83 em with their margins, plain bullets at the text's edge, inline
/// code on #38384f, code blocks on Material Ocean's #0F111A with 16 pt of
/// padding and square corners, cyan links without underline.
struct MarkdownView: View {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif
    @Environment(\.media) private var media
    /// Glossary terms and note links (Views/NotebookViews.swift).
    @Environment(\.notebookOpen) private var notebookOpen
    @Environment(\.glossaryScope) private var glossaryScope
    /// Run on a shell code block (Views/ShellViews.swift); nil: no button.
    @Environment(\.shellRun) private var shellRun
    /// Each code block's fence language, by block index.
    private let languages: [Int: String]
    private let blocks: [MarkdownBlock]
    /// Items of lists whose items read as paragraphs: spaced apart.
    private let loose: Set<Int>
    /// The picture and video paths each block names (`MediaPath`), shown
    /// under it; `all` is the message's, for the viewer's swiping.
    private let paths: [[String]]
    private let all: [String]
    /// The text's colour in place of the usual text and heading colours
    /// (a compaction's summary is muted).
    private let tone: Color?

    init(text: String, tone: Color? = nil) {
        self.tone = tone
        let parsed = MarkdownBlock.parse(text)
        var fences = MarkdownBlock.fenceLanguages(text).makeIterator()
        var languages: [Int: String] = [:]
        for (index, block) in parsed.enumerated() { if case .code = block { languages[index] = fences.next() ?? "" } }
        self.languages = languages
        loose = Self.looseItems(parsed)
        let linked = MarkdownBlock.linkingMedia(parsed)
        blocks = linked.blocks
        paths = linked.paths
        var all: [String] = []
        for path in linked.paths.joined() where !all.contains(path) { all.append(path) }
        self.all = all
    }

    /// A list is loose (its items spaced) when any item is paragraph-like:
    /// long enough to wrap on a phone, or holding a second paragraph. The
    /// whole list is, so the spacing in one list is even.
    static func looseItems(_ blocks: [MarkdownBlock]) -> Set<Int> {
        var result = Set<Int>()
        var run: [Int] = []
        func close() {
            let wide = run.contains { index in
                guard case .item(_, _, let text) = blocks[index] else { return false }
                return text.count > 60 || text.contains("\n\n")
            }
            if wide { result.formUnion(run) }
            run = []
        }
        for (index, block) in blocks.enumerated() {
            if case .item = block { run.append(index) } else { close() }
        }
        close()
        return result
    }

    var body: some View {
        // Read here, so a glossary change or a regex result draws again.
        let _ = glossaryScope != nil ? Notebook.shared.matchRevision : 0
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    view(block, at: index)
                    if media != nil, !paths[index].isEmpty {
                        MediaStrip(paths: paths[index])
                            .padding(.leading, Self.stripIndent(block))
                    }
                }
                .padding(.top, index == 0 ? 0 : Self.gap(blocks[index - 1], block, loose: loose.contains(index)))
            }
        }
        .type(.prose)
        .foregroundStyle(tone ?? Theme.Palette.text)
        .tint(Theme.Palette.link)
        .textSelection(.enabled)
        .environment(\.mediaPaths, all)
        .environment(\.openURL, OpenURLAction { url in
            if let notebookOpen, NotebookLink(url) != nil {
                notebookOpen.open(url)
                return .handled
            }
            guard let path = MediaPath.path(from: url) else { return .systemAction }
            media?.open(all, at: path)
            return .handled
        })
    }

    /// A list item's pictures sit under its text, not under its marker.
    static func stripIndent(_ block: MarkdownBlock) -> CGFloat {
        guard case .item(_, let depth, _) = block else { return 0 }
        return (markerWidth + 6) * CGFloat(depth + 1)
    }

    private var compact: Bool {
        #if os(iOS)
        width == .compact
        #else
        false
        #endif
    }

    /// The site's margins between two blocks, collapsed as CSS collapses
    /// them (the larger of the one's bottom and the other's top).
    static func gap(_ previous: MarkdownBlock, _ next: MarkdownBlock, loose: Bool = false) -> CGFloat {
        // The Mac sets blocks closer, as an editor does.
        let body = Theme.pick(Theme.body, mac: 7)
        func top(_ block: MarkdownBlock) -> CGFloat {
            switch block {
            case .heading(let level, _):
                switch level {
                case 1, 2: return body * 3          // 48: `h1,h2{margin-top:3em}`
                case 3: return Theme.Role.h3.points // 1em of h3
                case 4: return body * 1.33
                default: return body * 1.5          // `h5,h6{margin-top:1.5em}`
                }
            case .code: return body * 1.5           // the site's 40, held to 24 in a chat
            case .item: return body
            case .rule: return body * 0.5
            default: return body
            }
        }
        func bottom(_ block: MarkdownBlock) -> CGFloat {
            switch block {
            case .heading(let level, _):
                switch level {
                case 1: return Theme.Role.h1.points * 0.67
                case 2: return Theme.Role.h2.points * 0.83
                case 3: return Theme.Role.h3.points
                case 4: return body * 1.33
                default: return Theme.Role.h5.points * 1.67
                }
            case .code: return body * 1.5
            case .item: return body                 // a paragraph's gap after a list
            case .rule: return body * 0.5
            default: return body
            }
        }
        // Items of one list: tight lists by line height only (a nested
        // list 4 in), loose ones half a paragraph apart.
        if case .item(_, let a, _) = previous, case .item(_, let b, _) = next {
            if loose { return body * 0.5 }
            return b > a ? body * 0.25 : 2
        }
        return max(bottom(previous), top(next))
    }

    @ViewBuilder private func view(_ block: MarkdownBlock, at index: Int) -> some View {
        switch block {
        case .heading(let level, let text):
            let role = Self.role(level)
            Text(inline(text, role))
                .type(role)
                .foregroundStyle(tone ?? Theme.Palette.heading)
        case .paragraph(let text):
            Text(inline(text, .prose))
        case .code(let text):
            let command = shellRun == nil ? nil : ShellBlock.command(text, language: languages[index] ?? "")
            ScrollView(.horizontal) {
                Text(text)
                    .type(.code)
                    .foregroundStyle(Theme.Palette.codeText)
                    .padding(Theme.Space.lg)
                    .padding(.top, command == nil ? 0 : Theme.Space.md)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Palette.codeGround)
            // A shell command: Run (and Copy) in the block's corner and on a
            // long press; Run only opens the confirmation sheet.
            .overlay(alignment: .topTrailing) {
                if let command, let shellRun {
                    HStack(spacing: Theme.Space.xs) {
                        Button { Clip.copy(command) } label: { Image(systemName: "doc.on.doc") }
                            .accessibilityLabel("Copy command")
                        Button { shellRun.run(command) } label: { Label("Run", systemImage: "play.fill") }
                            .accessibilityLabel("Run command")
                    }
                    .font(.io(.caption).weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(Theme.Palette.link)
                    .padding(Theme.Space.xs)
                }
            }
            .contextMenu {
                if let command, let shellRun {
                    Button("Run…", systemImage: "play.fill") { shellRun.run(command) }
                    Button("Copy command", systemImage: "doc.on.doc") { Clip.copy(command) }
                }
            }
        case .item(let marker, let depth, let text):
            // The marker sits at the paragraph's edge; each level of
            // nesting moves one marker's width in.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.bullet(marker, depth))
                    .foregroundStyle(marker == "•" ? Theme.Palette.muted : tone ?? Theme.Palette.text)
                    .tabularDigits()
                    .frame(minWidth: Self.markerWidth, alignment: .leading)
                Text(inline(text, .prose))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, (Self.markerWidth + 6) * CGFloat(depth))
        case .quote(let text):
            Text(inline(text, .prose))
                .italic()
                .padding(.horizontal, 20)
                .padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: Theme.pick(3, mac: 2)).stroke(Theme.Palette.quoteEdge, lineWidth: 1))
                .padding(.horizontal, compact ? 12 : Theme.pick(40, mac: 0))
        case .table(let rows):
            table(rows)
        case .rule:
            Rectangle().fill(Theme.Palette.rule).frame(height: 1).frame(maxWidth: .infinity)
        }
    }

    static func role(_ level: Int) -> Theme.Role {
        switch level {
        case 1: .h1
        case 2: .h2
        case 3: .h3
        case 4: .h4
        default: .h5
        }
    }

    /// Plain markers: a bullet, then a hollow and a small square deeper;
    /// numbered lists keep their numbers.
    static func bullet(_ marker: String, _ depth: Int) -> String {
        guard marker == "•" else { return marker }
        return ["•", "◦", "▪"][depth % 3]
    }

    static let markerWidth: CGFloat = 14

    /// The repo's table style (`div.code-table`, global.css:124-186; the
    /// live site has no table): a framed grid, header in the link colour
    /// on a darker band, dashed rules between rows.
    private func table(_ rows: [[String]]) -> some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            CappedWidth(cap: Self.cellCap) {
                                Text(inline(cell, .code))
                                    .font(.role(.code).weight(index == 0 ? .semibold : .regular))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                                .foregroundStyle(index == 0 ? Theme.Palette.link : tone ?? Theme.Palette.text)
                                .padding(.vertical, Theme.pick(9, mac: 3))
                                .padding(.horizontal, Theme.Space.lg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(index == 0 ? Theme.Palette.tableHead : .clear)
                        }
                    }
                    if index < rows.count - 1 {
                        Line().stroke(Theme.Palette.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .frame(height: 1)
                    }
                }
            }
            .background(Theme.Palette.tableGround)
            .clipShape(.rect(cornerRadius: Theme.pick(4, mac: 2)))
            .overlay(RoundedRectangle(cornerRadius: Theme.pick(4, mac: 2)).stroke(Theme.Palette.border, lineWidth: 1))
            .padding(1)
        }
        .scrollIndicators(.visible)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        #if DEBUG
        // Scripted check: open wide tables scrolled to their right end.
        .defaultScrollAnchor(ProcessInfo.processInfo.environment["TMUX2_TEST_TABLE_END"] != nil ? .trailing : .leading)
        #endif
    }

    /// The widest a table cell gets before its text wraps.
    static let cellCap: CGFloat = 260

    private func inline(_ text: String, _ role: Theme.Role) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var parsed = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }
        // The site's inline code: light on slate, fixed width in any face.
        // 13/16 of the text around it is the browser's monospace quirk
        // with SF Mono beside SF; Iosevka has Aile's x-height, so on the
        // Mac it keeps the text's size (at 13/16 it read as small print).
        let size = role.points * Theme.pick(13.0 / 16, mac: 1)
        for run in parsed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            parsed[run.range].font = .mono(size, relativeTo: role.style)
            parsed[run.range].backgroundColor = Theme.Palette.inlineCode
            parsed[run.range].foregroundColor = Theme.Palette.inlineCodeText
        }
        for run in parsed.runs where run.link != nil {
            parsed[run.range].foregroundColor = Theme.Palette.link
            // A file path an agent named: linked in place; one the daemon
            // says is not there is struck through.
            if let url = run.link, let path = MediaPath.path(from: url) {
                if media == nil {
                    parsed[run.range].link = nil
                    parsed[run.range].foregroundColor = run.inlinePresentationIntent?.contains(.code) == true
                        ? Theme.Palette.inlineCodeText : nil
                } else if media?.state(path) == .missing {
                    parsed[run.range].foregroundColor = Theme.Palette.muted
                    parsed[run.range].strikethroughStyle = .single
                }
            }
        }
        if let glossaryScope { Notebook.shared.mark(&parsed, scope: glossaryScope) }
        return parsed
    }
}

private struct Line: Shape {
    func path(in rect: CGRect) -> Path {
        Path { $0.move(to: CGPoint(x: 0, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
    }
}

/// Proposes at most `cap` points of width to its content, so text wraps
/// there instead of running on in a sideways scroll view.
private struct CappedWidth: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified).width
        let width = min(ideal, cap, proposal.width ?? .infinity)
        return child.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
