import AppKit

/// One mirrored Android phone: its screen, with the phone's buttons below it.
final class AndroidTab: SessionTab, AndroidSessionDelegate {
    let sessionView = AndroidSessionView()
    private lazy var container = AndroidContainerView(sessionView: sessionView) { [weak self] action in
        self?.perform(action)
    }
    override var view: NSView { container }

    private var session: AndroidSession?
    private var screenOff = false

    override var title: String {
        if !node.name.isEmpty { return node.name }
        return node.hostname.isEmpty ? String(localized: "Android") : node.hostname
    }

    override init(node: ConnectionNode, manager: SessionManager) {
        super.init(node: node, manager: manager)
        sessionView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
    }

    override func start() throws {
        let session = AndroidSession(node: node)
        session.delegate = self
        sessionView.session = session
        self.session = session
        screenOff = session.settings.screenOff
        container.setControlsEnabled(false, screenOff: screenOff)
        status = .connecting
        session.start()
    }

    override func disconnect() {
        if let session { RDPClipboard.shared.unregister(session) }
        session?.delegate = nil
        session?.disconnect()
        session = nil
        sessionView.session = nil
        container.setControlsEnabled(false, screenOff: false)
    }

    private func perform(_ action: AndroidContainerView.Action) {
        guard let session else { return }
        switch action {
        case .back:
            session.backOrScreenOn(.down)
            session.backOrScreenOn(.up)
        case .home: session.pressKey(AndroidInput.Keycode.home)
        case .recents: session.pressKey(AndroidInput.Keycode.appSwitch)
        case .volumeDown: session.pressKey(AndroidInput.Keycode.volumeDown)
        case .volumeUp: session.pressKey(AndroidInput.Keycode.volumeUp)
        case .rotate: session.rotate()
        case .notifications: session.expandNotificationPanel()
        case .screen:
            screenOff.toggle()
            session.setDisplayPower(!screenOff)
            container.setControlsEnabled(true, screenOff: screenOff)
        case .power: session.pressKey(AndroidInput.Keycode.power)
        }
        sessionView.window?.makeFirstResponder(sessionView)
    }

    // MARK: - AndroidSessionDelegate

    func androidSession(_ session: AndroidSession, didConnectTo deviceName: String) {
        status = .connected
        if session.settings.clipboard { RDPClipboard.shared.register(session) }
        container.setControlsEnabled(session.canControl, screenOff: screenOff)
        sessionView.window?.makeFirstResponder(sessionView)
        sessionView.refresh()
    }

    func androidSessionNeedsDisplay(_ session: AndroidSession) {
        sessionView.refresh()
    }

    func androidSession(_ session: AndroidSession, didDisconnectWithError message: String?) {
        RDPClipboard.shared.unregister(session)
        container.setControlsEnabled(false, screenOff: false)
        guard let message else {
            manager?.close(self)
            return
        }
        status = .disconnected(message)
    }
}

/// The session view with a bar of the phone's buttons along the bottom.
final class AndroidContainerView: NSView {
    enum Action: CaseIterable {
        case back, home, recents, volumeDown, volumeUp, rotate, notifications, screen, power
    }

    private let sessionView: AndroidSessionView
    private let bar = NSStackView()
    private var buttons: [Action: NSButton] = [:]
    private let onAction: (Action) -> Void
    private static let barHeight: CGFloat = 34

    init(sessionView: AndroidSessionView, onAction: @escaping (Action) -> Void) {
        self.sessionView = sessionView
        self.onAction = onAction
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        sessionView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sessionView)

        bar.orientation = .horizontal
        bar.spacing = 4
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        bar.translatesAutoresizingMaskIntoConstraints = false
        let groups: [[Action]] = [[.back, .home, .recents], [.volumeDown, .volumeUp], [.rotate, .notifications, .screen, .power]]
        for (index, group) in groups.enumerated() {
            if index > 0 {
                let gap = NSView()
                gap.translatesAutoresizingMaskIntoConstraints = false
                gap.widthAnchor.constraint(equalToConstant: 14).isActive = true
                bar.addArrangedSubview(gap)
            }
            for action in group {
                let button = makeButton(action)
                buttons[action] = button
                bar.addArrangedSubview(button)
            }
        }
        addSubview(bar)

        NSLayoutConstraint.activate([
            sessionView.leadingAnchor.constraint(equalTo: leadingAnchor),
            sessionView.trailingAnchor.constraint(equalTo: trailingAnchor),
            sessionView.topAnchor.constraint(equalTo: topAnchor),
            sessionView.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
        ])
        setControlsEnabled(false, screenOff: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func makeButton(_ action: Action) -> NSButton {
        let (symbol, tip) = Self.appearance(action, screenOff: false)
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(),
                              target: self, action: #selector(buttonPressed(_:)))
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.contentTintColor = .white
        button.refusesFirstResponder = true   // the keyboard stays with the phone
        button.toolTip = tip
        button.imageScaling = .scaleProportionallyDown
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 34).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        button.tag = Action.allCases.firstIndex(of: action) ?? 0
        return button
    }

    private static func appearance(_ action: Action, screenOff: Bool) -> (String, String) {
        switch action {
        case .back: return ("chevron.backward", String(localized: "Back (right click, Esc)"))
        case .home: return ("circle", String(localized: "Home (middle click)"))
        case .recents: return ("square.on.square", String(localized: "Recent Apps"))
        case .volumeDown: return ("speaker.wave.1", String(localized: "Volume Down"))
        case .volumeUp: return ("speaker.wave.2", String(localized: "Volume Up"))
        case .rotate: return ("rotate.right", String(localized: "Rotate"))
        case .notifications: return ("bell", String(localized: "Notifications"))
        case .screen:
            return screenOff
                ? ("iphone.slash", String(localized: "Turn the Phone's Screen On"))
                : ("iphone", String(localized: "Turn the Phone's Screen Off (mirroring continues)"))
        case .power: return ("power", String(localized: "Power"))
        }
    }

    func setControlsEnabled(_ enabled: Bool, screenOff: Bool) {
        for (action, button) in buttons {
            button.isEnabled = enabled
            button.alphaValue = enabled ? 1 : 0.35
            if action == .screen {
                let (symbol, tip) = Self.appearance(.screen, screenOff: screenOff)
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
                button.toolTip = tip
            }
        }
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        guard Action.allCases.indices.contains(sender.tag) else { return }
        onAction(Action.allCases[sender.tag])
    }
}
