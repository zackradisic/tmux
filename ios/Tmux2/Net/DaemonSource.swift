import Foundation

/// An agenthubd, wherever it is: this Mac's over its socket (`LocalDaemon`)
/// or a host's over ssh (`RemoteDaemon`, the phone). The views that use
/// the daemon's own features (grouping order and folds shared with tmux,
/// unread, search, user facts, ended rows, links) talk to this, so both
/// get them.
@MainActor
protocol DaemonSource: AgentSource {
    var includeEnded: Bool { get set }
    /// `hello`'s `node`: this daemon's own node id.
    var node: String? { get }
    var freshAt: Date? { get }
    var links: [LocalDaemon.LinkInfo] { get }
    var projOrder: [String] { get }
    var folds: [String: Bool] { get }
    var pickGroup: String? { get }
    @discardableResult func get(_ agent: AgentRef) async throws -> Agent?
    func act(_ agent: Agent, _ verb: String, _ value: String?) async throws
    func search(_ query: String, limit: Int) async throws -> [LocalDaemon.SearchHit]
    func setSetting(_ key: String, _ value: Any)
    func successor(of agent: AgentRef) -> AgentRef?
    func deliver(_ text: String, to agent: Agent, priority: String?, msg: String) async throws -> SendReceipt
    func kill(_ agent: Agent) async throws
    /// One request as PROTOCOL.md writes it; the reply's body.
    func call(_ body: [String: Any], label: String, seconds: Double) async throws -> Any?
    /// `hello`'s `attach` limits (PROTOCOL.md "Attachments").
    var attachLimits: AttachLimits { get }
}

/// What the daemon takes with one message. An older daemon (no `attach`
/// in its `hello`) had 20 MB a file and 10 files.
struct AttachLimits: Equatable {
    var maxFile = 20 * 1024 * 1024
    var maxFiles = 10
    var maxTotal = 10 * 20 * 1024 * 1024
    var maxChunk = 4 * 1024 * 1024

    init() {}

    init(hello: [String: Any]?) {
        guard let map = hello?["attach"] as? [String: Any] else { return }
        func int(_ key: String) -> Int? { (map[key] as? NSNumber)?.intValue }
        maxFile = int("max_file") ?? maxFile
        maxFiles = int("max_files") ?? maxFiles
        maxTotal = int("max_total") ?? maxFile * maxFiles
        maxChunk = int("max_chunk") ?? maxChunk
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// A file going out with a message: a picture (already shrunk) or any file.
struct OutgoingFile: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var mime: String
    var data: Data
    /// A video's first frame (JPEG) and length, for its chip.
    var poster: Data? = nil
    var duration: Double? = nil
    var isImage: Bool { mime.hasPrefix("image/") }
    var isVideo: Bool { mime.hasPrefix("video/") }
}

extension DaemonSource {
    /// PROTOCOL.md "Attachments": upload in 3 MB pieces (4 MB decoded is the
    /// cap per line), each acknowledged before the next; the id names the
    /// file in `send`.
    func attach(_ file: OutgoingFile, to agent: Agent, sent: ((Int) -> Void)? = nil) async throws -> String {
        let piece = min(3 * 1024 * 1024, attachLimits.maxChunk)
        var id: String?
        var offset = 0
        var seq = 0
        repeat {
            try Task.checkCancellation()
            let end = min(offset + piece, file.data.count)
            let last = end >= file.data.count
            var body = agent.ref.body("attach")
            body["seq"] = seq
            body["last"] = last
            body["data"] = file.data[offset..<end].base64EncodedString()
            if let id { body["attachment"] = id } else { body["name"] = file.name; body["mime"] = file.mime }
            let reply = try await call(body, label: "Upload", seconds: 60) as? [String: Any]
            guard let got = reply?["attachment"] as? String else { throw SourceError.unsupported("Attachments on this daemon") }
            id = got
            sent?(end - offset)
            offset = end
            seq += 1
        } while offset < file.data.count
        return id!
    }

    /// `send` with files: uploaded first, then named. The text may be empty.
    /// `progress` gets the share of the files' bytes uploaded, 0...1.
    /// Cancelling the task stops between chunks.
    func deliver(_ text: String, files: [OutgoingFile], to agent: Agent, priority: String?, msg: String,
                 progress: ((Double) -> Void)? = nil) async throws -> SendReceipt {
        guard !files.isEmpty else { return try await deliver(text, to: agent, priority: priority, msg: msg) }
        var ids: [String] = []
        let total = max(1, files.reduce(0) { $0 + $1.data.count })
        var done = 0
        for file in files {
            ids.append(try await attach(file, to: agent) { bytes in
                done += bytes
                progress?(Double(done) / Double(total))
            })
        }
        try Task.checkCancellation()
        var body = agent.ref.body("send")
        body["text"] = text
        body["msg"] = msg
        body["attachments"] = ids
        if let priority { body["priority"] = priority }
        let reply = try await call(body, label: "Send", seconds: 30)
        guard let outcome = SendOutcome.parse(reply) else { throw SourceError.unsupported("Delivery") }
        return SendReceipt(msg: msg, outcome: outcome)
    }

    // PROTOCOL.md "Queued messages": routed to the agent's own node like
    // `send`. Each change comes back as the row's `queue`.

    /// Delivered now with priority `now` (Claude and Antigravity: into the
    /// running turn, Antigravity's subagents going on; Codex: the turn
    /// stops first), off the queue.
    func queueSteer(_ agent: Agent, qid: String) async throws {
        var body = agent.ref.body("queue_steer")
        body["qid"] = qid
        _ = try await call(body, label: "Steer", seconds: 30)
    }

    func queueEdit(_ agent: Agent, qid: String, text: String) async throws {
        var body = agent.ref.body("queue_edit")
        body["qid"] = qid
        body["text"] = text
        _ = try await call(body, label: "Edit", seconds: 15)
    }

    func queueDrop(_ agent: Agent, qid: String) async throws {
        var body = agent.ref.body("queue_drop")
        body["qid"] = qid
        _ = try await call(body, label: "Delete", seconds: 15)
    }

    /// `to`: the index it moves to, 0 = next to go.
    func queueMove(_ agent: Agent, qid: String, to: Int) async throws {
        var body = agent.ref.body("queue_move")
        body["qid"] = qid
        body["to"] = to
        _ = try await call(body, label: "Move", seconds: 15)
    }

    func queueResume(_ agent: Agent) async throws {
        _ = try await call(agent.ref.body("queue_resume"), label: "Resume", seconds: 15)
    }
}

extension DaemonSource {
    func act(_ agent: Agent, _ verb: String) async throws { try await act(agent, verb, nil) }
    func search(_ query: String) async throws -> [LocalDaemon.SearchHit] { try await search(query, limit: 30) }
}

extension LocalDaemon: DaemonSource {}

/// The unix socket already has the transport's shape, so `LocalDaemon`
/// can hand its `UnixLine` to a `DaemonClient` as it is.
extension UnixLine: LineTransport {}
