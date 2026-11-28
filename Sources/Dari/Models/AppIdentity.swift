import Foundation

/// The app's name and identifiers. Dari was first built as "mRemoteNG for macOS";
/// what that version saved is carried over once, on first launch.
enum AppIdentity {
    static let name = "Dari"
    static let bundleID = "io.github.venomi.dari"
    static let supportFolderName = "Dari"
    /// owner/name on GitHub, for the source link and update checks.
    static let githubRepository = "venomi/mRemoteNG-mac"
    static let sourceURL = URL(string: "https://github.com/\(githubRepository)")!

    static let legacyBundleID = "com.mremoteng.mac"
    static let legacySupportFolderName = "mRemoteNG"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
    }

    private static let migratedKey = "migratedFromLegacyName"

    /// Copies settings and the connection list saved under the former name. The old
    /// copies are left in place; the Keychain key is copied when first read.
    static func migrateFromLegacyName() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migratedKey) else { return }

        if let legacy = defaults.persistentDomain(forName: legacyBundleID) {
            for (key, value) in legacy where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }

        let fm = FileManager.default
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let old = support.appendingPathComponent(legacySupportFolderName, isDirectory: true)
            let new = support.appendingPathComponent(supportFolderName, isDirectory: true)
            if fm.fileExists(atPath: old.appendingPathComponent("connections.xml").path),
               !fm.fileExists(atPath: new.path) {
                try? fm.copyItem(at: old, to: new)
            }
        }
        defaults.set(true, forKey: migratedKey)
    }
}
