import AppKit

/// A session whose clipboard is kept in sync with the Mac pasteboard.
protocol ClipboardSession: AnyObject {
    /// Called on the main queue when the server's clipboard changes.
    var onRemoteClipboard: ((RDPClipboardContent) -> Void)? { get set }
    /// Replaces what this session offers the server's clipboard.
    func setLocalClipboard(text: String?, bmp: Data?)
    func setLocalFiles(_ urls: [URL])
}

/// Keeps the Mac pasteboard and every clipboard-enabled session in sync.
///
/// macOS has no pasteboard change notification, so the change count is polled
/// while at least one session is registered. Copying in one session also reaches
/// the other sessions through the Mac pasteboard (text and images only; files
/// copied on the server stay with that session until they are pasted).
final class RDPClipboard {
    static let shared = RDPClipboard()

    private enum LocalContent {
        case none
        case text(String)
        case bmp(Data)
        case files([URL])
    }

    private let pasteboard = NSPasteboard.general
    private let registered = NSHashTable<AnyObject>.weakObjects()
    private var sessions: [ClipboardSession] { registered.allObjects.compactMap { $0 as? ClipboardSession } }
    private var lastChangeCount: Int
    /// Change count of the pasteboard while it holds server files we offered.
    /// Reading those items would download them, so they are never read back.
    private var serverFilesChangeCount: Int?
    /// The server files on the pasteboard; their items only hold it weakly.
    private var remoteFileOffer: RDPRemoteFileOffer?
    /// Bumped on every server clipboard change, so a slow file list is dropped.
    private var remoteChangeSerial = 0
    private var timer: Timer?

    private init() {
        lastChangeCount = pasteboard.changeCount
    }

    func register(_ session: ClipboardSession) {
        registered.add(session)
        session.onRemoteClipboard = { [weak self, weak session] content in
            guard let self, let session else { return }
            self.remoteClipboardChanged(content, from: session)
        }
        // Offer what is already on the Mac pasteboard once the channel is up.
        offer(readPasteboard(), to: session)
        startPolling()
    }

    func unregister(_ session: ClipboardSession) {
        session.onRemoteClipboard = nil
        registered.remove(session)
        if sessions.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    // MARK: - Mac → remote

    private func startPolling() {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func poll() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        let content = readPasteboard()
        for session in sessions {
            offer(content, to: session)
        }
    }

    private func offer(_ content: LocalContent, to session: ClipboardSession) {
        switch content {
        case .none: session.setLocalClipboard(text: nil, bmp: nil)
        case .text(let text): session.setLocalClipboard(text: text, bmp: nil)
        case .bmp(let bmp): session.setLocalClipboard(text: nil, bmp: bmp)
        case .files(let urls): session.setLocalFiles(urls)
        }
    }

    /// Files first (Finder also puts their names on as text), then text, then an
    /// image as a .bmp file.
    private func readPasteboard() -> LocalContent {
        if pasteboard.changeCount == serverFilesChangeCount { return .none }
        serverFilesChangeCount = nil
        remoteFileOffer = nil

        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] {
            // Finder puts file reference URLs (file:///.file/id=...) on the pasteboard.
            let paths = urls.compactMap { ($0 as NSURL).filePathURL }
            if !paths.isEmpty { return .files(paths) }
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return .text(text)
        }
        guard NSImage.canInit(with: pasteboard),
              let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let bmp = rep.representation(using: .bmp, properties: [:]) else {
            return .none
        }
        return .bmp(bmp)
    }

    // MARK: - Remote → Mac

    private func remoteClipboardChanged(_ content: RDPClipboardContent, from source: ClipboardSession) {
        remoteChangeSerial += 1
        var forward: LocalContent = .none
        switch content {
        case .text(let value):
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
            forward = .text(value)
        case .bmp(let data):
            guard let image = NSImage(data: data) else { return }
            pasteboard.clearContents()
            pasteboard.writeObjects([image])
            forward = .bmp(data)
        case .files:
            if let source = source as? RDPSession { fetchRemoteFiles(from: source) }
            return
        }
        // Our own write must not bounce back to the session it came from.
        lastChangeCount = pasteboard.changeCount
        for session in sessions where session !== source {
            offer(forward, to: session)
        }
    }

    /// Lists the server's files off the main thread (a server round trip), then
    /// offers them on the pasteboard. They download, with progress, when pasted.
    private func fetchRemoteFiles(from source: RDPSession) {
        let serial = remoteChangeSerial
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak source] in
            let files = source?.remoteFiles()
            DispatchQueue.main.async {
                guard let self, let source, let files, serial == self.remoteChangeSerial,
                      let offer = RDPRemoteFileOffer(session: source, files: files),
                      offer.write(to: self.pasteboard) else { return }
                self.remoteFileOffer = offer
                self.serverFilesChangeCount = self.pasteboard.changeCount
                self.lastChangeCount = self.pasteboard.changeCount
                // Other sessions get nothing: these files stay with this one.
                for session in self.sessions where session !== source {
                    self.offer(.none, to: session)
                }
            }
        }
    }
}
