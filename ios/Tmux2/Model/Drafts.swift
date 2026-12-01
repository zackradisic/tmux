import Observation
import SwiftUI

/// What the user was writing to each agent, kept when they open another
/// one, fold the Duo, or quit: the text on disk (UserDefaults, keyed by
/// the agent's `host<tab>id`), the caret and picked files for the app's
/// lifetime. A draft goes only when its message is sent.
@MainActor @Observable
final class Drafts {
    static let shared = Drafts()

    private static let key = "drafts"
    private(set) var texts: [String: String]
    @ObservationIgnored var selections: [String: TextSelection] = [:]
    private(set) var files: [String: [OutgoingFile]] = [:]

    private init() {
        texts = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    func text(_ agent: String) -> String { texts[agent] ?? "" }
    func attachments(_ agent: String) -> [OutgoingFile] { files[agent] ?? [] }

    /// Shown on the agent's row.
    func has(_ agent: String) -> Bool {
        !(texts[agent] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(files[agent] ?? []).isEmpty
    }

    func setText(_ text: String, for agent: String) {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard texts[agent] != (empty ? nil : text) else { return }
        texts[agent] = empty ? nil : text
        UserDefaults.standard.set(texts, forKey: Self.key)
    }

    func setFiles(_ list: [OutgoingFile], for agent: String) {
        guard files[agent] ?? [] != list else { return }
        files[agent] = list.isEmpty ? nil : list
    }

    /// After a send went through.
    func clear(_ agent: String) {
        setText("", for: agent)
        setFiles([], for: agent)
        selections[agent] = nil
    }

    /// A draft saved under an agent's old key moves to its new one, unless
    /// the new one has its own.
    func adopt(from old: String, to new: String) {
        if texts[new] == nil, let text = texts.removeValue(forKey: old) {
            texts[new] = text
            UserDefaults.standard.set(texts, forKey: Self.key)
        }
        if files[new] == nil, let list = files.removeValue(forKey: old) { files[new] = list }
        if selections[new] == nil, let at = selections.removeValue(forKey: old) { selections[new] = at }
    }
}
