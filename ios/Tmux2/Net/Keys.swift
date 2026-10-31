import CryptoKit
import Foundation
import Security

/// The phone's ssh identity: one ed25519 key made on the device, kept in
/// the Keychain and never leaving it. Its public half goes in
/// authorized_keys on each host.
enum Keys {
    private static let account = "ssh-ed25519"

    static func signingKey() throws -> Curve25519.Signing.PrivateKey {
        #if DEBUG
        if let hex = ProcessInfo.processInfo.environment["TMUX2_TEST_KEY"], let seed = Data(hex: hex) {
            return try .init(rawRepresentation: seed)
        }
        #endif
        if let data = read() { return try .init(rawRepresentation: data) }
        let key = Curve25519.Signing.PrivateKey()
        store(key.rawRepresentation)
        return key
    }

    /// The `authorized_keys` line.
    static func publicLine() throws -> String {
        func field(_ bytes: Data) -> Data {
            var length = UInt32(bytes.count).bigEndian
            return Data(bytes: &length, count: 4) + bytes
        }
        let blob = field(Data("ssh-ed25519".utf8)) + field(try signingKey().publicKey.rawRepresentation)
        return "ssh-ed25519 \(blob.base64EncodedString()) tmux2-iphone"
    }

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "tmux2",
         kSecAttrAccount as String: account]
    }

    private static func read() -> Data? {
        var q = query()
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private static func store(_ data: Data) {
        var q = query()
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var at = hex.startIndex
        while at < hex.endIndex {
            let next = hex.index(at, offsetBy: 2)
            guard let byte = UInt8(hex[at..<next], radix: 16) else { return nil }
            out.append(byte)
            at = next
        }
        self = out
    }
}
