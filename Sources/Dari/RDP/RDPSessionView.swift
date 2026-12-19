import AppKit
import CFreeRDPBridge

/// Draws an RDPSession's frame buffer and forwards mouse/keyboard input to it.
final class RDPSessionView: RemoteDesktopView {
    var session: RDPSession? {
        didSet { refresh() }
    }
    /// Decides what the Han/Eng keys and ⌘C send (see RDPRemoteOS).
    var remoteOS: RDPRemoteOS = .Windows
    /// Files from Finder were dropped on the session at a remote desktop point.
    var onDropFiles: (([URL], (UInt16, UInt16)) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    private var wheelRemainder = CGPoint.zero

    // What the remote computer has been told is held down. macOS keeps the
    // release from this view when something else takes over mid-press: Mission
    // Control (often bound to ⌃↑ or a mouse button), ⌘Tab, a hot key. A Ctrl the
    // remote still holds turns the wheel into zoom, a held middle button into
    // auto-scroll, so stale presses are released (see releaseStalePresses).
    private var heldModifiers: [UInt16: NSEvent.ModifierFlags] = [:]   // Mac key code → flag
    private var heldButtons: Set<UInt32> = []                            // mrdp_mouse_button
    private var lastPoint: (UInt16, UInt16) = (0, 0)
    private var focusObservers: [NSObjectProtocol] = []

    // Command acts as Ctrl for shortcuts (⌘C → Ctrl+C; Ctrl+Insert for Linux) and as
    // the Windows key when tapped alone. Right ⌘ tapped alone sends the Korean
    // Han/Eng key instead.
    private var commandDown = false
    private var commandUsedForShortcut = false
    private var commandKeyCode: UInt16 = 0
    private var injectedControl = false
    private var lastCapsLockHangul = Date.distantPast

    // Shortcuts that stay with macOS while the session has focus.
    private static let reservedCommandKeys: Set<String> = ["q", "h", "m", "`"]

    private enum MacKey {
        static let leftCommand: UInt16 = 0x37
        static let rightCommand: UInt16 = 0x36
        static let capsLock: UInt16 = 0x39
        static let hangul: UInt16 = 0x68   // Han/Eng on Apple Korean keyboards
        static let c: UInt16 = 0x08
        static let modifierFlags: [UInt16: NSEvent.ModifierFlags] = [
            0x38: .shift, 0x3C: .shift,       // left / right shift
            0x3B: .control, 0x3E: .control,   // left / right control
            0x3A: .option, 0x3D: .option,     // left / right option
            0x3F: .function,
        ]
    }

    private enum Scancode {
        static let leftControl: UInt32 = 0x1D
        static let leftShift: UInt32 = 0x2A
        static let space: UInt32 = 0x39
        static let insert: UInt32 = 0x152        // extended 0x52
        static let leftWindows: UInt32 = 0x15B   // extended 0x5B
    }

    override func makeFrameImage() -> CGImage? { session?.makeImage() }

    // MARK: - Mouse

    private func button(_ event: NSEvent, _ button: mrdp_mouse_button, down: Bool) {
        guard let (x, y) = remotePoint(event) else { return }
        lastPoint = (x, y)
        if down {
            releaseStalePresses(event)
            heldButtons.insert(button.rawValue)
        } else {
            heldButtons.remove(button.rawValue)
        }
        session?.mouseButton(button, down: down, x: x, y: y)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        button(event, MRDP_MOUSE_LEFT, down: true)
    }
    override func mouseUp(with event: NSEvent) { button(event, MRDP_MOUSE_LEFT, down: false) }
    override func rightMouseDown(with event: NSEvent) { button(event, MRDP_MOUSE_RIGHT, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(event, MRDP_MOUSE_RIGHT, down: false) }
    override func otherMouseDown(with event: NSEvent) {
        if let b = Self.otherButton(event) { button(event, b, down: true) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if let b = Self.otherButton(event) { button(event, b, down: false) }
    }

    /// The wheel button, and the side buttons as Windows' back and forward. Other
    /// buttons are left alone: they used to arrive as the middle button.
    static func otherButton(_ event: NSEvent) -> mrdp_mouse_button? {
        switch event.buttonNumber {
        case 2: return MRDP_MOUSE_MIDDLE
        case 3: return MRDP_MOUSE_BACK
        case 4: return MRDP_MOUSE_FORWARD
        default: return nil
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let (x, y) = remotePoint(event) else { return }
        lastPoint = (x, y)
        releaseStalePresses(event)
        session?.mouseMove(x: x, y: y)
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = remotePoint(event) else { return }
        lastPoint = (x, y)
        releaseStalePresses(event)
        // One wheel notch is 120 units in Windows; trackpads report fine-grained points.
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 4 : 120
        wheelRemainder.y += event.scrollingDeltaY * factor
        wheelRemainder.x -= event.scrollingDeltaX * factor   // Windows: positive = right

        func flush(_ value: inout CGFloat, horizontal: Bool) {
            while abs(value) >= 1 {
                let chunk = Int32(max(-255, min(255, value.rounded(.towardZero))))
                session?.mouseWheel(horizontal: horizontal, delta: chunk, x: x, y: y)
                value -= CGFloat(chunk)
            }
        }
        flush(&wheelRemainder.y, horizontal: false)
        flush(&wheelRemainder.x, horizontal: true)
    }

    // MARK: - File drop

    private static let fileURLsOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    private func droppedFiles(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: Self.fileURLsOnly) as? [URL]
        return (urls ?? []).compactMap { ($0 as NSURL).filePathURL }
    }

    private func dropOperation(_ info: NSDraggingInfo) -> NSDragOperation {
        guard onDropFiles != nil, session?.isConnected == true,
              !droppedFiles(info).isEmpty else { return [] }
        return .copy
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropOperation(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = droppedFiles(sender)
        guard !urls.isEmpty, let onDropFiles,
              let point = remotePoint(inWindow: sender.draggingLocation) else { return false }
        window?.makeFirstResponder(self)
        onDropFiles(urls, point)
        return true
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        releaseStaleModifiers(event.modifierFlags)
        if commandDown {
            sendCommandShortcut(event)
            return
        }
        // The Korean keyboard's Han/Eng key; for Windows the bridge maps it.
        if event.keyCode == MacKey.hangul && remoteOS == .Linux {
            if !event.isARepeat { sendHangul() }
            return
        }
        session?.key(macKeyCode: event.keyCode, down: true, isRepeat: event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        guard !commandDown else { return }
        if event.keyCode == MacKey.hangul && remoteOS == .Linux { return }
        session?.key(macKeyCode: event.keyCode, down: false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) && Self.reservedCommandKeys.contains(key) { return false }
        if flags.contains(.command) && key == "w" {
            commandUsedForShortcut = true   // no stray Windows-key tap
            endCommand()
            onCloseRequest?()
            return true
        }
        if flags.contains([.command, .control]) && key == "f" { return false }   // full screen
        keyDown(with: event)
        return true
    }

    /// macOS never delivers keyUp while ⌘ is held, so send a complete tap.
    private func sendCommandShortcut(_ event: NSEvent) {
        commandUsedForShortcut = true
        if !injectedControl {
            session?.scancode(Scancode.leftControl, down: true)
            injectedControl = true
        }
        // Linux terminals take Ctrl+C as "stop the command"; Ctrl+Insert copies
        // there and in other apps. ⌘⇧C still sends Ctrl+Shift+C.
        let others = event.modifierFlags.intersection([.shift, .option, .control])
        if remoteOS == .Linux && event.keyCode == MacKey.c && others.isEmpty {
            session?.scancode(Scancode.insert, down: true)
            session?.scancode(Scancode.insert, down: false)
            return
        }
        session?.key(macKeyCode: event.keyCode, down: true, isRepeat: event.isARepeat)
        session?.key(macKeyCode: event.keyCode, down: false)
    }

    override func flagsChanged(with event: NSEvent) {
        let code = event.keyCode
        let flags = event.modifierFlags

        switch code {
        case MacKey.leftCommand, MacKey.rightCommand:
            if flags.contains(.command) {
                commandDown = true
                commandUsedForShortcut = false
                commandKeyCode = code
            } else {
                endCommand()
            }
        case MacKey.capsLock:
            // macOS reports the lock state, not the key, so send one tap per change.
            if RDPKeyboard.capsLockSendsHangul {
                // When macOS uses Caps Lock to switch input sources it can report
                // one tap twice; a second toggle would undo the first.
                let now = Date()
                guard now.timeIntervalSince(lastCapsLockHangul) > 0.3 else { return }
                lastCapsLockHangul = now
                sendHangul()
            } else {
                session?.key(macKeyCode: code, down: true)
                session?.key(macKeyCode: code, down: false)
            }
        default:
            if let flag = MacKey.modifierFlags[code] {
                let down = flags.contains(flag)
                heldModifiers[code] = down ? flag : nil
                session?.key(macKeyCode: code, down: down)
            }
        }
    }

    private func endCommand() {
        guard commandDown else { return }
        commandDown = false
        if injectedControl {
            session?.scancode(Scancode.leftControl, down: false)
            injectedControl = false
        }
        if !commandUsedForShortcut {
            if commandKeyCode == MacKey.rightCommand {
                sendHangul()
            } else {
                session?.scancode(Scancode.leftWindows, down: true)
                session?.scancode(Scancode.leftWindows, down: false)
            }
        }
    }

    private func sendHangul() {
        switch remoteOS {
        case .Windows:
            let code = RDPKeyboard.hangulScancode
            session?.scancode(code, down: true)
            session?.scancode(code, down: false)
        case .Linux:
            session?.scancode(Scancode.leftShift, down: true)
            session?.scancode(Scancode.space, down: true)
            session?.scancode(Scancode.space, down: false)
            session?.scancode(Scancode.leftShift, down: false)
        }
    }

    override func resignFirstResponder() -> Bool {
        releaseEverything()
        return super.resignFirstResponder()
    }

    // MARK: - Stuck keys and buttons

    /// Releases on the remote whatever the Mac no longer holds. The event's flags
    /// are the modifier state when it happened; mouse buttons are read now.
    private func releaseStalePresses(_ event: NSEvent) {
        releaseStaleModifiers(event.modifierFlags)
        guard !heldButtons.isEmpty else { return }
        let pressed = NSEvent.pressedMouseButtons
        for raw in heldButtons where pressed & (1 << Int(raw - 1)) == 0 {
            heldButtons.remove(raw)
            session?.mouseButton(mrdp_mouse_button(rawValue: raw), down: false, x: lastPoint.0, y: lastPoint.1)
        }
    }

    private func releaseStaleModifiers(_ flags: NSEvent.ModifierFlags) {
        for (code, flag) in heldModifiers where !flags.contains(flag) {
            heldModifiers[code] = nil
            session?.key(macKeyCode: code, down: false)
        }
        if commandDown && !flags.contains(.command) {
            commandUsedForShortcut = true   // macOS took this ⌘ (⌘Tab): no Windows key
            endCommand()
        }
    }

    /// When focus leaves the session nothing stays held on the remote.
    func releaseEverything() {
        for code in heldModifiers.keys { session?.key(macKeyCode: code, down: false) }
        heldModifiers.removeAll()
        for raw in heldButtons {
            session?.mouseButton(mrdp_mouse_button(rawValue: raw), down: false, x: lastPoint.0, y: lastPoint.1)
        }
        heldButtons.removeAll()
        if commandDown {
            commandUsedForShortcut = true
            endCommand()
        }
        wheelRemainder = .zero
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusObservers.forEach(NotificationCenter.default.removeObserver)
        focusObservers = []
        guard let window else {
            releaseEverything()
            return
        }
        let center = NotificationCenter.default
        let release: (Notification) -> Void = { [weak self] _ in self?.releaseEverything() }
        focusObservers = [
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: release),
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: release),
        ]
    }
}
