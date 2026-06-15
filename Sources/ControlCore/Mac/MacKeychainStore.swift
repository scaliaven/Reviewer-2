#if os(macOS)
import Foundation

/// Thin wrapper around the macOS Keychain for storing/retrieving raw blobs.
///
/// Uses `kSecClassGenericPassword` with a fixed service identifier and the
/// caller-supplied `account` key as the lookup handle. All access is
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
public enum MacKeychainStore {
    private static let service = "com.scaliaven.control-tower"

    @discardableResult
    public static func set(_ data: Data, account: String) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        query[kSecUseDataProtectionKeychain as String] = true

        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            return SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
        }
        return status
    }

    public static func get(account: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        query[kSecUseDataProtectionKeychain as String] = true

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    @discardableResult
    public static func delete(account: String) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        query[kSecUseDataProtectionKeychain as String] = true
        return SecItemDelete(query as CFDictionary)
    }
}
#endif
