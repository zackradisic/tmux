import Foundation
import Observation

/// "New chat" as T3 Code's iOS app does it (NewTaskDraftScreen): the button
/// opens an empty conversation at once, nothing is started, and where it
/// runs (server, folder, model, mode, project) is set in that conversation.
/// The first send starts the agent with that message, and the draft turns
/// into the real conversation in place.
///
/// A draft is an `Agent` whose id starts with `new:`, so the same view,
/// composer, drafts store and navigation serve it.
@MainActor @Observable
final class NewChats {
    static let shared = NewChats()

    struct Config: Codable, Equatable {
        /// The source (daemon) by its name, as `Agent.host`.
        var host: String
        /// A linked node's name; empty is the daemon's own machine.
        var node = ""
        /// Empty: no folder (the daemon gives it a scratch folder).
        var cwd = ""
        /// The harness it runs under (`spawn`'s `harness`); nil is Claude Code.
        var harness: String?
        /// Empty: the harness's own default. In the harness's naming.
        var model = ""
        /// Empty: the default mode.
        var mode = ""
        var project = ""
    }

    /// `new_chat`'s answer for one node (PROTOCOL.md "Owned agents").
    struct Node: Identifiable, Equatable {
        var id: String
        var name: String
        /// The link's name; nil for the daemon's own machine.
        var link: String?
        var online: Bool
        var models: [(id: String, label: String)]
        var modes: [String]
        var folders: [String]
        var scratch: Bool
        /// The daemon's `harnesses`; nil from an older daemon (Claude only).
        var harnesses: [HarnessChoice.Harness]? = nil
        /// False: the app's guess (no `new_chat`), whose modes the daemon
        /// did not list, so no bypass default is taken from them.
        var listed = true

        static func == (a: Node, b: Node) -> Bool {
            a.id == b.id && a.online == b.online && a.folders == b.folders && a.models.map(\.id) == b.models.map(\.id)
                && a.harnesses == b.harnesses
        }

        /// What the picker offers: the daemon's harnesses, or Claude Code
        /// alone with the flat list.
        var choices: [HarnessChoice.Harness] {
            if let harnesses { return HarnessChoice.groups(harnesses) }
            return [HarnessChoice.Harness(id: HarnessChoice.claude, label: "Claude Code", available: true,
                                          models: models.map { HarnessChoice.Model(id: $0.id, label: $0.label) },
                                          modes: modes, defaultModel: nil)]
        }

        func harness(_ id: String?) -> HarnessChoice.Harness? {
            choices.first { $0.id == (id ?? HarnessChoice.claude) }
        }
    }

    /// The chosen harness, model and mode as one value.
    static func pick(_ config: Config) -> HarnessChoice.Pick {
        HarnessChoice.Pick(harness: config.harness, model: config.model, mode: config.mode)
    }

    static let prefix = "new:"

    /// `/Users/x/Code/tab` as `~/Code/tab`.
    static func short(_ path: String) -> String {
        for prefix in ["/Users/", "/home/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") { return "~" + rest[slash...] }
            return "~"
        }
        return path
    }
    static func isDraft(_ agent: Agent) -> Bool { agent.id.hasPrefix(prefix) }

    /// A draft's `Agent` from its key (`host<tab>new:…`).
    static func agent(key: String) -> Agent? {
        let parts = key.split(separator: "\t", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[1].hasPrefix(prefix) else { return nil }
        return Agent(id: parts[1], host: parts[0])
    }

    private(set) var configs: [String: Config] = [:]
    /// What each source's daemon said in `new_chat`, by source name.
    private(set) var nodes: [String: [Node]] = [:]
    /// A draft that was started: its key, and the agent it became.
    var started: (draft: String, agent: String, host: String)?

    private let defaults = UserDefaults.standard

    /// The setting "New chats skip permission prompts" (on by default).
    static let skipKey = "newChat.skipPermissions"
    var skipPrompts: Bool { defaults.object(forKey: Self.skipKey) as? Bool ?? true }
    /// Drafts whose mode chip the owner set: the bypass default leaves them.
    private var chosenMode: Set<String> = []

    init() { migrateModes() }

    /// Remembered modes from before the setting (version 1) are dropped
    /// once, so an old "Ask" does not come back; bypass is kept.
    private func migrateModes() {
        let versionKey = "newChat.modeVersion"
        let version = defaults.integer(forKey: versionKey)
        guard version < HarnessChoice.modeVersion else { return }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("newChat.pick.") {
            guard let data = defaults.data(forKey: key),
                  var pick = try? JSONDecoder().decode(HarnessChoice.Pick.self, from: data) else { continue }
            pick.mode = HarnessChoice.migratedMode(pick.mode, from: version)
            if let data = try? JSONEncoder().encode(pick) { defaults.set(data, forKey: key) }
        }
        if let data = defaults.data(forKey: "newChat.last"), var last = try? JSONDecoder().decode(Config.self, from: data) {
            last.mode = HarnessChoice.migratedMode(last.mode, from: version)
            if let data = try? JSONEncoder().encode(last) { defaults.set(data, forKey: "newChat.last") }
        }
        defaults.set(HarnessChoice.modeVersion, forKey: versionKey)
    }

    /// The bypass default, once the node's harness is known.
    private func defaultMode(_ config: inout Config, key: String) {
        guard let node = node(config), node.listed else { return }
        config.mode = HarnessChoice.draftMode(config.mode, harness: node.harness(config.harness),
                                              skipPrompts: skipPrompts, chosen: chosenMode.contains(key))
    }

    /// The draft to open: the one left with text in it, else a new one.
    func draft(host: String) -> Agent {
        if let id = defaults.string(forKey: "newChat.open"), id.hasPrefix(Self.prefix) {
            let agent = Agent(id: id, host: host)
            if Drafts.shared.has(agent.key) { return agent }
        }
        let agent = Agent(id: Self.prefix + UUID().uuidString.lowercased(), host: host)
        defaults.set(agent.id, forKey: "newChat.open")
        return agent
    }

    /// The draft's settings came from this agent (its title), by draft key;
    /// and why they could not (its node is offline).
    private(set) var inherited: [String: String] = [:]
    private(set) var notes: [String: String] = [:]

    /// A new chat started while `from` was open takes its settings: node,
    /// folder (none for a no-folder chat), model, mode and project. A draft
    /// that already has text keeps its own.
    func draft(host: String, from source: Agent?) -> Agent {
        let agent = draft(host: host)
        guard let source, !Drafts.shared.has(agent.key) else { return agent }
        inherited[agent.key] = nil
        notes[agent.key] = nil
        chosenMode.remove(agent.key)
        if source.isLinkDown {
            configs[agent.key] = nil
            _ = config(agent)
            notes[agent.key] = "\(source.link ?? "Its node") is offline: last used settings"
            return agent
        }
        var config = Config(host: source.host)
        config.node = source.link ?? ""
        config.cwd = source.scratch == true ? "" : source.cwd ?? ""
        // Its harness too: an OpenCode agent's model means nothing to Claude.
        let harness = source.harnessID
        if harness == HarnessChoice.claude || harness == HarnessChoice.opencode || harness == HarnessChoice.antigravity {
            config.harness = harness == HarnessChoice.claude ? nil : harness
            config.model = source.model ?? ""
            config.mode = source.currentMode ?? ""
        }
        config.project = source.project ?? ""
        configs[agent.key] = config
        inherited[agent.key] = source.title
        revalidate(agent)
        return agent
    }

    /// Server, harness, model and mode as last used; folder and project
    /// start empty.
    func config(_ agent: Agent) -> Config {
        if let config = configs[agent.key] { return config }
        var config = Config(host: agent.host)
        if let data = defaults.data(forKey: "newChat.last"),
           let last = try? JSONDecoder().decode(Config.self, from: data), last.host == agent.host {
            config.node = last.node
            config.harness = last.harness
            config.model = last.model
            config.mode = last.mode
        }
        if let pick = remembered(host: config.host, node: config.node) { apply(pick, to: &config) }
        defaultMode(&config, key: agent.key)
        configs[agent.key] = config
        return config
    }

    /// Folder, model, project: the mode follows the bypass default unless
    /// it was chosen for this draft.
    func set(_ config: Config, for agent: Agent) {
        var config = config
        defaultMode(&config, key: agent.key)
        configs[agent.key] = config
    }

    /// The mode chip: the owner's choice for this draft, kept from now on.
    func setMode(_ mode: String, for agent: Agent) {
        chosenMode.insert(agent.key)
        var next = config(agent)
        next.mode = mode
        configs[agent.key] = next
    }

    /// Another server: its last used harness and model when there is one,
    /// then checked against what that server has.
    func move(_ agent: Agent, to node: String) {
        var next = config(agent)
        guard next.node != node else { return }
        next.node = node
        // A folder belongs to one machine.
        next.cwd = ""
        if inherited[agent.key] == nil, let pick = remembered(host: next.host, node: node) { apply(pick, to: &next) }
        configs[agent.key] = next
        notes[agent.key] = nil
        revalidate(agent)
    }

    /// The draft's harness, model and mode, as they can run on its node:
    /// what does not fit falls back to that node's default, with a note.
    func revalidate(_ agent: Agent) {
        guard var config = configs[agent.key], let node = node(config) else { return }
        let (pick, note) = HarnessChoice.validate(Self.pick(config), harnesses: node.harnesses, server: node.name)
        if pick != Self.pick(config) {
            apply(pick, to: &config)
            if let note { notes[agent.key] = note }
        }
        defaultMode(&config, key: agent.key)
        if config != configs[agent.key] { configs[agent.key] = config }
    }

    func remember(_ config: Config) {
        var last = config
        last.cwd = ""
        last.project = ""
        if let data = try? JSONEncoder().encode(last) { defaults.set(data, forKey: "newChat.last") }
        // Per server, so going back to one brings its harness back.
        if let data = try? JSONEncoder().encode(Self.pick(config)) {
            defaults.set(data, forKey: Self.pickKey(host: config.host, node: config.node))
        }
    }

    private static func pickKey(host: String, node: String) -> String { "newChat.pick.\(host)\t\(node)" }

    private func remembered(host: String, node: String) -> HarnessChoice.Pick? {
        defaults.data(forKey: Self.pickKey(host: host, node: node))
            .flatMap { try? JSONDecoder().decode(HarnessChoice.Pick.self, from: $0) }
    }

    private func apply(_ pick: HarnessChoice.Pick, to config: inout Config) {
        config.harness = pick.harnessID == HarnessChoice.claude ? nil : pick.harness
        config.model = pick.model
        config.mode = pick.mode
    }

    func finished(_ agent: Agent) {
        configs[agent.key] = nil
        inherited[agent.key] = nil
        notes[agent.key] = nil
        chosenMode.remove(agent.key)
        if defaults.string(forKey: "newChat.open") == agent.id { defaults.removeObject(forKey: "newChat.open") }
    }

    /// `new_chat` once per open; an older daemon without it gets what the
    /// app knows: its links, Claude's aliases, the folders its rows ran in.
    func load(_ source: any DaemonSource) async {
        do {
            var reply = try await source.call(["op": "new_chat"], label: "New chat", seconds: 10) as? [String: Any]
            #if DEBUG
            // A canned reply (a JSON file), for the picker's screenshots
            // before a daemon sends harnesses.
            if let path = ProcessInfo.processInfo.environment["TMUX2_TEST_NEWCHAT_REPLY"],
               let data = FileManager.default.contents(atPath: path),
               let canned = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                reply = canned
            }
            #endif
            let rows = reply?["nodes"] as? [[String: Any]] ?? []
            guard !rows.isEmpty else { throw SourceError.unsupported("new_chat") }
            nodes[source.name] = rows.map { row in
                let models = (row["models"] as? [[String: Any]] ?? []).compactMap { map -> (id: String, label: String)? in
                    guard let id = map["id"] as? String else { return nil }
                    return (id, map["label"] as? String ?? id)
                }
                let folders = (row["recent_folders"] as? [[String: Any]] ?? []).compactMap { $0["cwd"] as? String }
                return Node(id: row["node"] as? String ?? "", name: row["name"] as? String ?? source.name,
                            link: row["link"] as? String, online: row["online"] as? Bool ?? true,
                            models: models.isEmpty ? Self.aliases : Self.withAliases(models),
                            modes: row["permission_modes"] as? [String] ?? PermissionMode.allCases.map(\.rawValue),
                            folders: folders,
                            scratch: (row["scratch"] as? [String: Any])?["available"] as? Bool ?? false,
                            harnesses: HarnessChoice.parse(row))
            }
        } catch {
            nodes[source.name] = fallback(source)
        }
        // Open drafts of this source, against what it has now.
        for key in configs.keys {
            if let agent = Self.agent(key: key), agent.host == source.name { revalidate(agent) }
        }
    }

    static let aliases: [(id: String, label: String)] = [("default", "Default"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable")]

    /// A daemon's list with any alias it does not send yet put in after
    /// its own aliases (an older daemon's list stops at haiku).
    static func withAliases(_ models: [(id: String, label: String)]) -> [(id: String, label: String)] {
        let missing = aliases.filter { a in !models.contains { $0.id == a.id } }
        guard !missing.isEmpty else { return models }
        let at = models.lastIndex { m in aliases.contains { $0.id == m.id } }.map { $0 + 1 } ?? 0
        var out = models
        out.insert(contentsOf: missing, at: at)
        return out
    }

    private func fallback(_ source: any DaemonSource) -> [Node] {
        func folders(_ link: String?) -> [String] {
            var seen = Set<String>()
            return source.agents
                .filter { $0.link == link && $0.scratch != true }
                .sorted { ($0.last_active_ms ?? 0) > ($1.last_active_ms ?? 0) }
                .compactMap(\.cwd)
                .filter { seen.insert($0).inserted }
                .prefix(20).map { $0 }
        }
        let modes = PermissionMode.allCases.map(\.rawValue)
        var list = [Node(id: "", name: source.name, link: nil, online: source.state == .online,
                         models: Self.aliases, modes: modes, folders: folders(nil), scratch: false, listed: false)]
        for link in source.links {
            list.append(Node(id: link.name, name: link.name, link: link.name, online: link.state == "up",
                             models: Self.aliases, modes: modes, folders: folders(link.name), scratch: false,
                             listed: false))
        }
        return list
    }

    func node(_ config: Config) -> Node? {
        nodes[config.host]?.first { ($0.link ?? "") == config.node }
    }
}
