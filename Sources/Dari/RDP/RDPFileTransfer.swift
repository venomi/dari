import AppKit

/// Files the server copied, offered on the Mac pasteboard as one item per
/// top-level entry. The first paste downloads all of them into a temporary
/// folder, with a progress window, and the pasting application copies them
/// from there.
final class RDPRemoteFileOffer {
    private weak var session: RDPSession?
    private let sessionName: String
    private let files: [RDPRemoteFile]
    private let topLevel: [String]
    private let directory: URL
    /// NSPasteboardItem does not keep its data provider alive.
    private var providers: [Provider] = []

    private enum State {
        case idle
        case running
        case done
        /// Items already answered with nothing since the failure. Asking for one
        /// of them again is a new paste, which tries again.
        case failed(answered: Set<Int>)
    }
    private var state = State.idle

    init?(session: RDPSession, files: [RDPRemoteFile]) {
        let topLevel = files.map(\.path).filter { !$0.contains("/") }
        guard !topLevel.isEmpty, let directory = RDPRemoteFileOffer.newDirectory() else { return nil }
        self.session = session
        sessionName = session.displayName
        self.files = files
        self.topLevel = topLevel
        self.directory = directory
    }

    /// Replaces the pasteboard contents with these files. Nothing is downloaded yet.
    func write(to pasteboard: NSPasteboard) -> Bool {
        providers = topLevel.indices.map { Provider(offer: self, index: $0) }
        let items = providers.map { provider -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.fileURL])
            return item
        }
        // Universal Clipboard would read (download) the files right away.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        return pasteboard.writeObjects(items)
    }

    // MARK: - Paste

    private final class Provider: NSObject, NSPasteboardItemDataProvider {
        weak var offer: RDPRemoteFileOffer?
        let index: Int

        init(offer: RDPRemoteFileOffer, index: Int) {
            self.offer = offer
            self.index = index
        }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                        provideDataForType type: NSPasteboard.PasteboardType) {
            guard type == .fileURL, let url = offer?.fileURL(forItem: index) else { return }
            item.setString(url.absoluteString, forType: .fileURL)
        }
    }

    /// Main thread, while an application waits for the pasted file.
    private func fileURL(forItem index: Int) -> URL? {
        switch state {
        case .done:
            break
        case .running:
            // Another request while the download runs: wait for it.
            while case .running = state {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
            guard case .done = state else { return nil }
        case .failed(let answered) where !answered.contains(index):
            state = .failed(answered: answered.union([index]))
            return nil
        case .idle, .failed:
            state = .running
            let ok = download()
            state = ok ? .done : .failed(answered: [index])
            guard ok else { return nil }
        }
        return directory.appendingPathComponent(topLevel[index])
    }

    private func download() -> Bool {
        guard let session else { return false }
        let job = RDPFileDownload(session: session, files: files, directory: directory)
        let panel = RDPFileTransferPanel(sessionName: sessionName, job: job)
        var finished = false
        var succeeded = false
        var panelShown = false
        job.start { ok in
            succeeded = ok
            finished = true
            if panelShown { RDPFileTransferPanel.stopModal() }
        }

        // Short copies finish before the window would only flash.
        let showAt = Date(timeIntervalSinceNow: 0.5)
        while !finished && Date() < showAt {
            RunLoop.current.run(mode: .default, before: min(showAt, Date(timeIntervalSinceNow: 0.05)))
        }
        if !finished {
            panelShown = true
            panel.runModal()
        }

        if !succeeded && !job.isCancelled {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not copy the files from \(sessionName).")
            alert.informativeText = job.failure ?? String(localized: "The remote computer stopped sending them.")
            alert.runModal()
        }
        return succeeded
    }

    // MARK: - Temporary folders

    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("Dari-clipboard", isDirectory: true)
    private static var serial = 0

    /// A new folder per copy. The one before stays: a paste may still be copying
    /// from it.
    private static func newDirectory() -> URL? {
        let fm = FileManager.default
        if serial == 0 { try? fm.removeItem(at: root) }   // left over from an earlier run
        if serial >= 2 {
            try? fm.removeItem(at: root.appendingPathComponent(String(serial - 2)))
        }
        let url = root.appendingPathComponent(String(serial), isDirectory: true)
        serial += 1
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        return url
    }
}

// MARK: - Download

/// Downloads the server's files on a background thread and reports progress.
final class RDPFileDownload {
    struct Progress {
        var totalBytes: UInt64 = 0
        var doneBytes: UInt64 = 0
        var fileCount = 0
        var fileNumber = 0          // 1-based, 0 before the first file
        var currentName = ""
        var started = Date()
    }

    private static let chunkSize = 1024 * 1024

    private let session: RDPSession
    private let files: [RDPRemoteFile]
    private let directory: URL
    private let lock = NSLock()
    private var progressValue = Progress()
    private var cancelled = false
    private var failureValue: String?

    init(session: RDPSession, files: [RDPRemoteFile], directory: URL) {
        self.session = session
        self.files = files
        self.directory = directory
    }

    var progress: Progress { lock.withLock { progressValue } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    /// Why the download failed, when it was not cancelled.
    var failure: String? { lock.withLock { failureValue } }

    func cancel() {
        lock.withLock { cancelled = true }
        session.cancelRemoteFileRead()
    }

    /// `completion` runs on the main queue.
    func start(completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = self.run()
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private func fail(_ message: String) -> Bool {
        lock.withLock { failureValue = message }
        return false
    }

    private func run() -> Bool {
        // Sizes first, for the total.
        var sizes: [UInt64] = []
        for file in files where !file.isDirectory {
            if isCancelled { return false }
            guard let size = file.size ?? session.remoteFileSize(file.index) else {
                return fail(String(localized: "The size of “\(file.path)” could not be read."))
            }
            sizes.append(size)
        }
        lock.withLock {
            progressValue.totalBytes = sizes.reduce(0, +)
            progressValue.fileCount = sizes.count
            progressValue.started = Date()
        }

        let ok = copyFiles(sizes: sizes)
        if !ok {
            // Nothing half-copied is left to paste.
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] {
                try? fm.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        return ok
    }

    private func copyFiles(sizes: [UInt64]) -> Bool {
        let fm = FileManager.default
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkSize, alignment: 1)
        defer { buffer.deallocate() }

        var sizeIterator = sizes.makeIterator()
        var folders: [(URL, Date)] = []
        for file in files {
            let url = directory.appendingPathComponent(file.path)
            if file.isDirectory {
                do {
                    try fm.createDirectory(at: url, withIntermediateDirectories: true)
                } catch {
                    return fail(String(localized: "The folder “\(file.path)” could not be created."))
                }
                if let modified = file.modified { folders.append((url, modified)) }
                continue
            }

            let size = sizeIterator.next() ?? 0
            lock.withLock {
                progressValue.fileNumber += 1
                progressValue.currentName = url.lastPathComponent
            }
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                guard fm.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }

                var offset: UInt64 = 0
                while offset < size {
                    if isCancelled { return false }
                    let want = Int(min(UInt64(Self.chunkSize), size - offset))
                    guard let n = session.readRemoteFile(
                        file.index, offset: offset,
                        into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<want])), n > 0 else {
                        if isCancelled { return false }
                        return fail("“\(file.path)” stopped downloading. The connection may have been lost, or the file was changed on the remote computer.")
                    }
                    try handle.write(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                    offset += UInt64(n)
                    lock.withLock { progressValue.doneBytes += UInt64(n) }
                }
            } catch {
                return fail("“\(file.path)” could not be saved on this Mac: \(error.localizedDescription)")
            }
            if let modified = file.modified {
                try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
        }
        // Folder dates last: adding files changes them.
        for (url, modified) in folders.reversed() {
            try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return true
    }
}

// MARK: - Progress window

/// Modal progress window with a Cancel button.
final class RDPFileTransferPanel: NSObject {
    private let job: RDPFileDownload
    private let window: NSPanel
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let cancelButton = FirstClickButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private var timer: Timer?

    private static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
    private static let remaining: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.maximumUnitCount = 1
        f.allowedUnits = [.hour, .minute, .second]
        return f
    }()

    init(sessionName: String, job: RDPFileDownload) {
        self.job = job
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 120),
                         styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.title = String(localized: "Copying from \(sessionName)")
        // The paste usually happens in another app, so stay visible above it.
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false

        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        detailLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detailLabel.textColor = .secondaryLabelColor
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.style = .bar
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"

        let buttons = NSStackView(views: [NSView(), cancelButton])
        let stack = NSStackView(views: [titleLabel, bar, detailLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [titleLabel, bar, detailLabel, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 440),
        ])
        window.contentView = content
    }

    /// Shows the window and returns once `stopModal()` is called.
    func runModal() {
        refresh()
        window.center()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NSApp.runModal(for: window)
        timer.invalidate()
        window.orderOut(nil)
    }

    /// Ends `runModal()`. Called from a main-queue block, which does not wake the
    /// modal loop by itself, so an event is posted too.
    static func stopModal() {
        NSApp.stopModal()
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: 0, context: nil,
                                          subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: true)
        }
    }

    @objc private func cancel() {
        cancelButton.isEnabled = false
        titleLabel.stringValue = String(localized: "Cancelling…")
        job.cancel()
    }

    private func refresh() {
        guard !job.isCancelled else { return }
        let p = job.progress
        if p.fileNumber == 0 {
            titleLabel.stringValue = String(localized: "Preparing to copy…")
        } else if p.fileCount == 1 {
            titleLabel.stringValue = "Copying “\(p.currentName)”"
        } else {
            titleLabel.stringValue = "Copying \(p.fileNumber) of \(p.fileCount): “\(p.currentName)”"
        }

        bar.doubleValue = p.totalBytes > 0 ? Double(p.doneBytes) / Double(p.totalBytes) : 0
        var parts = ["\(Self.bytes.string(fromByteCount: Int64(p.doneBytes))) of \(Self.bytes.string(fromByteCount: Int64(p.totalBytes)))"]
        let elapsed = Date().timeIntervalSince(p.started)
        if elapsed >= 1, p.doneBytes > 0 {
            let speed = Double(p.doneBytes) / elapsed
            parts.append("\(Self.bytes.string(fromByteCount: Int64(speed)))/s")
            let left = Double(p.totalBytes - min(p.doneBytes, p.totalBytes)) / speed
            if let text = Self.remaining.string(from: max(1, left.rounded())) {
                parts.append("About \(text) remaining")
            }
        }
        detailLabel.stringValue = parts.joined(separator: " · ")
    }

    /// Works on the first click even while another application is active.
    private final class FirstClickButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}
