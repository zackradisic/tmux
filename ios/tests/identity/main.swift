// Checks that an agent is (node, id), not id alone (PROTOCOL.md "One id on
// two nodes"): AgentRef, Agent.key and its old form, AgentKeys, and
// DaemonClient's ops and growth-line routing over a fake transport.
// Built with Tmux2/Model/Agent.swift and Tmux2/Net/DaemonClient.swift:
//   ios/tests/run.sh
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

// Stand-ins for what the two files use from the rest of the app.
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
    var moved: [(String, String)] = []
    func adopt(from old: String, to new: String) { moved.append((old, new)) }
}

@MainActor final class TranscriptCache {
    static let shared = TranscriptCache()
    var moved: [(String, String)] = []
    func adopt(from old: String, to new: String) { moved.append((old, new)) }
}

/// Records what is sent; `deliver` plays a line from the daemon.
final class FakeLine: LineTransport, @unchecked Sendable {
    var sent: [[String: Any]] = []
    var onLine: (@MainActor (String) -> Void)?

    func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void) {
        self.onLine = onLine
    }

    func send(_ data: Data) {
        if let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { sent.append(map) }
    }

    func close() {}

    @MainActor func deliver(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        onLine?(String(decoding: data, as: UTF8.self))
    }
}

func row(_ id: String, node: String?, host: String = "phone") -> Agent {
    var fields: [String: Any] = ["id": id]
    if let node { fields["node"] = node }
    var agent = try! JSONDecoder().decode(Agent.self, from: JSONSerialization.data(withJSONObject: fields))
    agent.host = host
    return agent
}

let twin = "claude:0ae73347-05c1-49a5-8c04-23ceeda65d09"
let homemac = row(twin, node: "node-homemac")
let morph = row(twin, node: "node-morph")
let lone = row("claude:11111111", node: "node-homemac")

// AgentRef.resolve: what a line with or without `node` names.
let refs = [homemac.ref, morph.ref, lone.ref]
expect("resolve: id and node pick that node's copy", AgentRef.resolve(twin, node: "node-morph", among: refs) == morph.ref)
expect("resolve: a bare id two nodes have names neither", AgentRef.resolve(twin, node: nil, among: refs) == nil)
expect("resolve: a bare id one node has names it", AgentRef.resolve(lone.id, node: nil, among: refs) == lone.ref)
expect("resolve: another node's id is not this one", AgentRef.resolve(lone.id, node: "node-morph", among: refs) == nil)
expect("resolve: an empty node is no node", AgentRef.resolve(lone.id, node: "", among: refs) == lone.ref)
expect("resolve: a row with no node takes a line naming one",
       AgentRef.resolve("claude:x", node: "n1", among: [AgentRef(id: "claude:x", node: nil)]) == AgentRef(id: "claude:x", node: nil))

// Agent.key: unique across nodes; the old form for rows with no node.
expect("key: two copies differ", homemac.key != morph.key, "\(homemac.key) \(morph.key)")
expect("key: legacy is host<tab>id", homemac.legacyKey == "phone\t\(twin)")
let bare = row("claude:22222222", node: nil)
expect("key: a row with no node keeps the old key", bare.key == bare.legacyKey)
expect("key: parse round-trips", Agent.parse(key: morph.key).map { $0.host == "phone" && $0.ref == morph.ref } ?? false)
expect("key: parse reads the old form", Agent.parse(key: bare.key).map { $0.ref == bare.ref } ?? false)
expect("body: op, agent and node",
       (morph.ref.body("follow")["node"] as? String) == "node-morph" && (morph.ref.body("follow")["agent"] as? String) == twin)
expect("body: no node, no field", bare.ref.body("get")["node"] == nil)

// AgentKeys: saved state under the old key goes to the one row it can mean.
AgentKeys.adopt([homemac, morph, lone])
expect("adopt: the unambiguous row takes its old key's draft and cache",
       Drafts.shared.moved.map(\.1) == [lone.key] && TranscriptCache.shared.moved.map(\.0) == [lone.legacyKey],
       "\(Drafts.shared.moved)")
let index = AgentKeys.index([homemac, morph, lone])
expect("index: new keys find their rows", index[homemac.key]?.ref == homemac.ref && index[morph.key]?.ref == morph.ref)
expect("index: an old key two rows share finds neither", index[homemac.legacyKey] == nil)
expect("index: an old key one row has finds it", index[lone.legacyKey]?.ref == lone.ref)

// DaemonClient: every op names the node; growth lines go to their copy.
let line = FakeLine()
let client = DaemonClient(line)
client.start()
var gotHome = 0
var gotMorph = 0
let followHome = Task { _ = try await client.follow(homemac.ref) { _ in gotHome += 1 } }
let followMorph = Task { _ = try await client.follow(morph.ref) { _ in gotMorph += 1 } }
await Task.yield()
await Task.yield()
let follows = line.sent.filter { $0["op"] as? String == "follow" }
expect("follow: both copies asked for, each with its node",
       Set(follows.compactMap { $0["node"] as? String }) == ["node-homemac", "node-morph"], "\(line.sent)")
for request in follows {
    let node = request["node"] as! String
    line.deliver(["id": request["id"]!, "result": ["items": [["key": node]], "more": false, "node": node]])
}
_ = try? await followHome.value
_ = try? await followMorph.value
line.deliver(["transcript": twin, "node": "node-morph", "items": [["key": "m1"]]])
line.deliver(["transcript": twin, "node": "node-homemac", "items": [["key": "h1"]]])
line.deliver(["transcript": twin, "items": [["key": "who"]]])
expect("growth: by (transcript, node)", gotHome == 1 && gotMorph == 1, "home \(gotHome) morph \(gotMorph)")
client.unfollow(homemac.ref)
await Task.yield()
expect("unfollow: names the node",
       line.sent.last.map { $0["op"] as? String == "unfollow" && $0["node"] as? String == "node-homemac" } ?? false)
line.deliver(["transcript": twin, "items": [["key": "only"]]])
expect("growth: no node, one follow left with the id: that one", gotMorph == 2 && gotHome == 1)

for (op, run) in [("send", { _ = try await client.send(morph.ref, text: "x", msg: "m", priority: "queue") }),
                  ("get", { _ = try await client.get(morph.ref) }),
                  ("act", { _ = try await client.act(morph.ref, verb: "view", value: nil) }),
                  ("interrupt", { try await client.interrupt(morph.ref) }),
                  ("kill", { try await client.kill(morph.ref) }),
                  ("set", { try await client.set(morph.ref, model: nil, permissionMode: "plan") }),
                  ("answer", { try await client.answer(morph.ref, request: nil, decision: "deny", answers: [:], text: nil) }),
                  ("page", { _ = try await client.page(morph.ref, before: "k") })] as [(String, () async throws -> Void)] {
    let task = Task { try await run() }
    await Task.yield()
    guard let request = line.sent.last, request["op"] as? String == op else {
        expect("\(op): sent", false, "\(line.sent.last ?? [:])")
        continue
    }
    expect("\(op): names the node", request["node"] as? String == "node-morph" && request["agent"] as? String == twin)
    line.deliver(["id": request["id"]!, "result": [String: Any]()])
    _ = try? await task.value
}

// The daemon's answer to a bare ambiguous id: an error that says so.
let ambiguous = Task { _ = try await client.get(AgentRef(id: twin, node: nil)) }
await Task.yield()
if let request = line.sent.last {
    line.deliver(["id": request["id"]!, "error": "ambiguous: \(twin) is on nodes a (link homemac), b (link morph); name one with \"node\""])
}
do {
    _ = try await ambiguous.value
    expect("ambiguous: an error", false)
} catch let failure as DaemonFailure {
    expect("ambiguous: an error that says so", failure.isAmbiguous && (failure.errorDescription ?? "").contains("homemac"))
} catch {
    expect("ambiguous: a DaemonFailure", false, "\(error)")
}

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
