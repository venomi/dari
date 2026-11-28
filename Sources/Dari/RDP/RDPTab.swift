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
    /// Dropped files waiting for the server to accept them before they are pasted.
    private var pendingDrop: (serial: UInt32, point: (UInt16, UInt16), timeout: DispatchWorkItem)?

    /// mRemoteNG's "Automatic Resize"; Smart Size keeps the desktop size and scales it.
    private var followsViewSize: Bool { node.automaticResize && node.resolution != .SmartSize }

    override init(node: ConnectionNode, manager: SessionManager) {
        super.init(node: node, manager: manager)
        sessionView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
        sessionView.onGeometryChange = { [weak self] in self?.scheduleRemoteResize() }
        sessionView.onDropFiles = { [weak self] urls, point in self?.dropFiles(urls, at: point) }
    }

    // MARK: - File drop

    /// RDP has no drag and drop, so dropped files are put on this session's
    /// clipboard and pasted where they were dropped: once the server has the
    /// offer, the drop point is clicked (focusing that window) and Ctrl+V sent.
    private func dropFiles(_ urls: [URL], at point: (UInt16, UInt16)) {
        debugLog("drop: \(urls.count) item(s) at \(point.0),\(point.1), connected=\(session?.isConnected == true), clipboard=\(node.redirectClipboard)")
        guard let session, session.isConnected else { return }
        guard node.redirectClipboard else {
            showDropError(String(localized: "Turn on Clipboard redirection in this connection's settings and reconnect to drop files on the session."))
            return
        }
        let serial = session.offerFiles(urls)
        debugLog("drop: offered as clipboard list #\(serial)")
        guard serial != 0 else {
            showDropError(String(localized: "The session's clipboard is not ready yet. Try again in a moment."))
            return
        }
        pendingDrop?.timeout.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.pendingDrop?.serial == serial else { return }
            self.pendingDrop = nil
            self.showDropError(String(localized: "The remote computer did not take the files."))
        }
        pendingDrop = (serial, point, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
    }

    private func clipboardOfferAnswered(serial: UInt32, accepted: Bool) {
        debugLog("clipboard list #\(serial) answered, accepted=\(accepted), waiting for #\(pendingDrop?.serial ?? 0)")
        guard let drop = pendingDrop, serial >= drop.serial else { return }
        drop.timeout.cancel()
        pendingDrop = nil
        guard accepted else {
            showDropError(String(localized: "The remote computer did not take the files."))
            return
        }
        pasteDroppedFiles(at: drop.point)
    }

    private func pasteDroppedFiles(at point: (UInt16, UInt16)) {
        guard let session else { return }
        let (x, y) = point
        session.mouseMove(x: x, y: y)
        session.mouseButton(MRDP_MOUSE_LEFT, down: true, x: x, y: y)
        session.mouseButton(MRDP_MOUSE_LEFT, down: false, x: x, y: y)
        // Give the clicked window a moment to take the keyboard focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak session] in
            guard let session, self?.session === session else { return }
            session.scancode(Scancode.control, down: true)
            session.scancode(Scancode.v, down: true)
            session.scancode(Scancode.v, down: false)
            session.scancode(Scancode.control, down: false)
            self?.debugLog("drop: clicked \(x),\(y) and sent Ctrl+V")
        }
    }

    /// Diagnostics on stderr when the app runs with DARI_DEBUG=1.
    private func debugLog(_ message: String) {
        guard ProcessInfo.processInfo.environment["DARI_DEBUG"] == "1" else { return }
        FileHandle.standardError.write(Data("[Dari] \(message)\n".utf8))
    }

    private enum Scancode {
        static let control: UInt32 = 0x1D
        static let v: UInt32 = 0x2F
    }

    private func showDropError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Could not drop the files on \(title)")
        alert.informativeText = message
        present(alert) { _ in }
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
            throw LaunchError.scriptFailed(String(localized: "Could not initialise FreeRDP session"))
        }
        session.delegate = self
        session.onLocalClipboardAnswered = { [weak self] serial, accepted in
            self?.clipboardOfferAnswered(serial: serial, accepted: accepted)
        }
        sessionView.remoteCursor = .arrow
        sessionView.remoteOS = node.rdpRemoteOS
        if node.redirectClipboard { RDPClipboard.shared.register(session) }
        sessionView.session = session
        self.session = session
        status = .connecting
        guard session.start() else {
            throw LaunchError.scriptFailed(String(localized: "Could not start RDP connection thread"))
        }
    }

    override func disconnect() {
        resizeWork?.cancel()
        pendingDrop?.timeout.cancel()
        pendingDrop = nil
        session?.onLocalClipboardAnswered = nil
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
            ? String(localized: "The certificate for \(info.host) has changed")
            : String(localized: "Verify the certificate for \(info.host)")
        alert.informativeText = String(localized: "The remote computer's identity could not be verified.")
            + "\n\n" + String(localized: "Common name: \(info.commonName)")
            + "\n" + String(localized: "Subject: \(info.subject)")
            + "\n" + String(localized: "Issuer: \(info.issuer)")
            + "\n" + String(localized: "Fingerprint: \(info.fingerprint)")
        alert.addButton(withTitle: String(localized: "Always Trust"))
        alert.addButton(withTitle: String(localized: "Connect Once"))
        alert.addButton(withTitle: String(localized: "Cancel"))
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
        alert.messageText = gateway ? String(localized: "RD Gateway credentials") : String(localized: "Credentials for \(node.hostname)")
        alert.informativeText = String(localized: "Enter the credentials to sign in.")

        let user = NSTextField(string: current.username)
        let password = NSSecureTextField(string: current.password)
        let domain = NSTextField(string: current.domain)
        user.placeholderString = String(localized: "Username")
        password.placeholderString = String(localized: "Password")
        domain.placeholderString = String(localized: "Domain (optional)")
        let stack = NSStackView(views: [user, password, domain])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 90)
        [user, password, domain].forEach { $0.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "Connect"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = current.username.isEmpty ? user : password

        present(alert) { response in
            guard response == .alertFirstButtonReturn else { return completion(nil) }
            completion(RDPCredentials(username: user.stringValue,
                                      password: password.stringValue,
                                      domain: domain.stringValue))
        }
    }
}
