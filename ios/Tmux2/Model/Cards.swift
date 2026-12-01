import Foundation
import Observation

/// Anki card drafts (PROTOCOL.md "Anki"): z3's `~/z3/anki/*.md` on the
/// daemon's own node (the Mac, as notes), read and written through the
/// `anki_*` ops; sending goes through the Mac's Anki (AnkiConnect), never
/// from the phone. The file format is z3's (`z3/src/anki.rs`); the phone
/// edits the raw text and lets the daemon parse it.
@MainActor @Observable
final class Cards {
    static let shared = Cards()

    struct Draft: Identifiable, Hashable {
        var name: String
        var title: String
        var deck: String
        var tags: [String]
        var cards: Int
        var sent: Int
        var mtime: Int64
        /// The agent that drafted it, as z3 learned it.
        var agent: String?
        var id: String { name }

        init?(_ map: [String: Any]) {
            guard let name = map["name"] as? String else { return nil }
            self.name = name
            title = map["title"] as? String ?? ""
            deck = map["deck"] as? String ?? ""
            tags = map["tags"] as? [String] ?? []
            cards = (map["cards"] as? NSNumber)?.intValue ?? 0
            sent = (map["sent"] as? NSNumber)?.intValue ?? 0
            mtime = (map["mtime"] as? NSNumber)?.int64Value ?? 0
            agent = map["agent"] as? String
        }

        var label: String { title.isEmpty ? (name as NSString).deletingPathExtension : title }
    }

    struct Card: Hashable {
        var q: String
        var a: String
        var deck: String
        var tags: [String]
        var type: String
        var line: Int
        /// The note id once it is in Anki.
        var anki: Int64?

        init(_ map: [String: Any]) {
            q = map["q"] as? String ?? ""
            a = map["a"] as? String ?? ""
            deck = map["deck"] as? String ?? ""
            tags = map["tags"] as? [String] ?? []
            type = map["type"] as? String ?? "Basic"
            line = (map["line"] as? NSNumber)?.intValue ?? 0
            anki = (map["anki"] as? NSNumber)?.int64Value
        }
    }

    struct File: Equatable {
        var name: String
        var text: String
        var cards: [Card]
        var version: String
    }

    /// `anki_put` against a file that changed meanwhile: the file as it is now.
    struct Conflict: Equatable {
        var name: String
        var theirs: String
        var version: String
    }

    enum PutResult {
        case saved(version: String)
        case conflict(Conflict)
    }

    /// One card's outcome from `anki_send`.
    struct SendResult: Hashable {
        var card: Int
        var ok: Bool
        var noteID: Int64?
        var deck: String?
        var updated: Bool
        var error: String?
    }

    @ObservationIgnored weak var source: (any DaemonSource)?

    private(set) var drafts: [Draft] = []
    private(set) var listProblem: String?
    private(set) var loaded = false
    /// Bumped by every `anki` event: open drafts read themselves again.
    private(set) var revision = 0
    private(set) var decks: [String] = []
    @ObservationIgnored private var listVersion: String?

    /// The daemon's "Anki is not open on <host>": the whole op failed.
    static func ankiClosed(_ error: Error) -> Bool {
        error.localizedDescription.contains("Anki is not open")
    }

    private func call(_ body: [String: Any], _ label: String, seconds: Double = 15) async throws -> [String: Any] {
        guard let source else { throw CardsError.noDaemon }
        return try await source.call(body, label: label, seconds: seconds) as? [String: Any] ?? [:]
    }

    func load() async {
        do {
            let reply = try await call(["op": "anki_list"], "anki_list")
            drafts = (reply["drafts"] as? [[String: Any]] ?? []).compactMap(Draft.init)
                .sorted { $0.mtime > $1.mtime }
            listVersion = reply["version"] as? String
            listProblem = nil
        } catch {
            listProblem = error.localizedDescription
        }
        loaded = true
    }

    /// The `anki` event: a draft changed somewhere (z3, an agent, us).
    func changed(_ version: String?) {
        if let version, version == listVersion { return }
        revision += 1
        Task { await load() }
    }

    func get(_ name: String) async throws -> File {
        let reply = try await call(["op": "anki_get", "name": name], "anki_get")
        return File(name: reply["name"] as? String ?? name, text: reply["text"] as? String ?? "",
                    cards: (reply["cards"] as? [[String: Any]] ?? []).map(Card.init),
                    version: reply["version"] as? String ?? "")
    }

    /// Writes `text`; with `base` the write is refused (a conflict, which is
    /// a reply here, not an error) when the file is no longer that version.
    func put(_ name: String, _ text: String, base: String?) async throws -> PutResult {
        var body: [String: Any] = ["op": "anki_put", "name": name, "text": text]
        if let base, !base.isEmpty { body["base_version"] = base }
        let reply = try await call(body, "anki_put")
        if reply["conflict"] as? Bool == true {
            return .conflict(Conflict(name: reply["name"] as? String ?? name, theirs: reply["text"] as? String ?? "",
                                      version: reply["version"] as? String ?? ""))
        }
        Task { await load() }
        return .saved(version: reply["version"] as? String ?? "")
    }

    func delete(_ name: String, base: String?) async throws {
        var body: [String: Any] = ["op": "anki_delete", "name": name]
        if let base, !base.isEmpty { body["base_version"] = base }
        _ = try await call(body, "anki_delete")
        drafts.removeAll { $0.name == name }
    }

    /// `card`: a 0-based index, or nil for all. Throws "Anki is not open
    /// on <host>" as the daemon says it; per-card errors are results.
    func send(_ name: String, card: Int?, deck: String?) async throws -> [SendResult] {
        var body: [String: Any] = ["op": "anki_send", "name": name, "card": card.map { $0 as Any } ?? "all"]
        if let deck, !deck.isEmpty { body["deck"] = deck }
        let reply = try await call(body, "anki_send", seconds: 60)
        return (reply["results"] as? [[String: Any]] ?? []).map { map in
            SendResult(card: (map["card"] as? NSNumber)?.intValue ?? 0, ok: map["ok"] as? Bool ?? false,
                       noteID: (map["note_id"] as? NSNumber)?.int64Value, deck: map["deck"] as? String,
                       updated: map["updated"] as? Bool ?? false, error: map["error"] as? String)
        }
    }

    func loadDecks() async throws {
        let reply = try await call(["op": "anki_decks"], "anki_decks", seconds: 30)
        decks = reply["decks"] as? [String] ?? []
    }

    /// A free file name for a new draft from its first words.
    func newName(_ text: String) -> String {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(4).joined(separator: "-")
        let stem = words.isEmpty ? "card" : String(words.prefix(40))
        var name = "\(stem).md"
        var n = 2
        while drafts.contains(where: { $0.name == name }) {
            name = "\(stem)-\(n).md"
            n += 1
        }
        return name
    }
}

enum CardsError: LocalizedError {
    case noDaemon
    var errorDescription: String? { "Not connected to agenthubd" }
}
