import Foundation

/// One piece of a `user` item that the harness or another agent made: a
/// subagent's or teammate's `<agent-message>`, a background task's
/// `<task-notification>`, a slash command's output. Or the owner's own
/// words beside them, kept as they are.
struct Wrapped: Hashable {
    enum Kind: Hashable {
        /// Another agent in the same session (`<agent-message from=…>`).
        case agent
        /// A background task reporting in.
        case task
        /// What a command printed (`/model`'s line, a `!` shell's output).
        case output
        /// The owner's words: typed text, a slash command, a `!` command.
        case owner
    }

    var kind: Kind
    /// `.agent`: the `from` attribute, an agent id or a name.
    var from: String?
    /// `.task` / `.output`: the card's one header line.
    var title: String?
    var body: String
    var failed = false
}

/// Claude Code's machine-made wrappers, taken apart. Only a message that
/// starts with one of them (after Claude's "Another Claude session sent a
/// message" line) is split: a wrapper quoted inside what the owner typed
/// stays as typed.
enum Wrappers {
    /// Claude Code's line ahead of a message from another session.
    static let leads = [
        "Another Claude session sent a message while you were working:",
        "Another Claude session sent a message:",
    ]
    /// Claude Code's paragraph after one (to the agent, not the owner).
    static let tails = [
        "That \"other Claude session\" is an agent",
        "This came from another Claude session",
        "This was written by another agent",
    ]
    static let known: Set<String> = [
        "agent-message", "task-notification", "system-reminder", "local-command-stdout",
        "local-command-caveat", "command-name", "command-message", "command-args",
        "bash-input", "bash-stdout", "bash-stderr",
    ]

    /// The pieces, and the harness text dropped on the way (lead and tail
    /// lines, reminders), kept for "what the agent was told". Nil when the
    /// message is not one of these.
    static func split(_ raw: String) -> (pieces: [Wrapped], note: String)? {
        var s = Substring(raw).drop { $0.isWhitespace }
        var notes: [String] = []
        for lead in leads where s.hasPrefix(lead) {
            notes.append(lead)
            s = s.dropFirst(lead.count).drop { $0.isWhitespace }
            break
        }
        guard let first = openTag(at: s), known.contains(first) else { return nil }
        var pieces: [Wrapped] = []
        var command: Int?
        while true {
            s = s.drop { $0.isWhitespace }
            if s.isEmpty { break }
            if let tag = openTag(at: s), known.contains(tag),
               let gt = s.firstIndex(of: ">") {
                let head = String(s[s.startIndex...gt])
                let rest = s[s.index(after: gt)...]
                let selfClosing = head.hasSuffix("/>")
                // The block ends at its closing tag; one cut off ends where
                // the next block of its kind opens, or at the end.
                var end = rest.endIndex
                var after = rest.endIndex
                if selfClosing {
                    end = rest.startIndex; after = rest.startIndex
                } else if let close = rest.range(of: "</\(tag)>") {
                    end = close.lowerBound; after = close.upperBound
                }
                if !selfClosing, let next = rest.range(of: "\n<\(tag)"), next.lowerBound < end {
                    end = next.lowerBound; after = next.lowerBound
                }
                var content = String(rest[..<end])
                if end == rest.endIndex || after == end {
                    // Cut off: Claude's tail paragraph may follow the text.
                    let (kept, tail) = cutTail(content)
                    content = kept
                    if !tail.isEmpty { notes.append(tail) }
                }
                content = content.trimmingCharacters(in: .whitespacesAndNewlines)
                s = s[after...]
                switch tag {
                case "agent-message":
                    let attrs = attributes(head)
                    let from = attrs["from"] ?? attrs["from-name"] ?? attrs["name"] ?? attrs["teammate_id"]
                    pieces.append(Wrapped(kind: .agent, from: from.flatMap { $0.isEmpty ? nil : $0 }, body: content))
                case "task-notification":
                    let summary = inner("summary", in: content)
                    let status = inner("status", in: content)
                    let failed = status == "failed" || status == "killed"
                    let verb = failed ? "Background task failed" : status == "stopped" ? "Background task stopped"
                        : "Background task finished"
                    // Its fields come XML-escaped (`2&gt;&amp;1`).
                    pieces.append(Wrapped(kind: .task, title: summary.map { "\(verb): \(Entities.decode($0))" } ?? verb,
                                          body: Entities.decode(inner("result", in: content) ?? ""), failed: failed))
                case "local-command-stdout":
                    if !content.isEmpty { pieces.append(Wrapped(kind: .output, title: "Command output", body: content)) }
                case "bash-stdout", "bash-stderr":
                    if content.isEmpty { break }
                    if let last = pieces.last, last.kind == .output, last.title == "Shell output" {
                        pieces[pieces.count - 1].body += "\n" + content
                    } else {
                        pieces.append(Wrapped(kind: .output, title: "Shell output", body: content))
                    }
                case "command-name":
                    command = pieces.count
                    pieces.append(Wrapped(kind: .owner, body: content))
                case "command-args":
                    if let command, !content.isEmpty { pieces[command].body += " " + content }
                case "bash-input":
                    pieces.append(Wrapped(kind: .owner, body: "! " + content))
                default:
                    // system-reminder, local-command-caveat, command-message:
                    // for the agent, not the owner.
                    if !content.isEmpty { notes.append(content) }
                }
                continue
            }
            // Text between blocks, up to the next block that starts a line.
            var end = s.endIndex
            var search = s.startIndex
            while let nl = s[search...].firstIndex(of: "\n") {
                let next = s[s.index(after: nl)...]
                if let tag = openTag(at: next), known.contains(tag) { end = nl; break }
                search = s.index(after: nl)
            }
            let (kept, tail) = cutTail(String(s[..<end]))
            if !tail.isEmpty { notes.append(tail) }
            let lines = kept.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { line in !leads.contains { line.trimmingCharacters(in: .whitespaces) == $0 } }
            let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { pieces.append(Wrapped(kind: .owner, body: text)) }
            s = s[end...]
        }
        return (pieces, notes.joined(separator: "\n\n"))
    }

    /// "agent a60b2d86" for a long hex id, the roster's name for one it
    /// knows, any other name as it is.
    static func agentLabel(_ from: String?, names: [String: String] = [:]) -> String? {
        guard let from, !from.isEmpty else { return nil }
        if let name = names[from], !name.isEmpty { return name }
        if from.count >= 12, from.allSatisfy(\.isHexDigit) { return "agent " + from.prefix(8) }
        return from
    }

    /// The tag name a `<tag` at the start opens, if it does.
    private static func openTag(at s: Substring) -> String? {
        guard s.first == "<" else { return nil }
        let name = s.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !name.isEmpty else { return nil }
        let next = s.dropFirst(1 + name.count).first
        guard next == nil || next == ">" || next == "/" || next?.isWhitespace == true else { return nil }
        return String(name)
    }

    /// Claude's tail paragraph cut off the end: (what is left, the tail).
    private static func cutTail(_ text: String) -> (String, String) {
        var best: Range<String.Index>?
        for marker in tails {
            if let r = text.range(of: marker), best == nil || r.lowerBound < best!.lowerBound { best = r }
        }
        guard let best else { return (text, "") }
        // Only a paragraph of its own (or the whole text) is Claude's.
        let before = text[..<best.lowerBound]
        guard before.isEmpty || before.hasSuffix("\n") else { return (text, "") }
        return (String(before), String(text[best.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `key="value"` or `key='value'` pairs, in any order.
    static func attributes(_ tag: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let regex = try? NSRegularExpression(pattern: #"([A-Za-z_][\w-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')"#) else { return out }
        for m in regex.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
            guard let k = Range(m.range(at: 1), in: tag) else { continue }
            let v = Range(m.range(at: 2), in: tag) ?? Range(m.range(at: 3), in: tag)
            out[String(tag[k])] = v.map { String(tag[$0]) } ?? ""
        }
        return out
    }

    private static func inner(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
        let value = text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// XML entities as Claude Code writes them into a `<task-notification>`'s
/// fields (`2&gt;&amp;1`): `&lt; &gt; &amp; &quot; &apos; &#NN; &#xHH;`
/// decoded, anything else left as written. One pass, so `&amp;gt;` becomes
/// `&gt;`, not `>` (z3's `decode_entities`).
enum Entities {
    static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var rest = Substring(s)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            let tail = rest[amp...]
            if let semi = tail.firstIndex(of: ";"), tail.distance(from: amp, to: semi) <= 10,
               let ch = char(String(tail[tail.index(after: amp)..<semi])) {
                out.append(ch)
                rest = tail[tail.index(after: semi)...]
            } else {
                out.append("&")
                rest = tail[tail.index(after: amp)...]
            }
        }
        out += rest
        return out
    }

    private static func char(_ name: String) -> Character? {
        switch name {
        case "lt": return "<"
        case "gt": return ">"
        case "amp": return "&"
        case "quot": return "\""
        case "apos": return "'"
        default:
            let n: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                n = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                n = UInt32(name.dropFirst(), radix: 10)
            } else {
                n = nil
            }
            return n.flatMap(Unicode.Scalar.init).map(Character.init)
        }
    }
}
