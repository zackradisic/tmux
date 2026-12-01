import Citadel
import Crypto
import Foundation
import NIOCore
import NIOSSH

/// One ssh connection running the adapter: a line in, a line out.
/// Jump hosts are walked in order, as ProxyJump does.
final class Pipe: @unchecked Sendable {
    private var client: SSHClient?
    private var writer: TTYStdinWriter?

    /// Connect and run `host.command`, handing every stdout line to
    /// `onLine`. Returns when the command ends or the connection drops.
    func run(_ host: Host, via jumps: [Host], onLine: @escaping @Sendable (String) -> Void) async throws {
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
        self.client = client
        try await client.withExec(host.command) { [self] inbound, outbound in
            writer = outbound
            var pending = Data()
            for try await chunk in inbound {
                guard case .stdout(let buffer) = chunk else { continue }
                pending.append(contentsOf: buffer.readableBytesView)
                while let end = pending.firstIndex(of: 10) {
                    onLine(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...end)
                }
            }
        }
    }

    func send(_ line: String) async throws {
        guard let writer else { throw LinkError.notConnected }
        try await writer.write(ByteBuffer(string: line + "\n"))
    }

    func close() async {
        try? await client?.close()
        client = nil
        writer = nil
    }
}

/// Remember a host's key the first time and refuse a different one after.
final class TrustOnFirstUse: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let host: String

    init(host: String) {
        self.host = host
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let seen = String(openSSHPublicKey: hostKey)
        let key = "hostkey.\(host)"
        let known = UserDefaults.standard.string(forKey: key)
        if known == nil { UserDefaults.standard.set(seen, forKey: key) }
        if known == nil || known == seen {
            validationCompletePromise.succeed(())
        } else {
            validationCompletePromise.fail(LinkError.hostKeyChanged(host))
        }
    }
}

enum LinkError: LocalizedError {
    case notConnected
    case hostKeyChanged(String)
    case timedOut(String)
    case noAnswer(String)
    case remote(String)

    /// Citadel's errors have no text of their own; say what to go and fix.
    static func describe(_ error: Error) -> String {
        if let failure = error as? SSHClientError, case .allAuthenticationOptionsFailed = failure {
            return "The host refused this phone's key."
        }
        return error.localizedDescription
    }

    var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected"
        case .hostKeyChanged(let host): "The host key of \(host) changed"
        case .timedOut(let what): "\(what) timed out"
        case .noAnswer(let address): "No answer from \(address). Is Tailscale on?"
        case .remote(let message): message
        }
    }
}
