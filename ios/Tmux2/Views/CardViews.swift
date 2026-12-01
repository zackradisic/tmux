import SwiftUI

// The Cards tab of the book-icon view (NotebookScreen): z3's Anki drafts,
// read, edited and sent through the Mac (Model/Cards.swift).

/// Every draft: its title, deck, cards and how many are in Anki, and the
/// agent that wrote it when an agent did.
struct CardsList: View {
    @Environment(Fleet.self) private var fleet
    private var cards: Cards { Cards.shared }
    @State private var creating = false
    /// A draft opened by a script (TMUX2_TEST_CARD).
    @State private var opened: String?

    var body: some View {
        List {
            if let problem = cards.listProblem {
                Text(problem).font(.io(.caption)).foregroundStyle(Theme.Palette.danger)
            }
            ForEach(cards.drafts) { draft in
                NavigationLink {
                    CardDraftView(name: draft.name)
                } label: {
                    DraftRow(draft: draft, agentTitle: agentTitle(draft.agent))
                }
                .listRowBackground(Color.clear)
            }
            if cards.loaded, cards.drafts.isEmpty, cards.listProblem == nil {
                Text("No card drafts yet. Long-press a message in a chat and choose Make card, or tap +.")
                    .font(.io(.footnote)).foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.ground)
        .refreshable { await cards.load() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New draft", systemImage: "plus") { creating = true }
            }
        }
        .sheet(isPresented: $creating) { CardEditor(name: nil, text: CardEditor.scaffold(""), agent: nil) }
        .task(id: fleet.daemon?.state == .online) {
            cards.source = fleet.daemon
            await cards.load()
        }
        .navigationDestination(item: $opened) { CardDraftView(name: $0) }
        #if DEBUG
        .task {
            guard let name = ProcessInfo.processInfo.environment["TMUX2_TEST_CARD"] else { return }
            try? await Task.sleep(for: .seconds(1.5))
            opened = name
        }
        #endif
    }

    private func agentTitle(_ id: String?) -> String? {
        guard let id else { return nil }
        return fleet.agents.first { $0.id == id }?.title ?? String(id.split(separator: ":").last?.prefix(8) ?? "")
    }
}

private struct DraftRow: View {
    let draft: Cards.Draft
    let agentTitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(draft.label).font(.io(.body).weight(.medium)).lineLimit(2)
            HStack(spacing: 6) {
                if !draft.deck.isEmpty {
                    Label(draft.deck, systemImage: "rectangle.stack").lineLimit(1)
                }
                Text("\(draft.cards) card\(draft.cards == 1 ? "" : "s")")
                if draft.sent > 0 {
                    Label("\(draft.sent) sent", systemImage: "checkmark.circle")
                        .foregroundStyle(draft.sent == draft.cards ? Theme.Palette.working : .secondary)
                }
            }
            .font(.io(.caption)).foregroundStyle(.secondary)
            if let agentTitle {
                Label("Drafted by \(agentTitle)", systemImage: "sparkles")
                    .font(.io(.caption2)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// One draft: each card's front and back as markdown, with its deck, tags
/// and whether it is in Anki; send one or all through the Mac's Anki.
struct CardDraftView: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    private var cards: Cards { Cards.shared }

    @State private var file: Cards.File?
    @State private var problem: String?
    @State private var results: [Int: Cards.SendResult] = [:]
    @State private var sending: Set<Int> = []
    @State private var sendingAll = false
    /// "" sends each card to its own deck.
    @State private var deck = ""
    /// Anki was closed on the Mac: said once, with Retry; nothing loops.
    @State private var closed: (message: String, retry: Retry)?
    @State private var editing = false
    @State private var confirmingDelete = false

    enum Retry { case card(Int), all }

    var body: some View {
        List {
            if let closed {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(closed.message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text("Open Anki on the Mac, then retry.").font(.io(.caption)).foregroundStyle(.secondary)
                        HStack {
                            Button("Retry") { retry(closed.retry) }.buttonStyle(.borderedProminent)
                            Button("Dismiss") { self.closed = nil }.buttonStyle(.bordered)
                        }
                    }
                }
            }
            if let problem {
                Text(problem).font(.io(.footnote)).foregroundStyle(Theme.Palette.danger).textSelection(.enabled)
            }
            if let file {
                if file.cards.isEmpty {
                    Text("No cards: a card starts at a line `Q:` and its answer at `A:`. Tap Edit.")
                        .font(.io(.footnote)).foregroundStyle(.secondary)
                }
                ForEach(Array(file.cards.enumerated()), id: \.offset) { index, card in
                    Section {
                        cardView(index, card)
                    } header: {
                        cardHeader(index, card)
                    }
                }
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.ground)
        .navigationTitle(name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Deck", selection: $deck) {
                        Text("Each card's own deck").tag("")
                        ForEach(cards.decks, id: \.self) { Text($0).tag($0) }
                    }
                    Button("Send all to Anki", systemImage: "paperplane") { sendAll() }
                        .disabled(sendingAll || file?.cards.isEmpty != false)
                    Divider()
                    Button("Edit", systemImage: "pencil") { editing = true }
                    Button("Delete draft", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                } label: {
                    if sendingAll { ProgressView() } else { Label("Actions", systemImage: "ellipsis.circle") }
                }
            }
        }
        .confirmationDialog("Delete \(name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { delete() }
        } message: {
            Text("The file is removed from the Mac. Cards already in Anki stay there.")
        }
        .sheet(isPresented: $editing, onDismiss: { Task { await reload() } }) {
            if let file { CardEditor(name: file.name, text: file.text, agent: nil, base: file.version) }
        }
        .task { await reload() }
        .task {
            // The decks for the picker; Anki closed only empties it here.
            try? await cards.loadDecks()
        }
        .onChange(of: cards.revision) { Task { await reload() } }
        #if DEBUG
        .task {
            // TMUX2_TEST_CARD_SEND=0|all: press Send on that card (the fake daemon only).
            guard let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_CARD_SEND"] else { return }
            try? await Task.sleep(for: .seconds(2))
            if spec == "all" { sendAll() } else if let i = Int(spec) { send(i) }
        }
        #endif
    }

    private func cardHeader(_ index: Int, _ card: Cards.Card) -> some View {
        HStack(spacing: 6) {
            Text("Card \(index + 1)")
            Text("·")
            Text(card.deck.isEmpty ? "Default" : card.deck).lineLimit(1)
            if !card.tags.isEmpty {
                Text(card.tags.map { "#\($0)" }.joined(separator: " ")).lineLimit(1)
            }
            Spacer()
            if card.anki != nil {
                Label("In Anki", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.Palette.working)
            }
        }
        .font(.io(.caption))
        .textCase(nil)
    }

    @ViewBuilder
    private func cardView(_ index: Int, _ card: Cards.Card) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Front").font(.io(.caption2).weight(.semibold)).foregroundStyle(.secondary)
            MarkdownView(text: card.q.isEmpty ? "*(empty)*" : card.q)
            Divider()
            Text("Back").font(.io(.caption2).weight(.semibold)).foregroundStyle(.secondary)
            MarkdownView(text: card.a.isEmpty ? "*(empty)*" : card.a)
        }
        .listRowBackground(Theme.Palette.raised)
        HStack {
            if let result = results[index] {
                if let error = result.error {
                    Text(error).font(.io(.caption)).foregroundStyle(Theme.Palette.danger)
                } else {
                    Text(result.updated ? "Updated in Anki" : "Added to \(result.deck ?? "Anki")")
                        .font(.io(.caption)).foregroundStyle(Theme.Palette.working)
                }
            }
            Spacer()
            if sending.contains(index) {
                ProgressView()
            } else {
                Button(card.anki == nil ? "Send to Anki" : "Send again", systemImage: "paperplane") { send(index) }
                    .buttonStyle(.bordered)
                    .disabled(sendingAll)
            }
        }
        .listRowBackground(Theme.Palette.raised)
    }

    private func reload() async {
        do {
            file = try await cards.get(name)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func retry(_ what: Retry) {
        closed = nil
        switch what {
        case .card(let i): send(i)
        case .all: sendAll()
        }
    }

    private func send(_ index: Int) {
        guard !sending.contains(index) else { return }
        sending.insert(index)
        Task {
            defer { sending.remove(index) }
            await run(.card(index)) { try await cards.send(name, card: index, deck: deck) }
        }
    }

    private func sendAll() {
        guard !sendingAll else { return }
        sendingAll = true
        Task {
            defer { sendingAll = false }
            await run(.all) { try await cards.send(name, card: nil, deck: deck) }
        }
    }

    private func run(_ what: Retry, _ op: () async throws -> [Cards.SendResult]) async {
        do {
            for result in try await op() { results[result.card] = result }
            problem = nil
            closed = nil
            await reload()
        } catch where Cards.ankiClosed(error) {
            closed = (error.localizedDescription, what)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func delete() {
        Task {
            do {
                try await cards.delete(name, base: file?.version)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// The raw draft, as z3 writes it (`Q:`/`A:` cards, `deck:`/`tags:` lines).
/// A new draft gets a name; saving an existing one passes the version it
/// was read at, and a change on the Mac meanwhile shows both texts to
/// choose from.
struct CardEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Fleet.self) private var fleet
    /// nil: a new draft.
    let name: String?
    @State var text: String
    /// The chat it came from (shown in the title only).
    let agent: String?
    @State var base: String? = nil

    @State private var newName = ""
    @State private var problem: String?
    @State private var saving = false
    @State private var conflict: Cards.Conflict?

    init(name: String?, text: String, agent: String?, base: String? = nil) {
        self.name = name
        _text = State(initialValue: text)
        self.agent = agent
        _base = State(initialValue: base)
    }

    /// A card from a message: the question for him to write, the message
    /// as the answer.
    static func scaffold(_ message: String) -> String {
        let answer = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Q: \nA: \(answer)\n"
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                if name == nil {
                    TextField("File name", text: $newName)
                        .modifier(PlainTyping())
                        .font(.code(.callout))
                        .padding(8)
                        .background(Theme.Palette.raised, in: .rect(cornerRadius: 8))
                }
                if let conflict {
                    ConflictPanel(conflict: conflict, mine: text) { keepMine in
                        if keepMine {
                            base = conflict.version
                            self.conflict = nil
                            save()
                        } else {
                            text = conflict.theirs
                            base = conflict.version
                            self.conflict = nil
                        }
                    }
                } else {
                    TextEditor(text: $text)
                        .font(.code(.callout))
                        .modifier(PlainTyping())
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(Theme.Palette.raised, in: .rect(cornerRadius: 8))
                }
                Text("A card starts at `Q:`, its answer at `A:`. Lines `deck:` and `tags:` above the first card set them for all cards; under a card, for that card.")
                    .font(.io(.caption2)).foregroundStyle(.secondary)
                if let problem {
                    Text(problem).font(.io(.footnote)).foregroundStyle(Theme.Palette.danger).textSelection(.enabled)
                }
            }
            .padding()
            .background(Theme.Palette.ground)
            .navigationTitle(name ?? "New card draft")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else { Button("Save") { save() }.disabled(conflict != nil) }
                }
            }
            .onAppear {
                if Cards.shared.source == nil { Cards.shared.source = fleet.daemon }
                if name == nil, newName.isEmpty { newName = Cards.shared.newName(text.replacingOccurrences(of: "Q:", with: "").replacingOccurrences(of: "A:", with: "")) }
            }
            #if DEBUG
            .task {
                // TMUX2_TEST_CARD_SAVE=1: press Save (the fake daemon only).
                guard ProcessInfo.processInfo.environment["TMUX2_TEST_CARD_SAVE"] != nil else { return }
                try? await Task.sleep(for: .seconds(1.5))
                save()
            }
            #endif
        }
    }

    private func save() {
        let target = name ?? newName.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { problem = "Give the draft a file name."; return }
        saving = true
        Task {
            defer { saving = false }
            do {
                // A new draft must not replace a file of that name: the list
                // version "none" makes the daemon refuse a file that exists.
                switch try await Cards.shared.put(target, text, base: name == nil ? "none" : base) {
                case .saved:
                    dismiss()
                case .conflict(let found):
                    if name == nil {
                        problem = "\(found.name) already exists on the Mac: pick another name."
                    } else {
                        conflict = found
                    }
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// The draft changed on the Mac while it was being edited: both texts,
/// then keep this one (written over theirs) or take theirs.
private struct ConflictPanel: View {
    let conflict: Cards.Conflict
    let mine: String
    let choose: (_ keepMine: Bool) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Label("\(conflict.name) changed on the Mac while you edited it.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.io(.subheadline))
                text("Yours", mine)
                text("On the Mac now", conflict.theirs)
                HStack {
                    Button("Keep mine") { choose(true) }.buttonStyle(.borderedProminent)
                    Button("Take theirs") { choose(false) }.buttonStyle(.bordered)
                }
            }
        }
    }

    private func text(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.io(.caption).weight(.semibold)).foregroundStyle(.secondary)
            Text(body.isEmpty ? "(empty)" : body)
                .font(.code(.caption))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Theme.Palette.raised, in: .rect(cornerRadius: 8))
        }
    }
}

/// No capitals or autocorrection: file names and z3's raw format.
private struct PlainTyping: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        content.autocorrectionDisabled()
        #endif
    }
}
