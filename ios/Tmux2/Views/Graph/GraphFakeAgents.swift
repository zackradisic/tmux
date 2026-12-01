#if DEBUG
import Foundation

/// TMUX2_TEST_GRAPH=fake: a made-up fleet for screenshots and timing
/// (TMUX2_TEST_GRAPH_N agents, 60 by default), stable across launches.
enum GraphFakeAgents {
    static func make() -> [Agent] {
        let count = Int(ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPH_N"] ?? "") ?? 60
        let projects = ["tmux2", "tab", "dynamo", "z3 ios", "agenthub", "specdec", "vllm", "glm prep", "other"]
        let titles = ["Fix the link reconnect", "Bench verify at batch 8", "Port the picker search",
                      "Review the merge", "Hourly inference monitoring", "Slack round 12 reactions",
                      "Profile the decode step", "Write the release notes", "Chase the 502 storm",
                      "Graph view for agents", "Trim the bloom pass", "Tokenizer edge cases"]
        let states = ["working", "working", "waiting", "waiting", "waiting", "needs_input", "working"]
        var seed: UInt64 = 7
        func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % 1_000_000)
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return (0..<count).map { i in
            // Uneven project sizes, like a real fleet.
            // Two typed steps: as one expression Swift 6.3 (Xcode 26.6) times out type-checking it.
            let spread: Double = Double(next() % 1000) / 1000 * Double(projects.count) * 0.9
            let nudge: Double = i % 5 == 0 ? 0 : 0.2
            let p = min(projects.count - 1, Int(spread + nudge))
            var agent = Agent(id: "claude:fake-\(i)")
            agent.project = projects[p]
            agent.title_source = "fake"
            agent.name = ProcessInfo.processInfo.environment["TMUX2_TEST_CARDTITLE"] ?? titles[next() % titles.count]
            agent.status = states[next() % states.count]
            agent.last_active_ms = now - Int64(next() % 3_600_000)
            if next() % 9 == 0 { agent.ended_ms = now }
            if agent.status == "waiting", next() % 3 == 0 {
                agent.daemonUnread = true
            }
            agent.host = "fake"
            if let period = ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPH_CYCLE"].flatMap(Double.init) {
                // States that change: each agent steps through working,
                // waiting and needs input on its own staggered clock.
                let cycle = ["working", "working", "waiting", "needs_input"]
                let step = Int(Date().timeIntervalSince1970 / period + Double(i) * 0.37)
                agent.status = cycle[step % cycle.count]
                agent.daemonUnread = nil
                agent.ended_ms = nil
            }
            return agent
        }
    }
}
#endif
