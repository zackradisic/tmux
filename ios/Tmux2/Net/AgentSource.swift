import Foundation

/// Where a source stands. `notRunning` is the local daemon's own: nothing
/// listens on its socket, and the text is the command that starts it.
enum LinkState: Equatable {
    case offline
    case connecting
    case online
    case failed(String)
    case notRunning(String)
}

/// One place agents come from: a host over ssh running `tmux2-app`
/// (`HostLink`), or this machine's `agenthubd` (`LocalDaemon`). The views
/// talk to this and nothing below it.
@MainActor
protocol AgentSource: AnyObject, Sendable {
    /// Stable across launches; agents are tagged with `name`.
    var sourceID: String { get }
    var name: String { get }
    var state: LinkState { get }
    var agents: [Agent] { get }

    func connect()
    func disconnect()
    func reload() async throws

    /// The tail of the agent's transcript, then `onChange` with whatever
    /// grows. Same items whichever source.
    func follow(_ agent: Agent, onChange: @escaping ([Item]) -> Void) async throws -> TranscriptPage
    func earlier(_ agent: Agent, before key: String) async throws -> TranscriptPage
    func unfollow(_ agent: Agent)
    /// Whether `follow` works for this row; else `capture`.
    func hasTranscript(_ agent: Agent) -> Bool
    /// Whether a message can go to it now.
    func canSend(_ agent: Agent) -> Bool
    /// The pane's text, for an agent with no transcript to follow.
    func capture(_ agent: Agent) async throws -> String
    /// A user message into the agent. `steer` goes into the running turn
    /// instead of after it. Throws with the reason when refused.
    func send(_ text: String, to agent: Agent, steer: Bool) async throws
    /// Whether a message can steer the agent's running turn.
    func canSteer(_ agent: Agent) -> Bool

    /// Pictures go up as files the message names.
    var canUpload: Bool { get }
    func upload(_ jpeg: Data) async throws -> String
    /// The Remote Control session, for "Open in Claude".
    func remoteSession(of agent: Agent) async throws -> String?
    func fork(_ agent: Agent, name: String, prompt: String) async throws

    /// Start a new agent here (`New agent…`); the result is its id.
    var canSpawn: Bool { get }
    func spawn(_ options: SpawnOptions) async throws -> String
    /// Stop the running turn. A source may still refuse for one agent; the
    /// error says why.
    func canInterrupt(_ agent: Agent) -> Bool
    /// `force`: an Antigravity agent's running subagents are stopped too
    /// (without it the daemon refuses while any run).
    func interrupt(_ agent: Agent, force: Bool) async throws
    /// Answer the prompt the row carries (`request`), owned or terminal.
    func canAnswer(_ agent: Agent) -> Bool
    func answer(_ agent: Agent, _ answer: RequestAnswer) async throws
    /// Model and permission mode: agents the source started itself.
    func canSet(_ agent: Agent) -> Bool
    func set(_ agent: Agent, model: String?, permissionMode: String?, effort: String?) async throws
}

extension AgentSource {
    func set(_ agent: Agent, model: String?, permissionMode: String?) async throws {
        try await set(agent, model: model, permissionMode: permissionMode, effort: nil)
    }
}

struct SpawnOptions {
    var cwd: String
    var name = ""
    var model = ""
    var permissionMode = ""
    var resume = ""
    /// A linked node's name (agenthubd routes the spawn there); empty is here.
    var node = ""
    /// The project tag (`spawn`'s `project`).
    var project = ""
    /// `claude` or `opencode`; empty is left out (the daemon's default,
    /// Claude, and all an older daemon knows). `model` is in its naming.
    var harness = ""
}

extension PermissionMode {
    /// Any mode name the daemon lists, in T3's words where it has them.
    static func label(_ raw: String) -> String {
        switch raw {
        case "", "default": "Ask"
        case "acceptEdits": "Accept edits"
        case "plan": "Plan"
        case "auto": "Auto"
        case "bypassPermissions": "Skip permissions"
        case "full-access": "Full access"
        case "accept-edits": "Accept edits"
        default: raw
        }
    }
}

/// `answer`: a permission decision, or the answers to a question.
struct RequestAnswer {
    var request: String
    /// `allow`, `allow_session` or `deny`; nil for a question.
    var decision: String?
    /// Question text to the chosen labels, joined by ", " when several.
    var answers: [String: String] = [:]
    var text: String?
}

/// Claude Code's permission modes, as `--permission-mode` names them.
enum PermissionMode: String, CaseIterable {
    case standard = "default", acceptEdits, plan, bypassPermissions

    var title: String {
        switch self {
        case .standard: "Ask"
        case .acceptEdits: "Accept edits"
        case .plan: "Plan"
        case .bypassPermissions: "Bypass permissions"
        }
    }
}

enum SourceError: LocalizedError {
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let what): "\(what) is not available here"
        }
    }
}

/// What a source cannot do, it says so.
extension AgentSource {
    var canUpload: Bool { false }
    func upload(_ jpeg: Data) async throws -> String { throw SourceError.unsupported("Upload") }
    func remoteSession(of agent: Agent) async throws -> String? { nil }
    func fork(_ agent: Agent, name: String, prompt: String) async throws { throw SourceError.unsupported("Fork") }
    func canSteer(_ agent: Agent) -> Bool { false }
    func canSend(_ agent: Agent) -> Bool { true }
    var canSpawn: Bool { false }
    func spawn(_ options: SpawnOptions) async throws -> String { throw SourceError.unsupported("New agent") }
    func canInterrupt(_ agent: Agent) -> Bool { false }
    func canAnswer(_ agent: Agent) -> Bool { false }
    func canSet(_ agent: Agent) -> Bool { false }
    func interrupt(_ agent: Agent) async throws { try await interrupt(agent, force: false) }
    func interrupt(_ agent: Agent, force: Bool) async throws { throw SourceError.unsupported("Stop") }
    func answer(_ agent: Agent, _ answer: RequestAnswer) async throws { throw SourceError.unsupported("Answer") }
    func set(_ agent: Agent, model: String?, permissionMode: String?, effort: String?) async throws {
        throw SourceError.unsupported("Settings")
    }
}

/// The ssh path, as it was: these only route the protocol's calls to the
/// calls `HostLink` already had.
extension HostLink: AgentSource {
    var sourceID: String { host.id.uuidString }
    var name: String { host.name }
    var canUpload: Bool { true }

    func follow(_ agent: Agent, onChange: @escaping ([Item]) -> Void) async throws -> TranscriptPage {
        guard let path = agent.transcript_path else { throw SourceError.unsupported("Transcript") }
        return try await follow(path, onChange: onChange)
    }

    func earlier(_ agent: Agent, before key: String) async throws -> TranscriptPage {
        guard let path = agent.transcript_path else { throw SourceError.unsupported("Transcript") }
        return try await earlier(path, before: key)
    }

    func unfollow(_ agent: Agent) {
        if let path = agent.transcript_path { unfollow(path) }
    }

    func hasTranscript(_ agent: Agent) -> Bool { agent.transcript_path != nil && agent.kind == "claude" }

    func capture(_ agent: Agent) async throws -> String {
        (try await call("agents/capture", ["id": agent.id]) as? String) ?? ""
    }

    func send(_ text: String, to agent: Agent, steer: Bool) async throws {
        _ = try await call("mailbox/deliver", ["to": agent.id, "from": "iphone", "body": text])
    }
}

extension Item {
    /// A JSON array of items, dropping any that do not parse.
    static func list(_ value: Any?) -> [Item] {
        ((value as? [[String: Any]]) ?? []).compactMap(Item.init)
    }
}
