import AppKit
import Foundation

struct RemoteEntry: Identifiable, Equatable {
    var id: String { path }
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: UInt64?
    let modified: Date?
}

/// One upload or download, shown in the panel's transfer list.
final class FileTransfer: ObservableObject, Identifiable {
    enum Direction { case upload, download }
    enum State: Equatable {
        case queued, running, finished, cancelled
        case failed(String)
    }

    let id = UUID()
    let name: String
    let direction: Direction
    /// Where it goes: a remote folder for uploads, a local one for downloads.
    let destination: String
    @Published var state: State = .queued
    @Published var total: Int64 = 0
    @Published var done: Int64 = 0

    private let lock = NSLock()
    private var cancelRequested = false

    init(name: String, direction: Direction, destination: String) {
        self.name = name
        self.direction = direction
        self.destination = destination
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelRequested
    }

    func cancel() {
        lock.lock(); cancelRequested = true; lock.unlock()
        if state == .queued { state = .cancelled }
    }

    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    var isActive: Bool { state == .queued || state == .running }
}

/// The remote side of one SSH tab: the folder shown in the file panel, the folder
/// the shell reports, and the transfer queue. Lives on the main queue; SFTP work
/// runs on its own queues.
final class RemoteFiles: ObservableObject {
    enum Connection: Equatable {
        case waiting
        case ready
        case unavailable(String)
    }

    static let showHiddenKey = "remoteFilesShowHidden"

    @Published private(set) var connection: Connection = .waiting
    @Published private(set) var path = ""
    @Published private(set) var entries: [RemoteEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var listError: String?
    @Published var followsTerminal = true {
        didSet { if followsTerminal, let terminalPath { navigate(to: terminalPath) } }
    }
    @Published var showHidden = UserDefaults.standard.bool(forKey: RemoteFiles.showHiddenKey) {
        didSet {
            UserDefaults.standard.set(showHidden, forKey: Self.showHiddenKey)
            refresh()
        }
    }
    /// The shell's folder from OSC 7, when it reports one for this server.
    @Published private(set) var terminalPath: String?
    /// The host an OSC 7 report named when it was not this server (a nested ssh).
    @Published private(set) var terminalElsewhere: String?
    /// True once any OSC 7 report has arrived.
    @Published private(set) var shellReportsFolder = false
    @Published private(set) var transfers: [FileTransfer] = []

    /// Called when a transfer needs the panel on screen.
    var onNeedsPanel: (() -> Void)?

    private var control: SSHControl?
    /// Bumped on every session start and end; late results from an older one are dropped.
    private var generation = 0
    private var remoteHostName: String?
    private var pendingTerminalReport: String?

    private let browseQueue = DispatchQueue(label: "io.github.venomi.dari.sftp.browse")
    private let transferQueue = DispatchQueue(label: "io.github.venomi.dari.sftp.transfer")
    /// Touched only on browseQueue.
    private var browser: SFTPClient?

    // MARK: - Session

    func sessionStarted(_ control: SSHControl) {
        generation += 1
        self.control = control
        connection = .waiting
        remoteHostName = nil
        pendingTerminalReport = nil
        terminalPath = nil
        terminalElsewhere = nil
        shellReportsFolder = false
        entries = []
        path = ""
        listError = nil
        let old = generation
        browseQueue.async { [weak self] in
            self?.browser?.close()
            self?.browser = nil
        }
        waitForMaster(generation: old, attempt: 0)
    }

    func sessionEnded(reason: String) {
        generation += 1
        control = nil
        connection = .unavailable(reason)
        browseQueue.async { [weak self] in
            self?.browser?.close()
            self?.browser = nil
        }
    }

    /// The master appears once the user has signed in, which may take a while.
    private func waitForMaster(generation gen: Int, attempt: Int) {
        guard let control else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ready = control.isReady()
            let hostName = ready ? control.remoteHostName() : nil
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                if ready {
                    self.remoteHostName = hostName
                    self.connection = .ready
                    if let report = self.pendingTerminalReport { self.terminalDirectoryReported(report) }
                    if self.path.isEmpty { self.navigate(to: self.terminalPath ?? ".") }
                } else {
                    let delay = attempt < 20 ? 0.5 : 2
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        self.waitForMaster(generation: gen, attempt: attempt + 1)
                    }
                }
            }
        }
    }

    // MARK: - Shell folder (OSC 7)

    /// `report` is the OSC 7 text, "file://host/path" with the path percent-encoded.
    func terminalDirectoryReported(_ report: String) {
        shellReportsFolder = true
        guard connection == .ready else {
            pendingTerminalReport = report
            return
        }
        pendingTerminalReport = nil
        guard report.hasPrefix("file://") else { return }
        let rest = report.dropFirst("file://".count)
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let host = String(rest[..<slash])
        let rawPath = String(rest[slash...])
        guard !rawPath.isEmpty else { return }
        let path = rawPath.removingPercentEncoding ?? rawPath

        if isThisServer(host) {
            terminalPath = path
            terminalElsewhere = nil
            if followsTerminal { navigate(to: path) }
        } else {
            terminalPath = nil
            terminalElsewhere = host
        }
    }

    private func isThisServer(_ host: String) -> Bool {
        let host = host.lowercased()
        guard !host.isEmpty, host != "localhost", let remote = remoteHostName?.lowercased() else {
            return true
        }
        func short(_ s: String) -> Substring { s.split(separator: ".").first ?? Substring(s) }
        return host == remote || short(host) == short(remote)
    }

    /// Where a file dropped on the terminal goes.
    var terminalDropFolder: String? {
        guard connection == .ready else { return nil }
        if let terminalPath { return terminalPath }
        return path.isEmpty ? nil : path
    }

    // MARK: - Browsing

    func navigate(to target: String) {
        guard connection == .ready else { return }
        let gen = generation
        isLoading = true
        let showHidden = self.showHidden
        onBrowser(gen) { client in
            let resolved = try client.realpath(target)
            let names = try client.list(resolved)
            var entries: [RemoteEntry] = []
            for item in names where showHidden || !item.name.hasPrefix(".") {
                let full = RemotePath.join(resolved, item.name)
                var attrs = item.attributes
                // Listings describe links themselves; follow them to show what they point to.
                if attrs.isSymlink, let target = try? client.stat(full) {
                    attrs.size = target.size
                    attrs.permissions = target.permissions
                }
                entries.append(RemoteEntry(
                    name: item.name, path: full, isDirectory: attrs.isDirectory,
                    isSymlink: item.attributes.isSymlink,
                    size: attrs.isDirectory ? nil : attrs.size, modified: item.attributes.modified))
            }
            entries.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return (resolved, entries)
        } done: { [weak self] (result: Result<(String, [RemoteEntry]), Error>) in
            guard let self else { return }
            self.isLoading = false
            switch result {
            case .success(let (resolved, entries)):
                self.path = resolved
                self.entries = entries
                self.listError = nil
            case .failure(let error):
                self.listError = "\(target): \(error.localizedDescription)"
            }
        }
    }

    func refresh() {
        guard !path.isEmpty else { return }
        navigate(to: path)
    }

    func goUp() {
        guard !path.isEmpty, path != "/" else { return }
        followsTerminal = false
        navigate(to: RemotePath.parent(of: path))
    }

    func open(_ entry: RemoteEntry) {
        guard entry.isDirectory else { return }
        followsTerminal = false
        navigate(to: entry.path)
    }

    func goHome() {
        followsTerminal = false
        navigate(to: ".")
    }

    /// Runs `work` with the browsing connection, opening it if needed.
    private func onBrowser<T>(_ gen: Int, _ work: @escaping (SFTPClient) throws -> T,
                              done: @escaping (Result<T, Error>) -> Void) {
        guard let control else { return }
        browseQueue.async { [weak self] in
            guard let self else { return }
            let result = Result<T, Error> {
                if self.browser == nil { self.browser = try control.openSFTP() }
                do {
                    return try work(self.browser!)
                } catch let error as SFTPError where error.code == nil {
                    // The channel itself failed; open a fresh one next time.
                    self.browser?.close()
                    self.browser = nil
                    throw error
                }
            }
            DispatchQueue.main.async {
                guard self.generation == gen else { return }
                done(result)
            }
        }
    }

    // MARK: - Upload

    /// Uploads files and folders from the Mac into `folder`, asking first about
    /// items that already exist there.
    func upload(_ urls: [URL], to folder: String, from window: NSWindow?) {
        guard connection == .ready, !urls.isEmpty else {
            NSSound.beep()
            return
        }
        let gen = generation
        onBrowser(gen) { client in
            urls.filter { (try? client.statIfExists(RemotePath.join(folder, $0.lastPathComponent))) != nil }
        } done: { [weak self] (result: Result<[URL], Error>) in
            guard let self else { return }
            let existing = (try? result.get()) ?? []
            self.confirmReplace(existing, in: folder, window: window) { replace in
                let chosen = replace ? urls : urls.filter { url in !existing.contains(url) }
                for url in chosen { self.enqueueUpload(url, to: folder) }
            }
        }
    }

    private func confirmReplace(_ existing: [URL], in folder: String, window: NSWindow?,
                                then proceed: @escaping (Bool) -> Void) {
        guard !existing.isEmpty else { return proceed(true) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if existing.count == 1 {
            alert.messageText = String(localized: "“\(existing[0].lastPathComponent)” already exists in \(folder).")
        } else {
            alert.messageText = String(localized: "Items already exist in \(folder): \(existing.count).")
        }
        alert.informativeText = String(localized: "Replacing overwrites them on the server. A folder is merged: files with the same names are overwritten.")
        alert.addButton(withTitle: String(localized: "Replace"))
        alert.addButton(withTitle: String(localized: "Skip Existing"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn: proceed(true)
            case .alertSecondButtonReturn: proceed(false)
            default: break
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) }
        else { handle(alert.runModal()) }
    }

    private func enqueueUpload(_ url: URL, to folder: String) {
        guard let control else { return }
        let transfer = FileTransfer(name: url.lastPathComponent, direction: .upload, destination: folder)
        add(transfer)
        run(transfer, control: control) { client, progress in
            let items = Self.localItems(url, remoteBase: RemotePath.join(folder, url.lastPathComponent))
            progress.setTotal(items.reduce(0) { $0 + $1.size })
            for item in items {
                if transfer.isCancelled { throw SFTPError.cancelled }
                if item.isDirectory {
                    if try client.statIfExists(item.remote)?.isDirectory != true { try client.mkdir(item.remote) }
                } else {
                    try client.upload(item.local, to: item.remote,
                                      progress: progress.add, isCancelled: { transfer.isCancelled })
                }
            }
        } finished: { [weak self] in
            guard let self else { return }
            if folder == self.path { self.refresh() }
        }
    }

    private struct LocalItem {
        let local: URL
        let remote: String
        let isDirectory: Bool
        let size: Int64
    }

    /// A file, or a folder followed by everything in it, parents before children.
    private static func localItems(_ url: URL, remoteBase: String) -> [LocalItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        func item(_ u: URL, _ remote: String) -> LocalItem? {
            let values = try? u.resourceValues(forKeys: Set(keys))
            let resolved = values?.isSymbolicLink == true ? u.resolvingSymlinksInPath() : u
            let v = values?.isSymbolicLink == true ? try? resolved.resourceValues(forKeys: Set(keys)) : values
            let isDir = v?.isDirectory ?? false
            // A linked folder could loop back on itself; its files are skipped.
            if isDir && values?.isSymbolicLink == true { return nil }
            return LocalItem(local: resolved, remote: remote, isDirectory: isDir, size: Int64(v?.fileSize ?? 0))
        }
        guard let top = item(url, remoteBase) else { return [] }
        guard top.isDirectory else { return [top] }
        var items = [top]
        let base = url.standardizedFileURL.path
        if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) {
            for case let child as URL in walker {
                let relative = String(child.standardizedFileURL.path.dropFirst(base.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if let i = item(child, RemotePath.join(remoteBase, relative)) { items.append(i) }
            }
        }
        return items
    }

    // MARK: - Download

    /// Downloads into a local folder, picking a free name if one is taken.
    func download(_ entries: [RemoteEntry], into folder: URL) {
        for entry in entries {
            let target = Self.freeURL(folder.appendingPathComponent(entry.name))
            download(entry, to: target, completion: nil)
        }
    }

    /// Downloads one entry (a folder with its contents) to exactly `target`.
    func download(_ entry: RemoteEntry, to target: URL, completion: ((Error?) -> Void)?) {
        guard let control else {
            completion?(SFTPError(message: String(localized: "Not connected.")))
            return
        }
        let transfer = FileTransfer(name: entry.name, direction: .download,
                                    destination: target.deletingLastPathComponent().path)
        add(transfer)
        run(transfer, control: control) { client, progress in
            var items: [(remote: String, local: URL, isDirectory: Bool, size: UInt64)] = []
            func walk(_ remote: String, _ local: URL, isDirectory: Bool, size: UInt64?) throws {
                if transfer.isCancelled { throw SFTPError.cancelled }
                if isDirectory {
                    items.append((remote, local, true, 0))
                    for child in try client.list(remote) {
                        let a = child.attributes
                        // Linked folders are left out; they could loop back on themselves.
                        if a.isSymlink, let t = try? client.stat(RemotePath.join(remote, child.name)), t.isDirectory {
                            continue
                        }
                        try walk(RemotePath.join(remote, child.name),
                                 local.appendingPathComponent(child.name),
                                 isDirectory: a.isDirectory, size: a.size)
                    }
                } else {
                    let size = size ?? (try? client.stat(remote))?.size ?? 0
                    items.append((remote, local, false, size))
                }
            }
            try walk(entry.path, target, isDirectory: entry.isDirectory, size: entry.size)
            progress.setTotal(items.reduce(0) { $0 + Int64($1.size) })
            for item in items {
                if transfer.isCancelled { throw SFTPError.cancelled }
                if item.isDirectory {
                    try FileManager.default.createDirectory(at: item.local, withIntermediateDirectories: true)
                } else {
                    do {
                        try client.download(item.remote, to: item.local,
                                            progress: progress.add, isCancelled: { transfer.isCancelled })
                    } catch {
                        try? FileManager.default.removeItem(at: item.local)   // no half files
                        throw error
                    }
                }
            }
        } finished: {} completion: { error in
            completion?(error)
        }
    }

    static func freeURL(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let folder = url.deletingLastPathComponent()
        for n in 2... {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }

    // MARK: - Transfer queue

    /// Throttles progress updates to the main queue.
    final class Progress {
        private let transfer: FileTransfer
        private var done: Int64 = 0
        private var lastSent = Date.distantPast

        init(_ transfer: FileTransfer) { self.transfer = transfer }

        func setTotal(_ total: Int64) {
            DispatchQueue.main.async { self.transfer.total = total }
        }

        func add(_ bytes: Int) {
            done += Int64(bytes)
            let now = Date()
            guard now.timeIntervalSince(lastSent) > 0.1 else { return }
            lastSent = now
            flush()
        }

        func flush() {
            let value = done
            DispatchQueue.main.async { self.transfer.done = value }
        }
    }

    private func add(_ transfer: FileTransfer) {
        transfers.append(transfer)
        onNeedsPanel?()
    }

    /// Transfers run one at a time, each on its own SFTP channel.
    private func run(_ transfer: FileTransfer, control: SSHControl,
                     _ work: @escaping (SFTPClient, Progress) throws -> Void,
                     finished: @escaping () -> Void,
                     completion: ((Error?) -> Void)? = nil) {
        transferQueue.async { [weak self] in
            if transfer.isCancelled {
                completion?(SFTPError.cancelled)
                return
            }
            DispatchQueue.main.async { transfer.state = .running }
            let progress = Progress(transfer)
            var failure: Error?
            do {
                let client = try control.openSFTP()
                defer { client.close() }
                try work(client, progress)
            } catch {
                failure = error
            }
            progress.flush()
            completion?(failure)
            DispatchQueue.main.async {
                if let failure {
                    let cancelled = (failure as? SFTPError)?.isCancellation == true || transfer.isCancelled
                    transfer.state = cancelled ? .cancelled : .failed(failure.localizedDescription)
                } else {
                    transfer.state = .finished
                    finished()
                }
                self?.scheduleCleanup(transfer)
            }
        }
    }

    /// Finished and cancelled transfers leave the list after a moment; failures stay.
    private func scheduleCleanup(_ transfer: FileTransfer) {
        guard transfer.state == .finished || transfer.state == .cancelled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.transfers.removeAll { $0 === transfer }
        }
    }

    func dismiss(_ transfer: FileTransfer) {
        transfer.cancel()
        if !transfer.isActive {
            transfers.removeAll { $0 === transfer }
        }
    }
}
