import Foundation
import Security

enum ConnectionStoreError: Error, LocalizedError {
    case keyUnavailable(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .keyUnavailable(let detail):
            return String(localized: "The encryption key for the saved connections could not be read from the Keychain (\(detail)).")
        case .unreadable(let detail):
            return String(localized: "The saved connections file could not be read (\(detail)).")
        }
    }
}

/// The app's own connection list: an mRemoteNG-format XML file in Application
/// Support, fully encrypted with a random key that lives in the Keychain.
enum ConnectionStore {
    private static var cachedKey: String?

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(AppIdentity.supportFolderName, isDirectory: true)
            .appendingPathComponent("connections.xml")
    }

    static var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// Returns an empty list when nothing has been saved yet.
    static func load() throws -> [ConnectionNode] {
        guard exists else { return [] }
        let key = try storeKey(createIfMissing: false)
        do {
            return try MRNGParser.parse(url: fileURL, password: key).nodes
        } catch {
            throw ConnectionStoreError.unreadable(error.localizedDescription)
        }
    }

    static func save(_ nodes: [ConnectionNode]) throws {
        // A missing key next to an existing file means the file belongs to a key
        // we no longer have; load() reports that, and callers stop saving.
        let key = try storeKey(createIfMissing: !exists)
        let data = try MRNGSerializer.serialize(
            nodes: nodes,
            params: MRNGEncryptionParams(),
            password: key
        )
        let url = fileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func storeKey(createIfMissing: Bool) throws -> String {
        if let cachedKey { return cachedKey }
        switch KeychainManager.loadStoreKey() {
        case .found(let key):
            cachedKey = key
            return key
        case .unavailable(let status):
            throw ConnectionStoreError.keyUnavailable(describe(status))
        case .missing:
            guard createIfMissing else {
                throw ConnectionStoreError.keyUnavailable(String(localized: "no key in the Keychain"))
            }
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw ConnectionStoreError.keyUnavailable(String(localized: "could not generate a key"))
            }
            let key = Data(bytes).base64EncodedString()
            let status = KeychainManager.addStoreKey(key)
            guard status == errSecSuccess else {
                throw ConnectionStoreError.keyUnavailable(describe(status))
            }
            cachedKey = key
            return key
        }
    }

    private static func describe(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}
