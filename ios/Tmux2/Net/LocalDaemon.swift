import Foundation
import Observation

/// This machine's `agenthubd`, over its unix socket (`~/Code/agenthub/
/// PROTOCOL.md`). Lists and subscribes for the agent rows (its own and,
/// as a replica, its linked nodes'), follows transcripts with the phone
/// adapter's item format, holds the picker settings it shares with the
/// tmux picker, and keeps trying to connect while the daemon is away.
@MainActor @Observable
final class LocalDaemon: AgentSource {
    /// What the not-running state tells the user to run: the installed
    /// daemon, else the build in the agenthub checkout.
    static var startCommand: String {
        let home = NSHomeDirectory()
        for path in ["\(home)/.local/bin/agenthubd", "\(home)/Code/agenthub/daemon/target/release/agenthubd"]
        where FileManager.default.isExecutableFile(atPath: path) {
            return path.replacingOccurrences(of: home, with: "~")
        }
        return "agenthubd"
    }

    let sourceID = "agenthubd"
    let name: String
    let socketPath: String
    private(set) var state = LinkState.offline {
        didSet {
            #if DEBUG
            if "\(state)" != "\(oldValue)" { FileHandle.standardError.write(Data("[daemon] state \(state)\n".utf8)) }
            #endif
        }
    }
    /// Live rows, and with `includeEnded` the ended and imported ones too.
    /// Kept across a disconnect, shown as stale.
    private(set) var agents: [Agent] = []
    /// When the rows were last known current: set while online, frozen
    /// when the socket goes.
    private(set) var freshAt: Date?
    /// The daemon's `hello`.
    private(set) var node: String?
    private(set) var version: String?
    private(set) var attachLimits = AttachLimits()
    private(set) var replica = false
    /// `links`: the nodes this one dials, for the node picker.
    private(set) var links: [LinkInfo] = []
    /// The picker settings shared with tmux (`settings`).
    private(set) var projOrder: [String] = []
    /// `proj\u{1}<name>` (or `srv\u{1}<server>`) to expanded.
    private(set) var folds: [String: Bool] = [:]
    private(set) var pickGroup: String?

    /// `list` with `all`: ended agents and imported rows as well.
    var includeEnded = false {
        didSet { if includeEnded != oldValue { Task { try? await reload() } } }
    }

    private var line: UnixLine?
    private var loop: Task<Void, Never>?
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<Any?, Error>] = [:]
    /// Keyed by agent and node, as the daemon names growth lines; with the
    /// agent's `key` for the cache.
    private var follows: [AgentRef: (key: String, onChange: ([Item]) -> Void)] = [:]
    /// The last event applied; events at or below it are old news.
    private var seq: Int64 = 0
    /// Old ids to new, from `was` (`/clear` gave the session a new id).
    private var renamed: [AgentRef: AgentRef] = [:]

    struct LinkInfo: Hashable {
        var name: String
        var state: String
        var node: String?
        var downSince: Int64?
    }

    /// One conversation match from `search`.
    struct SearchHit: Identifiable, Hashable {
        var agent: String
        var name: String
        var snippet: String
        var live: Bool
        var lastActive: Int64?
        var id: String { agent }
    }

    init(socketPath: String = LocalDaemon.defaultSocket, name: String = "this Mac") {
        self.socketPath = socketPath
        self.name = name
    }

    nonisolated static var defaultSocket: String {
        if let path = ProcessInfo.processInfo.environment["AGENTHUB_SOCK"], !path.isEmpty { return path }
        return NSHomeDirectory() + "/.local/state/agenthub/agenthubd.sock"
    }

    // MARK: Connection

    func connect() {
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.run() }
    }

    func disconnect() {
        loop?.cancel()
        loop = nil
        line?.close()
        drop(.offline)
    }

    /// Connect, serve until the socket closes, then try again: at once
    /// after a drop, then backing off to 5 s while nothing listens. The
    /// rows stay as they were, marked stale by the state.
    private func run() async {
        var delay = 0.25
        while !Task.isCancelled {
            let attempt = UnixLine()
            do {
                try attempt.open(socketPath)
            } catch {
                state = .notRunning(Self.startCommand)
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 5)
                continue
            }
            line = attempt
            #if DEBUG
            FileHandle.standardError.write(Data("[daemon] opened \(ObjectIdentifier(attempt))\n".utf8))
            #endif
            state = .connecting
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                attempt.start(onLine: { [weak self] text in self?.receive(text) },
                              onClose: { done.resume() })
                Task { await self.start(attempt) }
            }
            guard line === attempt else { return }
            if case .failed = state {
                // It listens but does not answer: say why, and back off.
                drop(state)
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 5)
            } else {
                drop(.notRunning(Self.startCommand))
                delay = 0.25
            }
        }
    }

    private func drop(_ end: LinkState) {
        line = nil
        state = end
        let lost = waiting
        waiting = [:]
        for continuation in lost.values { continuation.resume(throwing: LinkError.notConnected) }
    }

    /// `hello`, the settings and links, a snapshot, then events after it.
    /// Online only once the snapshot and subscription answered.
    private func start(_ attempt: UnixLine) async {
        do {
            let hello = try await request(["op": "hello"], label: "hello") as? [String: Any]
            node = hello?["node"] as? String
            version = hello?["version"] as? String
            replica = hello?["replica"] as? Bool ?? false
            attachLimits = AttachLimits(hello: hello)
            try? await loadSettings()
            try? await loadLinks()
            try await resync()
            #if DEBUG
            FileHandle.standardError.write(Data("[daemon] resynced, current line \(line === attempt)\n".utf8))
            #endif
            if line === attempt {
                state = .online
                freshAt = Date()
            }
        } catch {
            guard line === attempt else { return }
            state = .failed(LinkError.describe(error))
            attempt.close()
        }
    }

    /// `list` then `subscribe` from its seq; `snapshot-required` lists again.
    private func resync() async throws {
        for _ in 0..<5 {
            try await reload()
            do {
                _ = try await request(["op": "subscribe", "after": seq], label: "subscribe")
                return
            } catch LinkError.remote(let why) where why == "snapshot-required" {
                continue
            }
        }
        throw LinkError.remote("snapshot-required, five times running")
    }

    func reload() async throws {
        var body: [String: Any] = ["op": "list"]
        if includeEnded {
            body["all"] = true
            body["limit"] = 1000
        }
        let result = try await request(body, label: "list") as? [String: Any]
        let rows = (result?["agents"] as? [[String: Any]]) ?? []
        agents = rows.compactMap(row)
        AgentKeys.adopt(agents)
        seq = (result?["seq"] as? NSNumber)?.int64Value ?? 0
    }

    func loadSettings() async throws {
        let result = try await request(["op": "settings"], label: "settings") as? [String: Any]
        let settings = result?["settings"] as? [String: Any] ?? [:]
        projOrder = settings["pick_proj_order"] as? [String] ?? []
        folds = settings["pick_folds"] as? [String: Bool] ?? [:]
        pickGroup = settings["pick_group"] as? String
    }

    func loadLinks() async throws {
        let result = try await request(["op": "links"], label: "links") as? [String: Any]
        links = ((result?["links"] as? [[String: Any]]) ?? []).compactMap { map in
            guard let name = map["name"] as? String else { return nil }
            return LinkInfo(name: name, state: map["state"] as? String ?? "down", node: map["node"] as? String,
                            downSince: (map["link_down_since"] as? NSNumber)?.int64Value)
        }
    }

    // MARK: Requests

    func call(_ body: [String: Any], label: String, seconds: Double) async throws -> Any? {
        try await request(body, label: label, seconds: Int(seconds.rounded(.up)))
    }

    private func request(_ body: [String: Any], label: String, seconds: Int = 10) async throws -> Any? {
        guard let line else { throw LinkError.notConnected }
        let id = nextID
        nextID += 1
        var object = body
        object["id"] = id
        let data = try JSONSerialization.data(withJSONObject: object)
        #if DEBUG
        FileHandle.standardError.write(Data("[daemon] -> \(label) \(id) on \(ObjectIdentifier(line))\n".utf8))
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            line.send(data)
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                self.waiting.removeValue(forKey: id)?.resume(throwing: LinkError.timedOut(label))
            }
        }
    }

    private func receive(_ text: String) {
        guard let data = text.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = (message["id"] as? NSNumber)?.intValue {
            guard let continuation = waiting.removeValue(forKey: id) else { return }
            if let error = message["error"] {
                continuation.resume(throwing: LinkError.remote(error as? String ?? "\(error)"))
            } else {
                continuation.resume(returning: message["result"])
            }
        } else if let id = message["transcript"] as? String {
            guard let ref = AgentRef.resolve(id, node: message["node"] as? String, among: follows.keys),
                  let follow = follows[ref] else { return }
            TranscriptCache.shared.merge(follow.key, items: message["items"])
            follow.onChange(Item.list(message["items"]))
        } else if let event = message["event"] as? String {
            apply(event, message)
        }
    }

    private func apply(_ event: String, _ message: [String: Any]) {
        if let at = (message["seq"] as? NSNumber)?.int64Value {
            guard at > seq else { return }
            seq = at
        }
        switch event {
        case "agent":
            guard let fields = message["agent"] as? [String: Any], let agent = row(fields) else { return }
            if let was = message["was"] as? String ?? fields["was"] as? String, was != agent.id {
                // `/clear` on that node: the old id there, not a namesake elsewhere.
                let old = AgentRef(id: was, node: agent.node)
                renamed[old] = agent.ref
                agents.removeAll { $0.ref == old }
            }
            upsert(agent)
        case "gone":
            // By id and node; a line with no node only when one row has the id.
            guard let id = message["id"] as? String,
                  let ref = AgentRef.resolve(id, node: message["node"] as? String, among: agents.map(\.ref)) else { return }
            if includeEnded, let at = agents.firstIndex(where: { $0.ref == ref }) {
                // Ended, not forgotten: `list all` would show it.
                if agents[at].ended_ms == nil { agents[at].ended_ms = Int64(Date().timeIntervalSince1970 * 1000) }
                agents[at].status = "done"
            } else {
                agents.removeAll { $0.ref == ref }
            }
        case "resync":
            Task { try? await resync() }
        case "note", "terms":
            // PROTOCOL.md "Notes" / "Glossary": node-local, this daemon's own.
            Notebook.shared.event(event, message)
        case "anki":
            Cards.shared.changed(message["version"] as? String)
        default:
            break
        }
    }

    private func upsert(_ agent: Agent) {
        if let at = agents.firstIndex(where: { $0.ref == agent.ref }) {
            agents[at] = agent
        } else {
            agents.append(agent)
            AgentKeys.adopt(agents)
        }
    }

    /// A daemon row as the app's `Agent`: `state` is the picker's `status`.
    private func row(_ fields: [String: Any]) -> Agent? {
        guard let data = try? JSONSerialization.data(withJSONObject: fields),
              var agent = try? JSONDecoder().decode(Agent.self, from: data) else { return nil }
        agent.host = name
        agent.status = agent.status ?? agent.state
        agent.request = (fields["request"] as? [String: Any]).flatMap(AgentRequest.init)
        return agent
    }

    /// The id a row moved to, when `/clear` gave its process a new one.
    func successor(of agent: AgentRef) -> AgentRef? { renamed[agent] }

    // MARK: Store ops

    /// The row as the daemon has it now, live or ended; kept in the list.
    @discardableResult
    func get(_ agent: AgentRef) async throws -> Agent? {
        let result = try await request(agent.body("get"), label: "Info") as? [String: Any]
        guard let fields = result?["agent"] as? [String: Any], let agent = row(fields) else { return nil }
        upsert(agent)
        return agent
    }

    /// A user fact: rename, project, archive, unarchive, ack, unack.
    func act(_ agent: Agent, _ verb: String, _ value: String? = nil) async throws {
        var body = agent.ref.body("act")
        body["verb"] = verb
        if let value { body["value"] = value }
        let result = try await request(body, label: verb.capitalized)
        if let fields = result as? [String: Any], let row = row(fields["agent"] as? [String: Any] ?? fields) {
            upsert(row)
        }
    }

    func search(_ query: String, limit: Int = 30) async throws -> [SearchHit] {
        let result = try await request(["op": "search", "query": query, "limit": limit], label: "Search", seconds: 20)
        let hits = (result as? [String: Any])?["hits"] as? [[String: Any]] ?? []
        return hits.compactMap { hit in
            guard let agent = hit["agent"] as? String else { return nil }
            return SearchHit(agent: agent, name: hit["name"] as? String ?? agent,
                             snippet: hit["snippet"] as? String ?? "", live: hit["live"] as? Bool ?? false,
                             lastActive: (hit["last_active_ms"] as? NSNumber)?.int64Value)
        }
    }

    func setSetting(_ key: String, _ value: Any) {
        switch key {
        case "pick_proj_order": projOrder = value as? [String] ?? projOrder
        case "pick_folds": folds = value as? [String: Bool] ?? folds
        case "pick_group": pickGroup = value as? String
        default: break
        }
        Task { _ = try? await request(["op": "set_setting", "key": key, "value": value], label: "Settings") }
    }

    // MARK: AgentSource

    func follow(_ agent: Agent, onChange: @escaping ([Item]) -> Void) async throws -> TranscriptPage {
        let key = agent.key
        follows[agent.ref] = (key, onChange)
        // Replies come back as each is ready, so a linked node's slow read
        // holds nothing else on this connection up.
        var body = agent.ref.body("follow")
        body["limit"] = TranscriptPage.first
        let result = try await request(body, label: "Transcript", seconds: agent.link != nil ? 60 : 30)
        TranscriptCache.shared.store(key, result: result)
        return TranscriptPage(result)
    }

    func earlier(_ agent: Agent, before key: String) async throws -> TranscriptPage {
        var body = agent.ref.body("page")
        body["before"] = key
        body["limit"] = TranscriptPage.older
        let result = try await request(body, label: "Transcript", seconds: 30)
        return TranscriptPage(result)
    }

    func unfollow(_ agent: Agent) {
        follows[agent.ref] = nil
        Task { _ = try? await request(agent.ref.body("unfollow"), label: "unfollow") }
    }

    func capture(_ agent: Agent) async throws -> String {
        throw SourceError.unsupported("A transcript for \(agent.kind ?? "this agent")")
    }

    /// Every agent row names its transcript by id; the daemon resolves it.
    /// Claude's transcript, or the events of another harness's agent the
    /// daemon runs itself (an OpenCode chat it started).
    // The daemon serves transcripts for Claude rows, for agents it owns and,
    // since Nov 20 2026, for every OpenCode row (terminal-started ones too).
    func hasTranscript(_ agent: Agent) -> Bool { agent.isClaude || agent.owned == true || agent.kind == "opencode"
        || agent.harnessID == HarnessChoice.antigravity }

    func canSend(_ agent: Agent) -> Bool { agent.allows("send") }

    func send(_ text: String, to agent: Agent, steer: Bool) async throws {
        _ = try await deliver(text, to: agent, priority: SendRules.priority(steer: steer, canQueue: agent.allows("queue"), harness: agent.harnessID),
                              msg: UUID().uuidString.lowercased())
    }

    /// The receipt keeps the message id and whether the daemon delivered it
    /// or holds it in the agent's queue.
    func deliver(_ text: String, to agent: Agent, priority: String?, msg: String) async throws -> SendReceipt {
        var body = agent.ref.body("send")
        body["text"] = text
        body["msg"] = msg
        if let priority { body["priority"] = priority }
        let reply = try await request(body, label: "Send")
        guard let outcome = SendOutcome.parse(reply) else { throw LinkError.remote("the daemon did not take it") }
        return SendReceipt(msg: msg, outcome: outcome)
    }

    /// Claude's own session file names the Remote Control session.
    func remoteSession(of agent: Agent) async throws -> String? {
        guard agent.remote != true, let pid = agent.pid else { return nil }
        let path = NSHomeDirectory() + "/.claude/sessions/\(pid).json"
        guard let data = FileManager.default.contents(atPath: path),
              let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return map["bridgeSessionId"] as? String
    }

    var canSpawn: Bool { true }

    func spawn(_ options: SpawnOptions) async throws -> String {
        var body: [String: Any] = ["op": "spawn", "cwd": options.cwd]
        for (key, value) in [("name", options.name), ("model", options.model),
                             ("permission_mode", options.permissionMode), ("resume", options.resume),
                             ("node", options.node), ("project", options.project), ("harness", options.harness)]
        where !value.isEmpty {
            body[key] = value
        }
        let result = try await request(body, label: "New agent", seconds: 60) as? [String: Any]
        return result?["agent"] as? String ?? ""
    }

    /// The row's `can` decides, never a guess from owned/observed.
    func canSteer(_ agent: Agent) -> Bool { agent.owned == true && agent.allows("send") && agent.status == "working" }
    func canInterrupt(_ agent: Agent) -> Bool { agent.allows("interrupt") }
    func canAnswer(_ agent: Agent) -> Bool { agent.request != nil && agent.allows("answer") }
    func canSet(_ agent: Agent) -> Bool { agent.allows("set") }

    func interrupt(_ agent: Agent, force: Bool) async throws {
        var body = agent.ref.body("interrupt")
        if force { body["force"] = true }
        _ = try await request(body, label: "Stop")
    }

    func answer(_ agent: Agent, _ answer: RequestAnswer) async throws {
        var body = agent.ref.body("answer")
        body["request"] = answer.request
        if let decision = answer.decision { body["decision"] = decision }
        if !answer.answers.isEmpty { body["answers"] = answer.answers }
        if let text = answer.text, !text.isEmpty { body["text"] = text }
        _ = try await request(body, label: "Answer")
    }

    func set(_ agent: Agent, model: String?, permissionMode: String?, effort: String?) async throws {
        var body = agent.ref.body("set")
        if let model { body["model"] = model }
        if let permissionMode { body["permission_mode"] = permissionMode }
        if let effort { body["effort"] = effort }
        _ = try await request(body, label: "Settings")
    }

    func kill(_ agent: Agent) async throws {
        _ = try await request(agent.ref.body("kill"), label: "Kill")
    }
}

/// What `send` answered: the message id it went under.
struct SendReceipt {
    var msg: String
    /// Delivered, or held in the daemon's queue.
    var outcome: SendOutcome
    var duplicate: Bool {
        switch outcome {
        case .delivered(let d), .queued(_, let d): d
        }
    }
    var queued: Bool { if case .queued = outcome { true } else { false } }
}

/// A unix stream socket read a line at a time on its own thread. Writes
/// go through one serial queue so lines never interleave.
final class UnixLine: @unchecked Sendable {
    private var fd: Int32 = -1
    private let writes = DispatchQueue(label: "agenthubd.write")
    private let lock = NSLock()

    enum Failure: LocalizedError {
        case path, socket(Int32), connect(Int32)
        var errorDescription: String? {
            switch self {
            case .path: "Socket path too long"
            case .socket(let code), .connect(let code): String(cString: strerror(code))
            }
        }
    }

    /// Connect, or throw at once: ENOENT and ECONNREFUSED both mean no
    /// daemon.
    func open(_ path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < room else { throw Failure.path }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        var on: Int32 = 1
        // A write after the daemon dies must fail, not kill the app.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard status == 0 else {
            let code = errno
            Darwin.close(fd)
            throw Failure.connect(code)
        }
        self.fd = fd
    }

    /// Read until EOF; every line and the close land on the main actor, in
    /// order.
    func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void) {
        let fd = self.fd
        Thread.detachNewThread {
            var pending = LineBuffer()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 { break }
                let lines = pending.append(buffer[0..<count])
                if !lines.isEmpty {
                    DispatchQueue.main.async { MainActor.assumeIsolated { lines.forEach(onLine) } }
                }
            }
            self.close()
            DispatchQueue.main.async { MainActor.assumeIsolated { onClose() } }
        }
    }

    func send(_ data: Data) {
        writes.async { [self] in
            lock.lock()
            let fd = self.fd
            lock.unlock()
            guard fd >= 0 else { return }
            var bytes = [UInt8](data)
            bytes.append(10)
            var sent = 0
            while sent < bytes.count {
                let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if count <= 0 { return }
                sent += count
            }
        }
    }

    /// Shut the socket: the reader sees EOF and reports the close.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        fd = -1
    }
}
