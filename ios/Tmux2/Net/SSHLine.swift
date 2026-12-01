import Citadel
import Foundation
import NIOCore
import NIOSSH

/// `LineTransport` over ssh: connect (walking jump hosts as ProxyJump does),
/// run `host.command` (`agenthub link`, a stdio pipe to that host's daemon
/// socket) and carry JSON lines over its stdin and stdout. Lines sent
/// before the channel is open wait for it, in order.
final class SSHLine: LineTransport, @unchecked Sendable {
    private let host: Host
    private let jumps: [Host]
    private let lock = NSLock()
    private var client: SSHClient?
    private var writer: TTYStdinWriter?
    /// Written before the channel opened.
    private var queued: [Data] = []
    private var closed = false
    private var task: Task<Void, Never>?
    /// The last stderr text and the failure, for `closeReason`.
    private var stderrTail = ""
    private var failure: String?

    init(host: Host, jumps: [Host]) {
        self.host = host
        self.jumps = jumps
    }

    #if DEBUG
    /// TMUX2_TEST_STALL: lines made before this time go silent (nothing in,
    /// nothing out, no close), as a socket iOS killed while suspended.
    nonisolated(unsafe) static var stalledBefore: Date?
    private let created = Date()
    private var stalled: Bool { Self.stalledBefore.map { created < $0 } ?? false }
    #else
    private var stalled: Bool { false }
    #endif

    var closeReason: String? {
        lock.lock()
        defer { lock.unlock() }
        let said = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        if let failure { return said.isEmpty ? failure : "\(failure): \(said)" }
        return said.isEmpty ? nil : said
    }

    func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void) {
        let (host, jumps) = (host, jumps)
        task = Task.detached { [self] in
            do {
                let key = try Keys.signingKey()
                let settings = { (h: Host) in
                    SSHClientSettings(
                        host: h.address,
                        port: h.port,
                        authenticationMethod: { .ed25519(username: h.user, privateKey: key) },
                        hostKeyValidator: .custom(TrustOnFirstUse(host: "\(h.address):\(h.port)"))
                    )
                }
                var client = try await SSHClient.connect(to: settings(jumps.first ?? host))
                for next in jumps.dropFirst() + (jumps.isEmpty ? [] : [host]) {
                    client = try await client.jump(to: settings(next))
                }
                guard adopt(client) else {
                    try? await client.close()
                    throw CancellationError()
                }
                try await client.withExec(host.command) { inbound, outbound in
                    try await self.opened(outbound)
                    var pending = LineBuffer()
                    for try await chunk in inbound {
                        switch chunk {
                        case .stdout(let buffer):
                            if self.stalled { continue }
                            let lines = pending.append(buffer.readableBytesView)
                            if !lines.isEmpty {
                                DispatchQueue.main.async { MainActor.assumeIsolated { lines.forEach(onLine) } }
                            }
                        case .stderr(let buffer):
                            self.noteStderr(String(buffer: buffer))
                        }
                    }
                }
                setFailure(nil)
            } catch is CancellationError {
            } catch {
                setFailure(LinkError.describe(error))
            }
            close()
            DispatchQueue.main.async { MainActor.assumeIsolated { onClose() } }
        }
    }

    private func adopt(_ client: SSHClient) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        self.client = client
        return true
    }

    /// The channel is up: flush what waited, then write directly.
    private func opened(_ outbound: TTYStdinWriter) async throws {
        while true {
            lock.lock()
            let batch = queued
            queued = []
            if batch.isEmpty { writer = outbound }
            lock.unlock()
            if batch.isEmpty { return }
            for data in batch { try await outbound.write(ByteBuffer(bytes: data)) }
        }
    }

    private func noteStderr(_ text: String) {
        lock.lock()
        stderrTail = String((stderrTail + text).suffix(400))
        lock.unlock()
    }

    private func setFailure(_ text: String?) {
        lock.lock()
        if failure == nil { failure = text }
        lock.unlock()
    }

    func send(_ data: Data) {
        if stalled { return }
        var line = data
        line.append(10)
        lock.lock()
        guard !closed else { lock.unlock(); return }
        guard let writer else {
            queued.append(line)
            lock.unlock()
            return
        }
        lock.unlock()
        // One writer task at a time keeps lines whole and in order.
        writes.enqueue { try? await writer.write(ByteBuffer(bytes: line)) }
    }

    private let writes = SerialTasks()

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let client = client
        self.client = nil
        writer = nil
        queued = []
        let task = task
        lock.unlock()
        // A connect that hangs (no route after a resume) is abandoned too.
        task?.cancel()
        Task { try? await client?.close() }
    }
}

/// Async work run one after another, in the order enqueued.
final class SerialTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func enqueue(_ work: @escaping @Sendable () async -> Void) {
        lock.lock()
        let previous = tail
        tail = Task {
            await previous?.value
            await work()
        }
        lock.unlock()
    }
}
