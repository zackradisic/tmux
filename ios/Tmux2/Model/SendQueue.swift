import Foundation

// Sending, queueing and steering as desktop z3 does it (z3 src/ui.rs
// `submit_as`, src/pending.rs, src/ui/queue.rs; PROTOCOL.md "Queued
// messages"):
//
// - Send on a row whose `can` lists `queue` goes as `priority:"queue"`:
//   the daemon delivers it at once to an idle agent, else holds it in the
//   agent's queue (reply `{"queued":true,"qid"}`), where every frontend can
//   steer, edit, delete or reorder it. The row's `queue` field lists what
//   is held; `queue_paused` says a user interrupt paused the drain.
// - Steer sends with no priority (the daemon's `next`: Claude takes it
//   into the running turn). Antigravity's steer is priority `now`: agy
//   takes a second prompt into the running turn, nothing cancelled (its
//   subagents go on). Codex has no mid-turn input: the daemon holds it
//   like a queued one, and the strip's steer (`queue_steer`, priority
//   `now`) stops the turn and sends it.
// - A message shows at once as a pending block ("sending…"), then "sent"
//   (idle agent) or "queued" (delivered while it worked), or red
//   "not sent: why" with retry / edit / discard; the transcript's echo
//   replaces it. A send the daemon holds leaves the pending list: the
//   queue strip shows it instead.

/// One message the daemon holds for a busy agent (row field `queue`).
struct QueuedMessage: Decodable, Hashable, Identifiable {
    var qid: String
    var text: String
    var attachments: [String]?
    var ts_ms: Int64?
    /// The last delivery failed; it stays at the head and is tried again.
    var error: String?

    var id: String { qid }
    var files: Int { attachments?.count ?? 0 }

    init(qid: String, text: String, attachments: [String]? = nil, ts_ms: Int64? = nil, error: String? = nil) {
        self.qid = qid
        self.text = text
        self.attachments = attachments
        self.ts_ms = ts_ms
        self.error = error
    }

    /// Lenient: the row is decoded whole with `try?`, so one odd entry must
    /// not drop the agent from the list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        qid = (try? c.decodeIfPresent(String.self, forKey: .qid)) ?? nil ?? ""
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? nil ?? ""
        attachments = (try? c.decodeIfPresent([String].self, forKey: .attachments)) ?? nil
        ts_ms = (try? c.decodeIfPresent(Int64.self, forKey: .ts_ms)) ?? nil
        error = (try? c.decodeIfPresent(String.self, forKey: .error)) ?? nil
    }

    private enum CodingKeys: String, CodingKey { case qid, text, attachments, ts_ms, error }

    /// The strip's text: the first non-empty line, "…" when there is more.
    var preview: String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return files > 0 ? "(files only)" : "" }
        return lines.count > 1 ? "\(first) …" : first
    }

    /// The dim note at the strip's right end (z3's wording).
    func note(ended: Bool, editing: Bool) -> String? {
        if ended { return "not delivered: agent ended" }
        if let error, !error.isEmpty { return "failed: \(error)" }
        if editing { return "editing below" }
        if files > 0 { return "\(files) file\(files == 1 ? "" : "s")" }
        return nil
    }
}

/// What a `send` reply says (z3 live.rs `send_outcome`).
enum SendOutcome: Equatable {
    /// Taken by the agent (`duplicate`: an earlier send of this msg was).
    case delivered(duplicate: Bool)
    /// Held in the daemon's queue; the row's `queue` shows it.
    case queued(qid: String?, duplicate: Bool)

    /// nil: the reply names neither, the message did not go.
    static func parse(_ reply: Any?) -> SendOutcome? {
        guard let map = reply as? [String: Any] else { return nil }
        let duplicate = map["duplicate"] as? Bool ?? false
        if map["queued"] as? Bool == true { return .queued(qid: map["qid"] as? String, duplicate: duplicate) }
        if map["delivered"] as? Bool == true { return .delivered(duplicate: duplicate) }
        return nil
    }
}

enum SendRules {
    /// z3's choice: send queues where the row can (`queue` in `can`);
    /// steer, or a daemon too old to queue, sends with no priority. An
    /// Antigravity steer is `now`: a second prompt agy takes into the
    /// running turn, nothing cancelled, so its subagents go on.
    static func priority(steer: Bool, canQueue: Bool, harness: String? = nil) -> String? {
        if steer, harness == "antigravity" { return "now" }
        return !steer && canQueue ? "queue" : nil
    }

    /// The row's node runs an agenthub older than queueing: it takes
    /// messages but cannot hold, edit or steer them.
    static func outdated(canSend: Bool, canQueue: Bool, linkDown: Bool) -> Bool {
        canSend && !canQueue && !linkDown
    }

    static let shown = 3

    /// The strip's rows: (strips shown, "+N more" line). Up to three, the
    /// rest behind "+N more" until opened.
    static func plan(count: Int, expanded: Bool) -> (shown: Int, more: Bool) {
        let open = expanded || count <= shown
        return (open ? count : shown, count > shown)
    }

    /// `queue_move`'s target index for one step up or down, nil at an end.
    static func moveTarget(from index: Int, up: Bool, count: Int) -> Int? {
        let to = up ? index - 1 : index + 1
        return (0..<count).contains(to) ? to : nil
    }
}

/// Where a message sent from this chat is (z3 `SendState`).
enum Delivery: Equatable {
    case sending
    /// Delivered to an idle agent; its echo is moments away.
    case sent
    /// Delivered while the agent worked: it waits for the turn to end.
    case queued
    case failed(String)

    /// The reply for a message sent while the agent was `busy` or not.
    static func after(_ outcome: SendOutcome, busy: Bool) -> Delivery {
        switch outcome {
        case .delivered: busy ? .queued : .sent
        case .queued: .queued
        }
    }

    var label: String {
        switch self {
        case .sending: "sending…"
        case .sent: "sent"
        case .queued: "queued"
        case .failed(let why): "not sent: \(why)"
        }
    }

    var symbol: String {
        switch self {
        case .sending: "arrow.up.circle"
        case .sent: "checkmark.circle"
        case .queued: "list.number"
        case .failed: "exclamationmark.circle"
        }
    }

    var failed: Bool { if case .failed = self { true } else { false } }
}

/// The status line's words (z3 `say`), one place so they match.
enum SendWords {
    static let sending = "sending…"
    static func uploading(_ n: Int) -> String { "uploading \(n) file\(n == 1 ? "" : "s") and sending…" }
    static let delivered = "delivered"
    static let queued = "queued: sent when the agent finishes · hold Send to steer instead"
    static let steering = "steering: sending it now…"
    static let deleted = "deleted the queued message"
    static let resuming = "resuming the queue…"
    static let saving = "saving the queued message…"
    static let leftQueue = "that message already left the queue: your edit is in the composer"
    static let endedSteer = "the agent ended: its queued messages are never delivered (edit or delete them)"
    static let pausedLine = "paused after interrupt"
    static let pausedDetail = "nothing is sent until you resume"
    static func editing(files: Int) -> String {
        files > 0 ? "editing queued message (its \(files) file\(files == 1 ? "" : "s") stay)" : "editing queued message"
    }
    static func outdated(_ node: String) -> String {
        "\(node) runs an older agenthub: messages there cannot be queued or steered"
    }
    static func outdatedBusy(_ node: String) -> String {
        "\(node) runs an older agenthub: this message waits for the turn to end and cannot be steered"
    }
    static func notSent(_ why: String) -> String { "not sent: \(why)" }
}
