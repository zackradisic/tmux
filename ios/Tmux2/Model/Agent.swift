import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// One row of `agents/list`, tagged with the host it came from.
///
/// Not `Identifiable`: `id` is the Claude session id, which two machines can
/// share (a session copied and resumed on both). An agent is `ref` (id and
/// node), and `key` (with the host) wherever a string is wanted, so a list
/// keyed by `id` alone does not compile by accident.
struct Agent: Decodable, Hashable {
    var id: String
    var kind: String?
    var status: String?
    var name: String?
    var user_name: String?
    var task: String?
    var note: String?
    var session: String?
    var server: String?
    var pane: Int?
    var cwd: String?
    var git_branch: String?
    var model: String?
    var project: String?
    var project_opt: String?
    var transcript_path: String?
    var last_active_ms: Int64?
    var ended_ms: Int64?
    var waiting_ms: Int64?
    var acked_ms: Int64?
    /// When the user last had it open in a frontend (`act view`).
    var viewed_ms: Int64?
    /// When the running turn began (working rows only).
    var turn_started_ms: Int64?
    /// Its turn ended but a background shell it started still runs ("shell").
    var parked: String?
    /// `{"kind":"compacting","since_ms","trigger"}` while it compacts its
    /// conversation (PROTOCOL.md "activity"); state stays working.
    var activity: Activity?
    struct Activity: Decodable, Hashable {
        var kind: String?
        var since_ms: Int64?
        var trigger: String?
    }
    var isCompacting: Bool { activity?.kind == "compacting" }
    /// agenthubd only: started in a pty the daemon holds, or only watched.
    var owned: Bool?
    var pid: Int?
    /// agenthubd's name for `status`.
    var state: String?
    var node: String?
    var started_ms: Int64?
    /// agenthubd: the prompt an owned agent waits on. Set by the source,
    /// not decoded (its input is free-form JSON).
    var request: AgentRequest?
    // agenthubd rows (PROTOCOL.md "Agents"); nil from the phone adapter.
    var title_source: String?
    var slug: String?
    var project_source: String?
    var branch: String?
    var harness_version: String?
    /// The program running it (`claude`, `opencode`, …), when the daemon
    /// says; `harnessID` falls back to `kind` and the id's prefix.
    var harness: String?
    var life: String?
    var archived: Bool?
    /// The daemon's own unread rule, when it sends one.
    var daemonUnread: Bool?
    var reason: String?
    var can: [String]?
    var permission_mode: String?
    /// Codex and Antigravity rows: their own mode and effort (PROTOCOL.md
    /// "Codex", "Antigravity"); Claude's mode is `permission_mode`.
    var mode: String?
    var effort: String?
    var waiting_for: String?
    var workspace: Workspace?
    /// Rows a replica holds for another node: the link's name here.
    var link: String?
    var remote: Bool?
    var link_down: Bool?
    var link_down_since: Int64?
    /// Started with no folder: the daemon's own scratch folder.
    var scratch: Bool?
    /// A fork's source (PROTOCOL.md "Fork"): `{agent, node}`.
    var forked_from: ForkedFrom?
    /// Messages the daemon holds until the agent is idle (PROTOCOL.md
    /// "Queued messages"), in delivery order; absent when empty.
    var queue: [QueuedMessage]?
    /// A user interrupt paused the queue: nothing is sent until a send,
    /// a steer or `queue_resume`.
    var queue_paused: Bool?
    /// Subagents the daemon sees running for this agent (PROTOCOL.md row
    /// fields). Only Antigravity's are drawn from here: its children run
    /// detached, so the transcript never shows them still going.
    var subagents: [Subagent]?
    struct Subagent: Decodable, Hashable {
        var id: String
        var desc: String?
        var type: String?
    }
    struct ForkedFrom: Decodable, Hashable {
        var agent: String
        var node: String?
    }
    var host: String = ""
    /// Which agent this is to the daemon: its id and owning node.
    var ref: AgentRef { AgentRef(id: id, node: node) }
    /// Unique across hosts and nodes, unlike `id`: `host<tab>node<tab>id`,
    /// or `host<tab>id` for a row with no node (the ssh adapter's).
    var key: String { Agent.key(host: host, ref: ref) }
    /// What `key` was before rows were told apart by node; persisted state
    /// saved under it is adopted by the one row it can mean (`AgentKeys`).
    var legacyKey: String { "\(host)\t\(id)" }

    static func key(host: String, ref: AgentRef) -> String {
        ref.node.map { "\(host)\t\($0)\t\(ref.id)" } ?? "\(host)\t\(ref.id)"
    }

    /// `key` taken apart: the host, the node when it names one, the id.
    static func parse(key: String) -> (host: String, ref: AgentRef)? {
        let parts = key.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 2: return (parts[0], AgentRef(id: parts[1], node: nil))
        case 3: return (parts[0], AgentRef(id: parts[2], node: parts[1]))
        default: return nil
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, status, name, user_name, task, note, session, server, pane, cwd
        case git_branch, model, project, project_opt, transcript_path
        case last_active_ms, ended_ms, waiting_ms, acked_ms, viewed_ms, turn_started_ms, parked, activity
        case owned, pid, state, node, started_ms
        case title_source, slug, project_source, branch, harness_version, harness, life, archived
        case daemonUnread = "unread"
        case reason, can, permission_mode, mode, effort, waiting_for, workspace, link, remote, link_down, link_down_since, scratch
        case forked_from, queue, queue_paused, subagents
    }

    struct Workspace: Decodable, Hashable {
        var kind: String?
        var session: String?
        var window: String?
        var pane: String?
    }

    /// The daemon's `name` is already the resolved title; the phone
    /// adapter's rows resolve it here.
    var title: String {
        let raw = title_source != nil ? (name ?? slug ?? shortID) : (user_name ?? name ?? shortID)
        return Agent.displayTitle(raw)
    }

    /// Claude Code puts a spinner glyph before its terminal title ("✳ Hourly
    /// inference monitoring", "* …"); the list shows the words.
    static func displayTitle(_ raw: String) -> String {
        var text = Substring(raw)
        while let first = text.first, "✳✶✻✽✢·*".contains(first),
              text.dropFirst().first?.isWhitespace == true {
            text = text.dropFirst().drop(while: \.isWhitespace)
        }
        return text.isEmpty ? raw : String(text)
    }

    var isEnded: Bool { ended_ms != nil || status == "done" && title_source != nil }
    var isArchived: Bool { archived == true || life == "archived" }
    var isLinkDown: Bool { link_down == true }

    /// The daemon's `can`: the ops that work on this row now.
    func allows(_ op: String) -> Bool { can?.contains(op) ?? false }
    /// Which harness runs it: the row's `harness`, its `kind`, else the
    /// id's prefix (`opencode:<session>`), Claude when nothing says.
    var harnessID: String {
        if let harness, !harness.isEmpty { return harness }
        if let kind, !kind.isEmpty { return kind }
        if let colon = id.firstIndex(of: ":"), colon != id.startIndex { return String(id[..<colon]) }
        return "claude"
    }
    var isClaude: Bool { harnessID == "claude" }
    /// The mode in its harness's terms: Claude's permission mode, else the
    /// row's `mode`.
    var currentMode: String? { isClaude ? permission_mode : mode ?? permission_mode }
    var shortID: String { String(id.split(separator: ":").last?.prefix(8) ?? "") }

    /// How another agent addresses this one (`agenthub msg send <to>`,
    /// PROTOCOL.md "Mailbox"): `claude:<uuid>`, and `@<node>` (the link's
    /// name) when it lives on a linked node.
    var address: String { link.map { "\(id)@\($0)" } ?? id }

    /// Puts `address` on the clipboard, with a tap on the phone.
    @MainActor func copyAddress() {
        #if os(iOS)
        UIPasteboard.general.string = address
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
        #endif
    }

    /// `project_of` in the picker: the tag, the `@project` option, the
    /// session unless it is only a number, then the directory.
    var group: String {
        func clean(_ text: String?) -> String? {
            text.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        if let name = clean(project) ?? clean(project_opt) { return name }
        if let name = clean(session), !name.allSatisfy(\.isNumber) { return name }
        // A chat with no folder: its scratch folder's name means nothing.
        if scratch == true { return "Chats" }
        return clean(cwd.map { ($0 as NSString).lastPathComponent }) ?? "other"
    }

    /// The server the row runs on: `local` means the host we asked.
    var serverName: String {
        guard let server, !server.isEmpty, server != "local" else { return host }
        return server
    }

    /// `agents new --fork` knows these, and only for the host's own rows.
    var canFork: Bool {
        (kind == "claude" || kind == "opencode") && session != nil && pane != nil && serverName == host
    }

    /// Stopped for the user since they last got to it.
    var unread: Bool {
        if let daemonUnread { return daemonUnread && !isEnded }
        guard ended_ms == nil, urgency < 3, let waiting_ms else { return false }
        return (acked_ms ?? -1) < waiting_ms
    }

    /// The rank a row sorts by: what wants you first.
    var urgency: Int {
        if isEnded { return 3 }
        return switch status {
        case "needs_input": 0
        case "working": 1
        case "waiting": 2
        default: 3
        }
    }

    var statusLabel: String {
        switch status {
        case "needs_input": "Needs input"
        case "working": "Working"
        case "waiting": "Idle"
        case "done": "Done"
        default: status ?? "Unknown"
        }
    }
}

/// Persisted state saved under `Agent.legacyKey` (`host<tab>id`, before a
/// row was told apart by its node) goes to the row's `key` when exactly one
/// row of that host has the id. With two (the same session live on two
/// nodes) neither takes it: there is no telling whose it was.
@MainActor enum AgentKeys {
    static func adopt(_ agents: [Agent]) {
        var rows: [String: [Agent]] = [:]
        for agent in agents { rows[agent.legacyKey, default: []].append(agent) }
        for (old, same) in rows where same.count == 1 && same[0].key != old {
            let new = same[0].key
            Drafts.shared.adopt(from: old, to: new)
            TranscriptCache.shared.adopt(from: old, to: new)
        }
    }

    /// The row each saved key names: its own `key`, or an old key that
    /// only one row can mean.
    static func index(_ agents: [Agent]) -> [String: Agent] {
        var map: [String: Agent] = [:]
        var old: [String: [Agent]] = [:]
        for agent in agents {
            map[agent.key] = agent
            if agent.key != agent.legacyKey { old[agent.legacyKey, default: []].append(agent) }
        }
        for (key, same) in old where same.count == 1 && map[key] == nil { map[key] = same[0] }
        return map
    }
}

struct AgentList: Decodable {
    var agents: [Agent]
}

/// What an owned agent waits on (agenthubd's `request`): a permission
/// prompt for one tool call, or AskUserQuestion's questions.
struct AgentRequest: Hashable {
    /// An option carries its `preview` when the tool gave one (both
    /// daemon paths pass the questions through whole).
    typealias Option = AskOption
    typealias Question = AskQuestion

    var id: String
    var kind: String
    var tool: String?
    /// The tool's input as pretty JSON, for the card to show.
    var input: String?
    /// The command or path the input is about, when it has one.
    var summary: String?
    var questions: [Question]
    /// Claude's own words for the prompt, when it gives them.
    var title: String?
    var detail: String?
    var reason: String?
    var blockedPath: String?
    /// `allow_session` has a rule to apply.
    var canAllowSession: Bool

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, let kind = json["kind"] as? String else { return nil }
        self.id = id
        self.kind = kind
        tool = json["tool"] as? String
        title = json["title"] as? String
        detail = json["description"] as? String
        reason = json["reason"] as? String
        blockedPath = json["blocked_path"] as? String
        canAllowSession = json["can_allow_session"] as? Bool ?? false
        if let value = json["input"] as? [String: Any] {
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                input = String(data: data, encoding: .utf8)
            }
            summary = ["command", "file_path", "url", "pattern", "description", "prompt"]
                .lazy.compactMap { value[$0] as? String }.first
        }
        questions = AskQuestion.list(json["questions"])
        if questions.isEmpty, kind == "question" {
            questions = AskQuestion.list((json["input"] as? [String: Any])?["questions"])
        }
    }

    var isPermission: Bool { kind == "permission" }

    /// The row's marker.
    var label: String { isPermission ? "Allow \(tool ?? "tool")?" : "Question" }
}
