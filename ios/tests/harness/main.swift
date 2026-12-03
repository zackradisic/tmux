// The new chat's harness picker: `new_chat`'s `harnesses` parsed, grouped
// (Claude first, OpenCode recents first) and a choice checked against a
// server. Built with Tmux2/Model/HarnessChoice.swift: ios/tests/run.sh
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

typealias H = HarnessChoice
let row: [String: Any] = [
    "node": "n1", "name": "laptop",
    "models": [["id": "opus", "label": "Opus"]],
    "harnesses": [
        ["id": "opencode", "label": "OpenCode", "available": true,
         "models": [["id": "morph-dsv41flash", "label": "DeepSeek V4.1 Flash"],
                    ["id": "morph-kimik3-fast", "label": "Kimi K3 Fast", "recent": true]],
         "modes": [], "default_model": "morph-dsv41flash"],
        ["id": "claude", "label": "Claude Code", "available": true,
         "models": [["id": "default", "label": "Default"], ["id": "opus", "label": "Opus"],
                    ["id": "claude-opus-5-5", "label": "claude-opus-5-5", "recent": true]],
         "modes": ["default", "plan"], "default_model": NSNull()],
    ],
]

let parsed = H.parse(row)
expect("parse: two harnesses", parsed?.count == 2)
expect("parse: no harnesses = old daemon", H.parse(["models": []]) == nil)
expect("parse: empty list = old daemon", H.parse(["harnesses": []]) == nil)
expect("parse: null default_model is nil", parsed?.first { $0.id == "claude" }?.defaultModel == nil)
let harnesses = parsed ?? []

let groups = H.groups(harnesses)
expect("groups: Claude Code first", groups.map(\.id) == ["claude", "opencode"])
expect("groups: OpenCode recents first", groups[1].models.map(\.id) == ["morph-kimik3-fast", "morph-dsv41flash"])
// Aliases the daemon leaves out (an older one stops at haiku) go after the
// ones it sends, before its recent full ids.
expect("groups: Claude order kept", groups[0].models.map(\.id) == ["default", "opus", "sonnet", "haiku", "fable", "claude-opus-5-5"])
expect("aliases: fable added to an old daemon's list",
       H.withClaudeAliases(["default", "opus", "sonnet", "haiku", "claude-opus-5-5"].map { H.Model(id: $0, label: $0) }).map(\.id)
       == ["default", "opus", "sonnet", "haiku", "fable", "claude-opus-5-5"])
expect("aliases: a full list is left alone",
       H.withClaudeAliases(H.claudeAliases).map(\.id) == ["default", "opus", "sonnet", "haiku", "fable"])

// A Kimi pick fits this server.
let kimi = H.Pick(harness: "opencode", model: "morph-kimik3-fast", mode: "")
var r = H.validate(kimi, harnesses: harnesses, server: "laptop")
expect("validate: Kimi on laptop kept", r.pick == kimi && r.note == nil, "\(r)")

// Claude takes a full id the list does not name (inherited).
let full = H.Pick(harness: nil, model: "claude-fable-5-2", mode: "plan")
r = H.validate(full, harnesses: harnesses, server: "laptop")
expect("validate: Claude keeps any full id", r.pick == full && r.note == nil, "\(r)")

// A mode the harness does not have is dropped.
r = H.validate(H.Pick(harness: nil, model: "", mode: "bypassPermissions"), harnesses: harnesses, server: "laptop")
expect("validate: unknown mode dropped", r.pick.mode == "" && r.note == nil, "\(r)")

// OpenCode not installed on the other server: Claude's default, with a note.
var other = harnesses
other[0].available = false
r = H.validate(kimi, harnesses: other, server: "box")
expect("validate: unavailable falls back to Claude", r.pick == H.Pick(harness: "claude", model: "", mode: ""), "\(r)")
expect("validate: note names the server", r.note?.contains("not installed on box") == true, r.note ?? "nil")

// Missing entirely.
r = H.validate(kimi, harnesses: harnesses.filter { $0.id == "claude" }, server: "box")
expect("validate: missing harness says not offered", r.note?.contains("not offered on box") == true, r.note ?? "nil")

// A model this server's OpenCode does not list: its default model.
r = H.validate(H.Pick(harness: "opencode", model: "morph-glm", mode: ""), harnesses: harnesses, server: "laptop")
expect("validate: unlisted OpenCode model -> default", r.pick.model == "morph-dsv41flash" && r.note != nil, "\(r)")

// Old daemon: Claude picks unchanged, OpenCode falls back.
r = H.validate(full, harnesses: nil, server: "old")
expect("validate: old daemon keeps Claude", r.pick == full && r.note == nil)
r = H.validate(kimi, harnesses: nil, server: "old")
expect("validate: old daemon drops OpenCode", r.pick.harnessID == "claude" && r.pick.model == "" && r.note != nil)

expect("owner: Kimi is OpenCode's", H.owner(of: "morph-kimik3-fast", in: harnesses) == "opencode")
expect("owner: shared id has none", H.owner(of: "opus", in: harnesses + [H.Harness(id: "x", label: "x", available: true, models: [.init(id: "opus", label: "o")], modes: [], defaultModel: nil)]) == nil)

// Remembered picks round-trip, and an old one (no harness key) is Claude.
let data = try! JSONEncoder().encode(kimi)
expect("pick: codable", (try? JSONDecoder().decode(H.Pick.self, from: data)) == kimi)
let old = try? JSONDecoder().decode(H.Pick.self, from: Data(#"{"model":"opus","mode":""}"#.utf8))
expect("pick: old record is Claude", old?.harnessID == "claude")

// A bare id resolves to the one `provider/model` it names.
let slashed = [H.Harness(id: "opencode", label: "OpenCode", available: true,
                         models: [.init(id: "morph/morph-kimik3-fast", label: "Kimi")], modes: ["build", "plan"],
                         defaultModel: nil)]
r = H.validate(H.Pick(harness: "opencode", model: "morph-kimik3-fast", mode: "plan"), harnesses: slashed, server: "l")
expect("validate: bare id -> provider/model", r.pick.model == "morph/morph-kimik3-fast" && r.pick.mode == "plan" && r.note == nil, "\(r)")

// New chats skip permission prompts: the bypass mode the daemon lists.
let claudeModes = H.Harness(id: "claude", label: "Claude Code", available: true, models: [],
                            modes: ["default", "acceptEdits", "plan", "auto", "bypassPermissions"], defaultModel: nil)
let noBypass = H.Harness(id: "claude", label: "Claude Code", available: true, models: [],
                         modes: ["default", "plan"], defaultModel: nil)
expect("bypass: Claude lists it", H.bypassMode(claudeModes) == "bypassPermissions")
expect("bypass: not listed, none", H.bypassMode(noBypass) == nil)
expect("bypass: OpenCode has none", H.bypassMode(slashed[0]) == nil)
expect("draft mode: fresh draft is bypass",
       H.draftMode("", harness: claudeModes, skipPrompts: true, chosen: false) == "bypassPermissions")
expect("draft mode: remembered/inherited Ask overridden",
       H.draftMode("plan", harness: claudeModes, skipPrompts: true, chosen: false) == "bypassPermissions")
expect("draft mode: chip choice kept",
       H.draftMode("plan", harness: claudeModes, skipPrompts: true, chosen: true) == "plan")
expect("draft mode: setting off = old behaviour",
       H.draftMode("acceptEdits", harness: claudeModes, skipPrompts: false, chosen: false) == "acceptEdits")
expect("draft mode: unlisted bypass not invented",
       H.draftMode("", harness: noBypass, skipPrompts: true, chosen: false) == "")
expect("draft mode: OpenCode left alone",
       H.draftMode("build", harness: slashed[0], skipPrompts: true, chosen: false) == "build")
let agyModes = H.Harness(id: "antigravity", label: "Antigravity", available: true, models: [],
                         modes: ["default", "accept-edits", "auto", "plan", "full-access"], defaultModel: nil)
expect("bypass: Antigravity's is full-access", H.bypassMode(agyModes) == "full-access")
expect("draft mode: Antigravity fresh draft is full access (setting off too)",
       H.draftMode("", harness: agyModes, skipPrompts: false, chosen: false) == "full-access")
var agyPlan = agyModes
agyPlan.defaultMode = "plan"
expect("draft mode: the daemon's default_mode", H.draftMode("", harness: agyPlan, skipPrompts: false, chosen: false) == "plan")
expect("draft mode: Antigravity chip choice kept",
       H.draftMode("default", harness: agyModes, skipPrompts: true, chosen: true) == "default")
expect("migrate: v1 Ask dropped", H.migratedMode("acceptEdits", from: 0) == "")
expect("migrate: v1 bypass kept", H.migratedMode("bypassPermissions", from: 1) == "bypassPermissions")
expect("migrate: v2 pick kept", H.migratedMode("plan", from: 2) == "plan")

// Antigravity as the live daemon sends it: per-model efforts.
let agyRow: [String: Any] = ["harnesses": [
    ["id": "antigravity", "label": "Antigravity", "available": true,
     "models": [["id": "gemini-4-neon", "label": "Gemini 4 Neon", "efforts": ["low", "medium", "high", "xhigh"],
                 "default_effort": "high"],
                ["id": "claude-opus-5-5", "label": "Claude Opus 5.5"]],
     "modes": ["default", "accept-edits", "auto", "plan", "full-access"], "default_model": NSNull()],
]]
let agy = H.parse(agyRow)?.first
expect("antigravity: parsed", agy?.id == "antigravity" && agy?.models.count == 2)
expect("antigravity: efforts", agy?.models[0].efforts == ["low", "medium", "high", "xhigh"]
       && agy?.models[0].defaultEffort == "high")
expect("antigravity: no efforts listed = none", agy?.models[1].efforts == [])
expect("antigravity: name", H.name("antigravity") == "Antigravity")
expect("antigravity: modes kept", agy?.modes.contains("accept-edits") == true)
let agyPick = H.validate(H.Pick(harness: "antigravity", model: "gemini-4-neon", mode: "plan"),
                         harnesses: agy.map { [$0] }, server: "mac")
expect("antigravity: pick fits", agyPick.note == nil && agyPick.pick.model == "gemini-4-neon" && agyPick.pick.mode == "plan")

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("harness: all passed")
