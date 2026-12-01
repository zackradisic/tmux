#if DEBUG
import Foundation
import Observation

/// TMUX2_TEST_CHURN=1 (debug): the list shows synthetic rows in place of the
/// sources' (`Fleet.agents`), and ListPullProbe's plan can change them while
/// the list rests at the top: "reorder" (Recent's order taken again with the
/// first row moved down and another brought up), "insert" (a new agent on
/// top), "grow" (the first rows gain or lose their second line), "title" (the
/// first row's title one line or two), "swap" (every row a new value, same
/// keys), "mix" (one of those at random). Each is logged with the geometry
/// at rest, as the pull and scroll cycles are.
@MainActor @Observable final class ListChurn {
    static let shared = ListChurn()
    static let on = ProcessInfo.processInfo.environment["TMUX2_TEST_CHURN"] != nil

    var rows: [Agent] = []
    /// StaysAtTop's rule, for A/B runs: 0 off, 1 the top as the size-change
    /// anchor only, 2 that and the list put back at the top (shipped).
    /// TMUX2_TEST_FIX sets it at launch; plan steps "fix0".."fix2" mid-run.
    var fix = Int(ProcessInfo.processInfo.environment["TMUX2_TEST_FIX"] ?? "") ?? 2
    /// Times StaysAtTop put the list back.
    var corrections = 0
    /// Bumped to run AgentsView's refresh (as the title's Refresh), or to
    /// show only its spinner for as long.
    var refreshes = 0
    var spins = 0
    /// Bumped to make the list's body run again with the same rows.
    var ticks = 0
    /// Bumped to make AgentsView take Recent's order again (as a refresh).
    var retakes = 0
    private var serial = 0
    private var seed: UInt64 = 11

    private init() {
        guard Self.on else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        rows = (0..<30).map { i in make(i, viewed: now - Int64(i) * 60_000) }
        serial = rows.count
    }

    private func next(_ n: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int((seed >> 33) % UInt64(n))
    }

    private func make(_ i: Int, viewed: Int64) -> Agent {
        let titles = ["Fix the link reconnect", "Bench verify at batch 8", "Port the picker search",
                      "Review the merge and write up what the reviewers asked for in the thread",
                      "Hourly inference monitoring", "Chase the 502 storm"]
        var agent = Agent(id: "claude:churn-\(i)")
        agent.title_source = "fake"
        agent.name = titles[i % titles.count]
        agent.project = ["tmux2", "tab", "dynamo"][i % 3]
        agent.status = i % 4 == 1 ? "needs_input" : (i % 2 == 0 ? "working" : "waiting")
        agent.waiting_for = agent.status == "needs_input" ? "input needed" : nil
        agent.last_active_ms = viewed - 5_000
        agent.viewed_ms = viewed
        agent.host = "fake"
        return agent
    }

    /// Recent's order as the list takes it: newest viewed first.
    private var recentOrder: [Int] {
        rows.indices.sorted { (rows[$0].viewed_ms ?? 0) > (rows[$1].viewed_ms ?? 0) }
    }

    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// One change; says what it did.
    func apply(_ kind: String) -> String {
        let order = recentOrder
        switch kind {
        case "reorder":
            // The first row down to the bottom, a random lower one to the top.
            let first = order[0], up = order[1 + next(order.count - 1)]
            rows[first].viewed_ms = (rows[order.last!].viewed_ms ?? 0) - 1000
            rows[up].viewed_ms = now
            retakes += 1
            return "reorder: \(rows[first].id) down, \(rows[up].id) up"
        case "insert":
            serial += 1
            rows.append(make(serial, viewed: now))
            return "insert: claude:churn-\(serial)"
        case "grow":
            for at in order.prefix(3) {
                let asks = rows[at].status != "needs_input"
                rows[at].status = asks ? "needs_input" : "working"
                rows[at].waiting_for = asks ? "input needed" : nil
            }
            return "grow: first three toggled"
        case "title":
            let at = order[0]
            rows[at].name = (rows[at].name ?? "").count > 30 ? "Short"
                : "A title long enough to wrap onto a second line in the sidebar column"
            return "title: \(rows[at].id)"
        case "swap":
            rows = rows.map { var row = $0; row.last_active_ms = now - Int64(next(600_000)); return row }
            retakes += 1
            return "swap: \(rows.count) rows"
        case "fix0", "fix1", "fix2":
            fix = Int(kind.dropFirst(3))!
            return "fix level \(fix)"
        case "mix":
            return apply(["reorder", "insert", "grow", "title", "swap"][next(5)])
        default:
            return "\(kind): unknown"
        }
    }
}
#endif
