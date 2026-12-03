import Foundation

/// A byte stream carrying JSON lines both ways: this Mac's unix socket
/// (`UnixLine`), an ssh channel running `agenthub link` on a host
/// (`SSHLine`), or, in tests, a child process. Every line and the close are
/// delivered on the main actor, in order.
protocol LineTransport: AnyObject, Sendable {
    func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void)
    func send(_ data: Data)
    func close()
    /// Why the stream ended, when the transport knows (ssh refused the
    /// key, the command was not found). Read after `onClose`.
    var closeReason: String? { get }
}

extension LineTransport {
    var closeReason: String? { nil }
}

/// Splits a byte stream into lines. Each byte is searched for the newline
/// once (a 5.6 MB `file` reply arrives in ~175 ssh packets; searching the
/// whole pending buffer again on each, and cutting it once per line, was
/// quadratic: about half a gigabyte scanned per chunk).
struct LineBuffer {
    private var pending: [UInt8] = []
    /// `pending[..<scanned]` holds no newline.
    private var scanned = 0

    init() {}

    /// The complete lines `bytes` finished, without their newlines.
    mutating func append<C: Collection>(_ bytes: C) -> [String] where C.Element == UInt8 {
        pending.append(contentsOf: bytes)
        var lines: [String] = []
        var start = 0
        pending.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var from = scanned
            while from < buffer.count,
                  let hit = memchr(base + from, 10, buffer.count - from) {
                let end = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                lines.append(String(decoding: UnsafeBufferPointer(start: base + start, count: end - start), as: UTF8.self))
                start = end + 1
                from = start
            }
        }
        if start > 0 { pending.removeFirst(start) }
        scanned = pending.count
        return lines
    }
}

/// A parsed line handed from a background task to the main actor.
final class ParsedLine: @unchecked Sendable {
    let message: [String: Any]?
    let size: Int
    init(_ message: [String: Any]?, size: Int) {
        self.message = message
        self.size = size
    }
}

/// What the daemon protocol can fail with, above the transport.
enum DaemonFailure: LocalizedError, Equatable {
    case notConnected
    case timedOut(String)
    case remote(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected"
        case .timedOut(let what): "\(what) timed out"
        case .remote(let message): message
        }
    }

    var isSnapshotRequired: Bool { self == .remote("snapshot-required") }

    /// A bare id more than one node has (PROTOCOL.md "One id on two
    /// nodes"): the daemon names them; nothing to retry.
    var isAmbiguous: Bool {
        if case .remote(let message) = self { return message.hasPrefix("ambiguous") }
        return false
    }
}

/// Which agent an op or a line is about. A Claude session id is not unique
/// across machines (PROTOCOL.md "One id on two nodes"): a session copied to
/// another machine and resumed there runs under the same id on both, so an
/// agent is (`id`, `node`), and every per-agent op names both.
struct AgentRef: Hashable, Sendable, CustomStringConvertible {
    var id: String
    /// The owning node's id (the row's `node`). Nil from a source that does
    /// not send one; the bare id is then all there is.
    var node: String?

    init(id: String, node: String?) {
        self.id = id
        self.node = node.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The fields every per-agent op starts with: `op`, `agent`, `node`.
    func body(_ op: String) -> [String: Any] {
        var body: [String: Any] = ["op": op, "agent": id]
        if let node { body["node"] = node }
        return body
    }

    var description: String { node.map { "\(id)@\($0.prefix(8))" } ?? id }

    /// The entry a line names by `id` and, when it carries one, `node`: that
    /// one exactly; else the only entry with that id whose node does not
    /// say otherwise. A line with no node and two entries with its id (one
    /// per node) names neither.
    static func resolve<S: Sequence>(_ id: String, node: String?, among refs: S) -> AgentRef? where S.Element == AgentRef {
        let node = node.flatMap { $0.isEmpty ? nil : $0 }
        let same = refs.filter { $0.id == id }
        if let node, let exact = same.first(where: { $0.node == node }) { return exact }
        let open = same.filter { node == nil || $0.node == nil }
        return open.count == 1 ? open[0] : nil
    }
}

/// The agenthubd frontend protocol (`~/Code/agenthub/PROTOCOL.md`) over any
/// `LineTransport`: request ids and deadlines, replies, events and
/// transcript growth lines. It holds no rows; its owner keeps those (and
/// maps them to whatever model it has). Raw JSON in and out, so it builds
/// on its own (the ssh transport test compiles it without the app).
///
/// The first line it sends is a plain `hello` (no `link` object), which is
/// what makes the daemon treat the connection as a FRONTEND: `list` and
/// `subscribe` then include the rows a replica holds for its linked nodes.
/// Over `agenthub link` the bytes are the same as over the socket, so the
/// phone is a frontend too.
@MainActor
final class DaemonClient {
    let transport: any LineTransport
    /// `{"event":…}` lines, by event name.
    var onEvent: (String, [String: Any]) -> Void = { _, _ in }
    /// The stream ended; pending requests have already failed.
    var onClose: () -> Void = {}
    /// `{"speech":"<stream>","partial":…}` lines, by stream id.
    private var speechStreams: [String: (String) -> Void] = [:]

    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<Any?, Error>] = [:]
    /// Growth lines by the agent they carry: `transcript` (the agent id)
    /// and `node`, as PROTOCOL.md "One id on two nodes" matches them.
    private var follows: [AgentRef: (Any?) -> Void] = [:]
    private(set) var closed = false
    /// When the last line came in: a link that hears from its daemon is up,
    /// with no ping needed (`RemoteDaemon.watch`).
    private(set) var lastHeard = Date()
    /// Ask for deflated long lines in `hello`. Worth it over ssh; on this
    /// Mac's socket inflating costs more than the bytes saved.
    var compress = false

    init(_ transport: any LineTransport) {
        self.transport = transport
    }

    func start() {
        transport.start(onLine: { [weak self] in self?.receive($0) },
                        onClose: { [weak self] in self?.finish() })
    }

    func close() {
        transport.close()
    }

    private func finish() {
        guard !closed else { return }
        // Lines read before the close are handled first.
        if parsing || !backlog.isEmpty {
            closing = true
            return
        }
        closed = true
        let lost = waiting
        waiting = [:]
        follows = [:]
        for continuation in lost.values { continuation.resume(throwing: DaemonFailure.notConnected) }
        onClose()
    }

    // MARK: Requests

    /// One request and its reply's `result`; an `error` reply throws
    /// `.remote` with the daemon's text.
    func request(_ body: [String: Any], label: String, seconds: Double = 10) async throws -> Any? {
        guard !closed else { throw DaemonFailure.notConnected }
        let id = nextID
        nextID += 1
        var object = body
        object["id"] = id
        let data = try JSONSerialization.data(withJSONObject: object)
        #if DEBUG
        if Self.tracing { sent[id] = (Date(), body["op"] as? String ?? "?") ; Self.trace("-> #\(id) \(body["op"] ?? "?") \(body["agent"] ?? "")") }
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            transport.send(data)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                self?.waiting.removeValue(forKey: id)?.resume(throwing: DaemonFailure.timedOut(label))
            }
        }
    }

    #if DEBUG
    /// TMUX2_TRACE: every request and reply with times and sizes, to
    /// stderr and Documents/trace.log.
    static let tracing = ProcessInfo.processInfo.environment["TMUX2_TRACE"] != nil
    private var sent: [Int: (Date, String)] = [:]
    static func trace(_ line: String) {
        let stamped = String(format: "%.3f ", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)) + line + "\n"
        FileHandle.standardError.write(Data(stamped.utf8))
        // The Mac app is not sandboxed: its Documents is the owner's own.
        #if os(macOS)
        let url = URL(fileURLWithPath: "/tmp/z3-trace.log")
        #else
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("trace.log")
        #endif
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(stamped.utf8)); try? handle.close()
        } else {
            try? Data(stamped.utf8).write(to: url)
        }
    }
    #endif

    /// Lines longer than this are parsed off the main actor (a `file`
    /// chunk is 5.6 MB of JSON); the lines after one wait for it, so the
    /// order is kept.
    nonisolated static let offMain = 256 * 1024
    private var backlog: [String] = []
    private var parsing = false
    private var closing = false

    private func receive(_ text: String) {
        lastHeard = Date()
        if parsing || !backlog.isEmpty || text.utf8.count > Self.offMain {
            backlog.append(text)
            pump()
            return
        }
        #if DEBUG
        let decodeStart = Date()
        #endif
        let message = Self.parse(text)
        #if DEBUG
        trace(message, size: text.utf8.count, decode: Date().timeIntervalSince(decodeStart))
        #endif
        if let message { handle(message) }
    }

    /// Handle the backlog in order, the long lines parsed on a task.
    private func pump() {
        while !parsing, !backlog.isEmpty {
            let text = backlog.removeFirst()
            guard text.utf8.count > Self.offMain else {
                if let message = Self.parse(text) { handle(message) }
                continue
            }
            parsing = true
            Task.detached(priority: .userInitiated) { [weak self] in
                #if DEBUG
                let start = Date()
                #endif
                let parsed = ParsedLine(Self.parse(text), size: text.utf8.count)
                #if DEBUG
                let took = Date().timeIntervalSince(start)
                #endif
                await MainActor.run {
                    guard let self else { return }
                    #if DEBUG
                    self.trace(parsed.message, size: parsed.size, decode: took)
                    #endif
                    self.parsing = false
                    if let message = parsed.message { self.handle(message) }
                    self.pump()
                }
            }
            return
        }
        if closing, !parsing, backlog.isEmpty { finish() }
    }

    /// One line as a JSON object: a compressed line inflated, and a long
    /// base64 `data` field of a result (a `file` or `attachment` chunk)
    /// decoded to `Data` here, off the main actor.
    nonisolated static func parse(_ text: String) -> [String: Any]? {
        guard let message = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return nil }
        if let codec = message["z"] as? String {
            // A compressed line: inflate it and parse what it carried.
            guard codec == "deflate", let b64 = message["b64"] as? String,
                  let packed = Data(base64Encoded: b64),
                  let plain = try? (packed as NSData).decompressed(using: .zlib) as Data else { return nil }
            return parse(String(decoding: plain, as: UTF8.self))
        }
        if var result = message["result"] as? [String: Any], let b64 = result["data"] as? String, b64.utf8.count > 64 * 1024,
           let bytes = Data(base64Encoded: b64) {
            result["data"] = bytes
            var message = message
            message["result"] = result
            return message
        }
        return message
    }

    #if DEBUG
    private func trace(_ message: [String: Any]?, size: Int, decode: TimeInterval) {
        if Self.tracing, let message, let id = (message["id"] as? NSNumber)?.intValue, let (at, op) = sent.removeValue(forKey: id) {
            Self.trace(String(format: "<- #%d %@ %.3fs %d bytes decode %.3fs%@", id, op, Date().timeIntervalSince(at), size,
                              decode, waiting[id] == nil ? " (late, dropped)" : ""))
        }
    }
    #endif

    private func handle(_ message: [String: Any]) {
        if let id = (message["id"] as? NSNumber)?.intValue {
            guard let continuation = waiting.removeValue(forKey: id) else { return }
            if let error = message["error"] {
                continuation.resume(throwing: DaemonFailure.remote(error as? String ?? "\(error)"))
            } else {
                // Parsed for this reply alone; nothing else holds it.
                nonisolated(unsafe) let result = message["result"]
                continuation.resume(returning: result)
            }
        } else if let id = message["transcript"] as? String {
            if let ref = AgentRef.resolve(id, node: message["node"] as? String, among: follows.keys) {
                follows[ref]?(message["items"])
            }
        } else if let stream = message["speech"] as? String {
            if let partial = message["partial"] as? String { speechStreams[stream]?(partial) }
        } else if let event = message["event"] as? String {
            onEvent(event, message)
        }
    }

    // MARK: Ops (PROTOCOL.md, "Ops")

    struct Hello {
        var node: String?
        var boot: String?
        var version: String?
        var replica: Bool
        /// `speech` as the daemon advertises it (PROTOCOL.md "Speech"):
        /// `available` says the host can transcribe uploaded audio.
        var speech: [String: Any]?
        var speechAvailable: Bool { speech?["available"] as? Bool ?? false }
        var attach = AttachLimits()
    }

    /// A frontend's hello: no `link` object.
    func hello(seconds: Double = 10) async throws -> Hello {
        // Long replies come deflated when the daemon can (PROTOCOL.md
        // "Compression"): a 785 KB transcript is about 334 KB on the wire.
        let body: [String: Any] = compress ? ["op": "hello", "compress": ["deflate"]] : ["op": "hello"]
        let map = try await request(body, label: "hello", seconds: seconds) as? [String: Any]
        return Hello(node: map?["node"] as? String, boot: map?["boot"] as? String,
                     version: map?["version"] as? String, replica: map?["replica"] as? Bool ?? false,
                     speech: map?["speech"] as? [String: Any], attach: AttachLimits(hello: map))
    }

    /// The rows as of event `seq`. `all` adds the ended and imported rows.
    func list(all: Bool, limit: Int = 1000) async throws -> (seq: Int64, rows: [[String: Any]]) {
        var body: [String: Any] = ["op": "list"]
        if all {
            body["all"] = true
            body["limit"] = limit
        }
        let map = try await request(body, label: "list", seconds: 20) as? [String: Any]
        return ((map?["seq"] as? NSNumber)?.int64Value ?? 0, map?["agents"] as? [[String: Any]] ?? [])
    }

    /// Events after `seq` from now on. Throws `.remote("snapshot-required")`
    /// when the daemon no longer has it: list again.
    func subscribe(after seq: Int64) async throws {
        _ = try await request(["op": "subscribe", "after": seq], label: "subscribe")
    }

    func get(_ agent: AgentRef) async throws -> [String: Any]? {
        let map = try await request(agent.body("get"), label: "Info") as? [String: Any]
        return map?["agent"] as? [String: Any]
    }

    func settings() async throws -> [String: Any] {
        let map = try await request(["op": "settings"], label: "settings") as? [String: Any]
        return map?["settings"] as? [String: Any] ?? [:]
    }

    func setSetting(_ key: String, _ value: Any) async throws {
        _ = try await request(["op": "set_setting", "key": key, "value": value], label: "Settings")
    }

    func links() async throws -> [[String: Any]] {
        let map = try await request(["op": "links"], label: "links") as? [String: Any]
        return map?["links"] as? [[String: Any]] ?? []
    }

    /// The tail of an agent's transcript; `onGrowth` gets the `items` of
    /// every growth line after it.
    func follow(_ agent: AgentRef, limit: Int = TranscriptPage.first, seconds: Double = 30, onGrowth: @escaping (Any?) -> Void) async throws -> Any? {
        follows[agent] = onGrowth
        var body = agent.body("follow")
        body["limit"] = limit
        return try await request(body, label: "Transcript", seconds: seconds)
    }

    func page(_ agent: AgentRef, before key: String, limit: Int = TranscriptPage.older) async throws -> Any? {
        var body = agent.body("page")
        body["before"] = key
        body["limit"] = limit
        return try await request(body, label: "Transcript", seconds: 30)
    }

    func unfollow(_ agent: AgentRef) {
        follows[agent] = nil
        guard !closed else { return }
        Task { _ = try? await request(agent.body("unfollow"), label: "unfollow") }
    }

    /// `priority`: `queue` (held while the agent works, PROTOCOL.md "Queued
    /// messages"), `now`, or nil (the daemon's `next`: into the running
    /// turn for Claude). The reply says delivered or queued.
    func send(_ agent: AgentRef, text: String, msg: String, priority: String?) async throws -> SendOutcome {
        var body = agent.body("send")
        body["text"] = text
        body["msg"] = msg
        if let priority { body["priority"] = priority }
        let reply = try await request(body, label: "Send")
        guard let outcome = SendOutcome.parse(reply) else { throw DaemonFailure.remote("the daemon did not take it") }
        return outcome
    }

    func answer(_ agent: AgentRef, request id: String?, decision: String?, answers: [String: String], text: String?) async throws {
        var body = agent.body("answer")
        if let id { body["request"] = id }
        if let decision { body["decision"] = decision }
        if !answers.isEmpty { body["answers"] = answers }
        if let text, !text.isEmpty { body["text"] = text }
        _ = try await request(body, label: "Answer")
    }

    func interrupt(_ agent: AgentRef, force: Bool = false) async throws {
        var body = agent.body("interrupt")
        if force { body["force"] = true }
        _ = try await request(body, label: "Stop")
    }

    func set(_ agent: AgentRef, model: String?, permissionMode: String?, effort: String? = nil) async throws {
        var body = agent.body("set")
        if let model { body["model"] = model }
        if let permissionMode { body["permission_mode"] = permissionMode }
        if let effort { body["effort"] = effort }
        _ = try await request(body, label: "Settings")
    }

    func kill(_ agent: AgentRef) async throws {
        _ = try await request(agent.body("kill"), label: "Kill")
    }

    /// Fields left empty are not sent. `node`: a link name or node id, to
    /// start it on a linked node.
    func spawn(cwd: String, name: String = "", model: String = "", permissionMode: String = "",
               resume: String = "", node: String = "", project: String = "",
               harness: String = "") async throws -> String {
        var body: [String: Any] = ["op": "spawn", "cwd": cwd]
        for (key, value) in [("name", name), ("model", model), ("permission_mode", permissionMode),
                             ("resume", resume), ("node", node), ("project", project),
                             ("harness", harness)] where !value.isEmpty {
            body[key] = value
        }
        let map = try await request(body, label: "New agent", seconds: 60) as? [String: Any]
        return map?["agent"] as? String ?? ""
    }

    /// A user fact; the reply is the row.
    func act(_ agent: AgentRef, verb: String, value: String?) async throws -> [String: Any]? {
        var body = agent.body("act")
        body["verb"] = verb
        if let value { body["value"] = value }
        let map = try await request(body, label: verb.capitalized) as? [String: Any]
        return map?["agent"] as? [String: Any] ?? map
    }

    /// A line that wants no reply (`audio`): no `id`.
    func notify(_ body: [String: Any]) {
        guard !closed, let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        transport.send(data)
    }

    // MARK: Speech (PROTOCOL.md "Speech")

    /// One recording at once: `audio` holds what fits in a line (6 MB).
    func transcribe(audio: Data, format: String, sampleRate: Int = 16000, language: String?) async throws -> String {
        var body: [String: Any] = ["op": "transcribe", "audio": audio.base64EncodedString(), "format": format,
                                   "sample_rate": sampleRate]
        if let language { body["language"] = language }
        let map = try await request(body, label: "Transcription", seconds: 180) as? [String: Any]
        return map?["text"] as? String ?? ""
    }

    /// A stream: `audio` chunks (pcm16) as they are recorded, partial text
    /// to `onPartial` when the engine has it, the text from `transcribeEnd`.
    func transcribeStart(sampleRate: Int = 16000, language: String?, onPartial: @escaping (String) -> Void) async throws -> String {
        var body: [String: Any] = ["op": "transcribe_start", "format": "pcm16", "sample_rate": sampleRate, "partials": true]
        if let language { body["language"] = language }
        let map = try await request(body, label: "Transcription") as? [String: Any]
        guard let stream = map?["stream"] as? String else { throw DaemonFailure.remote("transcribe_start gave no stream") }
        speechStreams[stream] = onPartial
        return stream
    }

    func audio(_ stream: String, _ pcm: Data) {
        notify(["op": "audio", "stream": stream, "data": pcm.base64EncodedString()])
    }

    func transcribeEnd(_ stream: String) async throws -> String {
        defer { speechStreams[stream] = nil }
        let map = try await request(["op": "transcribe_end", "stream": stream], label: "Transcription", seconds: 180) as? [String: Any]
        return map?["text"] as? String ?? ""
    }

    func transcribeCancel(_ stream: String) {
        speechStreams[stream] = nil
        guard !closed else { return }
        Task { _ = try? await request(["op": "transcribe_cancel", "stream": stream], label: "Transcription") }
    }

    func search(_ query: String, limit: Int = 30) async throws -> [[String: Any]] {
        let map = try await request(["op": "search", "query": query, "limit": limit], label: "Search", seconds: 20)
        return (map as? [String: Any])?["hits"] as? [[String: Any]] ?? []
    }
}
