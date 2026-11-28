import AppKit
import Foundation

/// A published GitHub release of Dari.
struct ReleaseInfo: Equatable {
    /// "1.2.0", from a tag such as "v1.2.0".
    let version: String
    let notes: String
    let pageURL: URL
    /// The macOS zip attached to the release, when there is one.
    let downloadURL: URL?
}

/// Looks for a newer release on GitHub. Only the version is compared; nothing is
/// downloaded or installed without the user, and the request carries no data
/// beyond the app's version in the User-Agent that GitHub requires.
enum UpdateChecker {
    static let automaticKey = "checkForUpdatesAutomatically"
    private static let lastCheckKey = "lastUpdateCheck"
    private static let skippedVersionKey = "skippedUpdateVersion"
    private static let interval: TimeInterval = 24 * 60 * 60

    private static var checking = false

    /// GitHub's latest release: published, not a draft or pre-release.
    /// DARI_UPDATE_URL points it elsewhere, for testing.
    static var latestReleaseURL: URL {
        if let override = ProcessInfo.processInfo.environment["DARI_UPDATE_URL"],
           let url = URL(string: override) { return url }
        return URL(string: "https://api.github.com/repos/\(AppIdentity.githubRepository)/releases/latest")!
    }

    static var checksAutomatically: Bool {
        UserDefaults.standard.object(forKey: automaticKey) as? Bool ?? true
    }

    // MARK: - Entry points

    /// At launch: at most once a day, and quiet unless there is something new.
    static func checkInBackgroundIfDue() {
        guard checksAutomatically, AppIdentity.version != "dev" else { return }
        let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) >= interval else { return }
        // Let the window come up first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { check(userInitiated: false) }
    }

    /// Dari ▸ Check for Updates…: always answers, including "up to date".
    static func checkNow() {
        check(userInitiated: true)
    }

    private static func check(userInitiated: Bool) {
        guard !checking else { return }
        checking = true
        fetchLatest { result in
            DispatchQueue.main.async {
                checking = false
                UserDefaults.standard.set(Date(), forKey: lastCheckKey)
                switch result {
                case .success(let release):
                    let current = AppIdentity.version
                    if isVersion(release.version, newerThan: current) {
                        let skipped = UserDefaults.standard.string(forKey: skippedVersionKey)
                        if userInitiated || skipped != release.version {
                            presentUpdate(release, current: current)
                        }
                    } else if userInitiated {
                        presentUpToDate(current)
                    }
                case .failure(let error):
                    if userInitiated { presentFailure(error) }
                }
            }
        }
    }

    // MARK: - GitHub

    enum CheckError: LocalizedError {
        case noReleases
        case rateLimited
        case server(Int)
        case unreadable

        var errorDescription: String? {
            switch self {
            case .noReleases: return String(localized: "No release of Dari has been published yet.")
            case .rateLimited: return String(localized: "GitHub is limiting requests right now. Try again later.")
            case .server(let code): return String(localized: "GitHub answered with HTTP status \(code).")
            case .unreadable: return String(localized: "GitHub's answer could not be read.")
            }
        }
    }

    static func fetchLatest(completion: @escaping (Result<ReleaseInfo, Error>) -> Void) {
        var request = URLRequest(url: latestReleaseURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Dari/\(AppIdentity.version)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { return completion(.failure(error)) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200: break
            case 404: return completion(.failure(CheckError.noReleases))
            case 403, 429: return completion(.failure(CheckError.rateLimited))
            default: return completion(.failure(CheckError.server(status)))
            }
            guard let data, let release = parseRelease(data) else {
                return completion(.failure(CheckError.unreadable))
            }
            completion(.success(release))
        }.resume()
    }

    static func parseRelease(_ data: Data) -> ReleaseInfo? {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        struct Release: Decodable {
            let tag_name: String
            let html_url: URL
            let body: String?
            let draft: Bool?
            let prerelease: Bool?
            let assets: [Asset]?
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              release.draft != true, release.prerelease != true else { return nil }
        let version = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        guard !version.isEmpty else { return nil }
        let zip = release.assets?.first { $0.name.lowercased().hasSuffix("-macos.zip") }
            ?? release.assets?.first { $0.name.lowercased().hasSuffix(".zip") }
        return ReleaseInfo(version: version, notes: release.body ?? "",
                           pageURL: release.html_url, downloadURL: zip?.browser_download_url)
    }

    /// Compares dotted versions numerically ("1.10.0" > "1.9.2"); a missing part
    /// counts as 0, and anything after "-" or "+" is ignored.
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let core = v.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                .split(whereSeparator: { $0 == "-" || $0 == "+" }).first ?? ""
            return core.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Alerts

    private static func presentUpdate(_ release: ReleaseInfo, current: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Dari \(release.version) is available")
        var info = String(localized: "You have version \(current).")
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            info += "\n\n" + (notes.count > 700 ? String(notes.prefix(700)) + "…" : notes)
        }
        alert.informativeText = info
        alert.addButton(withTitle: String(localized: "Download"))
        alert.addButton(withTitle: String(localized: "Later"))
        alert.addButton(withTitle: String(localized: "Skip This Version"))
        switch run(alert) {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(release.downloadURL ?? release.pageURL)
            // The zip goes to Downloads; the page says how to replace the app.
            if release.downloadURL != nil { NSWorkspace.shared.open(release.pageURL) }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: skippedVersionKey)
        default:
            break
        }
    }

    private static func presentUpToDate(_ current: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Dari is up to date")
        alert.informativeText = String(localized: "Version \(current) is the latest release.")
        run(alert)
    }

    private static func presentFailure(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Could not check for updates")
        alert.informativeText = error.localizedDescription
        run(alert)
    }

    @discardableResult
    private static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
}
