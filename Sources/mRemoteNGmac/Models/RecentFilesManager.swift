import Foundation
import SwiftUI

struct RecentFileEntry: Identifiable, Codable {
    let id: UUID
    let path: String
    let displayName: String
    let lastOpened: Date

    var url: URL { URL(fileURLWithPath: path) }
    var exists: Bool { FileManager.default.fileExists(atPath: path) }
    var directoryPath: String { URL(fileURLWithPath: path).deletingLastPathComponent().path }
}

final class RecentFilesManager: ObservableObject {
    static let shared = RecentFilesManager()

    @Published private(set) var files: [RecentFileEntry] = []

    private let key = "recentConnectionFiles"
    private let maxCount = 10

    private init() {
        load()
    }

    func add(url: URL) {
        var updated = files.filter { $0.path != url.path }
        let entry = RecentFileEntry(
            id: UUID(),
            path: url.path,
            displayName: url.lastPathComponent,
            lastOpened: Date()
        )
        updated.insert(entry, at: 0)
        files = Array(updated.prefix(maxCount))
        save()
    }

    func remove(id: UUID) {
        files.removeAll { $0.id == id }
        save()
    }

    func clear() {
        files = []
        save()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([RecentFileEntry].self, from: data) else { return }
        files = decoded.filter { $0.exists }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(files) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
