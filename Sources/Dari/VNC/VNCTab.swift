import AppKit

/// One embedded VNC connection (VNC or Apple Remote Desktop) and its view.
final class VNCTab: SessionTab, VNCSessionDelegate {
    let sessionView = VNCSessionView()
    override var view: NSView { sessionView }

    private var session: VNCSession?
    /// The saved credentials were sent for the current attempt.
    private var sentSavedCredentials = false
    /// The server turned the saved credentials down, so ask instead of resending them.
    private var savedCredentialsRejected = false
    private var resizeWork: DispatchWorkItem?
    /// Whether this connection's pointer scale has been worked out yet.
    private var cursorScaleDecided = false

    /// mRemoteNG's "Automatic Resize": the remote desktop follows the tab size
    /// on servers that allow it. Others, and Smart Size, scale the desktop instead.
    private var followsViewSize: Bool {
        node.automaticResize && node.resolution != .SmartSize && !node.vncViewOnly
    }

    override init(node: ConnectionNode, manager: SessionManager) {
        super.init(node: node, manager: manager)
        sessionView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
        sessionView.onGeometryChange = { [weak self] in self?.scheduleRemoteResize() }
    }

    /// Debounced so a live window resize sends one size, not dozens.
    private func scheduleRemoteResize() {
        guard followsViewSize, session != nil else { return }
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateRemoteSize() }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Asks for a desktop the size of the tab, in points: VNC has no way to tell
    /// the server about Retina scaling, so a pixel-sized desktop would have tiny text.
    override func updateRemoteSize() {
        guard followsViewSize, let session else { return }
        let size = sessionView.bounds.size
        guard size.width >= 100, size.height >= 100 else { return }
        session.requestDesktopSize(width: min(Int(size.width), 8192), height: min(Int(size.height), 8192))
    }

    override func start() throws {
        guard let session = VNCSession(node: node) else {
            throw LaunchError.scriptFailed(String(localized: "Could not initialise VNC session"))
        }
        session.delegate = self
        sessionView.remoteCursor = .arrow
        sessionView.cursorScale = 1
        cursorScaleDecided = false
        sessionView.remoteIsMac = node.protocol_ == .ARD
        if node.redirectClipboard && !node.vncViewOnly { RDPClipboard.shared.register(session) }
        sessionView.session = session
        self.session = session
        sentSavedCredentials = false
        status = .connecting
        // Sent once the server shows it can resize (in its first update).
        updateRemoteSize()
        guard session.start() else {
            throw LaunchError.scriptFailed(String(localized: "Could not start VNC connection thread"))
        }
    }

    override func disconnect() {
        resizeWork?.cancel()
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
        // macOS Screen Sharing sends the desktop in points but pointers at the
        // remote display's scale. The first pointer, normally the arrow (14x20
        // points), shows which: 28x40 pixels on a Retina display.
        if !cursorScaleDecided, case .image(let image, _) = cursor {
            cursorScaleDecided = true
            sessionView.cursorScale = session.isAppleServer && image.height >= 32 ? 2 : 1
        }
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
        alert.messageText = String(localized: "Credentials for \(node.hostname)")
        alert.informativeText = needsUsername
            ? String(localized: "Enter the user name and password of an account on the remote computer.")
            : String(localized: "Enter the VNC password.")

        let user = NSTextField(string: node.username)
        let password = NSSecureTextField(string: "")
        user.placeholderString = String(localized: "Username")
        password.placeholderString = String(localized: "Password")
        let fields = needsUsername ? [user, password] : [password]
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: needsUsername ? 56 : 24)
        fields.forEach { $0.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "Connect"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = needsUsername && node.username.isEmpty ? user : password

        present(alert) { response in
            guard response == .alertFirstButtonReturn else { return completion(nil) }
            completion(RDPCredentials(username: user.stringValue, password: password.stringValue,
                                      domain: ""))
        }
    }
}
