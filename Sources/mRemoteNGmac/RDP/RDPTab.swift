import AppKit
import CFreeRDPBridge

/// One embedded RDP connection and its view.
final class RDPTab: SessionTab, RDPSessionDelegate {
    let sessionView = RDPSessionView()
    override var view: NSView { sessionView }

    private var session: RDPSession?
    /// The server turned down a colour depth below 32 bits, so this tab asks for
    /// 32 bits from now on (GNOME Remote Desktop only accepts 32).
    private var forceTrueColor = false
    private var resizeWork: DispatchWorkItem?

    /// mRemoteNG's "Automatic Resize"; Smart Size keeps the desktop size and scales it.
    private var followsViewSize: Bool { node.automaticResize && node.resolution != .SmartSize }

    override init(node: ConnectionNode, manager: SessionManager) {
        super.init(node: node, manager: manager)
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
    override func updateRemoteSize() {
        guard followsViewSize, let session else { return }
        let size = sessionView.bounds.size
        guard size.width >= 100, size.height >= 100 else { return }
        let scale = sessionView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        session.requestResize(RDPDisplayMetrics(points: size, backingScale: scale))
    }

    override func start() throws {
        let metrics = manager?.initialMetrics(backingScale: sessionView.window?.backingScaleFactor)
            ?? RDPDisplayMetrics(points: CGSize(width: 1280, height: 800), backingScale: 1)
        guard let session = RDPSession(node: node, metrics: metrics,
                                       dynamicResolution: followsViewSize,
                                       forceTrueColor: forceTrueColor) else {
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

    override func disconnect() {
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

    func rdpSession(_ session: RDPSession, didChangeCursor cursor: RemoteCursor) {
        sessionView.remoteCursor = cursor
    }

    func rdpSessionNeedsDisplay(_ session: RDPSession) {
        sessionView.refresh()
    }

    func rdpSessionDidResize(_ session: RDPSession, width: Int, height: Int) {
        sessionView.refresh()
    }

    func rdpSession(_ session: RDPSession, didDisconnectWithError message: String?) {
        // Servers such as GNOME Remote Desktop drop the connection during the
        // capability exchange unless the session is 32-bit: try once more with it.
        if session.disconnectCode == MRDP_ERROR_TRANSPORT_FAILED, !session.everConnected,
           session.colorDepth < 32, !forceTrueColor {
            forceTrueColor = true
            do {
                try reconnect()
                return
            } catch {}
        }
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
}
