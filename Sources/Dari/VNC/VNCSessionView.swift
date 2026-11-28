import AppKit
import os
import IOSurface
import CVNCBridge

/// Draws a VNCSession's frame buffer and forwards mouse/keyboard input to it.
final class VNCSessionView: RemoteDesktopView {
    var session: VNCSession? {
        didSet {
            buttons = 0
            pressedKeys.removeAll()
            heldModifiers.removeAll()
            refresh()
        }
    }
    /// The remote computer is a Mac: ⌘ and ⌥ are sent as its Command and Option,
    /// and text is composed here (see VNCSessionView+TextInput). Otherwise ⌘ acts
    /// as Ctrl for shortcuts (⌘C → Ctrl+C) and as the Super key when tapped alone,
    /// ⌥ is Alt, and the remote input method composes text. Either way right ⌘
    /// tapped alone switches Korean/English (see switchInputSource).
    var remoteIsMac = false {
        didSet { if remoteIsMac != oldValue { commitComposition() } }
    }

    // Local composition for Mac remotes (VNCSessionView+TextInput).
    var markedText = ""
    /// The key event being interpreted by the input method, for doCommand(by:).
    var interpretingEvent: NSEvent?
    lazy var compositionLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 18)
        label.textColor = .white
        label.drawsBackground = true
        label.backgroundColor = NSColor.black.withAlphaComponent(0.75)
        label.isHidden = true
        addSubview(label)
        return label
    }()

    static let log = Logger(subsystem: "io.github.venomi.dari", category: "vnc")
    private var buttons: UInt8 = 0
    private var wheelRemainder = CGPoint.zero

    /// keyCode → keysym sent on key down, so key up releases the same keysym.
    private var pressedKeys: [UInt16: UInt32] = [:]
    /// Modifier keysyms currently held on the server.
    private var heldModifiers: Set<UInt32> = []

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
        static let leftOption: UInt16 = 0x3A
        static let rightOption: UInt16 = 0x3D
        static let hanEng: UInt16 = 0x68    // Han/Eng on Apple Korean keyboards
        static let modifiers: [UInt16: (flag: NSEvent.ModifierFlags, keysym: UInt32)] = [
            0x38: (.shift, VNCKeymap.Keysym.shiftLeft),
            0x3C: (.shift, VNCKeymap.Keysym.shiftRight),
            0x3B: (.control, VNCKeymap.Keysym.controlLeft),
            0x3E: (.control, VNCKeymap.Keysym.controlRight),
            0x3A: (.option, VNCKeymap.Keysym.altLeft),
            0x3D: (.option, VNCKeymap.Keysym.altRight),
        ]
    }

    override func makeFrameSurface() -> IOSurfaceRef? { session?.frameSurface() }

    // MARK: - Mouse

    private func sendPointer(_ event: NSEvent, extraButtons: UInt8 = 0) {
        guard let (x, y) = remotePoint(event) else { return }
        session?.pointer(x: x, y: y, buttons: buttons | extraButtons)
    }

    private func button(_ event: NSEvent, _ mask: Int, down: Bool) {
        if commandDown { commandUsedForShortcut = true }   // ⌘-click is not a tap
        if down { buttons |= UInt8(mask) } else { buttons &= ~UInt8(mask) }
        sendPointer(event)
    }

    override func mouseDown(with event: NSEvent) {
        commitComposition()   // a click moves the remote caret; finish the syllable first
        window?.makeFirstResponder(self)
        button(event, MVNC_BUTTON_LEFT, down: true)
    }
    override func mouseUp(with event: NSEvent) { button(event, MVNC_BUTTON_LEFT, down: false) }
    override func rightMouseDown(with event: NSEvent) { button(event, MVNC_BUTTON_RIGHT, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(event, MVNC_BUTTON_RIGHT, down: false) }
    override func otherMouseDown(with event: NSEvent) { button(event, MVNC_BUTTON_MIDDLE, down: true) }
    override func otherMouseUp(with event: NSEvent) { button(event, MVNC_BUTTON_MIDDLE, down: false) }

    override func mouseMoved(with event: NSEvent) { sendPointer(event) }
    override func mouseDragged(with event: NSEvent) { sendPointer(event) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event) }

    override func scrollWheel(with event: NSEvent) {
        if commandDown { commandUsedForShortcut = true }
        // VNC scrolls in whole wheel clicks; trackpads report fine-grained points.
        let divisor: CGFloat = event.hasPreciseScrollingDeltas ? 20 : 1
        wheelRemainder.y += event.scrollingDeltaY / divisor
        wheelRemainder.x += event.scrollingDeltaX / divisor

        func flush(_ value: inout CGFloat, positive: Int, negative: Int) {
            var clicks = min(10, Int(abs(value)))
            let mask = UInt8(value > 0 ? positive : negative)
            value -= CGFloat(value > 0 ? clicks : -clicks)
            if abs(value) >= 1 { value = 0 }   // drop what the cap left behind
            while clicks > 0 {
                sendPointer(event, extraButtons: mask)
                sendPointer(event)
                clicks -= 1
            }
        }
        flush(&wheelRemainder.y, positive: MVNC_WHEEL_UP, negative: MVNC_WHEEL_DOWN)
        flush(&wheelRemainder.x, positive: MVNC_WHEEL_LEFT, negative: MVNC_WHEEL_RIGHT)
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if remoteIsMac {
            // The Han/Eng key switches this Mac's input source by itself.
            if event.keyCode == MacKey.hanEng { return }
            // Typing goes through this Mac's input method; ⌘ and ⌃ shortcuts do not.
            if !commandDown && !event.modifierFlags.contains(.control) {
                interpretingEvent = event
                interpretKeyEvents([event])
                interpretingEvent = nil
                return
            }
            commitComposition()   // finish the syllable before the shortcut
        }
        guard let keysym = VNCKeymap.keysym(for: event) else { return }
        if commandDown {
            sendCommandShortcut(keysym)
            return
        }
        pressedKeys[event.keyCode] = keysym
        session?.key(keysym, down: true)
    }

    override func keyUp(with event: NSEvent) {
        guard let keysym = pressedKeys.removeValue(forKey: event.keyCode) else { return }
        session?.key(keysym, down: false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) && Self.reservedCommandKeys.contains(key) { return false }
        if flags.contains(.command) && key == "w" {
            commandUsedForShortcut = true   // no stray Super-key tap
            endCommand()
            onCloseRequest?()
            return true
        }
        if flags.contains([.command, .control]) && key == "f" { return false }   // full screen
        keyDown(with: event)
        return true
    }

    /// macOS never delivers keyUp while ⌘ is held, so send a complete tap.
    private func sendCommandShortcut(_ keysym: UInt32) {
        commandUsedForShortcut = true
        if !remoteIsMac && !injectedControl {
            session?.key(VNCKeymap.Keysym.controlLeft, down: true)
            injectedControl = true
        }
        session?.key(keysym, down: true)
        session?.key(keysym, down: false)
    }

    private func setModifier(_ keysym: UInt32, down: Bool) {
        guard down != heldModifiers.contains(keysym) else { return }
        if down { heldModifiers.insert(keysym) } else { heldModifiers.remove(keysym) }
        session?.key(keysym, down: down)
    }

    func tap(_ keysym: UInt32) {
        session?.key(keysym, down: true)
        session?.key(keysym, down: false)
    }

    /// Switches between Korean and English. Windows and Linux compose text in
    /// their own input method and take the Hangul key. macOS Screen Sharing types
    /// the characters it receives without its input method, so for a Mac the text
    /// is composed here and the switch is this Mac's input source.
    private func switchInputSource() {
        if remoteIsMac {
            commitComposition()
            let switched = LocalInputSource.toggleKorean()
            Self.log.log("Korean/English switch: local input source \(switched ? "toggled" : "unchanged", privacy: .public) (Mac)")
        } else {
            Self.log.log("Korean/English switch: sending Hangul")
            tap(VNCKeymap.Keysym.hangul)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let code = event.keyCode
        let flags = event.modifierFlags

        switch code {
        case MacKey.leftCommand, MacKey.rightCommand:
            if flags.contains(.command) {
                commitComposition()
                commandDown = true
                commandUsedForShortcut = false
                commandKeyCode = code
                // Screen Sharing takes Alt as the Command key.
                if remoteIsMac { setModifier(VNCKeymap.Keysym.altLeft, down: true) }
            } else {
                endCommand()
            }
        case MacKey.capsLock:
            // For a Mac, Caps Lock as Han/Eng already switched this Mac's input
            // source, which composes the text; the remote needs nothing.
            if remoteIsMac && RDPKeyboard.capsLockSendsHangul { return }
            // macOS reports the lock state, not the key, so send one tap per change.
            if RDPKeyboard.capsLockSendsHangul {
                // When macOS uses Caps Lock to switch input sources it can report
                // one tap twice; a second toggle would undo the first.
                let now = Date()
                guard now.timeIntervalSince(lastCapsLockHangul) > 0.3 else { return }
                lastCapsLockHangul = now
                switchInputSource()
            } else {
                tap(VNCKeymap.Keysym.capsLock)
            }
        case MacKey.leftOption where remoteIsMac, MacKey.rightOption where remoteIsMac:
            // Screen Sharing takes Super as the Option key.
            setModifier(code == MacKey.leftOption ? VNCKeymap.Keysym.superLeft : VNCKeymap.Keysym.superRight,
                        down: flags.contains(.option))
        default:
            if let modifier = MacKey.modifiers[code] {
                setModifier(modifier.keysym, down: flags.contains(modifier.flag))
            }
        }
    }

    private func endCommand() {
        guard commandDown else { return }
        commandDown = false
        if remoteIsMac {
            setModifier(VNCKeymap.Keysym.altLeft, down: false)
            if !commandUsedForShortcut && commandKeyCode == MacKey.rightCommand { switchInputSource() }
            return
        }
        if injectedControl {
            session?.key(VNCKeymap.Keysym.controlLeft, down: false)
            injectedControl = false
        }
        if !commandUsedForShortcut {
            tap(commandKeyCode == MacKey.rightCommand ? VNCKeymap.Keysym.hangul : VNCKeymap.Keysym.superLeft)
        }
    }

    /// Releases everything held on the server so no key stays stuck.
    private func releaseAllKeys() {
        endCommand()
        for keysym in pressedKeys.values { session?.key(keysym, down: false) }
        pressedKeys.removeAll()
        for keysym in heldModifiers { session?.key(keysym, down: false) }
        heldModifiers.removeAll()
    }

    override func resignFirstResponder() -> Bool {
        commitComposition()
        releaseAllKeys()
        return super.resignFirstResponder()
    }
}
