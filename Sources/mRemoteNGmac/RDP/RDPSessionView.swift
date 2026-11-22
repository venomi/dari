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
        session?.mouseButton(button, down: down, x: x, y: y)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        button(event, MRDP_MOUSE_LEFT, down: true)
    }
    override func mouseUp(with event: NSEvent) { button(event, MRDP_MOUSE_LEFT, down: false) }
    override func rightMouseDown(with event: NSEvent) { button(event, MRDP_MOUSE_RIGHT, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(event, MRDP_MOUSE_RIGHT, down: false) }
    override func otherMouseDown(with event: NSEvent) { button(event, MRDP_MOUSE_MIDDLE, down: true) }
    override func otherMouseUp(with event: NSEvent) { button(event, MRDP_MOUSE_MIDDLE, down: false) }

    override func mouseMoved(with event: NSEvent) {
        guard let (x, y) = remotePoint(event) else { return }
        session?.mouseMove(x: x, y: y)
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = remotePoint(event) else { return }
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
                session?.key(macKeyCode: code, down: flags.contains(flag))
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
        endCommand()
        return super.resignFirstResponder()
    }
}
