import AppKit

/// Remote pointer shape. Image pixels are remote desktop pixels.
enum RemoteCursor {
    case arrow
    case hidden
    case image(CGImage, hotSpot: CGPoint)
}

/// Draws a remote desktop frame, aspect-fit, with the server's pointer shape.
/// Subclasses supply the frame and turn mouse and keyboard events into protocol input.
class RemoteDesktopView: NSView {
    /// ⌘W while the session has focus closes its tab instead of the window.
    var onCloseRequest: (() -> Void)?
    /// The view's size or backing scale changed (e.g. window resized, moved to
    /// another display).
    var onGeometryChange: (() -> Void)?

    /// Pointer shape sent by the server.
    var remoteCursor: RemoteCursor = .arrow {
        didSet { rebuildCursor() }
    }
    private var cursor = NSCursor.arrow
    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)),
                                               hotSpot: .zero)

    private(set) var image: CGImage?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Showing a session tab gives it the keyboard.
        if let window { DispatchQueue.main.async { window.makeFirstResponder(self) } }
    }

    /// Snapshot of the session's current frame, or nil when there is none.
    func makeFrameImage() -> CGImage? { nil }

    func refresh() {
        let oldSize = image.map { CGSize(width: $0.width, height: $0.height) }
        image = makeFrameImage()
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
    func remotePoint(_ event: NSEvent) -> (UInt16, UInt16)? {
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
}
