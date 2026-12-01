import SwiftUI

// AskUserQuestion's pieces, shared by the answerable card (`RequestCard`)
// and the read-only question in the transcript (`AskedQuestionsView`).

extension EnvironmentValues {
    /// The open chat has an answerable question pending: the transcript's
    /// running AskUserQuestion points at the card instead of repeating it.
    @Entry var answerableQuestion = false
}

/// The question's `header` as a chip, its place among several, and
/// "choose any" for a multi-select. Nothing when there is nothing to say.
struct QuestionMeta: View {
    let question: AskQuestion
    var index = 0
    var count = 1

    var body: some View {
        if question.header != nil || count > 1 || question.multiSelect {
            HStack(spacing: Theme.Space.sm) {
                if let header = question.header {
                    Text(header)
                        .font(.sized(11.5, relativeTo: .caption).weight(.bold))
                        .tracking(0.8)
                        .textCase(.uppercase)
                        .lineLimit(1)
                        .foregroundStyle(Theme.Palette.input)
                        .padding(.horizontal, Theme.Space.sm)
                        .padding(.vertical, 3)
                        .background(Theme.Palette.input.opacity(0.12), in: .capsule)
                }
                if count > 1 {
                    Text("\(index + 1) of \(count)")
                }
                if question.multiSelect {
                    Text("Choose any")
                }
            }
            .font(.role(.small))
            .foregroundStyle(Theme.Palette.muted)
        }
    }
}

/// An option's label (bold) and description (muted), wrapping.
struct OptionText: View {
    let option: AskOption

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(option.label)
                .font(.role(.ui).weight(.bold))
                .foregroundStyle(Theme.Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = option.description {
                Text(detail)
                    .font(.role(.ui))
                    .foregroundStyle(Theme.Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The radio or checkbox in front of an option.
struct OptionMarker: View {
    let multi: Bool
    let on: Bool

    var body: some View {
        Image(systemName: multi ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
            .foregroundStyle(on ? Theme.Palette.primary : Theme.Palette.faint)
    }
}

/// An option's preview: a bordered block in the code face, line breaks as
/// written, URLs tappable. Prose wraps; a laid-out preview (a mockup, a
/// snippet) keeps its lines and scrolls sideways. Folded to
/// `PreviewText.foldLines` lines with "Show all" when longer; `forceOpen`
/// (the chosen option) shows it all.
struct PreviewBlock: View {
    let text: String
    var forceOpen = false

    @State private var open = PreviewBlock.testOpen
    @State private var fullHeight: CGFloat = 0
    @State private var foldedHeight: CGFloat = 0

    #if DEBUG
    static let testOpen = ProcessInfo.processInfo.environment["TMUX2_TEST_PREVIEW_OPEN"] != nil
    #else
    static let testOpen = false
    #endif

    private var code: Bool { PreviewText.looksLikeCode(text) }
    private var expanded: Bool { open || forceOpen }
    private var foldable: Bool { code ? PreviewText.head(text).cut : fullHeight > foldedHeight + 1 }
    private var styled: AttributedString { PreviewBlock.attributed(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if code { laidOut } else { prose }
            if foldable, !forceOpen {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    Label(open ? "Show less" : "Show all", systemImage: open ? "chevron.up" : "chevron.down")
                        .labelStyle(.titleAndIcon)
                        .font(.role(.meta).weight(.medium))
                        .foregroundStyle(Theme.Palette.link)
                        .frame(minHeight: Theme.pick(28, mac: 18))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.pick(10, mac: 6))
        .padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.small, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
            .stroke(Theme.Palette.border, lineWidth: 1))
    }

    /// Laid-out text gets no extra leading: box drawing joins up.
    private func face(_ text: Text, tight: Bool = false) -> some View {
        text.font(.role(.code))
            .lineSpacing(tight ? 0 : Theme.Role.code.lineSpacing)
            .foregroundStyle(Theme.Palette.text)
    }

    /// Wrapped; how tall it is whole and folded is measured, so "Show
    /// all" appears only when the fold hides something.
    private var prose: some View {
        face(Text(styled))
            .lineLimit(expanded ? nil : PreviewText.foldLines)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .background(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    face(Text(text))
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                    face(Text(text))
                        .lineLimit(PreviewText.foldLines)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { foldedHeight = $0 }
                }
                .hidden()
                .accessibilityHidden(true)
            }
    }

    /// Lines as written, scrolling sideways.
    private var laidOut: some View {
        let shown = expanded ? text : PreviewText.head(text).text
        return ScrollView(.horizontal) {
            face(Text(PreviewBlock.attributed(shown)), tight: true)
                .fixedSize(horizontal: true, vertical: true)
                .textSelection(.enabled)
                .padding(.bottom, 2)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    /// Plain text with its URLs as links.
    static func attributed(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        for (range, url) in PreviewText.links(text) {
            guard let span = Range<AttributedString.Index>(range, in: out) else { continue }
            out[span].link = url
            out[span].foregroundColor = Theme.Palette.link
            out[span].underlineStyle = .single
        }
        return out
    }
}

/// An AskUserQuestion call in the transcript, as a question to read, not
/// answer: the app cannot answer it (answered in the terminal, or still
/// open there). Once the result is in, the chosen options are marked.
struct AskedQuestionsView: View {
    let item: Item
    let questions: [AskQuestion]
    @Environment(\.answerableQuestion) private var answerable

    private var answers: [String: String] {
        guard let output = item.output, !output.isEmpty else { return [:] }
        return AskAnswers.parse(output, questions: questions)
    }

    var body: some View {
        let answers = answers
        if item.state == "running", answers.isEmpty, answerable {
            WorkLogLine(state: item.state, name: "Question", summary: "answer it in the card below", open: false) {}
                .allowsHitTesting(false)
                .frame(maxWidth: Theme.Measure.prose, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                status(answers)
                ForEach(Array(questions.enumerated()), id: \.element.question) { index, question in
                    asked(question, index: index, answer: answers[question.question])
                }
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Palette.card, in: .rect(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .stroke(Theme.Palette.border, lineWidth: 1))
            .frame(maxWidth: Theme.Measure.prose, alignment: .leading)
        }
    }

    /// Answered, still open in the terminal, or not answered (and why).
    @ViewBuilder private func status(_ answers: [String: String]) -> some View {
        let (text, symbol, tint): (String, String, Color) =
            if !answers.isEmpty { ("Answered", "checkmark.circle.fill", Theme.Palette.working) }
            else if item.state == "running" { ("Open in the terminal: answer it there", "hand.raised", Theme.Palette.needsInput) }
            else { ("Not answered", "xmark.circle", Theme.Palette.muted) }
        Label(text, systemImage: symbol)
            .font(.role(.meta).weight(.semibold))
            .foregroundStyle(tint)
        if answers.isEmpty, item.state != "running", let output = item.output, !output.isEmpty {
            Text(output)
                .font(.role(.meta))
                .foregroundStyle(Theme.Palette.muted)
                .lineLimit(3)
        }
    }

    private func asked(_ question: AskQuestion, index: Int, answer: String?) -> some View {
        let picked = answer.map { AskAnswers.picked($0, in: question) }
        return VStack(alignment: .leading, spacing: Theme.pick(7, mac: 4)) {
            QuestionMeta(question: question, index: index, count: questions.count)
            Text(question.question)
                .font(.role(.ui).weight(.semibold))
                .foregroundStyle(Theme.Palette.heading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ForEach(question.options, id: \.label) { option in
                let on = picked?.labels.contains(option.label) ?? false
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                        OptionMarker(multi: question.multiSelect, on: on)
                        OptionText(option: option)
                    }
                    if let preview = option.preview {
                        PreviewBlock(text: preview, forceOpen: on)
                    }
                }
                .padding(.horizontal, Theme.pick(12, mac: 8))
                .padding(.vertical, Theme.pick(10, mac: 4))
                .background(on ? Theme.Palette.primary.opacity(0.10) : Theme.Palette.ground,
                            in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .stroke(on ? Theme.Palette.primary : Theme.Palette.border, lineWidth: 1))
                .opacity(picked == nil || on ? 1 : 0.7)
            }
            if let other = picked?.other {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                    Image(systemName: "text.cursor").foregroundStyle(Theme.Palette.primary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Other answer").font(.role(.small)).foregroundStyle(Theme.Palette.muted)
                        Text(other).font(.role(.ui)).foregroundStyle(Theme.Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, Theme.pick(12, mac: 8))
                .padding(.vertical, Theme.pick(10, mac: 4))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Palette.primary.opacity(0.10), in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Palette.primary, lineWidth: 1))
            }
        }
    }
}
