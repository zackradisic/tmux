import Foundation

/// How a transcript folds: turns, and the runs of tool calls inside them.
/// Pure (items in, structure out) so tests/folds can check it; the views
/// in Transcript.swift draw it. The same rule as z3's `src/transcript.rs`.
///
/// The agent's prose is never folded. Only machinery folds: tool calls,
/// background-task reports and thinking.
///
/// - **Turns.** A turn starts at every user item and at every compaction;
///   a user item right after a compaction is that turn's prompt. A
///   finished turn with tools gets a dim, non-foldable header, "Worked for
///   4.2s · 12 tools"; it hides nothing.
/// - **Tool runs.** A run of consecutive machinery items (prose, notices,
///   compactions and AskUserQuestion end a run; daemon notes do not) with
///   two or more calls (a task report counts as one), or one call plus
///   thinking, folds into "N calls · Bash ×3, Task ×2"; the line adds
///   "· 1 running" and "· 1 failed". The run's latest running tool stays
///   in sight under that line. A lone call is its own row.
///
/// A run is keyed by its first item, so one that grows as items stream
/// in keeps its open state.
struct Turn: Identifiable {
    var prompt: Item?
    /// A compaction ahead of the turn: the work after it is the agent
    /// carrying on.
    var compaction: Item?
    var work: [Item] = []
    var id: String { compaction?.id ?? prompt?.id ?? work.first?.id ?? "empty" }

    static func split(_ items: [Item]) -> [Turn] {
        var turns: [Turn] = []
        for item in items {
            if item.isCompaction {
                turns.append(Turn(compaction: item))
            } else if item.kind == "user", let last = turns.last, last.compaction != nil,
                      last.prompt == nil, last.work.isEmpty {
                // A prompt right after the marker: one turn under it.
                turns[turns.count - 1].prompt = item
            } else if item.kind == "user" {
                turns.append(Turn(prompt: item))
            } else if turns.isEmpty {
                turns.append(Turn(prompt: nil, work: [item]))
            } else {
                turns[turns.count - 1].work.append(item)
            }
        }
        return turns
    }

    /// The turn's last assistant text.
    var answer: Item? {
        work.last { $0.kind == "assistant" && !($0.text ?? "").isEmpty }
    }

    var tools: Int { work.filter { $0.kind == "tool" }.count }

    /// A call not finished yet (background tasks aside).
    var running: Bool { work.contains { $0.kind == "tool" && $0.state == "running" && !$0.isTask } }

    var stopped: Bool {
        work.contains { $0.kind != "assistant" && ($0.text ?? "").contains("[Request interrupted by user") }
    }

    /// First to last timestamp; nil when the transcript has none.
    var duration: TimeInterval? {
        guard let start = prompt?.at ?? work.first?.at, let end = work.last(where: { $0.at != nil })?.at else {
            return nil
        }
        return max(0, end.timeIntervalSince(start))
    }

    /// A finished turn with tools (or one the user stopped) gets a header;
    /// a live one does not yet.
    func hasHeader(live: Bool) -> Bool { !live && (tools > 0 || stopped) }

    /// "Worked for 1m 5s · 12 tools", "You stopped after 4.2s · 1 tool".
    var label: String {
        let verb = stopped ? "You stopped after" : "Worked for"
        var parts = [duration.map { "\(verb) \(Turn.format($0))" } ?? (stopped ? "Stopped" : "Worked")]
        if tools > 0 { parts.append("\(tools) tool\(tools == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    /// T3's format: 850ms, 4.2s, 42s, 1m 5s, 1h 2m 0s.
    static func format(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "\(Int(seconds * 1000))ms" }
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m \(total % 60)s"
    }
}

/// A piece of a turn's work as drawn: one item, or a folded run of calls.
/// Keyed by its (first) item.
enum WorkRow: Identifiable, Equatable {
    case one(Item)
    case run([Item])

    var id: String {
        switch self {
        case .one(let item): item.id
        case .run(let items): items.first?.id ?? "run"
        }
    }

    /// The items' keys, for tests: `["a"]` for one, the run's otherwise.
    var keys: [String] {
        switch self {
        case .one(let item): [item.key]
        case .run(let items): items.map(\.key)
        }
    }

    var isRun: Bool { if case .run = self { true } else { false } }
}

/// What a fold line says about its run.
struct RunCounts: Equatable {
    var calls = 0
    var failed = 0
    /// Running tools (a background subagent does not hold the turn).
    var running = 0
}

enum Folds {
    /// A background subagent's call or a finished task's report: z3's
    /// `Task` kind.
    static func isTaskLike(_ item: Item) -> Bool {
        item.kind == "task" || (item.kind == "tool" && item.background && (item.name == "Agent" || item.name == "Task"))
    }

    /// A call a fold line counts: a tool or a task report.
    static func isCall(_ item: Item) -> Bool { item.kind == "task" || (item.kind == "tool" && !item.isQuestion) }

    /// Machinery a run folds: calls (not questions) and thinking.
    static func isMachinery(_ item: Item) -> Bool { isCall(item) || item.kind == "reasoning" }

    /// A daemon note ("started in …"): z3 never shows one, so it neither
    /// ends a run nor counts in it.
    static func isNote(_ item: Item) -> Bool { item.kind == "system" }

    /// Group consecutive machinery; everything else, the agent's prose
    /// first of all, is its own row and ends the run.
    static func split(_ items: [Item]) -> [WorkRow] {
        var out: [WorkRow] = []
        var run: [Item] = []
        func flush() {
            let calls = run.filter(isCall).count
            let thinking = run.contains { $0.kind == "reasoning" }
            if calls >= 2 || (calls == 1 && thinking) {
                out.append(.run(run))
            } else {
                out.append(contentsOf: run.map(WorkRow.one))
            }
            run = []
        }
        for item in items {
            if isMachinery(item) || (isNote(item) && !run.isEmpty) {
                run.append(item)
            } else {
                flush()
                out.append(.one(item))
            }
        }
        flush()
        return out
    }

    static func counts(_ run: [Item]) -> RunCounts {
        var c = RunCounts()
        for item in run where isCall(item) {
            c.calls += 1
            if item.state == "error" { c.failed += 1 }
            if item.kind == "tool", item.state == "running", !isTaskLike(item) { c.running += 1 }
        }
        return c
    }

    /// "Bash ×3, Read, Edit ×2": names in first-seen order.
    static func summary(_ run: [Item]) -> String {
        var names: [(String, Int)] = []
        for item in run where isCall(item) {
            let name = isTaskLike(item) ? "Task" : (item.name ?? "Tool")
            if let i = names.firstIndex(where: { $0.0 == name }) {
                names[i].1 += 1
            } else {
                names.append((name, 1))
            }
        }
        return names.map { $0.1 > 1 ? "\($0.0) ×\($0.1)" : $0.0 }.joined(separator: ", ")
    }

    /// The fold line's muted text: "Bash ×4, Task ×2", then "· 1 running".
    static func text(_ run: [Item]) -> String {
        let n = counts(run)
        return summary(run) + (n.running > 0 ? " · \(n.running) running" : "")
    }

    /// "running" if a tool runs, else "error" if a call failed, else nil.
    static func state(_ run: [Item]) -> String? {
        if counts(run).running > 0 { return "running" }
        if run.contains(where: { isCall($0) && $0.state == "error" }) { return "error" }
        return nil
    }

    /// The run's latest running tool, kept in sight under a closed fold.
    static func runningTool(_ run: [Item]) -> Item? {
        run.last { $0.kind == "tool" && $0.state == "running" && !isTaskLike($0) }
    }
}
