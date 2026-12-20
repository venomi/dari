import AppKit
import IOSurface

/// Shows an Android phone's screen and turns Mac input into touches and keys.
///
/// - Click and drag touch the screen; right click is Back; the middle button
///   is Home; the side buttons are Back and Recent apps.
/// - Scrolling scrolls; pinching on the trackpad zooms with two fingers.
/// - Text is composed by this Mac's input method (Korean too) and typed on the
///   phone; arrows, Delete, Return, Tab and Escape (Back) go as keys.
/// - ⌘C, ⌘X and ⌘V copy, cut and paste through the clipboards; other ⌘ shortcuts
///   go as Ctrl (⌘A selects all, ⌘Z undoes).
final class AndroidSessionView: RemoteDesktopView {
    var session: AndroidSession? {
        didSet {
            touching = false
            pinch = nil
            refresh()
        }
    }

    // Local composition (see the NSTextInputClient extension).
    var markedText = ""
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

    private var touching = false
    private var pinch: (center: CGPoint, spread: CGFloat)?

    // Shortcuts that stay with macOS while the session has focus.
    private static let reservedCommandKeys: Set<String> = ["q", "h", "m", "`"]

    override func makeFrameSurface() -> IOSurfaceRef? { session?.frameSurface() }

    /// The pointer as a fraction of the picture (0...1), or nil before the first frame.
    private func normalizedPoint(_ event: NSEvent) -> CGPoint? {
        guard let size = frameSize, size.width > 1, size.height > 1,
              let (x, y) = remotePoint(event) else { return nil }
        return CGPoint(x: CGFloat(x) / (size.width - 1), y: CGFloat(y) / (size.height - 1))
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        commitComposition()   // a tap moves the caret; finish the syllable first
        window?.makeFirstResponder(self)
        guard let session, let point = normalizedPoint(event) else { return }
        touching = true
        session.touch(.down, pointer: AndroidInput.pointerMouse, at: point, pressure: 1,
                      actionButton: AndroidInput.buttonPrimary, buttons: AndroidInput.buttonPrimary)
    }

    override func mouseDragged(with event: NSEvent) {
        guard touching, let session, let point = normalizedPoint(event) else { return }
        session.touch(.move, pointer: AndroidInput.pointerMouse, at: point, pressure: 1,
                      buttons: AndroidInput.buttonPrimary)
    }

    override func mouseUp(with event: NSEvent) {
        guard touching, let session else { return }
        touching = false
        // A release outside the picture still lifts the finger, at the edge.
        let point = normalizedPoint(event) ?? CGPoint(x: 0.5, y: 0.5)
        session.touch(.up, pointer: AndroidInput.pointerMouse, at: point, pressure: 0,
                      actionButton: AndroidInput.buttonPrimary, buttons: 0)
    }

    override func rightMouseDown(with event: NSEvent) { session?.backOrScreenOn(.down) }
    override func rightMouseUp(with event: NSEvent) { session?.backOrScreenOn(.up) }

    override func otherMouseDown(with event: NSEvent) {
        switch event.buttonNumber {
        case 2: session?.key(AndroidInput.Keycode.home, action: .down)
        case 3: session?.backOrScreenOn(.down)
        case 4: session?.key(AndroidInput.Keycode.appSwitch, action: .down)
        default: break
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        switch event.buttonNumber {
        case 2: session?.key(AndroidInput.Keycode.home, action: .up)
        case 3: session?.backOrScreenOn(.up)
        case 4: session?.key(AndroidInput.Keycode.appSwitch, action: .up)
        default: break
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let session, let point = normalizedPoint(event) else { return }
        // Android scrolls in wheel notches; a trackpad reports points.
        let divisor: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 1
        let vertical = Float(event.scrollingDeltaY / divisor)
        let horizontal = Float(-event.scrollingDeltaX / divisor)
        guard vertical != 0 || horizontal != 0 else { return }
        session.scroll(at: point, horizontal: horizontal, vertical: vertical)
    }

    /// Trackpad pinch: two fingers moving apart or together around the pointer.
    override func magnify(with event: NSEvent) {
        guard let session else { return }
        switch event.phase {
        case .began:
            guard let center = normalizedPoint(event) else { return }
            let spread: CGFloat = 0.1
            pinch = (center, spread)
            sendPinch(.down, session: session)
        case .changed:
            guard var current = pinch else { return }
            current.spread = min(0.48, max(0.02, current.spread * (1 + event.magnification)))
            pinch = current
            sendPinch(.move, session: session)
        case .ended, .cancelled:
            guard pinch != nil else { return }
            sendPinch(.up, session: session)
            pinch = nil
        default:
            break
        }
    }

    private func sendPinch(_ action: AndroidInput.MotionAction, session: AndroidSession) {
        guard let pinch else { return }
        let pressure: Float = action == .up ? 0 : 1
        let a = CGPoint(x: pinch.center.x - pinch.spread, y: pinch.center.y - pinch.spread)
        let b = CGPoint(x: pinch.center.x + pinch.spread, y: pinch.center.y + pinch.spread)
        // The second finger goes down after, and up before, the first.
        if action == .up {
            session.touch(.up, pointer: AndroidInput.pointerVirtualFinger, at: b, pressure: 0)
            session.touch(.up, pointer: AndroidInput.pointerFinger, at: a, pressure: 0)
        } else {
            session.touch(action, pointer: AndroidInput.pointerFinger, at: a, pressure: pressure)
            session.touch(action, pointer: AndroidInput.pointerVirtualFinger, at: b, pressure: pressure)
        }
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        guard let session, session.canControl else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) {
            commitComposition()
            shortcut(event, flags: flags, session: session)
            return
        }
        // Option+arrows jump by word, as Ctrl+arrows do on Android.
        if flags.contains(.option), let keycode = Self.keycode(for: event.keyCode),
           [AndroidInput.Keycode.dpadLeft, AndroidInput.Keycode.dpadRight, AndroidInput.Keycode.del].contains(keycode) {
            commitComposition()
            session.pressKey(keycode, meta: AndroidInput.Meta.ctrl | Self.meta(flags.subtracting(.option)))
            return
        }
        interpretingEvent = event
        interpretKeyEvents([event])
        interpretingEvent = nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) && Self.reservedCommandKeys.contains(key) { return false }
        if flags.contains(.command) && key == "w" {
            onCloseRequest?()
            return true
        }
        if flags.contains([.command, .control]) && key == "f" { return false }   // full screen
        keyDown(with: event)
        return true
    }

    private func shortcut(_ event: NSEvent, flags: NSEvent.ModifierFlags, session: AndroidSession) {
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) && !flags.contains(.control) {
            switch key {
            case "v":
                if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                    session.setClipboard(text, paste: true)
                }
                return
            case "c", "x":
                session.copyOnPhone(cut: key == "x")
                return
            default:
                break
            }
            // ⌘← and ⌘→ go to the start and end of the line, as on the Mac.
            switch event.keyCode {
            case 0x7B: session.pressKey(AndroidInput.Keycode.moveHome, meta: Self.meta(flags.subtracting(.command))); return
            case 0x7C: session.pressKey(AndroidInput.Keycode.moveEnd, meta: Self.meta(flags.subtracting(.command))); return
            default: break
            }
        }
        // Anything else as Ctrl+key.
        guard let keycode = Self.keycode(for: event.keyCode) ?? Self.letterKeycode(key) else { return }
        session.pressKey(keycode, meta: AndroidInput.Meta.ctrl | Self.meta(flags.subtracting([.command, .control])))
    }

    /// Sends text the input method produced.
    func send(_ text: String) {
        guard let session, session.canControl, !text.isEmpty else { return }
        var pending = ""
        for character in text {
            switch character {
            case "\n", "\r", "\r\n":
                session.type(pending); pending = ""
                session.pressKey(AndroidInput.Keycode.enter)
            case "\t":
                session.type(pending); pending = ""
                session.pressKey(AndroidInput.Keycode.tab)
            default:
                guard let scalar = character.unicodeScalars.first, scalar.value >= 0x20,
                      !(0xF700...0xF8FF).contains(scalar.value) else { continue }
                pending.append(character)
            }
        }
        session.type(pending)
    }

    /// A key the input method did not turn into text.
    func sendKey(for event: NSEvent) {
        guard let session, session.canControl else { return }
        if event.keyCode == 0x35 {   // Escape: Back
            session.backOrScreenOn(.down)
            session.backOrScreenOn(.up)
            return
        }
        guard let keycode = Self.keycode(for: event.keyCode) else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        session.pressKey(keycode, meta: Self.meta(flags))
    }

    private static func meta(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var meta: UInt32 = 0
        if flags.contains(.shift) { meta |= AndroidInput.Meta.shift }
        if flags.contains(.option) { meta |= AndroidInput.Meta.alt }
        if flags.contains(.control) { meta |= AndroidInput.Meta.ctrl }
        return meta
    }

    /// Android keycodes for Mac keys that are not text.
    static func keycode(for macKeyCode: UInt16) -> UInt32? {
        switch macKeyCode {
        case 0x24, 0x4C: return AndroidInput.Keycode.enter
        case 0x30: return AndroidInput.Keycode.tab
        case 0x31: return AndroidInput.Keycode.space
        case 0x33: return AndroidInput.Keycode.del
        case 0x75: return AndroidInput.Keycode.forwardDel
        case 0x35: return AndroidInput.Keycode.escape
        case 0x7B: return AndroidInput.Keycode.dpadLeft
        case 0x7C: return AndroidInput.Keycode.dpadRight
        case 0x7D: return AndroidInput.Keycode.dpadDown
        case 0x7E: return AndroidInput.Keycode.dpadUp
        case 0x73: return AndroidInput.Keycode.moveHome
        case 0x77: return AndroidInput.Keycode.moveEnd
        case 0x74: return AndroidInput.Keycode.pageUp
        case 0x79: return AndroidInput.Keycode.pageDown
        default:
            let functionKeys: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]
            if let index = functionKeys.firstIndex(of: macKeyCode) { return AndroidInput.Keycode.f1 + UInt32(index) }
            return nil
        }
    }

    /// Keycodes of letters and digits, for Ctrl shortcuts.
    private static func letterKeycode(_ key: String) -> UInt32? {
        guard key.count == 1, let scalar = key.unicodeScalars.first, scalar.isASCII else { return nil }
        switch scalar {
        case "a"..."z": return AndroidInput.Keycode.a + scalar.value - 97
        case "0"..."9": return AndroidInput.Keycode.digit0 + scalar.value - 48
        default: return nil
        }
    }

    override func resignFirstResponder() -> Bool {
        commitComposition()
        return super.resignFirstResponder()
    }
}

/// Text composed by this Mac's input method. Android types only characters its
/// keyboard map has, so finished text goes as text (or through the clipboard,
/// see AndroidSession.type) rather than as key presses. The syllable being
/// composed shows at the bottom of the picture until it is finished.
extension AndroidSessionView: NSTextInputClient {
    func commitComposition() {
        guard !markedText.isEmpty else { return }
        let text = markedText
        markedText = ""
        inputContext?.discardMarkedText()
        send(text)
        updateCompositionLabel()
    }

    private func updateCompositionLabel() {
        let label = compositionLabel
        label.stringValue = markedText
        label.isHidden = markedText.isEmpty
        guard !markedText.isEmpty else { return }
        label.sizeToFit()
        label.frame = NSRect(x: 12, y: 12, width: label.frame.width + 12, height: label.frame.height + 6)
        label.alignment = .center
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        markedText = ""
        updateCompositionLabel()
        send((string as? NSAttributedString)?.string ?? (string as? String) ?? "")
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        updateCompositionLabel()
    }

    func unmarkText() { commitComposition() }

    override func doCommand(by selector: Selector) {
        guard let event = interpretingEvent else { return }
        sendKey(for: event)
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }
    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0)
                           : NSRange(location: 0, length: (markedText as NSString).length)
    }
    func selectedRange() -> NSRange { NSRange(location: (markedText as NSString).length, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = compositionLabel.isHidden ? NSRect(x: 12, y: 12, width: 1, height: 24) : compositionLabel.frame
        guard let window else { return .zero }
        return window.convertToScreen(convert(rect, to: nil))
    }
}
