import Foundation
import CryptoKit
import Security

public enum MirrorCrypto {
    public static func key(fromCode code: String) -> SymmetricKey {
        let ikm = SymmetricKey(data: Data(code.utf8))
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm,
                                      salt: Data("RegionMirror pairing v1".utf8),
                                      info: Data(), outputByteCount: 32)
    }

    public static func newSessionKey() -> SymmetricKey { SymmetricKey(size: .bits256) }

    public static func seal(_ data: Data, key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key).combined else { throw MirrorError.crypto }
        return combined
    }

    public static func open(_ data: Data, key: SymmetricKey) throws -> Data {
        try AES.GCM.open(try AES.GCM.SealedBox(combined: data), using: key)
    }

    public static func randomCode() -> String {
        var n: UInt32 = 0
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &n)
        return String(format: "%06d", n % 1_000_000)
    }

    public static func randomID() -> String { UUID().uuidString }
}

public enum MirrorError: Error { case crypto, rejected, protocolViolation, frameTooLarge }

/// Length-prefixed frames: 4 bytes big endian, then payload.
public struct FrameBuffer {
    public static let maxFrame = 4 * 1024 * 1024
    private var data = Data()
    public init() {}

    public static func frame(_ payload: Data) -> Data {
        var len = UInt32(payload.count).bigEndian
        var out = Data(bytes: &len, count: 4)
        out.append(payload)
        return out
    }

    public mutating func append(_ d: Data) { data.append(d) }

    public mutating func next() throws -> Data? {
        guard data.count >= 4 else { return nil }
        let len = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard len <= Self.maxFrame else { throw MirrorError.frameTooLarge }
        guard data.count >= 4 + len else { return nil }
        let start = data.startIndex + 4
        let payload = data.subdata(in: start..<(start + len))
        data = Data(data.dropFirst(4 + len))
        return payload
    }
}

/// Small Keychain wrapper for session keys.
public enum KeyStore {
    private static let service = "RegionMirror"

    public static func set(_ data: Data, account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    public static func get(account: String) -> Data? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public static func delete(account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}
