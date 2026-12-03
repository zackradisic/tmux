import Foundation
import Network

/// A small on-device log of every host link's life (connect, online, why it
/// ended, network changes), kept in Documents/links.log so a failure on the
/// road can be read afterwards (`devicectl device copy from`). Capped at
/// ~256 KB: the older half is dropped when it grows past that.
enum LinkLog {
    private static let queue = DispatchQueue(label: "linklog")
    private static let cap = 256 * 1024
    private static let url: URL? = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask).first?
        .appending(path: "links.log")
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    static func note(_ line: String) {
        let text = "\(stamp.string(from: Date())) [\(NetWatch.shared.summary)] \(line)\n"
        queue.async {
            guard let url else { return }
            var data = (try? Data(contentsOf: url)) ?? Data()
            data.append(Data(text.utf8))
            if data.count > cap { data = data.suffix(cap / 2) }
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Watches the phone's network path (Wi-Fi / cellular / none, and which
/// interface). A change kicks every link at once instead of letting it wait
/// out its back-off or a dead socket's 35 s watchdog (a car moving between
/// cells, Wi-Fi to cellular).
final class NetWatch: @unchecked Sendable {
    static let shared = NetWatch()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var current = "?"
    private var handlers: [UUID: @MainActor () -> Void] = [:]

    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
        monitor.start(queue: DispatchQueue(label: "netwatch"))
    }

    private static func describe(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "no network" }
        var kinds: [String] = []
        if path.usesInterfaceType(.wifi) { kinds.append("wifi") }
        if path.usesInterfaceType(.cellular) { kinds.append("cell") }
        if path.usesInterfaceType(.wiredEthernet) { kinds.append("wired") }
        if path.usesInterfaceType(.other) { kinds.append("other") }
        if kinds.isEmpty { kinds.append("up") }
        if path.isExpensive { kinds.append("expensive") }
        if path.isConstrained { kinds.append("low-data") }
        let names = path.availableInterfaces.map(\.name).joined(separator: ",")
        return kinds.joined(separator: "+") + (names.isEmpty ? "" : " \(names)")
    }

    private func update(_ path: NWPath) {
        let now = Self.describe(path)
        lock.lock()
        let before = current
        current = now
        let calls = Array(handlers.values)
        lock.unlock()
        guard before != now else { return }
        LinkLog.note("network \(before) -> \(now)")
        // The first report is the starting state, not a change.
        guard before != "?", path.status == .satisfied else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { calls.forEach { $0() } } }
    }

    @discardableResult
    func onChange(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        handlers[id] = handler
        lock.unlock()
        return id
    }

    func remove(_ id: UUID) {
        lock.lock()
        handlers[id] = nil
        lock.unlock()
    }
}
