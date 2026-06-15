#if os(iOS)
import Foundation

/// Thin wrapper around the iOS Keychain for storing/retrieving raw blobs.
///
/// Uses `kSecClassGenericPassword` with a fixed service identifier and the
/// caller-supplied `account` key as the lookup handle. All access is
/// `kSecAttrAccessibleAfterFirstUnlock` so the data is available in
/// background (for APNs wakeups and Live Activity updates).
enum KeychainStore {

    /// The fixed service identifier for all Control Tower keychain entries.
    private static let service = "com.scaliaven.control-tower"

    /// Writes `data` under `account` (or replaces it if present).
    static func set(_ data: Data, account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            return SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
        }
        return status
    }

    /// Reads the blob stored under `account`, or `nil` if absent.
    static func get(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    /// Deletes the entry for `account` (idempotent).
    static func delete(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemDelete(query as CFDictionary)
    }
}
#endif
