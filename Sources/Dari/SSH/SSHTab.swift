import AppKit
import SwiftUI
import SwiftTerm

/// One SSH connection: the system's OpenSSH client running in an embedded terminal.
/// ssh itself handles host keys (~/.ssh/known_hosts), keys, the agent and ~/.ssh/config.
final class SSHTab: SessionTab, LocalProcessTerminalViewDelegate {
    static let sshPath = "/usr/bin/ssh"

    let terminalView = SSHTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
    let files = RemoteFiles()
    private lazy var container = SSHContainerView(
        terminal: terminalView,
        panel: NSHostingView(rootView: RemoteFilesPanel(files: files)))
    override var view: NSView { container }

    /// The shared connection the file panel uses; replaced on every start.
    private var control: SSHControl?
    private var quitObserver: NSObjectProtocol?
    override var noticeAlignment: Alignment { .bottom }

    /// The saved password goes to the first password prompt only; a second prompt
    /// means it was refused, and the user types instead.
    private var passwordSent = false
    /// The end of the output so far, to spot ssh's password prompt.
    private var outputTail = ""
    private var hasRun = false

    override init(node: ConnectionNode, manager: SessionManager) {
        super.init(node: node, manager: manager)
        terminalView.processDelegate = self
        terminalView.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.manager?.close(self)
        }
        terminalView.onOutput = { [weak self] bytes in self?.watchForPasswordPrompt(bytes) }
        terminalView.dropFolder = { [weak self] in self?.files.terminalDropFolder }
        terminalView.onFilesDropped = { [weak self] urls in
            guard let self, let folder = self.files.terminalDropFolder else { return }
            self.files.upload(urls, to: folder, from: self.terminalView.window)
        }
        files.onNeedsPanel = { [weak self] in self?.container.showPanel() }
        // Masters run in the background; don't leave them behind when the app quits.
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.control?.exit() }
    }

    deinit {
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        if let control { DispatchQueue.global().async { control.exit() } }
    }

    override func start() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.sshPath) else {
            throw LaunchError.appNotInstalled("ssh (\(Self.sshPath))")
        }
        passwordSent = false
        outputTail = ""
        if hasRun { terminalView.feed(text: "\r\n") }
        hasRun = true
        endControl(reason: String(localized: "Connecting…"))
        let control = SSHControl(node: node)
        self.control = control
        files.sessionStarted(control)
        terminalView.startProcess(
            executable: Self.sshPath,
            args: Self.arguments(for: node, extra: control.masterOptions),
            environment: Self.environment(),
            execName: "ssh"
        )
        // ssh reports its own progress and prompts in the terminal.
        status = .connected
        terminalView.window?.makeFirstResponder(terminalView)
    }

    override func disconnect() {
        if terminalView.process.running { terminalView.terminate() }
        endControl(reason: String(localized: "Not connected."))
    }

    private func endControl(reason: String) {
        guard let control else { return }
        self.control = nil
        files.sessionEnded(reason: reason)
        DispatchQueue.global(qos: .utility).async { control.exit() }
    }

    // MARK: - Command line

    /// `extra` comes after the user's SSH Options, so theirs win where both set
    /// something: ssh keeps the first value it sees.
    static func arguments(for node: ConnectionNode, extra: [String] = []) -> [String] {
        var args = splitOptions(node.sshOptions) + extra
        if node.port > 0 && node.port != 22 { args += ["-p", String(node.port)] }
        if !node.username.isEmpty { args += ["-l", node.username] }
        // "--" keeps a hostname that starts with "-" (say, from an imported file)
        // from being read as an option.
        args += ["--", node.hostname]
        return args
    }

    private static func environment() -> [String] {
        var env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        let inherited = ProcessInfo.processInfo.environment
        // The agent socket lets ssh use keys loaded with ssh-add or the Keychain.
        for name in ["SSH_AUTH_SOCK", "PATH", "TMPDIR"] {
            if let value = inherited[name] { env.append("\(name)=\(value)") }
        }
        return env
    }

    /// Splits the SSH Options field like a shell would: spaces separate words,
    /// quotes group them, a backslash escapes the next character.
    static func splitOptions(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character? = nil
        var escaped = false
        for ch in text {
            if escaped {
                current.append(ch); escaped = false; inWord = true
            } else if ch == "\\" && quote != "'" {
                escaped = true; inWord = true
            } else if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
            } else if ch == "'" || ch == "\"" {
                quote = ch; inWord = true
            } else if ch.isWhitespace {
                if inWord { words.append(current); current = ""; inWord = false }
            } else {
                current.append(ch); inWord = true
            }
        }
        if inWord { words.append(current) }
        return words
    }

    // MARK: - Saved password

    private func watchForPasswordPrompt(_ bytes: ArraySlice<UInt8>) {
        guard !passwordSent, !node.password.isEmpty else { return }
        outputTail = String((outputTail + String(decoding: bytes, as: UTF8.self)).suffix(512))
        let lastLine = outputTail
            .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .last.map(String.init) ?? ""
        guard Self.isPasswordPrompt(lastLine, hostname: node.hostname) else { return }
        passwordSent = true
        outputTail = ""
        terminalView.send(txt: node.password + "\r")
    }

    /// OpenSSH asks "user@host's password: ", or "(user@host) Password: " for
    /// keyboard-interactive sign-in. Requiring "@host" keeps the password away
    /// from prompts on the server, such as sudo's.
    static func isPasswordPrompt(_ line: String, hostname: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces).lowercased()
        let host = hostname.trimmingCharacters(in: .whitespaces).lowercased()
        guard !host.isEmpty, text.hasSuffix("password:") else { return false }
        return text.contains("@\(host)'s password:") || text.contains("@\(host)) password:")
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        // SwiftTerm passes the raw wait status.
        guard let waitStatus = exitCode else {
            endControl(reason: String(localized: "Not connected."))
            status = .disconnected(String(localized: "The connection ended."))
            return
        }
        let signal = waitStatus & 0x7f
        let code = (waitStatus >> 8) & 0xff
        endControl(reason: String(localized: "Not connected."))
        if signal != 0 {
            status = .disconnected(String(localized: "ssh was stopped (signal \(signal))."))
        } else if code == 255 {
            // ssh's own failures: refused, timed out, sign-in failed, connection lost.
            status = .disconnected(String(localized: "The connection failed or was lost. ssh's message is above."))
        } else {
            manager?.close(self)   // logout or exit; the status is the remote shell's
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory else { return }
        DispatchQueue.main.async { self.files.terminalDirectoryReported(directory) }
    }
}

/// SwiftTerm's local-process terminal, with the session tab conventions of the
/// RDP and VNC views: it takes the keyboard when shown and ⌘W closes the tab.
final class SSHTerminalView: LocalProcessTerminalView {
    var onCloseRequest: (() -> Void)?
    var onOutput: ((ArraySlice<UInt8>) -> Void)?
    /// Files dropped on the terminal are uploaded to this folder, when there is one.
    var dropFolder: (() -> String?)?
    var onFilesDropped: (([URL]) -> Void)?
    private var defaultsObserver: NSObjectProtocol?
    private var dropBanner: NSView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = TerminalSettings.font()
        // Settings and the text size commands change the font of open tabs too;
        // the new grid size reaches ssh as a window size change.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let wanted = TerminalSettings.font()
            if wanted.fontName != self.font.fontName || wanted.pointSize != self.font.pointSize {
                self.font = wanted
            }
        }
        nativeBackgroundColor = NSColor(white: 0.08, alpha: 1)
        nativeForegroundColor = NSColor(white: 0.9, alpha: 1)
        // Like Terminal.app: ⌥ types special characters instead of acting as Meta.
        optionAsMetaKey = false
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { DispatchQueue.main.async { window.makeFirstResponder(self) } }
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        super.dataReceived(slice: slice)
        onOutput?(slice)
    }

    // MARK: Dropping files to upload

    private func droppedURLs(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let folder = dropFolder?(), !droppedURLs(sender).isEmpty else { return [] }
        showDropBanner(String(localized: "Upload to \(folder)"))
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropBanner == nil ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { hideDropBanner() }
    override func draggingEnded(_ sender: NSDraggingInfo) { hideDropBanner() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hideDropBanner()
        let urls = droppedURLs(sender)
        guard !urls.isEmpty, dropFolder?() != nil else { return false }
        onFilesDropped?(urls)
        return true
    }

    private func showDropBanner(_ text: String) {
        hideDropBanner()
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingHead
        let banner = NSView()
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        banner.layer?.cornerRadius = 8
        label.translatesAutoresizingMaskIntoConstraints = false
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(label)
        addSubview(banner)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: banner.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -8),
            banner.centerXAnchor.constraint(equalTo: centerXAnchor),
            banner.centerYAnchor.constraint(equalTo: centerYAnchor),
            banner.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
        wantsLayer = true
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.borderWidth = 3
        dropBanner = banner
    }

    private func hideDropBanner() {
        dropBanner?.removeFromSuperview()
        dropBanner = nil
        layer?.borderWidth = 0
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
                onCloseRequest?()
                return true
            }
            // ⌘= without Shift, as in Terminal; the Session menu has ⌘+.
            if flags == .command, event.charactersIgnoringModifiers == "=" {
                TerminalSettings.changeSize(by: 1)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The terminal with the remote file panel beside it.
final class SSHContainerView: NSSplitView, NSSplitViewDelegate {
    static let panelVisibleKey = "sshFilesPanelVisible"
    static var panelVisible: Bool {
        UserDefaults.standard.object(forKey: panelVisibleKey) as? Bool ?? true
    }

    private let terminal: NSView
    private let panel: NSView
    private var panelWidth: CGFloat = 300
    private var placedDivider = false
    private var defaultsObserver: NSObjectProtocol?

    init(terminal: NSView, panel: NSView) {
        self.terminal = terminal
        self.panel = panel
        super.init(frame: CGRect(x: 0, y: 0, width: 1100, height: 500))
        isVertical = true
        dividerStyle = .thin
        delegate = self
        addArrangedSubview(terminal)
        addArrangedSubview(panel)
        // Window resizes go to the terminal; the panel keeps its width.
        setHoldingPriority(.defaultLow, forSubviewAt: 0)
        setHoldingPriority(.defaultHigh, forSubviewAt: 1)
        panel.isHidden = !Self.panelVisible
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applyVisibility() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    func showPanel() {
        UserDefaults.standard.set(true, forKey: Self.panelVisibleKey)
        applyVisibility()
    }

    private func applyVisibility() {
        let visible = Self.panelVisible
        guard panel.isHidden == visible else { return }
        panel.isHidden = !visible
        adjustSubviews()
        if visible { placeDivider() }
    }

    private func placeDivider() {
        guard bounds.width > 0 else { return }
        setPosition(bounds.width - panelWidth - dividerThickness, ofDividerAt: 0)
    }

    override func layout() {
        super.layout()
        if !placedDivider && bounds.width > 0 && !panel.isHidden {
            placedDivider = true
            placeDivider()
        }
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        if !panel.isHidden && panel.frame.width >= 200 { panelWidth = panel.frame.width }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(proposed, 300)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(proposed, splitView.bounds.width - 200)
    }
}
