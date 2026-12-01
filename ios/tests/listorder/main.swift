// The list's order against desktop z3's (`~/Code/z3/src/listnav.rs`, its
// tests `sort_modes`, `marks_search_and_order`, `grouping_modes_and_group_order`
// ported over the same fixture), and the state.toml reader.
// Built with Tmux2/Model/ListOrder.swift and Agent.swift: ios/tests/run.sh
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

// Stand-ins for what Agent.swift and DaemonClient.swift use from the rest of the app.
enum TranscriptPage {
    static let first = 40
    static let older = 100
}

struct AttachLimits {
    init() {}
    init(hello: [String: Any]?) {}
}

@MainActor final class Drafts {
    static let shared = Drafts()
    func adopt(from old: String, to new: String) {}
}

@MainActor final class TranscriptCache {
    static let shared = TranscriptCache()
    func adopt(from old: String, to new: String) {}
}

/// listnav.rs `agent(id, project, status, age)`: last active 1000 - age,
/// title "title <id>", node "n".
func agent(_ id: String, _ project: String, _ status: String, _ age: Int64) -> Agent {
    let fields: [String: Any] = ["id": id, "project": project, "status": status, "node": "n",
                                 "last_active_ms": 1000 - age, "name": "title \(id)", "title_source": "user"]
    return try! JSONDecoder().decode(Agent.self, from: JSONSerialization.data(withJSONObject: fields))
}

/// listnav.rs `fixture()`.
func fixture() -> [Agent] {
    [agent("a1", "alpha", "working", 1),
     agent("a2", "alpha", "waiting", 5),
     agent("b1", "beta", "needs_input", 3),
     agent("b2", "beta", "waiting", 2),
     agent("c1", "gamma", "done", 9)]
}

func notArchived(_ a: Agent) -> Bool { !a.isArchived }

func names(_ rows: [Agent], order: [String] = [], sort: ListOrder.Sort = .attention) -> [String] {
    ListOrder.groups(rows, listed: notArchived, order: order, sort: sort).map(\.name)
}

func ids(_ rows: [Agent], sort: ListOrder.Sort) -> [String] {
    ListOrder.groups(rows, listed: notArchived, order: [], sort: sort).flatMap { $0.agents.map(\.id) }
}

// sort_modes
var ag = fixture()
ag[1].name = "Aardvark"
expect("attention: state, then recent", ids(ag, sort: .attention) == ["a1", "a2", "b1", "b2", "c1"], "\(ids(ag, sort: .attention))")
expect("recent: last active only", ids(ag, sort: .recent) == ["a1", "a2", "b2", "b1", "c1"], "\(ids(ag, sort: .recent))")
expect("title: lower-cased title first", Array(ids(ag, sort: .title).prefix(2)) == ["a2", "a1"], "\(ids(ag, sort: .title))")

// Group order: first seen; proj_order re-ranks; a project with no live row stays below.
ag = fixture()
expect("first seen with no proj_order", names(ag) == ["alpha", "beta", "gamma"], "\(names(ag))")
expect("proj_order moves beta up (marks_search_and_order)", names(ag, order: ["beta", "alpha"]) == ["beta", "alpha", "gamma"],
       "\(names(ag, order: ["beta", "alpha"]))")
expect("a project with no live row stays last, proj_order or not",
       names(ag, order: ["gamma", "beta", "alpha"]) == ["beta", "alpha", "gamma"], "\(names(ag, order: ["gamma", "beta", "alpha"]))")
expect("unlisted names after every listed one", names(ag, order: ["beta"]) == ["beta", "alpha", "gamma"],
       "\(names(ag, order: ["beta"]))")

// First seen counts archived rows: beta's archived row came first, so beta
// stays above alpha after it was archived.
var arch = [agent("b0", "beta", "working", 0)] + fixture()
arch[0].archived = true
expect("first seen counts archived rows", names(arch) == ["beta", "alpha", "gamma"], "\(names(arch))")
expect("archived rows are not listed",
       ListOrder.groups(arch, listed: notArchived, order: [], sort: .attention).flatMap { $0.agents.map(\.id) }.contains("b0") == false)

// An ended row counts as done: its project is not live.
var ended = fixture()
ended[0].ended_ms = 5
ended[1].status = "done"
expect("ended and done rows make a project not live", names(ended) == ["beta", "alpha", "gamma"], "\(names(ended))")

// No project: z3's "(no project)".
var bare = fixture()
bare[4].project = "  "
expect("an empty project is (no project)", names(bare).last == "(no project)", "\(names(bare))")

// Tallies (z3's header): needs = needs input or a pending request; working.
var tally = fixture()
tally[3].request = AgentRequest(["id": "r", "kind": "permission", "tool": "Bash"])
let beta = ListOrder.groups(tally, listed: notArchived, order: [], sort: .attention).first { $0.name == "beta" }!
expect("needs counts a pending request", beta.needs == 2, "\(beta.needs)")
let alpha = ListOrder.groups(tally, listed: notArchived, order: [], sort: .attention).first { $0.name == "alpha" }!
expect("working tally", alpha.working == 1 && alpha.needs == 0)

// A search keeps groups with a match, their order from every row.
let found = ListOrder.groups(fixture(), listed: notArchived, shown: { $0.id == "b2" }, order: [], sort: .attention)
expect("search drops groups with no match", found.map(\.name) == ["beta"] && found[0].shown.map(\.id) == ["b2"]
       && found[0].agents.count == 2)

// grouping_modes_and_group_order (server): live first, then latest activity, then name.
var srv = fixture()
srv[4].link = "far"
let servers = ListOrder.groups(srv, listed: notArchived, by: { $0.link ?? "this Mac" }, order: nil, sort: .attention).map(\.name)
expect("server grouping: live first, then latest", servers == ["this Mac", "far"], "\(servers)")

// state.toml
let toml = """
# Written by z3 (window state, the session's theme pick). Your settings: config.toml.
sidebar_w = 451.0
list_group = "project"
term_form = [1, 0, 1]
recent = ["n/claude:x", "n/opencode:y"]
proj_order = ["GLM Faster", "Say \\"hi\\"", "caf\\u00e9", 'lit\\eral',
    # a comment inside
    "tab",
]
folds = ["Pangram", "ni-form", "tab"]
list_sort = "recent"

[later]
folds = ["not this"]
"""
let state = Z3ListState.parse(toml)
expect("proj_order across lines, escapes, literal strings",
       state.projOrder == ["GLM Faster", "Say \"hi\"", "café", "lit\\eral", "tab"], "\(state.projOrder)")
expect("folds", state.folds == ["Pangram", "ni-form", "tab"], "\(state.folds)")
expect("list_group and list_sort", state.listGroup == "project" && state.sort == .recent)
expect("numbers are not strings", TopLevelToml.values(toml)["term_form"] == .other)
expect("no list_sort is attention", Z3ListState.parse("list_group = \"project\"\n").sort == .attention)
expect("a wrong type is the default", Z3ListState.parse("proj_order = \"x\"\nfolds = [1, \"a\"]\n") == Z3ListState())
expect("not TOML at all is the default", Z3ListState.parse("not toml = = =\n[[[") == Z3ListState())
expect("an unterminated array is skipped", Z3ListState.parse("proj_order = [\"a\", \"b\"\n").projOrder.isEmpty)

if failures > 0 {
    print("listorder: \(failures) failed")
    exit(1)
}
print("listorder: all passed")
