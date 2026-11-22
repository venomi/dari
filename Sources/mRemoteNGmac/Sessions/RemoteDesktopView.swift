import AppKit
import IOSurface
import QuartzCore

/// Remote pointer shape. Image pixels are remote desktop pixels.
enum RemoteCursor {
    case arrow
    case hidden
    case image(CGImage, hotSpot: CGPoint)
}

/// Draws a remote desktop frame, aspect-fit, with the server's pointer shape.
/// Subclasses supply the frame and turn mouse and keyboard events into protocol input.
///
/// A frame comes either as a CGImage, drawn here on the CPU, or as an IOSurface,
/// which a sublayer shows directly: Core Animation scales it on the GPU and
/// nothing is copied or drawn on the main thread.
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
    /// Pixels of the pointer image per remote desktop pixel. 1 for most servers;
    /// macOS Screen Sharing sends a points-sized desktop with Retina (2x) pointers.
    var cursorScale: CGFloat = 1 {
        didSet { if cursorScale != oldValue { rebuildCursor() } }
    }
    private var cursor = NSCursor.arrow
    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)),
                                               hotSpot: .zero)

    private(set) var image: CGImage?
    private var surfaceLayer: CALayer?
    private var surfaceSize: CGSize?
    private var trackingArea: NSTrackingArea?

    /// Size of the remote desktop in pixels, or nil before the first frame.
    var frameSize: CGSize? {
        if let surfaceSize { return surfaceSize }
        return image.map { CGSize(width: $0.width, height: $0.height) }
    }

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

    /// The session's current frame as an IOSurface, for sessions that keep one.
    /// When this returns a surface, makeFrameImage is not used.
    func makeFrameSurface() -> IOSurfaceRef? { nil }

    func refresh() {
        let oldSize = frameSize
        if let surface = makeFrameSurface() {
            show(surface)
        } else if surfaceLayer == nil {
            image = makeFrameImage()
            needsDisplay = true
        }
        // A new remote desktop size changes how big a remote pixel is on screen.
        if frameSize != oldSize {
            layoutSurfaceLayer()
            rebuildCursor()
        }
    }

    private func show(_ surface: IOSurfaceRef) {
        if surfaceLayer == nil {
            wantsLayer = true
            let sublayer = CALayer()
            sublayer.isOpaque = true
            sublayer.contentsGravity = .resize
            sublayer.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(sublayer)
            surfaceLayer = sublayer
            image = nil
            needsDisplay = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer?.contents = surface
        CATransaction.commit()
        surfaceSize = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
    }

    /// Keeps the surface layer on the aspect-fit rectangle. Whole-number scales
    /// (1:1, or a points-sized desktop doubled on Retina) stay sharp; others are smoothed.
    private func layoutSurfaceLayer() {
        guard let surfaceLayer, let size = surfaceSize, size.width > 0 else { return }
        let rect = imageRect
        let backing = window?.backingScaleFactor ?? 1
        let ratio = rect.width * backing / size.width
        let whole = ratio >= 0.999 && abs(ratio - ratio.rounded()) < 0.01
            && abs(rect.height * backing - size.height * ratio.rounded()) < 1.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.frame = rect
        surfaceLayer.magnificationFilter = whole ? .nearest : .linear
        surfaceLayer.minificationFilter = whole ? .nearest : .linear
        CATransaction.commit()
    }

    // MARK: - Geometry

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            layoutSurfaceLayer()
            rebuildCursor()
            onGeometryChange?()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutSurfaceLayer()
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
            let pointsPerPixel = (frameSize.map { rect.width / $0.width } ?? 1) / max(cursorScale, 1)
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
        guard let size = frameSize, size.width > 0, size.height > 0 else { return bounds }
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
        remotePoint(inWindow: event.locationInWindow)
    }

    /// Converts a point in window coordinates into remote desktop coordinates.
    func remotePoint(inWindow location: NSPoint) -> (UInt16, UInt16)? {
        guard let size = frameSize, size.width >= 1, size.height >= 1 else { return nil }
        let p = convert(location, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let x = (p.x - rect.minX) * size.width / rect.width
        let y = (rect.maxY - p.y) * size.height / rect.height
        let cx = min(max(x, 0), size.width - 1)
        let cy = min(max(y, 0), size.height - 1)
        return (UInt16(cx), UInt16(cy))
    }
}
