import Foundation
import CryptoKit
import Security

/// Authenticated encryption for the secret-chat archive. Peer identity is bound
/// to the ciphertext so swapping two session records fails authentication.
enum SoftgramSecretVaultCipher {
    static func seal(_ plaintext: Data, key: SymmetricKey, peerId: Int64) -> Data? {
        return try? AES.GCM.seal(plaintext, using: key, authenticating: Data("softgram.secret.v1:\(peerId)".utf8)).combined
    }

    static func open(_ ciphertext: Data, key: SymmetricKey, peerId: Int64) -> Data? {
        guard let box = try? AES.GCM.SealedBox(combined: ciphertext) else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: Data("softgram.secret.v1:\(peerId)".utf8))
    }
}

/// A separate device-bound key per Telegram account. Never replace an existing key:
/// inaccessible or malformed keys fail closed. Only the main app uses this vault.
enum SoftgramSecretVaultKeychain {
    static func key(accountId: Int64, create: Bool) -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.softgram.shadow.secret.v1",
            kSecAttrAccount as String: String(accountId)
        ]
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, data.count == 32 else { return nil }
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, create else { return nil }
        var bytes = Data(count: 32)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { return nil }
        var insertion = query
        insertion[kSecValueData as String] = bytes
        insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(insertion as CFDictionary, nil)
        if added == errSecDuplicateItem { return key(accountId: accountId, create: false) }
        guard added == errSecSuccess else { return nil }
        return SymmetricKey(data: bytes)
    }
}
