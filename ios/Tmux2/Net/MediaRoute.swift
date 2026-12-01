import Foundation

/// Which way a file's bytes came: straight from the node that has the
/// file, or relayed by the daemon the app is connected to.
enum MediaVia: Equatable, Sendable {
    case direct(String)
    case relayed(String)

    var label: String {
        switch self {
        case .direct(let name): "direct · \(name)"
        case .relayed(let name): "via \(name)"
        }
    }

    var isDirect: Bool { if case .direct = self { true } else { false } }
}

/// One way to reach a node's own daemon without the relay: a host the app
/// knows (`key` is stable across launches, `name` is shown) and how to
/// open a line to its daemon (`agenthub link` over ssh in the app).
struct DirectDial: Sendable {
    var key: String
    var name: String
    var make: @Sendable () throws -> any LineTransport
}

/// Bulk reads (`file`, `file_stat`) of a file that lives on a linked node
/// go to that node's own daemon over a second connection when the app can
/// reach it, instead of node → relay → phone. The relay's uplink can be the
/// slowest hop on the path (a laptop at home), while the node is often on
/// the same tailnet as the phone with a far faster one.
///
/// - The connection is trusted only when its `hello` names the node the row
///   is on. A host whose daemon turned out to be another node is not tried
///   for this node again (until relaunch).
/// - Hosts that might be the node are dialed in parallel; the whole try
///   (ssh and `hello`) gets `connectTimeout`. Any failure (unreachable,
///   refused, wrong node, an op error that is not about the file) falls
///   back to the relayed request at once and is remembered for `forget`
///   seconds, so a video does not wait on a dead host every time.
/// - An open direct connection is kept for further reads and closed after
///   `idle` seconds without one. Control traffic never uses it.
@MainActor
final class MediaRoutes {
    static let shared = MediaRoutes()

    /// The hosts that might be `node` (whose link name is `link`), best
    /// guess first. Set by the app (`Fleet`); none means always relayed.
    var dials: (_ node: String, _ link: String?) -> [DirectDial] = { _, _ in [] }
    var connectTimeout: Double = 3
    var forget: TimeInterval = 300
    var idle: TimeInterval = 120
    var compress = true
    var now: () -> Date = { Date() }

    private struct Open {
        let client: DaemonClient
        let name: String
        var used: Date
    }

    private var open: [String: Open] = [:]
    private var dialing: [String: Task<Open?, Never>] = [:]
    /// When the direct route to a node last failed.
    private var failedAt: [String: Date] = [:]
    /// The node each dial's daemon said it is, by dial key.
    private var nodeOf: [String: String] = [:]
    private var sweeper: Task<Void, Never>?

    /// Hosts dialed so far (the tests count them).
    private(set) var dialCount = 0

    /// One bulk request about an agent on `node`: direct when possible,
    /// else `relayed(body)`. `node` nil (or the relay's own node) is
    /// always relayed: that daemon already reads the file itself.
    func call(node: String?, link: String?, body: [String: Any], label: String, seconds: Double,
              via relay: String, relayed: @MainActor ([String: Any]) async throws -> Any?) async throws -> (Any?, MediaVia) {
        if let node, let (client, name) = await direct(node: node, link: link) {
            var local = body
            // The node's own daemon: its own row, no forwarding.
            local["node"] = nil
            do {
                let reply = try await client.request(local, label: label, seconds: seconds)
                open[node]?.used = now()
                return (reply, .direct(name))
            } catch {
                if !Self.aboutTheFile(error) { fail(node) }
            }
        }
        return (try await relayed(body), .relayed(relay))
    }

    /// What the last request would use for `node` right now, without dialing.
    func current(node: String) -> String? {
        guard let entry = open[node], !entry.client.closed else { return nil }
        return entry.name
    }

    /// A live connection to `node`'s own daemon, dialing one if none is
    /// open and the last failure is old enough.
    func direct(node: String, link: String?) async -> (DaemonClient, String)? {
        if let entry = open[node] {
            if !entry.client.closed { return (entry.client, entry.name) }
            open[node] = nil
        }
        if let at = failedAt[node], now().timeIntervalSince(at) < forget { return nil }
        let task: Task<Open?, Never>
        if let running = dialing[node] {
            task = running
        } else {
            task = Task { await self.dial(node: node, link: link) }
            dialing[node] = task
        }
        let got = await task.value
        if dialing[node] == task { dialing[node] = nil }
        guard let got, !got.client.closed else {
            if open[node] == nil { failedAt[node] = now() }
            return open[node].map { ($0.client, $0.name) }
        }
        if open[node] == nil {
            open[node] = got
            sweep()
        }
        let entry = open[node]!
        return (entry.client, entry.name)
    }

    /// Stop using the direct route to `node` for `forget` seconds.
    func fail(_ node: String) {
        failedAt[node] = now()
        open.removeValue(forKey: node)?.client.close()
    }

    /// Close everything (the app went to the background).
    func closeAll() {
        for entry in open.values { entry.client.close() }
        open = [:]
        sweeper?.cancel()
        sweeper = nil
    }

    /// Close connections idle for `idle` seconds; runs while any is open.
    func sweepNow() {
        let limit = now().addingTimeInterval(-idle)
        for (node, entry) in open where entry.used < limit || entry.client.closed {
            entry.client.close()
            open[node] = nil
        }
    }

    private func sweep() {
        guard sweeper == nil else { return }
        sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self else { return }
                self.sweepNow()
                if self.open.isEmpty {
                    self.sweeper = nil
                    return
                }
            }
        }
    }

    /// Every host that might be `node` at once; the first whose `hello`
    /// names `node` wins.
    private func dial(node: String, link: String?) async -> Open? {
        let tries = dials(node, link).filter { nodeOf[$0.key] == nil || nodeOf[$0.key] == node }
        guard !tries.isEmpty else { return nil }
        final class Race {
            var left: Int
            var done = false
            init(_ left: Int) { self.left = left }
        }
        let race = Race(tries.count)
        return await withCheckedContinuation { (finish: CheckedContinuation<Open?, Never>) in
            for dial in tries {
                Task { @MainActor in
                    let said = await self.probe(dial)
                    race.left -= 1
                    if let (client, id) = said {
                        if id == node, !race.done {
                            race.done = true
                            finish.resume(returning: Open(client: client, name: dial.name, used: self.now()))
                            return
                        }
                        client.close()
                    }
                    if race.left == 0, !race.done {
                        race.done = true
                        finish.resume(returning: nil)
                    }
                }
            }
        }
    }

    /// Open the line and ask `hello`; the node id it gives, or nil.
    private func probe(_ dial: DirectDial) async -> (DaemonClient, String?)? {
        dialCount += 1
        guard let transport = try? dial.make() else { return nil }
        let client = DaemonClient(transport)
        client.compress = compress
        client.start()
        do {
            let hello = try await client.hello(seconds: connectTimeout)
            if let id = hello.node { nodeOf[dial.key] = id }
            return (client, hello.node)
        } catch {
            client.close()
            return nil
        }
    }

    /// An error the relay would give too (the file is missing, too large, a
    /// folder, unreadable): not a reason to stop using the route.
    nonisolated static func aboutTheFile(_ error: Error) -> Bool {
        guard case .remote(let text) = error as? DaemonFailure else { return false }
        return ["not_found", "is_directory", "permission_denied", "too_large", "bad_request"]
            .contains { text.hasPrefix($0) }
    }
}
