import Foundation
import Security

/// Provider keys and the Claude Code token, kept in the login Keychain so they
/// never sit in UserDefaults or on disk in plain text.
enum CloudKeychain {
    enum Item: String {
        case boat, vercel
        /// From `claude setup-token`. Sent to the cloud computer only for the
        /// length of a hand-over and deleted there when the work comes back.
        case claude
    }

    private static let service = "dev.whattheport.cloud"

    static func read(_ item: Item) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        let value = String(decoding: data, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    /// Saves atomically using SecItemUpdate when an item already exists, never
    /// deleting an existing credential before the replacement succeeds.
    @discardableResult
    static func save(_ value: String, for item: Item) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
        ]
        if trimmed.isEmpty {
            let status = SecItemDelete(match as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var add = match
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Checks whether an item exists without decrypting its secret into memory.
    static func has(_ item: Item) -> Bool { savedAt(item) != nil }

    /// When an item was last saved, or nil when there isn't one, without
    /// decrypting its secret into memory.
    static func savedAt(_ item: Item) -> Date? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as? [String: Any])?[kSecAttrModificationDate as String] as? Date ?? .distantPast
    }
}
