import Foundation

/// One entry of a conversation, as `tmux2-app` normalizes it. A later
/// update with the same key replaces it: that is how a tool call gets its
/// result.
struct Item: Identifiable, Hashable {
    var key: String
    var kind: String
    var text: String?
    var name: String?
    var input: String?
    var output: String?
    var state: String?
    var background = false
    var type: String?
    /// The model that wrote it, as the transcript names it.
    var model: String?

    /// When the transcript wrote it, if it says.
    var at: Date?
    /// Who a `user` item is from: the user typing, the user through a
    /// frontend, or another agent or program.
    var sender = Sender.user
    /// Files the message carried (PROTOCOL.md "Attachments").
    var files: [ItemFile] = []
    /// A `notice` item's tag ("compact"), and what it holds behind the
    /// line (a compaction's summary).
    var notice: String?
    var detail: String?
    /// A background call's task id (a subagent's agent id).
    var task: String?
    /// A `user` item the harness assembled (agent messages, a task's
    /// report, a command's output, the owner's words around them): one
    /// item per piece, drawn in order in its place. Empty for the rest.
    var parts: [Item] = []

    var id: String { key }

    /// A context compaction (PROTOCOL.md "Transcripts"): one marker, its
    /// summary behind it.
    var isCompaction: Bool { kind == "notice" && notice == "compact" }

    /// How Claude Code opens a compaction's summary. Before the daemon made
    /// it a notice, the summary came as a user message.
    static let compactionLead = "This session is being continued from a previous conversation that ran out of context"

    init?(_ json: [String: Any]) {
        guard let key = json["key"] as? String, let kind = json["kind"] as? String else { return nil }
        var wrapped: (pieces: [Wrapped], note: String)?
        self.key = key
        self.kind = kind
        text = json["text"] as? String
        at = (json["ts"] as? String).flatMap(Item.parseDate)
        notice = json["notice"] as? String
        detail = json["detail"] as? String
        if kind == "user", let raw = text, raw.hasPrefix(Item.compactionLead) {
            // The old form: the summary as the user's message.
            self.kind = "notice"
            notice = "compact"
            detail = raw
            text = "Compacted"
        } else if kind == "user", let raw = text, let split = Wrappers.split(raw) {
            wrapped = split
        } else if kind == "user", let raw = text {
            (sender, text) = Sender.unwrap(raw, peer: json["peer"] as? Bool ?? false,
                                           fromName: json["from_name"] as? String,
                                           fromKind: json["from_kind"] as? String)
        }
        name = json["name"] as? String
        files = ((json["attachments"] as? [[String: Any]]) ?? []).map {
            ItemFile(type: $0["type"] as? String ?? "file", name: $0["name"] as? String,
                     bytes: $0["bytes"] as? Int, attachment: $0["attachment"] as? String,
                     mime: $0["mime"] as? String, item: $0["item"] as? String, index: $0["index"] as? Int)
        }
        output = json["output"] as? String
        state = json["state"] as? String
        background = json["background"] as? Bool ?? false
        model = json["model"] as? String
        type = (json["input"] as? [String: Any])?["subagent_type"] as? String
        if let value = json["input"], !(value is NSNull),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            input = String(data: data, encoding: .utf8)
        }
        task = json["task"] as? String
        if kind == "task" {
            // A `<task-notification>`'s summary and result come XML-escaped.
            text = text.map(Entities.decode)
            output = output.map(Entities.decode)
        }
        if let wrapped { split(wrapped.pieces, note: wrapped.note) }
    }

    /// One part per piece; the item itself reads as its first sender and
    /// all the pieces' text (for whatever lists it in one line).
    private mutating func split(_ pieces: [Wrapped], note: String) {
        var made: [Item] = []
        for (i, piece) in pieces.enumerated() {
            var part = self
            part.key = "\(key)#\(i)"
            part.files = []
            part.text = piece.body
            switch piece.kind {
            case .owner:
                part.sender = .user
            case .agent:
                part.sender = Sender(kind: .peer, name: piece.from, caveat: note.isEmpty ? nil : note, agent: true)
            case .task, .output:
                part.sender = Sender(kind: .peer, caveat: nil, title: piece.title,
                                     icon: piece.kind == .task ? (piece.failed ? "xmark.circle" : "checkmark.circle") : "terminal")
            }
            made.append(part)
        }
        // Files sent with it go under the last words.
        if !files.isEmpty {
            var part = self
            part.key = "\(key)#files"
            part.text = ""
            part.sender = .user
            made.append(part)
        }
        parts = made
        sender = made.first?.sender ?? .user
        text = pieces.map(\.body).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Subagents this transcript started, by agent id: what an
    /// `<agent-message from=…>` names.
    static func agentNames(_ items: [Item]) -> [String: String] {
        var names: [String: String] = [:]
        for item in items where item.kind == "tool" && (item.name == "Agent" || item.name == "Task") {
            guard let task = item.task else { continue }
            let title = item.summary.isEmpty ? (item.type ?? "") : item.summary
            if !title.isEmpty { names[task] = title }
        }
        return names
    }

    private static func parseDate(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle()))
    }

    /// `claude-opus-5-5` as Opus 5.5; anything else as it came.
    static func modelName(_ id: String) -> String {
        var parts = id.replacingOccurrences(of: "[1m]", with: "").split(separator: "-").map(String.init)
        guard parts.first == "claude", parts.count >= 3 else { return id }
        parts.removeFirst()
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        return parts[0].capitalized + " " + parts.dropFirst().joined(separator: ".")
    }

    /// Still going beside the conversation: a subagent, or a shell or
    /// subagent sent to the background.
    var isTask: Bool {
        kind == "tool" && state == "running" && (background || name == "Agent" || name == "Task")
    }

    /// The one line a collapsed tool call shows.
    var summary: String {
        guard let input, let data = input.data(using: .utf8),
              let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        for field in ["description", "command", "file_path", "pattern", "url", "prompt"] {
            if let value = map[field] as? String { return value }
        }
        return AskQuestion.list(map["questions"]).first?.question ?? ""
    }

    /// An AskUserQuestion call: drawn as the question, never folded into
    /// a run of calls.
    var isQuestion: Bool { kind == "tool" && name == "AskUserQuestion" }
}

/// Who wrote a `user` item. The daemon marks relayed messages (`peer`,
/// `from_name`, `from_kind`, PROTOCOL.md "What the receiving agent sees")
/// and strips the wrapper; older transcripts, and wrappers it does not
/// know, still carry it in the text, so this takes it off here, in one
/// place.
struct Sender: Hashable {
    enum Kind: Hashable {
        /// Typed by the user in the agent's own terminal or sent as-is.
        case user
        /// The user, through a frontend ("the user, via z3", the phone).
        case frontend
        /// Another agent or a program.
        case peer
    }

    var kind: Kind
    /// "z3" for a frontend, the agent's name or address for a peer.
    var name: String?
    /// The note the wrapper adds for the receiving agent, kept to show on
    /// request.
    var caveat: String?
    /// The card's header instead of "From …" (a task's report, a
    /// command's output), and its symbol.
    var title: String?
    var icon: String?
    /// `name` is an `<agent-message>`'s `from`: an agent id, shown by the
    /// subagent's description when the transcript has it.
    var agent = false

    static let user = Sender(kind: .user)

    static func unwrap(_ raw: String, peer: Bool, fromName: String?, fromKind: String?) -> (Sender, String) {
        var name = fromName
        var body = raw
        var caveat: String?
        if let open = raw.range(of: "<cross-session-message"),
           let tagEnd = raw.range(of: ">", range: open.upperBound..<raw.endIndex) {
            // Claude Code's inbox wrapper, around whatever the sender wrote.
            let tag = String(raw[open.lowerBound..<tagEnd.upperBound])
            name = name ?? attribute("from-name", in: tag)
            let close = raw.range(of: "</cross-session-message>", range: tagEnd.upperBound..<raw.endIndex)
            body = String(raw[tagEnd.upperBound..<(close?.lowerBound ?? raw.endIndex)])
            let outside = String(raw[..<open.lowerBound]) + "\n" + (close.map { String(raw[$0.upperBound...]) } ?? "")
            caveat = outside.trimmingCharacters(in: .whitespacesAndNewlines)
            body = body.replacingOccurrences(of: "<\\/cross-session-message>", with: "</cross-session-message>")
        }
        // The relayed text may carry a mailbox header of its own.
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[agenthub message") {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let split = trimmed.range(of: "\n\n")
            let header = String(trimmed[..<(split?.lowerBound ?? trimmed.endIndex)])
            if name == nil || name?.isEmpty == true {
                name = capture(#"from agent "([^"]*)""#, in: header) ?? capture(#"from (\S+)"#, in: header)
            }
            caveat = [caveat, header].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            body = split.map { String(trimmed[$0.upperBound...]) } ?? ""
        } else if let line = body.range(of: #"^Message from (\S+) via the tmux2 mailbox[^\n]*:\n"#, options: .regularExpression) {
            // The tmux2 mailbox's line, before agenthub.
            let header = String(body[line]).trimmingCharacters(in: .whitespacesAndNewlines)
            name = name ?? capture(#"^Message from (\S+)"#, in: header)
            caveat = [caveat, header].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            body = String(body[line.upperBound...])
        }
        // The tmux2 phone app's old note ahead of what the user typed.
        if body.hasPrefix("[Sent from the tmux2 phone app"), let end = body.firstIndex(of: "]") {
            caveat = [caveat, String(body[...end])].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            body = String(body[body.index(after: end)...])
            name = name ?? "iphone@"
        }
        // Claude Code may close with its own note on peer messages.
        for marker in ["\n\nThis came from another Claude session", "\n\nThis was written by another agent"] {
            if let note = body.range(of: marker, options: .backwards) {
                let tail = String(body[note.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                caveat = [caveat, tail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
                body = String(body[..<note.lowerBound])
            }
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard peer || name != nil || caveat != nil else { return (.user, raw) }
        // The user through a frontend: the daemon names it "the user, via
        // z3"; the phone's old address was iphone@….
        let label = name ?? ""
        if fromKind == "user" || label.hasPrefix("the user") || label.hasPrefix("iphone@") {
            let via = label.range(of: "via ").map { String(label[$0.upperBound...]) }
                ?? (label.hasPrefix("iphone@") ? "iPhone" : nil)
            return (Sender(kind: .frontend, name: via, caveat: caveat), body)
        }
        return (Sender(kind: .peer, name: name.flatMap { $0.isEmpty ? nil : $0 }, caveat: caveat), body)
    }

    private static func attribute(_ key: String, in tag: String) -> String? {
        capture(key + #"="([^"]*)""#, in: tag)
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

/// One file a user item carried.
struct ItemFile: Hashable {
    var type: String
    var name: String?
    var bytes: Int?
    var attachment: String?
    var mime: String?
    /// An image pasted in the terminal: the message's record and which block.
    var item: String?
    var index: Int?

    /// The key `MediaFiles` reads it by (the `attachment` op, not `file`):
    /// `@att/<id>/<name>` or `@img/<item>/<index>/<name>`.
    var mediaKey: String? {
        let video = mime?.hasPrefix("video/") == true || MediaPath.kind(name ?? "") == .video
        guard type == "image" || video else { return nil }
        let ext = mime.map { $0.replacingOccurrences(of: "image/", with: "").replacingOccurrences(of: "video/", with: "") } ?? "png"
        var name = (name ?? "\(video ? "video" : "image").\(ext)").replacingOccurrences(of: "/", with: "_")
        // The viewer tells a video by its name.
        if video, MediaPath.kind(name) != .video { name += ".mp4" }
        if let attachment { return "@att/\(attachment)/\(name)" }
        if let item, let index { return "@img/\(item)/\(index)/\(name)" }
        return nil
    }
}
