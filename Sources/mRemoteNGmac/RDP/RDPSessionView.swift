import AppKit
import CFreeRDPBridge

/// Draws an RDPSession's frame buffer and forwards mouse/keyboard input to it.
final class RDPSessionView: NSView {
    var session: RDPSession? {
        didSet { refresh() }
    }
    /// ⌘W while the session has focus closes its tab instead of the window.
    var onCloseRequest: (() -> Void)?
    /// The view's size or backing scale changed (e.g. window resized, moved to
    /// another display).
    var onGeometryChange: (() -> Void)?

    /// Pointer shape sent by the server.
    var remoteCursor: RDPCursor = .arrow {
        didSet { rebuildCursor() }
    }
    private var cursor = NSCursor.arrow
    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)),
                                               hotSpot: .zero)

    private var image: CGImage?
    private var trackingArea: NSTrackingArea?
    private var wheelRemainder = CGPoint.zero

    // Command acts as Ctrl for shortcuts (⌘C → Ctrl+C) and as the Windows key when
    // tapped alone. Right ⌘ tapped alone sends the Korean Han/Eng key instead.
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
        static let modifierFlags: [UInt16: NSEvent.ModifierFlags] = [
            0x38: .shift, 0x3C: .shift,       // left / right shift
            0x3B: .control, 0x3E: .control,   // left / right control
            0x3A: .option, 0x3D: .option,     // left / right option
            0x3F: .function,
        ]
    }

    private enum Scancode {
        static let leftControl: UInt32 = 0x1D
        static let leftWindows: UInt32 = 0x15B   // extended 0x5B
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Showing a session tab gives it the keyboard.
        if let window { DispatchQueue.main.async { window.makeFirstResponder(self) } }
    }

    func refresh() {
        let oldSize = image.map { CGSize(width: $0.width, height: $0.height) }
        image = session?.makeImage()
        needsDisplay = true
        // A new remote desktop size changes how big a remote pixel is on screen.
        if image.map({ CGSize(width: $0.width, height: $0.height) }) != oldSize { rebuildCursor() }
    }

    // MARK: - Geometry

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            rebuildCursor()
            onGeometryChange?()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onGeometryChange?()
    }

    // MARK: - Cursor

    /// Scales the remote pointer by the same factor as the remote desktop.
    private func rebuildCursor() {
        switch remoteCursor {
        case .arrow:
            cursor = .arrow
        case .hidden:
            cursor = Self.hiddenCursor
        case .image(let cgImage, let hotSpot):
            let rect = imageRect
            let pointsPerPixel = image.map { rect.width / CGFloat($0.width) } ?? 1
            let size = NSSize(width: max(1, CGFloat(cgImage.width) * pointsPerPixel),
                              height: max(1, CGFloat(cgImage.height) * pointsPerPixel))
            let nsImage = NSImage(cgImage: cgImage, size: size)
            cursor = NSCursor(image: nsImage, hotSpot: NSPoint(x: hotSpot.x * pointsPerPixel,
                                                               y: hotSpot.y * pointsPerPixel))
        }
        window?.invalidateCursorRects(for: self)
        if let window, window.isKeyWindow,
           bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            cursor.set()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    override func cursorUpdate(with event: NSEvent) {
        cursor.set()
    }

    // MARK: - Drawing

    /// Where the remote desktop is drawn: aspect-fit and centered in the view.
    private var imageRect: CGRect {
        guard let image else { return bounds }
        let size = CGSize(width: image.width, height: image.height)
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let drawn = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (bounds.width - drawn.width) / 2, y: (bounds.height - drawn.height) / 2,
                      width: drawn.width, height: drawn.height).integral
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(bounds)
        guard let image else { return }
        let rect = imageRect
        // Pixel-exact (e.g. Retina sessions that match the view) needs no filtering.
        let backing = window?.backingScaleFactor ?? 1
        let exact = abs(rect.width * backing - CGFloat(image.width)) < 1
            && abs(rect.height * backing - CGFloat(image.height)) < 1
        context.interpolationQuality = exact ? .none : .medium
        context.draw(image, in: rect)
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    /// Converts a window event location into remote desktop coordinates.
    private func remotePoint(_ event: NSEvent) -> (UInt16, UInt16)? {
        guard let image else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let x = (p.x - rect.minX) * CGFloat(image.width) / rect.width
        let y = (rect.maxY - p.y) * CGFloat(image.height) / rect.height
        let cx = min(max(x, 0), CGFloat(image.width - 1))
        let cy = min(max(y, 0), CGFloat(image.height - 1))
        return (UInt16(cx), UInt16(cy))
    }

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

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if commandDown {
            sendCommandShortcut(event)
            return
        }
        session?.key(macKeyCode: event.keyCode, down: true, isRepeat: event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        guard !commandDown else { return }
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
        let code = RDPKeyboard.hangulScancode
        session?.scancode(code, down: true)
        session?.scancode(code, down: false)
    }

    override func resignFirstResponder() -> Bool {
        endCommand()
        return super.resignFirstResponder()
    }
}
