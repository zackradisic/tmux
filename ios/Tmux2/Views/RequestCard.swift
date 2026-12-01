import SwiftUI

/// An owned agent's pending prompt, pinned above the composer: a tool
/// permission (Allow once, Allow for session, Deny with the composer's
/// text as the reason) or AskUserQuestion's questions.
struct RequestCard: View {
    let request: AgentRequest
    /// A terminal agent shows the same prompt in its terminal.
    var inTerminal = false
    @Binding var draft: String
    let answer: (RequestAnswer) async throws -> Void

    /// Question text to the chosen labels.
    @State private var chosen: [String: Set<String>] = [:]
    @State private var other: [String: String] = [:]
    @State private var showInput = false
    @State private var busy = false
    /// T3's collapsed card: one pill line, the conversation in view.
    @State private var folded = false
    @State private var problem: String?
    /// The questions' own height: the card is that tall, up to
    /// `maxCardHeight`, and scrolls past it.
    @State private var questionsHeight: CGFloat?

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.pick(9, mac: 5)) {
            if folded {
                foldedLine
            } else if request.isPermission {
                permission
            } else {
                // Questions can outgrow a phone: they scroll inside the
                // card past 60% of the screen.
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.pick(9, mac: 5)) { questions }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { questionsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: questionsHeight.map { min($0, maxCardHeight) })
            }
            if inTerminal, !folded {
                Text("Also asked in its terminal; the first answer wins.")
                    .font(.role(.small)).foregroundStyle(Theme.Palette.muted)
            }
            if let problem {
                Text(problem).font(.role(.meta)).foregroundStyle(Theme.Palette.danger)
            }
        }
        // T3's pending card: radius 20, hairline border, 14 of padding.
        .padding(Theme.pick(14, mac: 8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.card, in: .rect(cornerRadius: Theme.Radius.sheet, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous).stroke(Theme.Palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(Theme.pick(0.08, mac: 0)), radius: 12, y: 4)
        .padding(.horizontal, Theme.pick(10, mac: Theme.Space.gutter))
        .disabled(busy)
    }

    private var compact: Bool {
        #if os(iOS)
        width == .compact
        #else
        false
        #endif
    }

    private var maxCardHeight: CGFloat {
        #if os(iOS)
        (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.bounds.height ?? 800) * 0.55
        #else
        520
        #endif
    }

    private var foldedLine: some View {
        HStack(spacing: Theme.Space.sm) {
            eyebrow(request.isPermission ? "Approval needed" : "Input needed",
                    request.isPermission ? "exclamationmark.shield" : "questionmark.bubble",
                    request.isPermission ? Theme.Palette.warning : Theme.Palette.input)
            Text(request.isPermission ? (request.tool ?? "") : "\(request.questions.count) question\(request.questions.count == 1 ? "" : "s")")
                .font(.role(.meta)).foregroundStyle(Theme.Palette.muted).lineLimit(1)
            Spacer(minLength: 0)
            foldButton
        }
    }

    private var foldButton: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { folded.toggle() } } label: {
            Image(systemName: folded ? "chevron.up" : "chevron.down")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.Palette.muted)
                .frame(width: Theme.pick(28, mac: 18), height: Theme.pick(28, mac: 18))
                .background(Theme.Palette.raised, in: Theme.disc)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(folded ? "Show the request" : "Fold the request")
    }

    /// "APPROVAL NEEDED": 12 bold, uppercase, tracked.
    private func eyebrow(_ text: String, _ symbol: String, _ tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.sized(Theme.pick(12, mac: 10.5), relativeTo: .caption).weight(.bold))
            .tracking(Theme.pick(1.1, mac: 0.6))
            .textCase(.uppercase)
            .foregroundStyle(tint)
    }

    // MARK: Permission

    @ViewBuilder private var permission: some View {
        HStack(alignment: .firstTextBaseline) {
            eyebrow("Approval needed", "exclamationmark.shield", Theme.Palette.warning)
            Spacer()
            if request.input != nil {
                Button(showInput ? "Less" : "Details") { showInput.toggle() }
                    .buttonStyle(.borderless)
                    .font(.role(.meta))
            }
            foldButton
        }
        Text(request.title ?? "Allow \(request.tool ?? "this tool")?")
            .font(.sized(Theme.pick(18, mac: 14), relativeTo: .headline).weight(.bold))
            .foregroundStyle(Theme.Palette.heading)
            .lineLimit(2)
        if let detail = request.detail {
            Text(detail).font(.role(.ui)).lineSpacing(Theme.pick(4, mac: 1)).foregroundStyle(Theme.Palette.muted).lineLimit(3)
        }
        if let reason = request.reason, reason != request.detail {
            Text(reason).font(.role(.meta)).foregroundStyle(Theme.Palette.warning).lineLimit(3)
        }
        if let path = request.blockedPath {
            Label(path, systemImage: "folder.badge.minus").font(.role(.code)).lineLimit(1).truncationMode(.middle)
        }
        if let summary = request.summary {
            Text(summary)
                .font(.role(.code))
                .foregroundStyle(Theme.Palette.codeText)
                .lineLimit(showInput ? nil : 3)
                .textSelection(.enabled)
                .padding(Theme.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Palette.codeGround, in: .rect(cornerRadius: Theme.Radius.small))
        }
        if showInput || request.summary == nil, let input = request.input {
            ScrollView {
                Text(input).font(.role(.code)).foregroundStyle(Theme.Palette.codeText).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            .padding(Theme.Space.md)
            .background(Theme.Palette.codeGround, in: .rect(cornerRadius: Theme.Radius.small))
        }
        // T3 stacks them full width on a phone: Allow once, Allow for
        // session, Decline. Side by side where there is room.
        let layout = compact ? AnyLayout(VStackLayout(spacing: Theme.pick(7, mac: 4))) : AnyLayout(HStackLayout(spacing: Theme.pick(7, mac: 4)))
        layout {
            PillButton(title: "Allow once", tone: .primary) { decide("allow") }
                .keyboardShortcut(.defaultAction)
            if request.canAllowSession {
                // Claude proposed a rule ("always allow …") to apply.
                PillButton(title: "Allow for session", tone: .secondary) { decide("allow_session") }
            }
            PillButton(title: draft.isEmpty ? "Deny" : "Deny with message", tone: .danger) { decide("deny") }
        }
        .padding(.top, 3)
        if !draft.isEmpty {
            Text("Deny sends the message box as the reason.")
                .font(.role(.small)).foregroundStyle(Theme.Palette.muted)
        }
    }

    private func decide(_ decision: String) {
        let text = decision == "deny" ? draft : nil
        submit(RequestAnswer(request: request.id, decision: decision, text: text))
    }

    // MARK: Question

    @ViewBuilder private var questions: some View {
        HStack {
            eyebrow("Input needed", "questionmark.bubble", Theme.Palette.input)
            Spacer()
            foldButton
        }
        ForEach(Array(request.questions.enumerated()), id: \.element.question) { index, question in
            VStack(alignment: .leading, spacing: Theme.pick(7, mac: 4)) {
                QuestionMeta(question: question, index: index, count: request.questions.count)
                Text(question.question)
                    .font(.role(.prose).weight(.semibold))
                    .foregroundStyle(Theme.Palette.heading)
                    .fixedSize(horizontal: false, vertical: true)
                // T3's option rows: full width, radius 14, label bold,
                // description muted; chosen ones outlined in the primary.
                // A preview sits under its option, inside the outline,
                // outside the button (it has links and its own toggle).
                ForEach(question.options, id: \.label) { option in
                    let on = chosen[question.question, default: []].contains(option.label)
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Button { toggle(question, option.label) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                                OptionMarker(multi: question.multiSelect, on: on)
                                OptionText(option: option)
                            }
                            .frame(minHeight: 22)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .help(option.description ?? option.label)
                        if let preview = option.preview {
                            PreviewBlock(text: preview, forceOpen: on)
                        }
                    }
                    .padding(.horizontal, Theme.pick(12, mac: 8))
                    .padding(.vertical, Theme.pick(10, mac: 4))
                    .frame(minHeight: Theme.pick(42, mac: 24))
                    .background(on ? Theme.Palette.primary.opacity(0.10) : Theme.Palette.ground,
                                in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .stroke(on ? Theme.Palette.primary : Theme.Palette.border, lineWidth: 1))
                }
                TextField("Other answer", text: Binding(
                    get: { other[question.question] ?? "" },
                    set: { other[question.question] = $0 }), axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .font(.role(.ui))
                    .padding(.horizontal, Theme.pick(12, mac: 8))
                    .padding(.vertical, Theme.pick(10, mac: 4))
                    .frame(minHeight: Theme.pick(42, mac: 24))
                    .background(Theme.Palette.ground, in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Palette.border, lineWidth: 1))
            }
            .padding(.top, 4)
        }
        if request.questions.count > 1 {
            let answered = request.questions.filter { answerText($0) != nil }.count
            Text("\(answered) of \(request.questions.count) answered")
                .font(.role(.small)).foregroundStyle(Theme.Palette.muted)
                .padding(.top, 3)
        }
        PillButton(title: "Submit answers", tone: complete ? .primary : .secondary) { submitAnswers() }
            .disabled(!complete)
            .padding(.top, 3)
    }

    private func toggle(_ question: AgentRequest.Question, _ label: String) {
        var set = chosen[question.question, default: []]
        if question.multiSelect {
            if set.remove(label) == nil { set.insert(label) }
        } else {
            set = set.contains(label) ? [] : [label]
        }
        chosen[question.question] = set
    }

    /// Every question has a choice or typed text.
    private var complete: Bool {
        request.questions.allSatisfy { answerText($0) != nil }
    }

    /// The chosen labels in option order, then the typed text.
    private func answerText(_ question: AgentRequest.Question) -> String? {
        let set = chosen[question.question, default: []]
        var parts = question.options.map(\.label).filter(set.contains)
        if let typed = other[question.question]?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty {
            parts.append(typed)
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func submitAnswers() {
        var answers: [String: String] = [:]
        for question in request.questions {
            answers[question.question] = answerText(question)
        }
        submit(RequestAnswer(request: request.id, answers: answers))
    }

    private func submit(_ value: RequestAnswer) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await answer(value)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// T3's button: a full-width capsule, at least 42 tall, medium label.
struct PillButton: View {
    enum Tone { case primary, secondary, danger }

    let title: String
    let tone: Tone
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.role(.ui).weight(.medium))
                .foregroundStyle(enabled ? foreground : Theme.Palette.muted)
                .frame(maxWidth: Theme.pick(.infinity, mac: nil), minHeight: Theme.pick(42, mac: 24))
                .padding(.horizontal, Theme.pick(18, mac: 12))
                .background(enabled ? background : Theme.Palette.raised, in: Theme.pill)
                .overlay(Theme.pill.stroke(tone == .secondary ? Theme.Palette.border : .clear, lineWidth: 1))
                .contentShape(Theme.pill)
        }
        .buttonStyle(.plain)
    }

    private var background: Color {
        switch tone {
        case .primary: Theme.Palette.primary
        case .secondary: Theme.Palette.raised
        case .danger: Theme.Palette.dangerGround
        }
    }

    private var foreground: Color {
        switch tone {
        case .primary: .white
        case .secondary: Theme.Palette.text
        case .danger: Theme.Palette.danger
        }
    }
}
