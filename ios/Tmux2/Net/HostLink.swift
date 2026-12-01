import Foundation
import Observation

/// The app's end of one host. Holds what that host last said, so the list
/// stays on screen across a reconnect.
@MainActor @Observable
final class HostLink: Identifiable {
    typealias State = LinkState

    let host: Host
    let jumps: [Host]
    private(set) var state = State.offline
    private(set) var agents: [Agent] = []
    nonisolated var id: UUID { host.id }

    private var pipe: Pipe?
    private var task: Task<Void, Never>?
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<Any?, Error>] = [:]
    private var follows: [String: ([Item]) -> Void] = [:]
    private var refresh: Task<Void, Never>?

    init(host: Host, jumps: [Host]) {
        self.host = host
        self.jumps = jumps
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let list = try? JSONDecoder().decode(AgentList.self, from: data) {
            agents = tagged(list.agents)
        }
    }

    private var cacheKey: String { "agents.\(host.id)" }

    private func tagged(_ rows: [Agent]) -> [Agent] {
        rows.map { row in
            var row = row
            row.host = host.name
            return row
        }
    }

    func connect() {
        guard task == nil else { return }
        state = .connecting
        let pipe = Pipe()
        self.pipe = pipe
        let (host, jumps) = (host, jumps)
        task = Task { [weak self] in
            do {
                try await pipe.run(host, via: jumps) { line in
                    Task { @MainActor in self?.receive(line) }
                }
                if self?.pipe === pipe { self?.finish(.offline) }
            } catch {
                if self?.pipe === pipe { self?.finish(.failed(LinkError.describe(error))) }
            }
        }
        Task { await start(pipe) }
    }

    func disconnect() {
        let pipe = pipe
        task?.cancel()
        finish(.offline)
        Task { await pipe?.close() }
    }

    private func finish(_ end: State) {
        task = nil
        pipe = nil
        state = end
        let lost = waiting
        waiting = [:]
        for continuation in lost.values { continuation.resume(throwing: LinkError.notConnected) }
    }

    /// The first exchange: it succeeds only once the adapter answers, so
    /// `online` means the server is really there, not just the ssh port.
    private func start(_ attempt: Pipe) async {
        do {
            try await write(["subscribe": "agents/changed"])
            try await reload()
            state = .online
        } catch {
            guard self.pipe === attempt else { return }
            // Drop the attempt too, or `connect` would think it still runs.
            task?.cancel()
            finish(.failed(LinkError.describe(error)))
            await attempt.close()
        }
    }

    private func write(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        // The adapter is not up the instant ssh is: wait for the channel.
        for _ in 0..<150 {
            guard let pipe else { throw LinkError.notConnected }
            do {
                try await pipe.send(String(decoding: data, as: UTF8.self))
                return
            } catch LinkError.notConnected {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw LinkError.noAnswer("\(host.address):\(host.port)")
    }

    /// A call with a deadline: a request the server drops never answers.
    func call(_ name: String, _ payload: [String: Any] = [:]) async throws -> Any? {
        try await request(["call": name, "payload": payload], label: name, seconds: 10)
    }

    private func request(_ body: [String: Any], label: String, seconds: Int) async throws -> Any? {
        let id = nextID
        nextID += 1
        var object = body
        object["id"] = id
        try await write(object)
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                self.waiting.removeValue(forKey: id)?.resume(throwing: LinkError.timedOut(label))
            }
        }
    }

    func reload() async throws {
        let result = try await call("agents/list")
        guard let result, JSONSerialization.isValidJSONObject(result) else { return }
        let data = try JSONSerialization.data(withJSONObject: result)
        let list = try JSONDecoder().decode(AgentList.self, from: data)
        agents = tagged(list.agents)
        UserDefaults.standard.set(data, forKey: cacheKey)
    }

    /// The Remote Control session of a Claude agent, if it has one.
    func remoteSession(of agent: Agent) async throws -> String? {
        let uuid = agent.id.split(separator: ":").last.map(String.init) ?? agent.id
        let result = try await request(["session": uuid], label: "Session", seconds: 10)
        return (result as? [String: Any])?["bridgeSessionId"] as? String
    }

    /// A copy of `agent` in a new window of its session.
    func fork(_ agent: Agent, name: String, prompt: String) async throws {
        var body: [String: Any] = ["fork": agent.id, "session": agent.session ?? "", "pane": agent.pane ?? -1]
        if !name.isEmpty { body["name"] = name }
        if !prompt.isEmpty { body["prompt"] = prompt }
        _ = try await request(body, label: "Fork", seconds: 10)
    }

    /// Put a picture on the host and return its path there, for a message
    /// to name: a mailbox message is text only.
    func upload(_ jpeg: Data) async throws -> String {
        let result = try await request(["image": jpeg.base64EncodedString()], label: "Upload", seconds: 60)
        guard let path = result as? String else { throw LinkError.timedOut("Upload") }
        return path
    }

    /// The tail of a transcript, then `onChange` with whatever grows.
    func follow(_ path: String, onChange: @escaping ([Item]) -> Void) async throws -> TranscriptPage {
        follows[path] = onChange
        return TranscriptPage(try await request(["follow": path, "tail": 60], label: "Transcript", seconds: 30))
    }

    /// The items before `key`, for scrolling up.
    func earlier(_ path: String, before key: String) async throws -> TranscriptPage {
        TranscriptPage(try await request(["page": path, "before": key, "count": 100], label: "Transcript", seconds: 30))
    }

    func unfollow(_ path: String) {
        follows[path] = nil
        Task { try? await write(["unfollow": path]) }
    }

    fileprivate nonisolated static func items(_ value: Any?) -> [Item] {
        ((value as? [[String: Any]]) ?? []).compactMap(Item.init)
    }

    private func receive(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = message["id"] as? Int, let continuation = waiting.removeValue(forKey: id) {
            if let error = message["error"] as? String {
                continuation.resume(throwing: LinkError.remote(error))
            } else {
                continuation.resume(returning: message["result"])
            }
        } else if let path = message["transcript"] as? String {
            follows[path]?(Self.items(message["items"]))
        } else if message["event"] as? String == "agents/changed" {
            // The event carries stored rows; `list` adds what the session
            // files know. A burst of changes is one reload.
            refresh?.cancel()
            refresh = Task {
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled { try? await reload() }
            }
        }
    }
}

/// A run of a transcript, and where the run before it ends.
struct TranscriptPage {
    /// Items asked for when a chat opens, and per page scrolling up. A
    /// reply over 1 MB comes clipped (`more` stays true, `oldest` moves),
    /// so paging up fetches what it dropped.
    static let first = 40
    static let older = 100

    var items: [Item]
    var oldest: String?
    var more: Bool

    init(_ value: Any?) {
        let map = value as? [String: Any]
        items = HostLink.items(map?["items"])
        oldest = map?["oldest"] as? String
        more = map?["more"] as? Bool ?? false
    }
}
