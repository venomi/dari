import AppKit
import SwiftUI

/// Open RDP sessions shown as tabs in the detail pane. `activeTabID == nil`
/// means the connection info tab is showing.
final class RDPSessionManager: ObservableObject {
    static let shared = RDPSessionManager()

    @Published private(set) var tabs: [RDPTab] = []
    @Published var activeTabID: String?

    /// Size of the session area, recorded by the detail pane so new sessions
    /// can request a remote desktop that fits it.
    var sessionAreaSize = CGSize(width: 1280, height: 800)

    var activeTab: RDPTab? { tabs.first { $0.id == activeTabID } }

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
        let tab = RDPTab(node: node, manager: self)
        try tab.start()
        tabs.append(tab)
        activeTabID = tab.id
    }

    func close(_ tab: RDPTab) {
        tab.disconnect()
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        if activeTabID == tab.id {
            // Prefer the tab to the left, like most tabbed apps; fall back to info.
            activeTabID = tabs.isEmpty ? nil : tabs[max(0, index - 1)].id
        }
    }

    func tab(for node: ConnectionNode) -> RDPTab? {
        tabs.first { $0.node.id == node.id }
    }

    /// Remote desktop metrics for a new session, sized to the session area.
    fileprivate func initialMetrics(backingScale: CGFloat?) -> RDPDisplayMetrics {
        let scale = backingScale ?? NSScreen.main?.backingScaleFactor ?? 1
        return RDPDisplayMetrics(points: sessionAreaSize, backingScale: scale)
    }
}

/// One embedded RDP connection and its view.
final class RDPTab: ObservableObject, Identifiable, RDPSessionDelegate {
    enum Status: Equatable {
        case connecting
        case connected
        case disconnected(String)
    }

    let id = UUID().uuidString
    let node: ConnectionNode
    let sessionView = RDPSessionView()
    @Published private(set) var status: Status = .connecting

    private weak var manager: RDPSessionManager?
    private var session: RDPSession?
    private var resizeWork: DispatchWorkItem?

    /// mRemoteNG's "Automatic Resize"; Smart Size keeps the desktop size and scales it.
    private var followsViewSize: Bool { node.automaticResize && node.resolution != .SmartSize }

    var title: String { node.name.isEmpty ? node.hostname : node.name }

    fileprivate init(node: ConnectionNode, manager: RDPSessionManager) {
        self.node = node
        self.manager = manager
        sessionView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
        sessionView.onGeometryChange = { [weak self] in self?.scheduleRemoteResize() }
    }

    /// Debounced so a live window resize sends one layout, not dozens.
    private func scheduleRemoteResize() {
        guard followsViewSize, session != nil else { return }
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateRemoteSize() }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Requests a remote desktop that matches the session view right now.
    func updateRemoteSize() {
        guard followsViewSize, let session else { return }
        let size = sessionView.bounds.size
        guard size.width >= 100, size.height >= 100 else { return }
        let scale = sessionView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        session.requestResize(RDPDisplayMetrics(points: size, backingScale: scale))
    }

    fileprivate func start() throws {
        let metrics = manager?.initialMetrics(backingScale: sessionView.window?.backingScaleFactor)
            ?? RDPDisplayMetrics(points: CGSize(width: 1280, height: 800), backingScale: 1)
        guard let session = RDPSession(node: node, metrics: metrics,
                                       dynamicResolution: followsViewSize) else {
            throw LaunchError.scriptFailed("Could not initialise FreeRDP session")
        }
        session.delegate = self
        sessionView.remoteCursor = .arrow
        if node.redirectClipboard { RDPClipboard.shared.register(session) }
        sessionView.session = session
        self.session = session
        status = .connecting
        guard session.start() else {
            throw LaunchError.scriptFailed("Could not start RDP connection thread")
        }
    }

    func reconnect() throws {
        disconnect()
        try start()
    }

    fileprivate func disconnect() {
        resizeWork?.cancel()
        if let session { RDPClipboard.shared.unregister(session) }
        session?.delegate = nil
        session?.disconnect()
        session = nil
        sessionView.session = nil
    }

    // MARK: - RDPSessionDelegate

    func rdpSessionDidConnect(_ session: RDPSession, width: Int, height: Int) {
        status = .connected
        sessionView.window?.makeFirstResponder(sessionView)
        sessionView.refresh()
        // The view may have changed size while connecting.
        updateRemoteSize()
    }

    func rdpSession(_ session: RDPSession, didChangeCursor cursor: RDPCursor) {
        sessionView.remoteCursor = cursor
    }

    func rdpSessionNeedsDisplay(_ session: RDPSession) {
        sessionView.refresh()
    }

    func rdpSessionDidResize(_ session: RDPSession, width: Int, height: Int) {
        sessionView.refresh()
    }

    func rdpSession(_ session: RDPSession, didDisconnectWithError message: String?) {
        guard let message else {
            manager?.close(self)   // remote logoff / normal disconnect
            return
        }
        status = .disconnected(message)
    }

    func rdpSession(_ session: RDPSession, verifyCertificate info: RDPCertificateInfo,
                    completion: @escaping (RDPCertificateDecision) -> Void) {
        manager?.activeTabID = id
        let alert = NSAlert()
        alert.alertStyle = info.changed ? .critical : .warning
        alert.messageText = info.changed
            ? "The certificate for \(info.host) has changed"
            : "Verify the certificate for \(info.host)"
        alert.informativeText = """
            The remote computer's identity could not be verified.

            Common name: \(info.commonName)
            Subject: \(info.subject)
            Issuer: \(info.issuer)
            Fingerprint: \(info.fingerprint)
            """
        alert.addButton(withTitle: "Always Trust")
        alert.addButton(withTitle: "Connect Once")
        alert.addButton(withTitle: "Cancel")
        present(alert) { response in
            switch response {
            case .alertFirstButtonReturn: completion(.acceptPermanently)
            case .alertSecondButtonReturn: completion(.acceptOnce)
            default: completion(.reject)
            }
        }
    }

    func rdpSession(_ session: RDPSession, needsCredentialsForGateway gateway: Bool,
                    current: RDPCredentials, completion: @escaping (RDPCredentials?) -> Void) {
        manager?.activeTabID = id
        let alert = NSAlert()
        alert.messageText = gateway ? "RD Gateway credentials" : "Credentials for \(node.hostname)"
        alert.informativeText = "Enter the credentials to sign in."

        let user = NSTextField(string: current.username)
        let password = NSSecureTextField(string: current.password)
        let domain = NSTextField(string: current.domain)
        user.placeholderString = "Username"
        password.placeholderString = "Password"
        domain.placeholderString = "Domain (optional)"
        let stack = NSStackView(views: [user, password, domain])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 90)
        [user, password, domain].forEach { $0.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = current.username.isEmpty ? user : password

        present(alert) { response in
            guard response == .alertFirstButtonReturn else { return completion(nil) }
            completion(RDPCredentials(username: user.stringValue,
                                      password: password.stringValue,
                                      domain: domain.stringValue))
        }
    }

    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = sessionView.window ?? NSApp.mainWindow ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }
}
