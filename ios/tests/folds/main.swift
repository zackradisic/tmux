// How a transcript folds (Tmux2/Model/Folds.swift), the same cases as z3's
// src/transcript.rs tests: only runs of 2+ calls fold, prose never does.
// Built with Folds.swift, Item.swift and what Item needs: ios/tests/run.sh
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

nonisolated(unsafe) var n = 0
func make(_ json: [String: Any]) -> Item {
    n += 1
    var j = json
    j["key"] = j["key"] ?? "\(n)"
    return Item(j)!
}
func user(_ t: String) -> Item { make(["kind": "user", "text": t]) }
func asst(_ t: String) -> Item { make(["kind": "assistant", "text": t]) }
func think() -> Item { make(["kind": "reasoning", "text": "hm"]) }
func tool(_ name: String, _ state: String = "done", background: Bool = false) -> Item {
    make(["kind": "tool", "name": name, "state": state, "background": background])
}
func task(_ text: String, _ state: String = "done") -> Item { make(["kind": "task", "text": text, "state": state]) }
func notice(_ t: String) -> Item { make(["kind": "notice", "text": t]) }
func note(_ t: String) -> Item { make(["kind": "system", "text": t]) }

/// Rows as item positions: one(3) = [3], a run = [1, 2].
func shape(_ items: [Item], _ rows: [WorkRow]) -> [[Int]] {
    rows.map { $0.keys.map { k in items.firstIndex { $0.key == k }! } }
}
func rows(_ items: [Item]) -> [[Int]] {
    shape(items, Folds.split(Turn.split(items).last!.work))
}
func runs(_ items: [Item]) -> [Bool] { Folds.split(Turn.split(items).last!.work).map(\.isRun) }

// Prose between tools is never folded: tool tool text tool text.
do {
    let items = [user("q"), tool("Bash"), tool("Read"), asst("Let me check X."), tool("Edit"), asst("done")]
    expect("prose ends a run", rows(items) == [[1, 2], [3], [4], [5]], "\(rows(items))")
    expect("prose is never in a run", runs(items) == [true, false, false, false])
    expect("summary", Folds.summary(Array(items[1...2])) == "Bash, Read")
    let t = Turn.split(items)[0]
    expect("header when finished", t.hasHeader(live: false) && !t.hasHeader(live: true))
}
// The owner's screenshot: one Bash, a long answer, a task report, a short
// follow-up. Every line stays top level.
do {
    let items = [user("status?"), tool("Bash"), asst("The four-engine arm ..."),
                 task("Agent \"Prep\" is waiting"), asst("The production control is booting.")]
    expect("screenshot turn", rows(items) == [[1], [2], [3], [4]], "\(rows(items))")
    expect("screenshot label", Turn.split(items)[0].label.hasSuffix("1 tool"), Turn.split(items)[0].label)
}
// A single tool is its own row; a tool with thinking folds; thinking alone stays.
do {
    let a = [user("q"), tool("Read"), asst("a")]
    expect("single tool", rows(a) == [[1], [2]] && runs(a) == [false, false])
    let b = [user("q"), think(), tool("Read"), asst("a")]
    expect("tool + thinking folds", rows(b) == [[1, 2], [3]] && runs(b) == [true, false])
    let c = [user("q"), think(), asst("a")]
    expect("thinking alone", rows(c) == [[1], [2]] && runs(c) == [false, false])
    let d = [user("q"), tool("AskUserQuestion"), tool("Bash"), asst("a")]
    expect("question is not a call", rows(d) == [[1], [2], [3]] && runs(d) == [false, false, false])
}
// A run of 2+ folds, failures counted.
do {
    let items = [user("q"), tool("Bash", "error"), tool("Bash"), tool("Read", "error"), asst("Two failed.")]
    expect("run of three", rows(items) == [[1, 2, 3], [4]])
    let run = Array(items[1...3])
    expect("failed summary", Folds.summary(run) == "Bash ×2, Read")
    expect("failed counts", Folds.counts(run) == RunCounts(calls: 3, failed: 2, running: 0))
    expect("failed state", Folds.state(run) == "error")
}
// Task reports and daemon notes do not split a run; notices, questions and
// user items do.
do {
    let items = [user("q"), asst("After the merge:"), task("Background command \"cd tab\""), tool("Bash"),
                 asst("Green."), tool("Bash"), tool("Bash"), task("boat-dev status"), note("hook ran"),
                 tool("Bash"), task("boat-dev health", "error"), asst("The box is up."), tool("Bash"),
                 notice("Notice"), tool("Bash")]
    expect("tasks and notes inside runs", rows(items) == [[1], [2, 3], [4], [5, 6, 7, 8, 9, 10], [11], [12], [13], [14]],
           "\(rows(items))")
    let six = Array(items[5...10])
    expect("task summary", Folds.summary(six) == "Bash ×3, Task ×2", Folds.summary(six))
    expect("task counts", Folds.counts(six) == RunCounts(calls: 5, failed: 1, running: 0), "\(Folds.counts(six))")
    expect("task text", Folds.text(Array(items[2...3])) == "Task, Bash")
    // A lone task stays its own row; a note alone too.
    let lone = [user("q"), task("a"), asst("x"), note("n"), tool("Bash"), asst("y")]
    expect("lone task, lone note", rows(lone) == [[1], [2], [3], [4], [5]], "\(rows(lone))")
    // A note before any call does not start a run.
    let lead = [user("q"), note("started"), tool("Bash"), tool("Read")]
    expect("leading note", rows(lead) == [[1], [2, 3]], "\(rows(lead))")
}
// The running tool: the run says so and keeps it in sight under the line;
// a background subagent does not make a run running.
do {
    let items = [user("q"), asst("Looking."), tool("Bash"), tool("Grep"), tool("Bash", "running")]
    let t = Turn.split(items)[0]
    expect("turn running", t.running && !t.hasHeader(live: true))
    expect("running run", rows(items) == [[1], [2, 3, 4]])
    let run = Array(items[2...4])
    expect("running text", Folds.text(run) == "Bash ×2, Grep · 1 running", Folds.text(run))
    expect("running state", Folds.state(run) == "running")
    expect("running kept in sight", Folds.runningTool(run)?.key == items[4].key)
    let bg = [tool("Agent", "running", background: true), tool("Bash")]
    expect("background subagent", Folds.counts(bg) == RunCounts(calls: 2, failed: 0, running: 0)
           && Folds.state(bg) == nil && Folds.runningTool(bg) == nil && Folds.summary(bg) == "Task, Bash")
}
// The last assistant text of a turn is always its own visible row, as is
// every narration line.
do {
    let items = [user("q"), asst("First I look."), tool("Bash"), tool("Read"), asst("Then I edit."),
                 tool("Edit"), tool("Bash"), asst("The answer.")]
    let r = Folds.split(Turn.split(items)[0].work)
    let prose = Set(items.filter { $0.kind == "assistant" }.map(\.key))
    let shown = Set(r.compactMap { if case .one(let i) = $0 { i.key } else { nil } })
    expect("all prose visible", prose.isSubset(of: shown))
    expect("answer last", r.last == .one(items[7]) && Turn.split(items)[0].answer?.key == items[7].key)
    expect("no prose in a fold", !r.contains { if case .run(let v) = $0 { v.contains { $0.kind == "assistant" } } else { false } })
}
// No tools: no header, everything in order.
do {
    let items = [user("q"), asst("just text"), asst("more")]
    expect("no tools no header", rows(items) == [[1], [2]] && !Turn.split(items)[0].hasHeader(live: false))
}
// Live appends grow the last run; its key (first item) never moves.
do {
    var items = [user("q"), asst("a"), tool("Bash"), make(["kind": "tool", "name": "Read", "state": "running", "key": "r"])]
    let before = Folds.split(Turn.split(items)[0].work)
    expect("before", shape(items, before) == [[1], [2, 3]])
    items[3] = make(["kind": "tool", "name": "Read", "state": "done", "key": "r"])
    items.append(tool("Edit", "running"))
    let mid = Folds.split(Turn.split(items)[0].work)
    expect("grown", shape(items, mid) == [[1], [2, 3, 4]])
    expect("same ids", before.map(\.id) == mid.map(\.id), "\(before.map(\.id)) \(mid.map(\.id))")
    items.append(asst("b"))
    items.append(tool("Bash"))
    let after = Folds.split(Turn.split(items)[0].work)
    expect("after", shape(items, after) == [[1], [2, 3, 4], [5], [6]])
    expect("earlier ids kept", Array(after.map(\.id).prefix(2)) == before.map(\.id))
}
// Turns split at users and compactions.
do {
    let items = [user("a"), tool("Read"), asst("mid"), tool("Bash"), asst("answer"),
                 make(["kind": "notice", "notice": "compact", "text": "Compacted"]), user("b"), tool("Bash", "running")]
    let t = Turn.split(items)
    expect("two turns", t.count == 2)
    expect("first", t[0].prompt?.key == items[0].key && t[0].answer?.key == items[4].key && t[0].tools == 2)
    expect("second", t[1].compaction?.key == items[5].key && t[1].prompt?.key == items[6].key && t[1].running
           && t[1].answer == nil)
}
// Task reports' text comes XML-escaped; the item shows it decoded.
do {
    let t = make(["kind": "task", "text": "boat-dev status 2&gt;&amp;1 | head", "output": "&lt;x&gt;"])
    expect("task text decoded", t.text == "boat-dev status 2>&1 | head", t.text ?? "")
    expect("task output decoded", t.output == "<x>")
    let a = make(["kind": "assistant", "text": "a &lt; b"])
    expect("prose left alone", a.text == "a &lt; b")
}

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("folds: all passed")
