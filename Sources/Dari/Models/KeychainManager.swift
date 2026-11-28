import Foundation
import Security

enum KeychainManager {
    private static let service = AppIdentity.bundleID
    private static let storeKeyAccount = "connection-store-key"

    enum Lookup {
        case found(String)
        case missing
        /// The item may exist but could not be read (denied, locked keychain, …).
        case unavailable(OSStatus)
    }

    // MARK: - Connection store key

    static func loadStoreKey() -> Lookup {
        let lookup = loadStoreKey(service: service)
        guard case .missing = lookup else { return lookup }
        // Copied over from the app's former name; the old item stays as a fallback.
        let legacy = loadStoreKey(service: AppIdentity.legacyBundleID)
        if case .found(let key) = legacy { _ = addStoreKey(key) }
        return legacy
    }

    private static func loadStoreKey(service: String) -> Lookup {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: storeKeyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
                return .unavailable(errSecDecode)
            }
            return .found(key)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable(status)
        }
    }

    /// Adds the key; never replaces an existing one, since that would orphan the store.
    static func addStoreKey(_ key: String) -> OSStatus {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: storeKeyAccount,
            kSecAttrLabel as String: "Dari connection store key",
            kSecValueData as String: Data(key.utf8)
        ]
        return SecItemAdd(attributes as CFDictionary, nil)
    }
}
