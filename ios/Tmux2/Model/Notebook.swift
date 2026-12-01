import Observation
import SwiftUI

/// The daemon's notes (PROTOCOL.md "Notes") and glossary (PROTOCOL.md
/// "Glossary"), as the phone sees them. Both are node-local: every op goes
/// to `Fleet.daemon` (the first agenthub host, the laptop); a glossary op
/// that names an agent is routed by the daemon to that agent's node. The views (Views/NotebookViews.swift) take what is here;
/// nothing is kept on the phone across launches.
@MainActor @Observable
final class Notebook {
    static let shared = Notebook()

    /// Where the ops go; set by the views from `Fleet.daemon`.
    @ObservationIgnored weak var source: (any DaemonSource)? {
        didSet { if source !== oldValue { Task { await reloadAll() } } }
    }

    // MARK: Notes

    struct Note: Identifiable, Hashable {
        struct Ref: Hashable { var id: String?; var title: String; var firstLine: String; var missing: Bool }
        var id: String
        var title: String
        var createdMs: Int64
        var updatedMs: Int64
        var status: String
        var error: String?
        var agent: String?
        var agentTitle: String?
        var project: String?
        var firstLine: String
        var provisionalTitle: Bool
        var aliases: [String]
        /// `note_get`'s fields; nil from a list or an event.
        var body: String?
        var original: String?
        var links: [Ref] = []
        var backlinks: [Ref] = []

        var created: Date { Date(timeIntervalSince1970: Double(createdMs) / 1000) }
        var pending: Bool { status == "pending" }

        init?(_ map: [String: Any]) {
            guard let id = map["id"] as? String else { return nil }
            self.id = id
            title = map["title"] as? String ?? id
            createdMs = (map["created_ms"] as? NSNumber)?.int64Value ?? 0
            updatedMs = (map["updated_ms"] as? NSNumber)?.int64Value ?? createdMs
            status = map["status"] as? String ?? "ready"
            error = map["error"] as? String
            let source = map["source"] as? [String: Any] ?? [:]
            agent = source["agent"] as? String
            agentTitle = source["agent_title"] as? String
            project = source["project"] as? String
            firstLine = map["first_line"] as? String ?? ""
            provisionalTitle = map["provisional_title"] as? Bool ?? false
            aliases = map["aliases"] as? [String] ?? []
            body = map["body"] as? String
            original = map["original"] as? String
            links = Self.refs(map["links"])
            backlinks = Self.refs(map["backlinks"])
        }

        /// Resolved (`note_get`) refs; a list's bare ids are dropped.
        private static func refs(_ value: Any?) -> [Ref] {
            (value as? [[String: Any]] ?? []).map {
                Ref(id: $0["id"] as? String, title: $0["title"] as? String ?? "",
                    firstLine: $0["first_line"] as? String ?? "", missing: $0["missing"] as? Bool ?? false)
            }
        }

        /// The body to show and edit: without the daemon's `Related:` line.
        var text: String {
            guard let body else { return firstLine }
            var lines = body.components(separatedBy: "\n")
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            if let last = lines.last, last.hasPrefix("Related: ") { lines.removeLast() }
            return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
        }
    }

    private(set) var notes: [Note] = []
    private(set) var notesTotal = 0
    private(set) var notesProblem: String?
    private(set) var loadingNotes = false
    /// Full notes fetched with `note_get`, by id; an event drops a stale one.
    private(set) var full: [String: Note] = [:]
    /// Bumps on every note event, for open views to refetch.
    private(set) var noteRevision = 0

    func loadNotes(query: String = "") async {
        guard let source else { notesProblem = "Not connected to agenthubd"; return }
        loadingNotes = true
        defer { loadingNotes = false }
        do {
            var body: [String: Any] = ["op": "note_list", "limit": 200]
            if !query.isEmpty { body["q"] = query }
            let reply = try await source.call(body, label: "note_list", seconds: 15) as? [String: Any] ?? [:]
            notes = (reply["notes"] as? [[String: Any]] ?? []).compactMap(Note.init)
            notesTotal = (reply["total"] as? NSNumber)?.intValue ?? notes.count
            notesProblem = nil
        } catch {
            notesProblem = error.localizedDescription
        }
    }

    func note(_ id: String) async throws -> Note {
        guard let source else { throw DaemonFailure.notConnected }
        let reply = try await source.call(["op": "note_get", "note": id], label: "note_get", seconds: 15) as? [String: Any]
        guard let map = reply?["note"] as? [String: Any], let note = Note(map) else { throw NotebookError.bad("no note in the reply") }
        full[id] = note
        return note
    }

    /// The note a wikilink names: by title (case-insensitive), alias, or id.
    func resolve(_ target: String) -> Note? {
        let t = target.lowercased()
        return notes.first { $0.title.lowercased() == t }
            ?? notes.first { $0.aliases.contains { $0.lowercased() == t } }
            ?? notes.first { $0.id == target }
    }

    func capture(text: String, agent: String?, message: String?, instructions: String) async throws -> Note {
        guard let source else { throw DaemonFailure.notConnected }
        var body: [String: Any] = ["op": "note_capture", "text": text]
        var from: [String: Any] = [:]
        if let agent { from["agent"] = agent }
        if let message { from["message"] = message }
        if !from.isEmpty { body["source"] = from }
        let ask = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ask.isEmpty { body["instructions"] = ask }
        let reply = try await source.call(body, label: "note_capture", seconds: 20) as? [String: Any]
        guard let map = reply?["note"] as? [String: Any], let note = Note(map) else { throw NotebookError.bad("no note in the reply") }
        upsert(note)
        full[note.id] = note
        return note
    }

    func update(_ note: Note, title: String?, body: String?) async throws -> Note {
        guard let source else { throw DaemonFailure.notConnected }
        var request: [String: Any] = ["op": "note_update", "note": note.id, "base": note.updatedMs]
        if let title { request["title"] = title }
        if let body { request["body"] = body }
        let reply = try await source.call(request, label: "note_update", seconds: 15) as? [String: Any]
        guard let map = reply?["note"] as? [String: Any], let saved = Note(map) else { throw NotebookError.bad("no note in the reply") }
        upsert(saved)
        full[saved.id] = saved
        return saved
    }

    func delete(_ note: Note) async throws {
        guard let source else { throw DaemonFailure.notConnected }
        _ = try await source.call(["op": "note_delete", "note": note.id], label: "note_delete", seconds: 15)
        notes.removeAll { $0.id == note.id }
        full[note.id] = nil
    }

    func retry(_ note: Note) async throws {
        guard let source else { throw DaemonFailure.notConnected }
        _ = try await source.call(["op": "note_retry", "note": note.id], label: "note_retry", seconds: 15)
    }

    private func upsert(_ note: Note) {
        if let at = notes.firstIndex(where: { $0.id == note.id }) {
            notes[at] = note
        } else {
            notes.insert(note, at: 0)
            notesTotal += 1
        }
    }

    // MARK: Glossary

    struct Term: Identifiable, Hashable {
        enum Pattern: Hashable {
            case lit(String)
            case re(String)

            /// As typed in the form: a literal, or `/regex/`.
            init?(typed: String) {
                let t = typed.trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else { return nil }
                if t.count > 2, t.hasPrefix("/"), t.hasSuffix("/") { self = .re(String(t.dropFirst().dropLast())) } else { self = .lit(t) }
            }
            var typed: String { switch self { case .lit(let l): l; case .re(let r): "/\(r)/" } }
            var json: [String: Any] { switch self { case .lit(let l): ["lit": l]; case .re(let r): ["re": r] } }
        }
        var id: String
        var term: String
        var match: [Pattern]
        var caseSensitive: Bool
        var def: String
        var source: String
        var created: String
        var updated: String
        /// "local" (the agent's repo's file) or "global".
        var scope = "global"

        init?(_ map: [String: Any]) {
            guard let id = map["id"] as? String, let term = map["term"] as? String else { return nil }
            self.id = id
            self.term = term
            match = (map["match"] as? [[String: Any]] ?? []).compactMap { m in
                if let l = m["lit"] as? String, !l.isEmpty { return .lit(l) }
                if let r = m["re"] as? String, !r.isEmpty { return .re(r) }
                return nil
            }
            if match.isEmpty { match = [.lit(term)] }
            caseSensitive = map["case"] as? Bool ?? false
            def = map["def"] as? String ?? ""
            let src = map["source"] as? [String: Any] ?? [:]
            source = ["agent", "node", "project"].compactMap { src[$0] as? String }.filter { !$0.isEmpty }.joined(separator: " · ")
            created = map["created"] as? String ?? ""
            updated = map["updated"] as? String ?? ""
            scope = map["scope"] as? String ?? "global"
        }

        init(id: String = "", term: String, match: [Pattern], caseSensitive: Bool, def: String) {
            self.id = id; self.term = term; self.match = match; self.caseSensitive = caseSensitive; self.def = def
            source = ""; created = ""; updated = ""
        }
    }

    /// Which glossary: the global file only, or an agent's (its repo's
    /// local file first, then global; the op runs on that agent's node),
    /// or a folder's on the daemon's node (`terms_roots`).
    enum Scope: Hashable {
        case global
        case agent(String)
        case cwd(String)

        var params: [String: Any] {
            switch self {
            case .global: [:]
            case .agent(let id): ["agent": id]
            case .cwd(let path): ["cwd": path]
            }
        }
    }

    /// One `terms_list` answer and its matcher.
    @MainActor @Observable
    final class Glossary {
        let scope: Scope
        fileprivate(set) var terms: [Term] = []
        fileprivate(set) var version: String?
        fileprivate(set) var warnings: [String] = []
        fileprivate(set) var problem: String?
        fileprivate(set) var localRoot: String?
        fileprivate(set) var file: String?
        fileprivate(set) var localFile: String?
        /// Replaced (never changed) on a new version.
        @ObservationIgnored fileprivate(set) var matcher = GlossaryMatcher(terms: [])

        init(scope: Scope) { self.scope = scope }

        /// The repo's name, for a section header.
        var repoName: String? { localRoot.map { ($0 as NSString).lastPathComponent } }
        var local: [Term] { terms.filter { $0.scope == "local" } }
        var global: [Term] { terms.filter { $0.scope != "local" } }
        func term(_ id: String) -> Term? { terms.first { $0.id == id } }
    }

    /// Fetched glossaries by scope; created on first use, kept for the run.
    @ObservationIgnored private var glossaries: [Scope: Glossary] = [:]
    /// The local roots that have a terms file (`terms_roots`).
    private(set) var roots: [String] = []

    func glossary(_ scope: Scope) -> Glossary {
        if let known = glossaries[scope] { return known }
        let made = Glossary(scope: scope)
        glossaries[scope] = made
        return made
    }

    /// For the old single-glossary callers: the global one.
    var terms: [Term] { glossary(.global).terms }

    func loadTerms(_ scope: Scope = .global) async {
        let g = glossary(scope)
        guard let source else { return }
        do {
            let reply = try await source.call(["op": "terms_list"].merging(scope.params) { a, _ in a },
                                              label: "terms_list", seconds: 15) as? [String: Any] ?? [:]
            let list = (reply["terms"] as? [[String: Any]] ?? []).compactMap(Term.init)
            let version = (reply["version"] as? String) ?? (reply["version"] as? NSNumber)?.stringValue ?? UUID().uuidString
            g.warnings = (reply["warnings"] as? [[String: Any]] ?? []).map { w in
                "\(w["scope"] as? String ?? "global") line \((w["line"] as? NSNumber)?.intValue ?? 0): \(w["why"] as? String ?? "?")"
            }
            g.problem = nil
            g.localRoot = reply["local_root"] as? String
            g.file = reply["file"] as? String
            g.localFile = reply["local_file"] as? String
            guard version != g.version || list != g.terms else { return }
            g.terms = list
            g.version = version
            g.matcher = GlossaryMatcher(terms: list)
            matchRevision += 1
        } catch {
            g.problem = error.localizedDescription
        }
    }

    func loadRoots() async {
        guard let source else { return }
        let reply = try? await source.call(["op": "terms_roots"], label: "terms_roots", seconds: 15) as? [String: Any]
        roots = (reply?["roots"] as? [[String: Any]] ?? []).compactMap { $0["root"] as? String }
    }

    /// Bumps when any glossary changes or regex hits come in: prose draws again.
    private(set) var matchRevision = 0

    /// A dotted underline and a `z3term:` link on every term of `scope`'s
    /// glossary in `text`, outside inline code and existing links (fenced
    /// code never gets here). The first listed term of a pattern wins
    /// (local before global).
    func mark(_ text: inout AttributedString, scope: Scope) {
        guard let g = glossaries[scope], !g.matcher.isEmpty else { return }
        let plain = String(text.characters)
        let hits = g.matcher.hits(in: plain) { [weak self] in self?.matchRevision += 1 }
        guard !hits.isEmpty else { return }
        let utf16 = plain.utf16
        for hit in hits {
            guard let lo16 = utf16.index(utf16.startIndex, offsetBy: hit.range.location, limitedBy: utf16.endIndex),
                  let hi16 = utf16.index(lo16, offsetBy: hit.range.length, limitedBy: utf16.endIndex),
                  let lo = lo16.samePosition(in: plain), let hi = hi16.samePosition(in: plain) else { continue }
            let from = plain.distance(from: plain.startIndex, to: lo), count = plain.distance(from: lo, to: hi)
            let start = text.characters.index(text.characters.startIndex, offsetBy: from)
            let end = text.characters.index(start, offsetBy: count)
            let range = start..<end
            let clear = text[range].runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }
            guard clear, let url = NotebookLink.term(hit.term).url else { continue }
            text[range].link = url
            text[range].underlineStyle = Text.LineStyle(pattern: .dot, color: Theme.Palette.muted)
            text[range].foregroundColor = Theme.Palette.text
        }
    }

    /// `term_upsert` in `scope`'s glossary: no id adds one (in `file`,
    /// "local" or "global"; nil leaves it to the daemon: global for a new
    /// term, where it is for an edit; the other file moves it). Every field
    /// of the form is sent, so an edit replaces them; `case:false` is sent
    /// as null (removed).
    @discardableResult
    func save(_ term: Term, in scope: Scope, file: String?, agent: String?) async throws -> Term {
        guard let source else { throw DaemonFailure.notConnected }
        var fields: [String: Any] = ["term": term.term, "match": term.match.map(\.json), "def": term.def,
                                     "case": term.caseSensitive ? true : NSNull()]
        if !term.id.isEmpty {
            fields["id"] = term.id
        } else if let agent {
            fields["source"] = ["agent": agent]
        }
        var body: [String: Any] = ["op": "term_upsert", "term": fields].merging(scope.params) { a, _ in a }
        if let file { body["scope"] = file }
        let reply = try await source.call(body, label: "term_upsert", seconds: 15) as? [String: Any]
        let saved = (reply?["term"] as? [String: Any]).flatMap(Term.init) ?? term
        await reloadAll()
        return saved
    }

    func delete(_ term: Term, in scope: Scope) async throws {
        guard let source else { throw DaemonFailure.notConnected }
        _ = try await source.call(["op": "term_delete", "term": term.id].merging(scope.params) { a, _ in a },
                                  label: "term_delete", seconds: 15)
        await reloadAll()
    }

    /// Every glossary fetched so far (a write can touch several: the
    /// global file is in all of them).
    func reloadAll() async {
        for scope in Array(glossaries.keys) { await loadTerms(scope) }
    }

    /// `term_define`: a draft, or nil when the model does not know it.
    func define(_ term: String, context: String, agent: String?) async throws -> String? {
        guard let source else { throw DaemonFailure.notConnected }
        var body: [String: Any] = ["op": "term_define", "term": term, "context": String(context.prefix(8000))]
        if let agent { body["agent"] = agent }
        let reply = try await source.call(body, label: "term_define", seconds: 60) as? [String: Any] ?? [:]
        if reply["unknown"] as? Bool == true { return nil }
        let def = reply["def"] as? String ?? ""
        return def.isEmpty ? nil : def
    }

    // MARK: Events (RemoteDaemon / LocalDaemon pass them on)

    func event(_ name: String, _ message: [String: Any]) {
        switch name {
        case "note":
            if let gone = message["deleted"] as? String {
                notes.removeAll { $0.id == gone }
                full[gone] = nil
            } else if let map = message["note"] as? [String: Any], let note = Note(map) {
                upsert(note)
                full[note.id] = nil
            }
            noteRevision += 1
        case "terms":
            // The global file is in every glossary; a local one only in
            // those of its root.
            let root = message["root"] as? String
            let stale = glossaries.values.filter { root == nil || $0.localRoot == root }.map(\.scope)
            Task { for scope in stale { await loadTerms(scope) } }
            if root != nil, !roots.contains(root!) { Task { await loadRoots() } }
        default:
            break
        }
    }
}

enum NotebookError: LocalizedError {
    case bad(String)
    var errorDescription: String? { switch self { case .bad(let why): why } }
}

/// Where the glossary's terms are in a piece of prose: literals whole-word
/// (case-insensitive unless the term says `case`), the longest at a place
/// winning, through two alternations compiled once per glossary version;
/// regex terms on a background task, merged in when done. Results are
/// cached per text, so a scroll never matches again.
@MainActor
final class GlossaryMatcher {
    struct Hit: Hashable { var range: NSRange; var term: String }

    private let lits: [NSRegularExpression]
    private let litTerm: [[String: String]]
    private let regexes: [(NSRegularExpression, String)]
    private var cache: [String: [Hit]] = [:]
    private var running: Set<String> = []
    let isEmpty: Bool

    init(terms: [Notebook.Term]) {
        var insensitive: [String: String] = [:], sensitive: [String: String] = [:]
        var regexes: [(NSRegularExpression, String)] = []
        for term in terms {
            for pattern in term.match {
                switch pattern {
                case .lit(let l):
                    if term.caseSensitive { sensitive[l] = sensitive[l] ?? term.id } else { insensitive[l.lowercased()] = insensitive[l.lowercased()] ?? term.id }
                case .re(let r):
                    let opts: NSRegularExpression.Options = term.caseSensitive ? [] : [.caseInsensitive]
                    if let re = try? NSRegularExpression(pattern: r, options: opts) { regexes.append((re, term.id)) }
                }
            }
        }
        func alternation(_ words: [String: String], _ opts: NSRegularExpression.Options) -> NSRegularExpression? {
            guard !words.isEmpty else { return nil }
            // Longest first: at one place the alternation takes the first that fits.
            let body = words.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
            return try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_])(?:\(body))(?![\\p{L}\\p{N}_])", options: opts)
        }
        var lits: [NSRegularExpression] = [], litTerm: [[String: String]] = []
        if let re = alternation(insensitive, [.caseInsensitive]) { lits.append(re); litTerm.append(insensitive) }
        if let re = alternation(sensitive, []) { lits.append(re); litTerm.append(sensitive) }
        self.lits = lits
        self.litTerm = litTerm
        self.regexes = regexes
        isEmpty = lits.isEmpty && regexes.isEmpty
    }

    /// The hits in `text`, as far as known now; `ready` runs once the regex
    /// terms are in, for the caller to draw again.
    func hits(in text: String, ready: @escaping @MainActor () -> Void) -> [Hit] {
        guard !isEmpty, !text.isEmpty else { return [] }
        if let known = cache[text] { return known }
        let ns = text as NSString
        var found: [Hit] = []
        for (re, map) in zip(lits, litTerm) {
            let insensitive = re.options.contains(.caseInsensitive)
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let word = ns.substring(with: m.range)
                if let id = map[insensitive ? word.lowercased() : word] { found.append(Hit(range: m.range, term: id)) }
            }
        }
        let literal = Self.resolve(found)
        if regexes.isEmpty {
            cache[text] = literal
            return literal
        }
        if !running.contains(text) {
            running.insert(text)
            let regexes = self.regexes
            Task.detached(priority: .utility) {
                var more: [Hit] = []
                let length = (text as NSString).length
                for (re, id) in regexes {
                    for m in re.matches(in: text, range: NSRange(location: 0, length: length)) where m.range.length > 0 {
                        more.append(Hit(range: m.range, term: id))
                    }
                }
                await MainActor.run {
                    self.cache[text] = Self.resolve(found + more)
                    self.running.remove(text)
                    if self.cache.count > 4000 { self.cache.removeAll() }
                    ready()
                }
            }
        }
        return literal
    }

    /// Leftmost first, the longest at one place; no overlaps.
    nonisolated static func resolve(_ hits: [Hit]) -> [Hit] {
        let sorted = hits.sorted { ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length) }
        var out: [Hit] = []
        var end = 0
        for hit in sorted where hit.range.location >= end {
            out.append(hit)
            end = hit.range.location + hit.range.length
        }
        return out
    }
}
