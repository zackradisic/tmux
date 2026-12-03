// Sending, queueing and steering as desktop z3 does it: SendQueue.swift on
// its own (the `send` reply, the priority, a row's `queue`, the strip's
// plan, the pending block's states). ios/tests/run.sh
import Foundation

nonisolated(unsafe) var failures = 0

func expect(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok {
        print("ok   \(name)")
    } else {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

// The `send` reply (PROTOCOL.md "send", "Queued messages").
expect("reply: delivered", SendOutcome.parse(["delivered": true]) == .delivered(duplicate: false))
expect("reply: duplicate", SendOutcome.parse(["delivered": true, "duplicate": true]) == .delivered(duplicate: true))
expect("reply: queued with qid", SendOutcome.parse(["queued": true, "qid": "q1a"]) == .queued(qid: "q1a", duplicate: false))
expect("reply: held codex send is queued",
       SendOutcome.parse(["queued": true, "qid": "q2", "held": "codex turn running"]) == .queued(qid: "q2", duplicate: false))
expect("reply: queued duplicate", SendOutcome.parse(["queued": true, "qid": "q3", "duplicate": true]) == .queued(qid: "q3", duplicate: true))
expect("reply: neither = not taken", SendOutcome.parse(["delivered": false]) == nil)
expect("reply: not a map", SendOutcome.parse("ok") == nil && SendOutcome.parse(nil) == nil)

// z3's priority: Enter queues where the row can; steer and old daemons send plain.
expect("priority: send queues", SendRules.priority(steer: false, canQueue: true) == "queue")
expect("priority: steer has none", SendRules.priority(steer: true, canQueue: true) == nil)
expect("priority: no queue in can", SendRules.priority(steer: false, canQueue: false) == nil)
expect("priority: Antigravity steer is now", SendRules.priority(steer: true, canQueue: true, harness: "antigravity") == "now")
expect("priority: Antigravity send queues", SendRules.priority(steer: false, canQueue: true, harness: "antigravity") == "queue")
expect("outdated: send without queue", SendRules.outdated(canSend: true, canQueue: false, linkDown: false))
expect("outdated: not when it queues", !SendRules.outdated(canSend: true, canQueue: true, linkDown: false))
expect("outdated: not while the link is down", !SendRules.outdated(canSend: true, canQueue: false, linkDown: true))

// Pending block states (z3 pending.rs on_reply).
expect("state: idle delivery is sent", Delivery.after(.delivered(duplicate: false), busy: false) == .sent)
expect("state: busy delivery is queued", Delivery.after(.delivered(duplicate: false), busy: true) == .queued)
expect("state: held is queued", Delivery.after(.queued(qid: "q", duplicate: false), busy: false) == .queued)
expect("label: sending", Delivery.sending.label == "sending…")
expect("label: failed", Delivery.failed("agent ended").label == "not sent: agent ended" && Delivery.failed("x").failed)
expect("label: sent not failed", !Delivery.sent.failed)

// A row's `queue` as the daemon sends it.
let row = """
{"queue":[{"qid":"q1","text":"first\\nsecond","attachments":["a-1"],"ts_ms":1796000000000},
          {"qid":"q2","text":"retry me","ts_ms":1796000001000,"error":"agent busy"},
          {"qid":"q3","text":"","attachments":["a-2","a-3"]}],
 "queue_paused":true}
""".data(using: .utf8)!
struct Row: Decodable { var queue: [QueuedMessage]?; var queue_paused: Bool? }
let parsed = try! JSONDecoder().decode(Row.self, from: row)
let q = parsed.queue ?? []
expect("queue: three in order", q.map(\.qid) == ["q1", "q2", "q3"])
expect("queue: paused", parsed.queue_paused == true)
expect("queue: files counted", q[0].files == 1 && q[1].files == 0 && q[2].files == 2)
expect("preview: first line and …", q[0].preview == "first …")
expect("preview: files only", q[2].preview == "(files only)")
expect("note: error", q[1].note(ended: false, editing: false) == "failed: agent busy")
expect("note: ended wins", q[1].note(ended: true, editing: false) == "not delivered: agent ended")
expect("note: editing", q[0].note(ended: false, editing: true) == "editing below")
expect("note: files", q[0].note(ended: false, editing: false) == "1 file" && q[2].note(ended: false, editing: false) == "2 files")
let odd = try? JSONDecoder().decode(Row.self, from: #"{"queue":[{"qid":"q9","text":"x","attachments":[1,2],"ts_ms":"soon"}]}"#.data(using: .utf8)!)
expect("queue: an odd entry still decodes", odd?.queue?.first?.qid == "q9" && odd?.queue?.first?.files == 0)
let none = try! JSONDecoder().decode(Row.self, from: "{}".data(using: .utf8)!)
expect("queue: absent when empty", none.queue == nil && none.queue_paused == nil)

// The strip: three shown, "+N more" until opened.
expect("plan: two fit", SendRules.plan(count: 2, expanded: false) == (2, false))
expect("plan: five folded", SendRules.plan(count: 5, expanded: false) == (3, true))
expect("plan: five opened", SendRules.plan(count: 5, expanded: true) == (5, true))
expect("move: up from the head is none", SendRules.moveTarget(from: 0, up: true, count: 3) == nil)
expect("move: down from the head", SendRules.moveTarget(from: 0, up: false, count: 3) == 1)
expect("move: down from the tail is none", SendRules.moveTarget(from: 2, up: false, count: 3) == nil)

// The words match z3.
expect("words: queued", SendWords.queued.hasPrefix("queued: sent when the agent finishes"))
expect("words: editing with files", SendWords.editing(files: 2) == "editing queued message (its 2 files stay)")
expect("words: outdated", SendWords.outdated("morph") == "morph runs an older agenthub: messages there cannot be queued or steered")

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("sendqueue: all passed")
