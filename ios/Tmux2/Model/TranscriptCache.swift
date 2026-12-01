import CryptoKit
import Foundation

/// The last `keep` transcript items of each agent opened (or prefetched),
/// on disk, so a chat paints at once on open and refreshes after.
///
/// Kept as the daemon's raw JSON items (what `follow` and its growth lines
/// carry), keyed by `Agent.key` (source, node and agent id: the same
/// session id can be live on two nodes, with different transcripts). The sources write to it as replies
/// arrive; the chat reads it on open. Bounded: files beyond `budget` bytes
/// go, least recently used first.
@MainActor
final class TranscriptCache {
    static let shared = TranscriptCache()
    static let keep = 60
    static let budget = 40 * 1024 * 1024

    private var memory: [String: [[String: Any]]] = [:]
    private var saved: [String: Date] = [:]
    private var writes: [String: Task<Void, Never>] = [:]

    private let folder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("z3transcripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    #if DEBUG
    /// TMUX2_NO_CACHE: measure a cold open.
    private let off = ProcessInfo.processInfo.environment["TMUX2_NO_CACHE"] != nil
    #else
    private let off = false
    #endif

    private func file(_ key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("\(hash).json")
    }

    /// What is kept for this agent, oldest first; nil when nothing is.
    func items(_ agent: Agent) -> [Item]? {
        guard !off else { return nil }
        let key = agent.key
        if memory[key] == nil {
            let url = file(key)
            guard let data = try? Data(contentsOf: url),
                  let raw = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
            memory[key] = raw
            saved[key] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            // Touch it: least recently used goes first.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        let items = Item.list(memory[key])
        return items.isEmpty ? nil : items
    }

    /// When it was last written (for the prefetch to skip fresh ones).
    func age(_ key: String) -> TimeInterval? {
        if let at = saved[key] { return Date().timeIntervalSince(at) }
        let date = (try? file(key).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return date.map { Date().timeIntervalSince($0) }
    }

    /// A `follow` reply's items: the tail as it is now.
    func store(_ key: String, result: Any?) {
        guard let raw = (result as? [String: Any])?["items"] as? [[String: Any]] else { return }
        memory[key] = Array(raw.suffix(Self.keep))
        save(key)
    }

    /// A growth line's items: changed ones replaced in place, new ones
    /// appended.
    func merge(_ key: String, items: Any?) {
        guard let changed = items as? [[String: Any]], !changed.isEmpty else { return }
        var list = memory[key] ?? []
        for item in changed {
            if let at = list.firstIndex(where: { ($0["key"] as? String) == (item["key"] as? String) }) {
                list[at] = item
            } else {
                list.append(item)
            }
        }
        memory[key] = Array(list.suffix(Self.keep))
        save(key)
    }

    /// What was kept under an agent's old key (`Agent.legacyKey`) becomes
    /// its new key's, unless that has its own (`AgentKeys`).
    func adopt(from old: String, to new: String) {
        guard !off, memory[new] == nil else { return }
        let (from, to) = (file(old), file(new))
        let fm = FileManager.default
        guard !fm.fileExists(atPath: to.path) else { return }
        if let raw = memory.removeValue(forKey: old) { memory[new] = raw }
        saved[new] = saved.removeValue(forKey: old)
        if fm.fileExists(atPath: from.path) { try? fm.moveItem(at: from, to: to) }
    }

    /// Written a moment after the last change, off the main thread.
    private func save(_ key: String) {
        guard !off else { return }
        writes[key]?.cancel()
        writes[key] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, let raw = memory[key],
                  let data = try? JSONSerialization.data(withJSONObject: raw) else { return }
            let url = file(key)
            saved[key] = Date()
            writes[key] = nil
            let folder = folder
            await Task.detached(priority: .utility) {
                try? data.write(to: url, options: .atomic)
                Self.prune(folder)
            }.value
        }
    }

    /// Least recently used files go until the folder fits the budget.
    nonisolated private static func prune(_ folder: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }
        var total = entries.reduce(0) { $0 + $1.2 }
        guard total > budget else { return }
        entries.sort { $0.1 < $1.1 }
        for (url, _, size) in entries where total > budget {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    /// The list is up and idle: warm the few most recently active agents
    /// one at a time, linked nodes' too (the daemon answers reads out of
    /// order, so a prefetch does not sit in front of the open chat).
    func warm(_ agents: [Agent], sources: [any AgentSource], skip: String?, count: Int = 4) async {
        try? await Task.sleep(for: .seconds(2))
        let picks = agents
            .filter { $0.isClaude && $0.key != skip && $0.ended_ms == nil }
            .sorted { ($0.last_active_ms ?? 0) > ($1.last_active_ms ?? 0) }
            .prefix(count)
        for agent in picks {
            guard !Task.isCancelled else { return }
            if let age = age(agent.key), age < 120 { continue }
            guard let source = sources.first(where: { $0.name == agent.host }) as? any DaemonSource,
                  source.state == .online else { continue }
            await prefetch(agent, via: source)
            #if DEBUG
            if DaemonClient.tracing { DaemonClient.trace("prefetched \(agent.ref)") }
            #endif
        }
    }

    /// Warm the cache for one agent nobody has open: its tail, then stop
    /// following. Cheap for an agent on the daemon's own machine.
    func prefetch(_ agent: Agent, via source: any DaemonSource) async {
        guard !off else { return }
        do {
            var body = agent.ref.body("follow")
            body["limit"] = TranscriptPage.first
            let result = try await source.call(body, label: "Prefetch", seconds: agent.link != nil ? 30 : 10)
            _ = try? await source.call(agent.ref.body("unfollow"), label: "unfollow", seconds: 5)
            store(agent.key, result: result)
        } catch {}
    }
}
