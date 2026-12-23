import Foundation
import Security

/// The access token tailnet clients must send. Made on the phone, kept in its Keychain.
enum Token {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "phone-llm",
        kSecAttrAccount as String: "access-token"]

    /// The saved token, made on first use; nil if the Keychain refuses, so nothing can match it.
    static func current() -> String? {
        var query = item
        query[kSecReturnData as String] = true
        var data: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &data)
        if status == errSecSuccess, let data = data as? Data { return String(data: data, encoding: .utf8) }
        return status == errSecItemNotFound ? replace() : nil
    }

    /// Makes and saves a new token; the old one stops working at once.
    @discardableResult
    static func replace() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        SecItemDelete(item as CFDictionary)
        var new = item
        new[kSecValueData as String] = Data(token.utf8)
        new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(new as CFDictionary, nil) == errSecSuccess ? token : nil
    }
}
