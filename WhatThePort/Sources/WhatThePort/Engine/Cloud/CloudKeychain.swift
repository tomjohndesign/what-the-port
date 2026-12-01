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

    @discardableResult
    static func save(_ value: String, for item: Item) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
        ]
        SecItemDelete(match as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var add = match
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func has(_ item: Item) -> Bool { read(item) != nil }
}
