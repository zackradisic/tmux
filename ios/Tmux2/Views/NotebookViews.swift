import SwiftUI

// Notes and the glossary (Model/Notebook.swift) on the phone: one screen
// with a Notes | Terms switch, reached by a button from a chat and from the
// agent list (NotebookButton). `NotebookScreen` is a self-contained view
// (its own NavigationStack), so the unfolded Duo can later show it in a
// column beside the chat instead of as a sheet.

extension EnvironmentValues {
    /// Tapping a term or a note link in prose (MarkdownView) asks this.
    @Entry var notebookOpen: NotebookOpen? = nil
    /// Underline this glossary's terms in prose (a chat: its agent's; a
    /// note: its source agent's, else global); nil: none.
    @Entry var glossaryScope: Notebook.Scope? = nil
    /// A message's long-press menu: Capture note, Define term (SessionView).
    @Entry var notebookActions: NotebookActions? = nil
}

struct NotebookOpen {
    let open: @MainActor (URL) -> Void
}

struct NotebookActions {
    let capture: @MainActor (_ text: String, _ message: String?) -> Void
    let define: @MainActor (_ text: String) -> Void
    /// A new Anki draft from the message (Cards).
    var makeCard: (@MainActor (_ text: String) -> Void)? = nil
    /// "Fork from here": the message's item key (Claude rows only).
    var fork: (@MainActor (_ key: String) -> Void)? = nil
}

/// `z3term:<id>` and `z3note:<title>` links inside rendered markdown.
enum NotebookLink: Equatable {
    case term(String)
    case note(String)

    init?(_ url: URL) {
        let rest = url.absoluteString.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        let value = rest.removingPercentEncoding ?? rest
        switch url.scheme {
        case "z3term": self = .term(value)
        case "z3note": self = .note(value)
        default: return nil
        }
    }

    var url: URL? {
        switch self {
        case .term(let id): URL(string: "z3term:" + (id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id))
        case .note(let title): URL(string: "z3note:" + (title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? title))
        }
    }

    /// `[[Target|shown]]` as `shown`, for a one-line preview.
    static func plainWikilinks(_ text: String) -> String {
        guard text.contains("[[") else { return text }
        let re = try! NSRegularExpression(pattern: #"\[\[(?:[^\]\|\n]+\|)?([^\]\n]*)\]\]"#)
        return re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "$1")
    }

    /// `[[Target|shown]]` / `[[Target]]` as markdown links to the target.
    static func linkingWikilinks(_ text: String) -> String {
        guard text.contains("[[") else { return text }
        let re = try! NSRegularExpression(pattern: #"\[\[([^\]\|\n]+)(?:\|([^\]\n]*))?\]\]"#)
        let ns = text as NSString
        var out = ""
        var at = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            let target = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let shown = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : target
            if let url = NotebookLink.note(target).url {
                out += "[\(shown.replacingOccurrences(of: "]", with: "\\]"))](\(url.absoluteString))"
            } else {
                out += shown
            }
            at = m.range.location + m.range.length
        }
        out += ns.substring(from: at)
        return out
    }
}

/// The button that switches to Notes / Terms (a chat's bar, the list's bar).
struct NotebookButton: View {
    @Binding var showing: NotebookScreen.Tab?

    var body: some View {
        Menu {
            Button("Notes", systemImage: "note.text") { showing = .notes }
            Button("Terms", systemImage: "character.book.closed") { showing = .terms }
        } label: {
            Label("Notes and terms", systemImage: "book.closed")
        } primaryAction: {
            showing = .notes
        }
        .accessibilityLabel("Notes and terms")
    }
}

// MARK: The screen

struct NotebookScreen: View {
    enum Tab: String, Identifiable, Hashable { case notes, terms, cards; var id: String { rawValue } }
    enum Route: Hashable { case note(String), terms(Notebook.Scope) }

    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State var tab: Tab
    /// The chat this was opened from: new terms name it as their source.
    var agent: String? = nil
    @State private var path: [Route] = []
    @State private var termShown: ShownTerm?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch tab {
                case .notes: NotesList()
                case .terms: TermsList(scope: agent.map { .agent($0) } ?? .global, agent: agent)
                case .cards: CardsList()
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .note(let id): NoteDetail(id: id)
                case .terms(let scope): TermsList(scope: scope, agent: nil)
                }
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Show", selection: $tab) {
                        Text("Notes").tag(Tab.notes)
                        Text("Terms").tag(Tab.terms)
                        Text("Cards").tag(Tab.cards)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 250)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .environment(\.notebookOpen, NotebookOpen { url in open(url) })
        .sheet(item: $termShown) { TermSheet(term: $0.term, scope: $0.scope, agent: agent) }
        .task { Notebook.shared.source = fleet.daemon }
        #if DEBUG
        .task {
            // TMUX2_TEST_NOTEBOOK=note:<title>: that note open; TMUX2_TEST_ADDTERM: the new term form.
            let env = ProcessInfo.processInfo.environment
            try? await Task.sleep(for: .seconds(1.5))
            if let spec = env["TMUX2_TEST_NOTEBOOK"], spec.hasPrefix("note:"),
               let note = Notebook.shared.resolve(String(spec.dropFirst(5))) { path.append(.note(note.id)) }
            if let id = env["TMUX2_TEST_TERM"], tab == .terms { termShown = ShownTerm.find(id, agent.map { .agent($0) } ?? .global) }
            if let root = env["TMUX2_TEST_ROOT"] { path.append(.terms(.cwd(root))) }
        }
        #endif
    }

    private func open(_ url: URL) {
        switch NotebookLink(url) {
        case .term(let id): termShown = ShownTerm.find(id, agent.map { .agent($0) } ?? .global)
        case .note(let target):
            if let note = Notebook.shared.resolve(target) { path.append(.note(note.id)) }
        case nil: break
        }
    }
}

// MARK: Notes

struct NotesList: View {
    private var book: Notebook { Notebook.shared }
    @State private var query = ""

    var body: some View {
        List {
            if let problem = book.notesProblem {
                Text(problem).font(.io(.caption)).foregroundStyle(Theme.Palette.danger)
            }
            ForEach(book.notes) { note in
                NavigationLink(value: NotebookScreen.Route.note(note.id)) { NoteRow(note: note) }
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.ground)
        .overlay {
            if book.notes.isEmpty && !book.loadingNotes && book.notesProblem == nil {
                ContentUnavailableView(query.isEmpty ? "No notes yet" : "No notes match", systemImage: "note.text",
                                       description: Text(query.isEmpty ? "Long-press a message in a chat and choose Capture note." : ""))
            }
        }
        .searchable(text: $query, prompt: "Search notes")
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            await book.loadNotes(query: query)
        }
        .refreshable { await book.loadNotes(query: query) }
        .navigationTitle("Notes")
    }
}

private struct NoteRow: View {
    let note: Notebook.Note

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(note.title).font(.io(.headline)).foregroundStyle(Theme.Palette.heading).lineLimit(1)
                Spacer()
                Text(note.created.formatted(date: .abbreviated, time: .omitted)).font(.io(.caption)).foregroundStyle(Theme.Palette.faint)
            }
            if !note.firstLine.isEmpty {
                Text(NotebookLink.plainWikilinks(note.firstLine)).font(.io(.subheadline)).foregroundStyle(Theme.Palette.muted).lineLimit(2)
            }
            HStack(spacing: 6) {
                if note.pending { Label("formatting", systemImage: "hourglass").foregroundStyle(Theme.Palette.warning) }
                if note.status == "failed" { Label("failed", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.Palette.danger) }
                if let from = note.agentTitle ?? note.project { Text(from).lineLimit(1) }
            }
            .font(.io(.caption))
            .foregroundStyle(Theme.Palette.faint)
        }
        .padding(.vertical, 2)
    }
}

struct NoteDetail: View {
    let id: String
    @Environment(\.dismiss) private var dismiss
    private var book: Notebook { Notebook.shared }
    @State private var note: Notebook.Note?
    @State private var problem: String?
    @State private var showOriginal = false
    @State private var editing = false
    @State private var confirmDelete = false

    var body: some View {
        ScrollView {
            if let note {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(note.title).font(.role(.h2)).foregroundStyle(Theme.Palette.heading).textSelection(.enabled)
                    meta(note)
                    if note.pending {
                        Label("The model is still formatting this note.", systemImage: "hourglass")
                            .font(.io(.caption)).foregroundStyle(Theme.Palette.warning)
                    }
                    if let error = note.error {
                        HStack {
                            Label(error, systemImage: "exclamationmark.triangle").font(.io(.caption)).foregroundStyle(Theme.Palette.danger)
                            if note.status == "failed" {
                                Button("Retry") { Task { try? await book.retry(note) } }.font(.io(.caption))
                            }
                        }
                    }
                    MarkdownView(text: NotebookLink.linkingWikilinks(note.text))
                        // The note's own agent's glossary (its repo's terms), else global.
                        .environment(\.glossaryScope, Self.scope(note))
                        .task(id: note.agent) { await Notebook.shared.loadTerms(Self.scope(note)) }
                    if let original = note.original, !original.isEmpty {
                        DisclosureGroup("Show original", isExpanded: $showOriginal) {
                            Text(original).font(.role(.code)).foregroundStyle(Theme.Palette.muted)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, Theme.Space.sm)
                        }
                        .font(.io(.subheadline))
                    }
                    refs("Links", note.links)
                    refs("Backlinks", note.backlinks)
                }
                .padding(Theme.Space.gutter)
                .frame(maxWidth: Theme.Measure.chat, alignment: .leading)
                .frame(maxWidth: .infinity)
            } else if let problem {
                Notice(symbol: "exclamationmark.triangle", title: "Could not load the note", detail: problem)
            } else {
                ProgressView().padding(.top, Theme.Space.section)
            }
        }
        .background(Theme.Palette.ground)
        .navigationTitle(note?.title ?? "Note")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let note {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Edit", systemImage: "pencil") { editing = true }
                    Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .confirmationDialog("Delete this note?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                guard let note else { return }
                Task {
                    do { try await book.delete(note); dismiss() } catch { problem = error.localizedDescription }
                }
            }
        } message: {
            Text("It moves to the notes folder's .trash.")
        }
        .sheet(isPresented: $editing) {
            if let note { NoteEditor(note: note) { self.note = $0 } }
        }
        // A capture's job, an edit elsewhere: fetch it again.
        .task(id: book.noteRevision) { await load() }
    }

    static func scope(_ note: Notebook.Note) -> Notebook.Scope { note.agent.map { .agent($0) } ?? .global }

    private func load() async {
        do { note = try await book.note(id); problem = nil } catch { if note == nil { problem = error.localizedDescription } }
    }

    private func meta(_ note: Notebook.Note) -> some View {
        let parts = [note.created.formatted(date: .abbreviated, time: .shortened), note.agentTitle, note.project].compactMap { $0 }
        return Text(parts.joined(separator: " · ")).font(.io(.caption)).foregroundStyle(Theme.Palette.faint)
    }

    @ViewBuilder private func refs(_ title: String, _ refs: [Notebook.Note.Ref]) -> some View {
        if !refs.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(title).font(.io(.subheadline).weight(.semibold)).foregroundStyle(Theme.Palette.muted)
                ForEach(Array(refs.enumerated()), id: \.offset) { _, ref in
                    if let id = ref.id {
                        NavigationLink(value: NotebookScreen.Route.note(id)) { refRow(ref) }.buttonStyle(.plain)
                    } else {
                        refRow(ref).opacity(0.5)
                    }
                }
            }
            .padding(.top, Theme.Space.lg)
        }
    }

    private func refRow(_ ref: Notebook.Note.Ref) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ref.title + (ref.missing ? " (missing)" : "")).font(.io(.body)).foregroundStyle(Theme.Palette.link)
            if !ref.firstLine.isEmpty {
                Text(NotebookLink.plainWikilinks(ref.firstLine)).font(.io(.caption)).foregroundStyle(Theme.Palette.muted).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.sm)
        .background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.card))
    }
}

/// Plain markdown: the title and the body above `Related:`.
private struct NoteEditor: View {
    let note: Notebook.Note
    let saved: (Notebook.Note) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                TextField("Title", text: $title).font(.io(.headline))
                    .padding(Theme.Space.sm).background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.small))
                TextEditor(text: $text).font(.code(.body)).scrollContentBackground(.hidden)
                    .padding(Theme.Space.xs).background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.small))
                if let problem { Text(problem).font(.io(.caption)).foregroundStyle(Theme.Palette.danger) }
            }
            .padding(Theme.Space.gutter)
            .navigationTitle("Edit note")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save() }.disabled(saving || title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onAppear { title = note.title; text = note.text }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                let new = try await Notebook.shared.update(note, title: title == note.title ? nil : title,
                                                           body: text == note.text ? nil : text)
                saved((try? await Notebook.shared.note(new.id)) ?? new)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// From a chat: the message's text (trim it to the part you want), optional
/// instructions for the model, then the note as the daemon has it: pending
/// until its job's event says ready.
struct CaptureSheet: View {
    let agent: String?
    let message: String?
    @State var text: String
    @Environment(\.dismiss) private var dismiss
    @State private var instructions = ""
    @State private var captured: String?
    @State private var busy = false
    @State private var problem: String?
    private var book: Notebook { Notebook.shared }

    var body: some View {
        NavigationStack {
            Group {
                if let id = captured { result(id) } else { form }
            }
            .padding(Theme.Space.gutter)
            .frame(maxHeight: .infinity, alignment: .top)
            .navigationTitle("Capture note")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(captured == nil ? "Cancel" : "Done") { dismiss() } }
                if captured == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(busy ? "Capturing…" : "Capture") { capture() }
                            .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }

    #if DEBUG
    /// TMUX2_TEST_CAPTURE_GO: press Capture once the sheet shows.
    private var autoCapture: Bool { ProcessInfo.processInfo.environment["TMUX2_TEST_CAPTURE_GO"] != nil }
    #endif

    private var form: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Text (trim it to the part to keep)").font(.io(.caption)).foregroundStyle(Theme.Palette.muted)
            TextEditor(text: $text).font(.io(.body)).scrollContentBackground(.hidden)
                .padding(Theme.Space.xs).background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.small))
                .frame(minHeight: 160)
            Text("Instructions (optional)").font(.io(.caption)).foregroundStyle(Theme.Palette.muted)
            TextField("e.g. keep only the formula", text: $instructions, axis: .vertical).lineLimit(1...4)
                .padding(Theme.Space.sm).background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.small))
            if let problem { Text(problem).font(.io(.caption)).foregroundStyle(Theme.Palette.danger) }
        }
        #if DEBUG
        .task { if autoCapture { try? await Task.sleep(for: .seconds(1)); capture() } }
        #endif
    }

    @ViewBuilder private func result(_ id: String) -> some View {
        let note = book.notes.first { $0.id == id }
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if let note {
                HStack(spacing: Theme.Space.sm) {
                    if note.pending { ProgressView() } else if note.status == "failed" {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.Palette.danger)
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                    }
                    Text(note.pending ? "Saved; the model is titling and linking it…" : note.status == "failed" ? (note.error ?? "The model job failed") : "Ready")
                        .font(.io(.subheadline)).foregroundStyle(Theme.Palette.muted)
                }
                Text(note.title).font(.role(.h3)).foregroundStyle(note.provisionalTitle ? Theme.Palette.muted : Theme.Palette.heading)
                Text(note.firstLine).font(.io(.body)).foregroundStyle(Theme.Palette.text).lineLimit(6)
            }
        }
    }

    private func capture() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let note = try await book.capture(text: text, agent: agent, message: message, instructions: instructions)
                captured = note.id
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

// MARK: Terms

/// A term and the glossary it was found in (for Edit and Delete).
struct ShownTerm: Identifiable {
    let term: Notebook.Term
    let scope: Notebook.Scope
    var id: String { term.id }

    /// In `scope`'s glossary first, then the global one.
    @MainActor static func find(_ id: String, _ scope: Notebook.Scope) -> ShownTerm? {
        let book = Notebook.shared
        if let t = book.glossary(scope).term(id) { return ShownTerm(term: t, scope: scope) }
        if let t = book.glossary(.global).term(id) { return ShownTerm(term: t, scope: .global) }
        return nil
    }
}

/// One glossary: a repo's own terms under its name first (an agent's or a
/// folder's glossary), then the global ones; on the global one, the repos
/// that have a glossary, each a tap away.
struct TermsList: View {
    let scope: Notebook.Scope
    var agent: String?
    private var book: Notebook { Notebook.shared }
    private var g: Notebook.Glossary { book.glossary(scope) }
    @State private var query = ""
    @State private var shown: Notebook.Term?
    @State private var adding = false

    private func rows(_ terms: [Notebook.Term]) -> [Notebook.Term] {
        let words = query.lowercased().split(separator: " ")
        return terms
            .filter { t in words.allSatisfy { (t.term + " " + t.def + " " + t.match.map(\.typed).joined(separator: " ")).lowercased().contains($0) } }
            .sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
    }

    var body: some View {
        List {
            if let problem = g.problem {
                Text(problem).font(.io(.caption)).foregroundStyle(Theme.Palette.danger)
            }
            ForEach(g.warnings, id: \.self) { Text($0).font(.io(.caption)).foregroundStyle(Theme.Palette.warning) }
            if let repo = g.repoName {
                Section { ForEach(rows(g.local)) { row($0) } } header: {
                    header(repo, g.local.isEmpty ? "no terms of its own yet" : nil)
                }
            }
            Section { ForEach(rows(g.global)) { row($0) } } header: {
                if g.localRoot != nil { header("Global", nil) }
            }
            if scope == .global, !book.roots.isEmpty {
                Section {
                    ForEach(book.roots, id: \.self) { root in
                        NavigationLink(value: NotebookScreen.Route.terms(.cwd(root))) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text((root as NSString).lastPathComponent).font(.io(.headline)).foregroundStyle(Theme.Palette.heading)
                                Text((root as NSString).abbreviatingWithTildeInPath).font(.io(.caption)).foregroundStyle(Theme.Palette.faint)
                            }
                        }
                        .listRowBackground(Color.clear)
                    }
                } header: { header("Repository glossaries", nil) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.ground)
        .overlay {
            if g.terms.isEmpty && g.problem == nil && (scope != .global || book.roots.isEmpty) {
                ContentUnavailableView("No terms yet", systemImage: "character.book.closed",
                                       description: Text("Add one with +, or long-press a message and choose Define term."))
            }
        }
        .searchable(text: $query, prompt: "Search terms")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("Add term", systemImage: "plus") { adding = true } }
        }
        .sheet(item: $shown) { TermSheet(term: $0, scope: scope, agent: agent) }
        .sheet(isPresented: $adding) { TermForm(term: nil, scope: scope, prefill: "", context: "", agent: agent) }
        .navigationTitle(g.repoName ?? "Terms")
    }

    private func load() async {
        await book.loadTerms(scope)
        if scope == .global { await book.loadRoots() }
    }

    private func header(_ title: String, _ note: String?) -> some View {
        HStack {
            Text(title).font(.io(.subheadline).weight(.semibold)).foregroundStyle(Theme.Palette.muted)
            if let note { Text(note).font(.io(.caption)).foregroundStyle(Theme.Palette.faint) }
        }
    }

    private func row(_ term: Notebook.Term) -> some View {
        Button { shown = term } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(term.term).font(.io(.headline)).foregroundStyle(Theme.Palette.heading)
                Text(Transcript.plain(term.def)).font(.io(.subheadline)).foregroundStyle(Theme.Palette.muted).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
    }
}

/// A term tapped in prose or in the list: its definition, Edit, Delete.
struct TermSheet: View {
    @State var term: Notebook.Term
    let scope: Notebook.Scope
    var agent: String?
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var confirmDelete = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(term.term).font(.role(.h2)).foregroundStyle(Theme.Palette.heading)
                    if term.match.count > 1 || term.match.first != .lit(term.term) {
                        Text("Matches " + term.match.map(\.typed).joined(separator: ", ") + (term.caseSensitive ? " (case)" : ""))
                            .font(.io(.caption)).foregroundStyle(Theme.Palette.faint)
                    }
                    MarkdownView(text: term.def.isEmpty ? "_No definition yet._" : term.def)
                    let meta = [term.scope == "local" ? "This repo's glossary" : "Global glossary",
                                term.source.isEmpty ? nil : "From " + term.source, term.updated.isEmpty ? nil : "Updated " + Self.date(term.updated)]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !meta.isEmpty { Text(meta).font(.io(.caption)).foregroundStyle(Theme.Palette.faint) }
                    if let problem { Text(problem).font(.io(.caption)).foregroundStyle(Theme.Palette.danger) }
                }
                .padding(Theme.Space.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Edit", systemImage: "pencil") { editing = true }
                    Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .presentationDetents([.medium, .large])
        .confirmationDialog("Delete \u{201C}\(term.term)\u{201D}?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    do { try await Notebook.shared.delete(term, in: scope); dismiss() } catch { problem = error.localizedDescription }
                }
            }
        }
        .sheet(isPresented: $editing, onDismiss: {
            if let fresh = Notebook.shared.glossary(scope).term(term.id) { term = fresh }
        }) {
            TermForm(term: term, scope: scope, prefill: term.term, context: "", agent: agent)
        }
    }

    static func date(_ stamp: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: stamp) else { return stamp }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Add or edit a term. A new one from a chat has its definition drafted by
/// `term_define` (seconds); the draft is editable and saving never waits
/// on it.
struct TermForm: View {
    let term: Notebook.Term?
    /// The glossary it was opened on: with a local root, a Scope picker.
    let scope: Notebook.Scope
    let prefill: String
    let context: String
    var agent: String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var patterns = ""
    @State private var caseSensitive = false
    @State private var def = ""
    @State private var drafting = false
    @State private var draftNote: String?
    @State private var saving = false
    @State private var problem: String?
    @State private var draftTask: Task<Void, Never>?
    /// "local" or "global".
    @State private var file = "global"
    private var glossary: Notebook.Glossary { Notebook.shared.glossary(scope) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Term") {
                    TextField("Term", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Also matches (comma separated; /regex/)", text: $patterns)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    Toggle("Match case", isOn: $caseSensitive)
                    if let repo = glossary.repoName {
                        Picker("Glossary", selection: $file) {
                            Text("This repo (\(repo))").tag("local")
                            Text("Global").tag("global")
                        }
                    }
                }
                Section {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $def).frame(minHeight: 140).font(.io(.body))
                        if def.isEmpty && drafting {
                            Text("drafting…").foregroundStyle(Theme.Palette.faint).padding(.top, 8).padding(.leading, 5)
                        }
                    }
                } header: {
                    HStack {
                        Text("Definition (markdown)")
                        Spacer()
                        if drafting {
                            ProgressView().controlSize(.mini)
                            Text("drafting…")
                        } else if !name.trimmingCharacters(in: .whitespaces).isEmpty {
                            Button(def.isEmpty ? "Draft" : "Redraft") { draft() }.font(.io(.caption))
                        }
                    }
                } footer: {
                    if let draftNote { Text(draftNote) }
                }
                if let problem { Text(problem).foregroundStyle(Theme.Palette.danger) }
            }
            .navigationTitle(term == nil ? "New term" : "Edit term")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { draftTask?.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save() }
                        .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        #if DEBUG
        .task {
            // TMUX2_TEST_SAVE=<seconds>: press Save that long after the form shows.
            if let s = ProcessInfo.processInfo.environment["TMUX2_TEST_SAVE"].flatMap(Double.init) {
                try? await Task.sleep(for: .seconds(s)); save()
            }
        }
        #endif
        .onAppear {
            guard name.isEmpty else { return }
            name = term?.term ?? prefill
            // A new term from a chat in a repo goes in the repo's glossary.
            file = term?.scope ?? (glossary.localRoot != nil && agent != nil ? "local" : "global")
            if let term {
                patterns = term.match.filter { $0 != .lit(term.term) }.map(\.typed).joined(separator: ", ")
                caseSensitive = term.caseSensitive
                def = term.def
            } else if !name.isEmpty {
                draft()
            }
        }
    }

    private func draft() {
        let word = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        drafting = true
        draftNote = nil
        draftTask?.cancel()
        draftTask = Task {
            defer { drafting = false }
            do {
                let answer = try await Notebook.shared.define(word, context: context, agent: agent)
                guard !Task.isCancelled else { return }
                if let answer {
                    // Never over what was typed meanwhile.
                    if def.isEmpty { def = answer } else { draftNote = "Draft (not applied, you typed one):\n" + answer }
                } else {
                    draftNote = "The model does not know this term; write the definition."
                }
            } catch {
                if !Task.isCancelled { draftNote = "No draft: \(error.localizedDescription)" }
            }
        }
    }

    private func save() {
        saving = true
        let word = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var match: [Notebook.Term.Pattern] = [.lit(word)]
        for piece in patterns.split(separator: ",") {
            if let p = Notebook.Term.Pattern(typed: String(piece)), !match.contains(p) { match.append(p) }
        }
        var edited = term ?? Notebook.Term(term: word, match: match, caseSensitive: caseSensitive, def: def)
        edited.term = word
        edited.match = match
        edited.caseSensitive = caseSensitive
        edited.def = def.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { saving = false }
            do {
                try await Notebook.shared.save(edited, in: scope, file: glossary.localRoot != nil ? file : nil, agent: agent)
                draftTask?.cancel()
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

// MARK: In a chat

/// A chat's notebook: term taps open the term, a message's menu captures a
/// note or defines a term, and the bar's button switches to Notes / Terms.
struct ChatNotebook: ViewModifier {
    let agent: Agent
    @Environment(Fleet.self) private var fleet
    @Binding var showing: NotebookScreen.Tab?
    /// "Fork from here" on a message: the chat's fork sheet at that message.
    var fork: ((String) -> Void)? = nil
    @State private var termShown: ShownTerm?
    @State private var capturing: (text: String, message: String?)?
    @State private var defining: String?
    @State private var makingCard: String?

    func body(content: Content) -> some View {
        content
        .environment(\.glossaryScope, .agent(agent.id))
        .environment(\.notebookOpen, NotebookOpen { url in
            if case .term(let id) = NotebookLink(url) { termShown = ShownTerm.find(id, .agent(agent.id)) }
            if case .note = NotebookLink(url) { showing = .notes }
        })
        .environment(\.notebookActions, NotebookActions(
            capture: { text, message in capturing = (text, message) },
            define: { text in defining = text },
            makeCard: { text in makingCard = text },
            fork: fork.map { fork in { key in if let at = Agent.messageUUID(key) { fork(at) } } }))
        .sheet(isPresented: Binding(get: { makingCard != nil }, set: { if !$0 { makingCard = nil } })) {
            if let makingCard { CardEditor(name: nil, text: CardEditor.scaffold(makingCard), agent: agent.id) }
        }
        .sheet(item: $termShown) { TermSheet(term: $0.term, scope: $0.scope, agent: agent.id) }
        .sheet(isPresented: Binding(get: { capturing != nil }, set: { if !$0 { capturing = nil } })) {
            if let capturing { CaptureSheet(agent: agent.id, message: capturing.message, text: capturing.text) }
        }
        .sheet(isPresented: Binding(get: { defining != nil }, set: { if !$0 { defining = nil } })) {
            if let defining {
                TermForm(term: nil, scope: .agent(agent.id), prefill: Self.guess(defining), context: defining, agent: agent.id)
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $showing) { tab in NotebookScreen(tab: tab, agent: agent.id) }
        #else
        .sheet(item: $showing) { tab in NotebookScreen(tab: tab, agent: agent.id).frame(minWidth: 520, minHeight: 600) }
        #endif
        .task(id: fleet.daemon?.state == .online) {
            Notebook.shared.source = fleet.daemon
            Cards.shared.source = fleet.daemon
            // This agent's glossary: its repo's terms first, then global.
            await Notebook.shared.loadTerms(.agent(agent.id))
        }
        #if DEBUG
        .task {
            // Scripted screenshots: TMUX2_TEST_NOTEBOOK=notes|terms|note:<title>,
            // TMUX2_TEST_CAPTURE=<text>, TMUX2_TEST_DEFINE=<text>, TMUX2_TEST_TERM=<id>.
            let env = ProcessInfo.processInfo.environment
            try? await Task.sleep(for: .seconds(2.5))
            if let tab = env["TMUX2_TEST_NOTEBOOK"] { showing = NotebookScreen.Tab(rawValue: tab) ?? .notes }
            if let text = env["TMUX2_TEST_CAPTURE"] { capturing = (text, nil) }
            if let text = env["TMUX2_TEST_DEFINE"] { defining = text }
            if let id = env["TMUX2_TEST_TERM"] { termShown = ShownTerm.find(id, .agent(agent.id)) }
            if let text = env["TMUX2_TEST_MAKECARD"] { makingCard = text }
        }
        #endif
    }

    /// The term field's first guess from a message: a short selection is
    /// the term; a whole message leaves it to the user.
    static func guess(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count <= 80 && !t.contains("\n") ? t : ""
    }
}

/// A message's long-press menu with the notebook's actions.
struct NotebookMenu: ViewModifier {
    let text: String
    let message: String?
    @Environment(\.notebookActions) private var actions

    func body(content: Content) -> some View {
        if let actions, !text.isEmpty {
            content.contextMenu {
                Button("Capture note", systemImage: "note.text.badge.plus") { actions.capture(text, message) }
                Button("Define term", systemImage: "character.book.closed") { actions.define(text) }
                if let make = actions.makeCard {
                    Button("Make card", systemImage: "rectangle.on.rectangle.angled") { make(text) }
                }
                if let fork = actions.fork, let message, Agent.messageUUID(message) != nil {
                    Button("Fork from here", systemImage: "arrow.triangle.branch") { fork(message) }
                }
                Button("Copy", systemImage: "doc.on.doc") {
                    #if os(iOS)
                    UIPasteboard.general.string = text
                    #else
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                    #endif
                }
            }
        } else {
            content
        }
    }
}
