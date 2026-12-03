import Foundation
import Observation

/// A host's `agenthubd`, reached over ssh: the phone runs `agenthub link`
/// there (a stdio pipe to the daemon's socket, starting it if need be) and
/// speaks the frontend protocol through `DaemonClient`, as `LocalDaemon`
/// does over the socket. A plain `hello` makes it a frontend, so a replica
/// host lists the rows of the nodes linked to it as well as its own.
///
/// The rows stay on screen across a reconnect and a relaunch (cached),
/// shown as stale until the snapshot is current again.
@MainActor @Observable
final class RemoteDaemon: DaemonSource {
    let host: Host
    let jumps: [Host]
    private(set) var state = LinkState.offline {
        didSet {
            #if DEBUG
            if DaemonClient.tracing, state != oldValue { DaemonClient.trace("link \(host.name) \(state)") }
            #endif
            if state != oldValue {
                let took = connectingSince.map { String(format: " after %.1fs", Date().timeIntervalSince($0)) } ?? ""
                LinkLog.note("\(host.name) \(host.user)@\(host.address): \(state)\(state == .connecting ? "" : took)")
            }
        }
    }
    private(set) var agents: [Agent] = []
    private(set) var freshAt: Date?
    private(set) var node: String?
    private(set) var version: String?
    private(set) var replica = false
    private(set) var attachLimits = AttachLimits()
    /// The host transcribes uploaded audio (`hello`'s `speech.available`).
    private(set) var speechAvailable = false
    /// It takes audio while it is recorded (`transcribe_start`).
    private(set) var speechStreaming = false
    private(set) var links: [LocalDaemon.LinkInfo] = []
    private(set) var projOrder: [String] = []
    private(set) var folds: [String: Bool] = [:]
    private(set) var pickGroup: String?

    var includeEnded = false {
        didSet { if includeEnded != oldValue { Task { try? await reload() } } }
    }

    var sourceID: String { host.id.uuidString }
    var name: String { host.name }

    private var client: DaemonClient?
    private var loop: Task<Void, Never>?
    private var seq: Int64 = 0
    private var renamed: [AgentRef: AgentRef] = [:]
    /// The rows as the daemon sent them, for the cache, by agent and node.
    private var raw: [AgentRef: [String: Any]] = [:]

    /// Ends the running `serve` at once (a restart does not wait for a dead
    /// ssh connection to notice it is dead).
    @ObservationIgnored private var endServe: ((String) -> Void)?
    @ObservationIgnored private var connectingSince: Date?

    init(host: Host, jumps: [Host] = []) {
        self.host = host
        self.jumps = jumps
        restoreCache()
        #if os(iOS)
        netWatch = NetWatch.shared.onChange { [weak self] in self?.networkChanged() }
        #endif
    }

    @ObservationIgnored private var netWatch: UUID?

    /// The phone moved network (Wi-Fi to cellular, a new cell, back): a link
    /// that is not up tries again now instead of waiting out its back-off;
    /// one that says it is up must answer a `hello` within 4 s or start over
    /// (its socket may be bound to the network that just went away).
    private func networkChanged() {
        guard loop != nil else { return }
        LinkLog.note("\(host.name): network changed while \(state)")
        guard let client, !client.closed, state == .online else {
            restart()
            return
        }
        Task {
            do {
                _ = try await client.request(["op": "hello"], label: "hello", seconds: 4)
            } catch {
                if self.client === client {
                    LinkLog.note("\(host.name): no hello in 4 s after the network change, reconnecting")
                    restart()
                }
            }
        }
    }

    // MARK: Connection

    func connect() {
        if loop != nil, case .failed = state {
            // "Tap to retry": skip the rest of the back-off.
            loop?.cancel()
            loop = nil
            endServe?("Retry")
            endServe = nil
        }
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.run() }
    }

    func disconnect() {
        loop?.cancel()
        loop = nil
        endServe?("Disconnected")
        endServe = nil
        client?.close()
        client = nil
        saveCache()
        state = .offline
    }

    /// Back on screen: iOS may have killed the socket while the app was
    /// suspended without either end noticing. A link that is not up starts
    /// over at once; one that says it is up must answer a `hello` within a
    /// few seconds, or it starts over too.
    func wake() {
        if state == .connecting, let since = connectingSince, Date().timeIntervalSince(since) < 8 { return }
        guard loop != nil, let client, !client.closed, state == .online else {
            restart()
            return
        }
        Task {
            do {
                _ = try await client.request(["op": "hello"], label: "hello", seconds: 4)
            } catch {
                if self.client === client { restart() }
            }
        }
    }

    /// Drop everything about the current connection and connect afresh.
    private func restart() {
        #if DEBUG
        if DaemonClient.tracing { DaemonClient.trace("link \(host.name) restart from \(state)") }
        #endif
        disconnect()
        connect()
    }

    /// The transport: ssh to the host, or in a debug run this Mac's socket
    /// directly (the simulator can reach it), to look at the views against
    /// the fake daemon.
    private func transport() throws -> any LineTransport {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["TMUX2_TEST_DAEMON_SOCK"], !path.isEmpty {
            let line = UnixLine()
            try line.open(path)
            return line
        }
        #endif
        return SSHLine(host: host, jumps: jumps)
    }

    /// Connect, serve until the stream ends, then again: at once after a
    /// drop of a link that was up, else backing off to 30 s.
    private func run() async {
        var delay = 1.0
        while !Task.isCancelled {
            state = .connecting
            connectingSince = Date()
            let reason: String
            var attempt: DaemonClient?
            do {
                let client = DaemonClient(try transport())
                client.compress = true
                attempt = client
                self.client = client
                let closed = await serve(client)
                reason = closed
            } catch {
                reason = LinkError.describe(error)
            }
            // Only this run's own connection: a run that ends after a newer
            // one started must not take that one's client away.
            if let attempt {
                attempt.close()
                if client === attempt { client = nil }
            }
            guard !Task.isCancelled else { return }
            saveCache()
            if freshAt != nil, case .online = state {
                delay = 1
            }
            state = .failed(reason)
            try? await Task.sleep(for: .seconds(delay * Double.random(in: 0.75...1.25)))
            delay = min(delay * 2, 30)
        }
    }

    /// `hello`, settings and links, a snapshot, then events; returns why
    /// it ended.
    private func serve(_ client: DaemonClient) async -> String {
        await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            var finished = false
            let end = { (why: String) in
                guard !finished else { return }
                finished = true
                done.resume(returning: why)
            }
            endServe = end
            client.onEvent = { [weak self] event, message in self?.apply(event, message) }
            client.onClose = { end(client.transport.closeReason ?? "The connection closed") }
            client.start()
            Task {
                do {
                    let hello = try await client.hello()
                    node = hello.node
                    version = hello.version
                    replica = hello.replica
                    speechAvailable = hello.speechAvailable
                    attachLimits = hello.attach
                    speechStreaming = hello.speech?["streaming"] as? Bool ?? false
                    try? await loadSettings()
                    try? await loadLinks()
                    try await resync()
                    if self.client === client {
                        state = .online
                        freshAt = Date()
                        watch(client)
                    }
                } catch {
                    // Always end this attempt: a run left waiting here kept
                    // the link "connecting" for good.
                    client.close()
                    end(Self.describe(error, client))
                }
            }
        }
    }

    /// A connection that goes quiet without closing (the host asleep, a
    /// hotspot that dropped the route) must not keep reading as up: sends
    /// to it sat in the dead ssh stream until the host woke. Every 20 s
    /// with nothing heard, a `hello`; no answer in 15 s ends the
    /// connection, and `run` reconnects (offline meanwhile, so `Fleet`
    /// routes around it). In the background iOS suspends this; `wake`
    /// checks on the way back.
    private func watch(_ client: DaemonClient) {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(20))
                guard let self, self.client === client, !client.closed else { return }
                guard Date().timeIntervalSince(client.lastHeard) >= 20 else { continue }
                do {
                    _ = try await client.request(["op": "hello"], label: "hello", seconds: 15)
                } catch {
                    if self.client === client { self.endServe?("No answer from \(self.host.name) in 15 s") }
                    return
                }
            }
        }
    }

    private static func describe(_ error: Error, _ client: DaemonClient) -> String {
        if let why = client.transport.closeReason { return why }
        return LinkError.describe(error)
    }

    private func resync() async throws {
        for _ in 0..<5 {
            try await reload()
            do {
                try await live().subscribe(after: seq)
                return
            } catch let failure as DaemonFailure where failure.isSnapshotRequired {
                continue
            }
        }
        throw DaemonFailure.remote("snapshot-required, five times running")
    }

    /// The connection, for the host transcriber to send audio over.
    func liveClient() -> DaemonClient? {
        guard state == .online, let client, !client.closed else { return nil }
        return client
    }

    func call(_ body: [String: Any], label: String, seconds: Double) async throws -> Any? {
        try await live().request(body, label: label, seconds: seconds)
    }

    private func live() throws -> DaemonClient {
        guard let client, !client.closed else { throw DaemonFailure.notConnected }
        return client
    }

    func reload() async throws {
        let (at, rows) = try await live().list(all: includeEnded)
        raw = [:]
        for fields in rows {
            guard let ref = Self.ref(fields) else { continue }
            raw[ref] = fields
        }
        agents = rows.compactMap(row)
        AgentKeys.adopt(agents)
        seq = at
        saveCache()
    }

    func loadSettings() async throws {
        let settings = try await live().settings()
        projOrder = settings["pick_proj_order"] as? [String] ?? []
        folds = settings["pick_folds"] as? [String: Bool] ?? [:]
        pickGroup = settings["pick_group"] as? String
    }

    func loadLinks() async throws {
        links = try await live().links().compactMap { map in
            guard let name = map["name"] as? String else { return nil }
            return LocalDaemon.LinkInfo(name: name, state: map["state"] as? String ?? "down",
                                        node: map["node"] as? String,
                                        downSince: (map["link_down_since"] as? NSNumber)?.int64Value)
        }
    }

    // MARK: Events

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
                raw[old] = nil
            }
            raw[agent.ref] = fields
            upsert(agent)
        case "gone":
            // By id and node; a line with no node only when one row has the id.
            guard let id = message["id"] as? String,
                  let ref = AgentRef.resolve(id, node: message["node"] as? String, among: agents.map(\.ref)) else { return }
            if includeEnded, let at = agents.firstIndex(where: { $0.ref == ref }) {
                if agents[at].ended_ms == nil { agents[at].ended_ms = Int64(Date().timeIntervalSince1970 * 1000) }
                agents[at].status = "done"
            } else {
                agents.removeAll { $0.ref == ref }
                raw[ref] = nil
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

    private static func ref(_ fields: [String: Any]) -> AgentRef? {
        (fields["id"] as? String).map { AgentRef(id: $0, node: fields["node"] as? String) }
    }

    private func row(_ fields: [String: Any]) -> Agent? {
        guard let data = try? JSONSerialization.data(withJSONObject: fields),
              var agent = try? JSONDecoder().decode(Agent.self, from: data) else { return nil }
        agent.host = name
        agent.status = agent.status ?? agent.state
        agent.request = (fields["request"] as? [String: Any]).flatMap(AgentRequest.init)
        #if DEBUG
        if QuestionFixture.on, agent.id.contains("55555555") {
            agent.request = AgentRequest(QuestionFixture.request)
        }
        #endif
        return agent
    }

    func successor(of agent: AgentRef) -> AgentRef? { renamed[agent] }

    // MARK: Cache

    private var cacheKey: String { "daemon.rows.\(host.id)" }

    private func saveCache() {
        let rows = agents.compactMap { raw[$0.ref] }.filter { $0["ended_ms"] == nil || includeEnded }
        guard let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey)
        if let freshAt { UserDefaults.standard.set(freshAt, forKey: cacheKey + ".at") }
    }

    private func restoreCache() {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        for fields in rows {
            if let ref = Self.ref(fields) { raw[ref] = fields }
        }
        agents = rows.compactMap(row)
        AgentKeys.adopt(agents)
        freshAt = UserDefaults.standard.object(forKey: cacheKey + ".at") as? Date
    }

    // MARK: Store ops

    @discardableResult
    func get(_ agent: AgentRef) async throws -> Agent? {
        guard let fields = try await live().get(agent), let agent = row(fields) else { return nil }
        upsert(agent)
        return agent
    }

    func act(_ agent: Agent, _ verb: String, _ value: String?) async throws {
        if let fields = try await live().act(agent.ref, verb: verb, value: value), let row = row(fields) {
            upsert(row)
        }
    }

    func search(_ query: String, limit: Int) async throws -> [LocalDaemon.SearchHit] {
        try await live().search(query, limit: limit).compactMap { hit in
            guard let agent = hit["agent"] as? String else { return nil }
            return LocalDaemon.SearchHit(agent: agent, name: hit["name"] as? String ?? agent,
                                         snippet: hit["snippet"] as? String ?? "",
                                         live: hit["live"] as? Bool ?? false,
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
        nonisolated(unsafe) let value = value
        Task { try? await live().setSetting(key, value) }
    }

    // MARK: AgentSource

    func follow(_ agent: Agent, onChange: @escaping ([Item]) -> Void) async throws -> TranscriptPage {
        _ = try live()
        let key = agent.key
        let growth = { (raw: Any?) in
            TranscriptCache.shared.merge(key, items: raw)
            onChange(Item.list(raw))
        }
        // The daemon answers reads concurrently (PROTOCOL.md "Replies may
        // arrive out of order"), so a slow linked node holds nothing else up.
        let result = try await live().follow(agent.ref, seconds: agent.link != nil ? 60 : 30, onGrowth: growth)
        TranscriptCache.shared.store(key, result: result)
        #if DEBUG
        if QuestionFixture.on, agent.id.contains("33333333") {
            var page = TranscriptPage(result)
            page.items += QuestionFixture.items
            return page
        }
        #endif
        return TranscriptPage(result)
    }

    func earlier(_ agent: Agent, before key: String) async throws -> TranscriptPage {
        return TranscriptPage(try await live().page(agent.ref, before: key))
    }

    func unfollow(_ agent: Agent) {
        client?.unfollow(agent.ref)
    }

    func capture(_ agent: Agent) async throws -> String {
        throw SourceError.unsupported("A transcript for \(agent.kind ?? "this agent")")
    }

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

    func deliver(_ text: String, to agent: Agent, priority: String?, msg: String) async throws -> SendReceipt {
        SendReceipt(msg: msg, outcome: try await live().send(agent.ref, text: text, msg: msg, priority: priority))
    }

    var canSpawn: Bool { true }

    func spawn(_ options: SpawnOptions) async throws -> String {
        try await live().spawn(cwd: expand(options.cwd, node: options.node), name: options.name, model: options.model,
                               permissionMode: options.permissionMode, resume: options.resume, node: options.node,
                               project: options.project, harness: options.harness)
    }

    /// The daemon takes the folder as a path (it does not expand `~`), and
    /// a phone does not know the host's home: it is read off the folders
    /// that machine's agents ran in (`/Users/<user>`, `/home/<user>`).
    private func expand(_ path: String, node: String) -> String {
        let path = path.trimmingCharacters(in: .whitespaces)
        guard path == "~" || path.hasPrefix("~/") else { return path }
        var counts: [String: Int] = [:]
        for cwd in agents.filter({ ($0.link ?? "") == node }).compactMap(\.cwd) {
            let parts = cwd.split(separator: "/", omittingEmptySubsequences: true)
            if parts.count >= 2, parts[0] == "Users" || parts[0] == "home" {
                counts["/\(parts[0])/\(parts[1])", default: 0] += 1
            } else if parts.first == "root" {
                counts["/root", default: 0] += 1
            }
        }
        guard let home = counts.max(by: { $0.value < $1.value })?.key else { return path }
        return home + path.dropFirst()
    }

    func canSteer(_ agent: Agent) -> Bool { agent.owned == true && agent.allows("send") && agent.status == "working" }
    func canInterrupt(_ agent: Agent) -> Bool { agent.allows("interrupt") }
    func canAnswer(_ agent: Agent) -> Bool { agent.request != nil && agent.allows("answer") }
    func canSet(_ agent: Agent) -> Bool { agent.allows("set") }

    func interrupt(_ agent: Agent, force: Bool) async throws { try await live().interrupt(agent.ref, force: force) }

    func answer(_ agent: Agent, _ answer: RequestAnswer) async throws {
        try await live().answer(agent.ref, request: answer.request, decision: answer.decision,
                                answers: answer.answers, text: answer.text)
    }

    func set(_ agent: Agent, model: String?, permissionMode: String?, effort: String?) async throws {
        try await live().set(agent.ref, model: model, permissionMode: permissionMode, effort: effort)
    }

    func kill(_ agent: Agent) async throws { try await live().kill(agent.ref) }
}
