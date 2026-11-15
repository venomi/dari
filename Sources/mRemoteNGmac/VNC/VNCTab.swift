import AppKit

/// One embedded VNC connection (VNC or Apple Remote Desktop) and its view.
final class VNCTab: SessionTab, VNCSessionDelegate {
    let sessionView = VNCSessionView()
    override var view: RemoteDesktopView { sessionView }

    private var session: VNCSession?
    /// The saved credentials were sent for the current attempt.
    private var sentSavedCredentials = false
    /// The server turned the saved credentials down, so ask instead of resending them.
    private var savedCredentialsRejected = false

    override init(node: ConnectionNode, manager: SessionManager) {
        super.init(node: node, manager: manager)
        sessionView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
    }

    override func start() throws {
        guard let session = VNCSession(node: node) else {
            throw LaunchError.scriptFailed("Could not initialise VNC session")
        }
        session.delegate = self
        sessionView.remoteCursor = .arrow
        sessionView.remoteIsMac = node.protocol_ == .ARD
        if node.redirectClipboard && !node.vncViewOnly { RDPClipboard.shared.register(session) }
        sessionView.session = session
        self.session = session
        sentSavedCredentials = false
        status = .connecting
        guard session.start() else {
            throw LaunchError.scriptFailed("Could not start VNC connection thread")
        }
    }

    override func disconnect() {
        if let session { RDPClipboard.shared.unregister(session) }
        session?.delegate = nil
        session?.disconnect()
        session = nil
        sessionView.session = nil
    }

    // MARK: - VNCSessionDelegate

    func vncSessionDidConnect(_ session: VNCSession, width: Int, height: Int) {
        status = .connected
        savedCredentialsRejected = false
        sessionView.remoteIsMac = session.isAppleServer || node.protocol_ == .ARD
        sessionView.window?.makeFirstResponder(sessionView)
        sessionView.refresh()
    }

    func vncSession(_ session: VNCSession, didChangeCursor cursor: RemoteCursor) {
        sessionView.remoteCursor = cursor
    }

    func vncSessionNeedsDisplay(_ session: VNCSession) {
        sessionView.refresh()
    }

    func vncSessionDidResize(_ session: VNCSession, width: Int, height: Int) {
        sessionView.refresh()
    }

    func vncSession(_ session: VNCSession, didDisconnectWithError message: String?) {
        guard let message else {
            manager?.close(self)   // requested disconnect or cancelled sign-in
            return
        }
        if status == .connecting && sentSavedCredentials { savedCredentialsRejected = true }
        status = .disconnected(message)
    }

    func vncSession(_ session: VNCSession, needsCredentialsWithUsername needsUsername: Bool,
                    completion: @escaping (RDPCredentials?) -> Void) {
        let hasSaved = !node.password.isEmpty && (!needsUsername || !node.username.isEmpty)
        if hasSaved && !savedCredentialsRejected {
            sentSavedCredentials = true
            completion(RDPCredentials(username: node.username, password: node.password, domain: ""))
            return
        }

        manager?.activeTabID = id
        let alert = NSAlert()
        alert.messageText = "Credentials for \(node.hostname)"
        alert.informativeText = needsUsername
            ? "Enter the user name and password of an account on the remote computer."
            : "Enter the VNC password."

        let user = NSTextField(string: node.username)
        let password = NSSecureTextField(string: "")
        user.placeholderString = "Username"
        password.placeholderString = "Password"
        let fields = needsUsername ? [user, password] : [password]
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: needsUsername ? 56 : 24)
        fields.forEach { $0.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = needsUsername && node.username.isEmpty ? user : password

        present(alert) { response in
            guard response == .alertFirstButtonReturn else { return completion(nil) }
            completion(RDPCredentials(username: user.stringValue, password: password.stringValue,
                                      domain: ""))
        }
    }
}
