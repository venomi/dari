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

    /// Remote desktop size in points for a new session.
    fileprivate var desktopSize: CGSize {
        // Even widths keep some servers' codecs happy.
        let width = max(640, (Int(sessionAreaSize.width) / 2) * 2)
        let height = max(480, Int(sessionAreaSize.height))
        return CGSize(width: width, height: height)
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

    var title: String { node.name.isEmpty ? node.hostname : node.name }

    fileprivate init(node: ConnectionNode, manager: RDPSessionManager) {
        self.node = node
        self.manager = manager
        sessionView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
    }

    fileprivate func start() throws {
        let size = manager?.desktopSize ?? CGSize(width: 1280, height: 800)
        guard let session = RDPSession(node: node, width: Int(size.width), height: Int(size.height)) else {
            throw LaunchError.scriptFailed("Could not initialise FreeRDP session")
        }
        session.delegate = self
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
