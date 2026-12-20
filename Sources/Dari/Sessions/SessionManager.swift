import AppKit
import SwiftUI

/// Open RDP, VNC, SSH and Android sessions shown as tabs in the detail pane. `activeTabID == nil`
/// means the connection info tab is showing.
final class SessionManager: ObservableObject {
    static let shared = SessionManager()

    @Published private(set) var tabs: [SessionTab] = []
    @Published var activeTabID: String?

    /// Size of the session area, recorded by the detail pane so new sessions
    /// can request a remote desktop that fits it.
    var sessionAreaSize = CGSize(width: 1280, height: 800)

    var activeTab: SessionTab? { tabs.first { $0.id == activeTabID } }

    private var highDPI = RDPDisplayMetrics.highDPIEnabled
    private var defaultsObserver: NSObjectProtocol?

    private init() {
        // Toggling Retina resolution resizes open sessions that can follow it.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let value = RDPDisplayMetrics.highDPIEnabled
            guard value != self.highDPI else { return }
            self.highDPI = value
            self.tabs.forEach { $0.updateRemoteSize() }
        }
    }

    func connect(_ node: ConnectionNode) throws {
        if let existing = tabs.first(where: { $0.node.id == node.id }) {
            activeTabID = existing.id
            if case .disconnected = existing.status { try existing.reconnect() }
            return
        }
        let tab: SessionTab
        switch node.protocol_ {
        case .VNC, .ARD: tab = VNCTab(node: node, manager: self)
        case .SSH1, .SSH2: tab = SSHTab(node: node, manager: self)
        case .Android: tab = AndroidTab(node: node, manager: self)
        default: tab = RDPTab(node: node, manager: self)
        }
        try tab.start()
        tabs.append(tab)
        activeTabID = tab.id
    }

    func close(_ tab: SessionTab) {
        tab.disconnect()
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        if activeTabID == tab.id {
            // Prefer the tab to the left, like most tabbed apps; fall back to info.
            activeTabID = tabs.isEmpty ? nil : tabs[max(0, index - 1)].id
        }
    }

    func tab(for node: ConnectionNode) -> SessionTab? {
        tabs.first { $0.node.id == node.id }
    }

    /// Remote desktop metrics for a new session, sized to the session area.
    func initialMetrics(backingScale: CGFloat?) -> RDPDisplayMetrics {
        let scale = backingScale ?? NSScreen.main?.backingScaleFactor ?? 1
        return RDPDisplayMetrics(points: sessionAreaSize, backingScale: scale)
    }
}

/// One embedded connection and its view. Subclasses own the protocol session.
class SessionTab: ObservableObject, Identifiable {
    enum Status: Equatable {
        case connecting
        case connected
        case disconnected(String)
    }

    let id = UUID().uuidString
    let node: ConnectionNode
    @Published var status: Status = .connecting
    private(set) weak var manager: SessionManager?

    var title: String { node.name.isEmpty ? node.hostname : node.name }

    /// Where the session connects to, for the connecting and disconnected notices.
    var target: String { node.hostname.isEmpty ? title : node.hostname }

    /// The long-lived view that draws the session; it survives tab switches.
    var view: NSView { fatalError("SessionTab subclasses provide the view") }

    /// Where the connecting and disconnected notices sit over the view. A terminal
    /// keeps them clear of its last lines, which usually say why it ended.
    var noticeAlignment: Alignment { .center }

    init(node: ConnectionNode, manager: SessionManager) {
        self.node = node
        self.manager = manager
    }

    func start() throws {}
    func disconnect() {}

    func reconnect() throws {
        disconnect()
        try start()
    }

    /// Re-requests a remote desktop that matches the view, where the protocol can.
    func updateRemoteSize() {}

    func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = view.window ?? NSApp.mainWindow ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }
}
