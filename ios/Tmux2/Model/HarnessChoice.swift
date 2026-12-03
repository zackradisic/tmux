import Foundation

/// Which program a new chat runs under, and the model in that program's
/// naming: `new_chat`'s `harnesses` per node (PROTOCOL.md "OpenCode"), the
/// picker's groups, and the check that a choice still fits a node (another
/// server, a harness that is not installed there). Foundation only, so the
/// tests build it on its own (ios/tests/run.sh).
enum HarnessChoice {
    static let claude = "claude"
    static let opencode = "opencode"
    static let antigravity = "antigravity"

    struct Model: Equatable {
        var id: String
        var label: String
        var recent = false
        /// The effort levels it takes (Codex, Antigravity); empty = none.
        var efforts: [String] = []
        var defaultEffort: String?
    }

    struct Harness: Equatable {
        var id: String
        var label: String
        var available: Bool
        var models: [Model]
        var modes: [String]
        /// Nil: leave `model` out and let the harness choose.
        var defaultModel: String?
        /// The daemon's mode for a spawn that names none (Antigravity:
        /// `antigravity_mode`, full access unless configured).
        var defaultMode: String? = nil
    }

    static func name(_ id: String?) -> String {
        switch id ?? claude {
        case claude: "Claude Code"
        case opencode: "OpenCode"
        case "codex": "Codex"
        case antigravity: "Antigravity"
        case let other: other
        }
    }

    /// A node's `harnesses`, or nil when the daemon sends none (an older
    /// daemon: the flat, Claude-only `models` as before).
    static func parse(_ row: [String: Any]) -> [Harness]? {
        guard let list = row["harnesses"] as? [[String: Any]] else { return nil }
        let harnesses = list.compactMap { map -> Harness? in
            guard let id = map["id"] as? String, !id.isEmpty else { return nil }
            let models = (map["models"] as? [[String: Any]] ?? []).compactMap { m -> Model? in
                guard let mid = m["id"] as? String else { return nil }
                return Model(id: mid, label: m["label"] as? String ?? mid, recent: m["recent"] as? Bool ?? false,
                             efforts: m["efforts"] as? [String] ?? [], defaultEffort: m["default_effort"] as? String)
            }
            return Harness(id: id, label: map["label"] as? String ?? name(id),
                           available: map["available"] as? Bool ?? true,
                           models: id == claude ? withClaudeAliases(models) : models,
                           modes: map["modes"] as? [String] ?? map["permission_modes"] as? [String] ?? [],
                           defaultModel: map["default_model"] as? String,
                           defaultMode: map["default_mode"] as? String)
        }
        return harnesses.isEmpty ? nil : harnesses
    }

    /// Claude Code's aliases, in the picker's order.
    static let claudeAliases = [Model(id: "default", label: "Default"), Model(id: "opus", label: "Opus"),
                                Model(id: "sonnet", label: "Sonnet"), Model(id: "haiku", label: "Haiku"),
                                Model(id: "fable", label: "Fable")]

    /// Claude's list with any alias the daemon does not send yet (an older
    /// daemon's stops at haiku) put in after the aliases it does send.
    static func withClaudeAliases(_ models: [Model]) -> [Model] {
        let missing = claudeAliases.filter { a in !models.contains { $0.id == a.id } }
        guard !missing.isEmpty else { return models }
        let at = models.lastIndex { m in claudeAliases.contains { $0.id == m.id } }.map { $0 + 1 } ?? 0
        var out = models
        out.insert(contentsOf: missing, at: at)
        return out
    }

    /// The picker's order: Claude Code first, then the others as sent;
    /// within a harness other than Claude, recently used models first
    /// (Claude's list is its aliases, then its recent full ids, kept).
    static func groups(_ harnesses: [Harness]) -> [Harness] {
        let ordered = harnesses.filter { $0.id == claude } + harnesses.filter { $0.id != claude }
        return ordered.map { harness in
            guard harness.id != claude else { return harness }
            var next = harness
            next.models = harness.models.filter(\.recent) + harness.models.filter { !$0.recent }
            return next
        }
    }

    /// What a draft asks for: harness (nil = Claude), model (empty = the
    /// harness's default) and permission mode (empty = default).
    struct Pick: Equatable, Codable {
        var harness: String?
        var model: String
        var mode: String

        var harnessID: String { harness ?? HarnessChoice.claude }
    }

    /// The pick as it can run on a node with these harnesses, and why it
    /// changed, if it did. The note names the server.
    static func validate(_ pick: Pick, harnesses: [Harness]?, server: String) -> (pick: Pick, note: String?) {
        guard let harnesses, !harnesses.isEmpty else {
            // An older daemon: Claude only, as before.
            if pick.harnessID != claude {
                return (Pick(harness: nil, model: "", mode: ""),
                        "\(name(pick.harnessID)) is not offered on \(server): Claude Code")
            }
            return (pick, nil)
        }
        if let harness = harnesses.first(where: { $0.id == pick.harnessID }), harness.available {
            var next = pick
            // Claude takes any full id (one an open agent ran); another
            // harness only the models this server lists for it.
            if harness.id != claude, !pick.model.isEmpty,
               !harness.models.contains(where: { $0.id == pick.model }) {
                // A bare id that one listed `provider/model` ends in is that
                // model (PROTOCOL.md "Harnesses": the daemon accepts it too).
                let bare = harness.models.filter { $0.id.hasSuffix("/" + pick.model) }
                if bare.count == 1 {
                    next.model = bare[0].id
                    next.mode = fit(pick.mode, harness)
                    return (next, nil)
                }
                next.model = harness.defaultModel ?? ""
                next.mode = fit(pick.mode, harness)
                return (next, "\(label(pick.model, harness)) is not on \(server): \(modelName(next.model, harness))")
            }
            next.mode = fit(pick.mode, harness)
            return (next, nil)
        }
        // Not there, or not installed: the server's default harness.
        let fallback = harnesses.first { $0.id == claude && $0.available } ?? harnesses.first { $0.available }
        guard let fallback else {
            return (pick, "No harness is installed on \(server)")
        }
        let next = Pick(harness: fallback.id, model: fallback.defaultModel ?? "", mode: "")
        let missing = harnesses.contains { $0.id == pick.harnessID } ? "not installed" : "not offered"
        return (next, "\(name(pick.harnessID)) is \(missing) on \(server): \(fallback.label), \(modelName(next.model, fallback))")
    }

    /// The harness a model belongs to on this node, when only one lists it
    /// (a remembered model from before harnesses were sent).
    static func owner(of model: String, in harnesses: [Harness]) -> String? {
        let owners = harnesses.filter { $0.models.contains { $0.id == model } }
        return owners.count == 1 ? owners[0].id : nil
    }

    /// Claude Code's mode that runs every tool without asking.
    static let bypass = "bypassPermissions"

    /// The bypass mode as this harness lists it; nil when it lists none.
    /// OpenCode's modes are its agents (`build`, `plan`), none of them an
    /// auto-approve, so it has none.
    static func bypassMode(_ harness: Harness?) -> String? {
        guard let harness else { return nil }
        if let mode = harness.modes.first(where: { $0 == bypass }) { return mode }
        // Antigravity's: agy without its sandbox, nothing asked.
        return harness.id == antigravity && harness.modes.contains(fullAccess) ? fullAccess : nil
    }

    /// Antigravity's never-ask mode.
    static let fullAccess = "full-access"

    /// A new chat's mode: with "New chats skip permission prompts" on, the
    /// harness's bypass mode unless the owner chose one for this draft;
    /// otherwise the mode it had (last used, inherited, or the default).
    static func draftMode(_ mode: String, harness: Harness?, skipPrompts: Bool, chosen: Bool) -> String {
        if skipPrompts, !chosen, let bypass = bypassMode(harness) { return bypass }
        // No mode yet: the daemon's default, shown (Antigravity's full
        // access), also from a daemon too old to send it.
        if mode.isEmpty, !chosen, let harness {
            let fallback = harness.id == antigravity ? fullAccess : nil
            if let def = harness.defaultMode ?? fallback, harness.modes.contains(def) { return def }
        }
        return mode
    }

    /// The remembered mode's version: 1 had no setting and remembered the
    /// last mode per server; 2 drops those once (bypass kept), then keeps
    /// what is picked.
    static let modeVersion = 2

    static func migratedMode(_ mode: String, from version: Int) -> String {
        version < modeVersion && mode != bypass ? "" : mode
    }

    private static func fit(_ mode: String, _ harness: Harness) -> String {
        mode.isEmpty || harness.modes.contains(mode) ? mode : ""
    }

    private static func label(_ model: String, _ harness: Harness) -> String {
        harness.models.first { $0.id == model }?.label ?? model
    }

    static func modelName(_ model: String, _ harness: Harness) -> String {
        model.isEmpty ? "default model" : label(model, harness)
    }
}
