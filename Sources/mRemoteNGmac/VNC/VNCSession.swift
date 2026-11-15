import Foundation
import CoreGraphics
import CVNCBridge

/// All delegate calls arrive on the main queue.
protocol VNCSessionDelegate: AnyObject {
    func vncSessionDidConnect(_ session: VNCSession, width: Int, height: Int)
    func vncSessionNeedsDisplay(_ session: VNCSession)
    func vncSessionDidResize(_ session: VNCSession, width: Int, height: Int)
    func vncSession(_ session: VNCSession, didDisconnectWithError message: String?)
    /// `needsUsername` is false for classic VNC password authentication.
    func vncSession(_ session: VNCSession, needsCredentialsWithUsername needsUsername: Bool,
                    completion: @escaping (RDPCredentials?) -> Void)
    func vncSession(_ session: VNCSession, didChangeCursor cursor: RemoteCursor)
}

/// Swift owner of one embedded LibVNCClient connection. The RFB loop runs on its
/// own thread; this object keeps itself alive until that thread has finished.
final class VNCSession: ClipboardSession {
    weak var delegate: VNCSessionDelegate?
    private(set) var isConnected = false
    /// The server is macOS Screen Sharing, which expects Mac modifier keys.
    private(set) var isAppleServer = false
    /// Called on the main queue when the server's clipboard changes.
    var onRemoteClipboard: ((RDPClipboardContent) -> Void)?

    private var handle: OpaquePointer?
    private var keepAlive: VNCSession?
    private let redrawLock = NSLock()
    private var redrawPending = false

    /// LibVNCClient's encodings in its own default order of preference.
    private static let encodings = ["tight", "zrle", "ultra", "copyrect", "hextile", "zlib", "corre", "rre", "raw"]
    /// Longest clipboard text sent to the server, in UTF-8 bytes.
    private static let clipboardLimit = 1 << 20

    init?(node: ConnectionNode) {
        var callbacks = mvnc_callbacks()
        callbacks.userdata = Unmanaged.passUnretained(self).toOpaque()
        callbacks.on_connected = { ud, w, h, apple in
            VNCSession.from(ud).onMain {
                $0.isConnected = true
                $0.isAppleServer = apple != 0
                $0.delegate?.vncSessionDidConnect($0, width: Int(w), height: Int(h))
            }
        }
        callbacks.on_invalidate = { ud in
            VNCSession.from(ud).scheduleRedraw()
        }
        callbacks.on_resize = { ud, w, h in
            VNCSession.from(ud).onMain { $0.delegate?.vncSessionDidResize($0, width: Int(w), height: Int(h)) }
        }
        callbacks.on_disconnected = { ud, message in
            let text = message.map { String(cString: $0) }
            VNCSession.from(ud).onMain { session in
                session.isConnected = false
                session.delegate?.vncSession(session, didDisconnectWithError: text)
                session.keepAlive = nil
            }
        }
        callbacks.on_authenticate = { ud, needsUsername, user, userLen, pass, passLen in
            guard let user, let pass else { return 0 }
            let result: RDPCredentials? = VNCSession.from(ud).waitForMain(default: nil) { session, done in
                session.delegate?.vncSession(session, needsCredentialsWithUsername: needsUsername != 0,
                                             completion: done) ?? done(nil)
            }
            guard let result else { return 0 }
            VNCSession.copy(result.username, into: user, length: userLen)
            VNCSession.copy(result.password, into: pass, length: passLen)
            return 1
        }
        callbacks.on_cursor = { ud, pixels, w, h, hotX, hotY in
            let cursor: RemoteCursor
            if let pixels, let image = VNCSession.cursorImage(pixels, width: Int(w), height: Int(h)) {
                cursor = .image(image, hotSpot: CGPoint(x: Int(hotX), y: Int(hotY)))
            } else {
                cursor = .hidden
            }
            VNCSession.from(ud).onMain { $0.delegate?.vncSession($0, didChangeCursor: cursor) }
        }
        callbacks.on_remote_clipboard = { ud, bytes, length, utf8 in
            guard let bytes, length > 0 else { return }
            let data = Data(bytes: bytes, count: length)
            guard let text = String(data: data, encoding: utf8 != 0 ? .utf8 : .isoLatin1),
                  !text.isEmpty else { return }
            VNCSession.from(ud).onMain { $0.onRemoteClipboard?(.text(text)) }
        }

        var config = mvnc_config()
        config.port = UInt16(clamping: node.port)
        config.view_only = node.vncViewOnly ? 1 : 0
        config.compress_level = Int32(node.vncCompression.level ?? -1)
        config.jpeg_quality = Int32(node.vncImageQuality.jpegQuality)
        config.eight_bit_color = node.vncColors == .Col8Bit ? 1 : 0
        // The preferred encoding first, the rest as fallbacks.
        let encodings = node.vncEncoding.engineName.map { preferred in
            ([preferred] + VNCSession.encodings.filter { $0 != preferred }).joined(separator: " ")
        } ?? ""
        let created: OpaquePointer? = node.hostname.withCString { host in
            encodings.withCString { encodingNames in
                config.hostname = host
                config.encodings = encodings.isEmpty ? nil : encodingNames
                return withUnsafePointer(to: &callbacks) { mvnc_session_new(&config, $0) }
            }
        }
        guard let created else { return nil }
        handle = created
    }

    deinit {
        if let handle { mvnc_session_free(handle) }
    }

    func start() -> Bool {
        guard let handle else { return false }
        keepAlive = self
        if mvnc_session_start(handle) == 0 {
            keepAlive = nil
            return false
        }
        return true
    }

    func disconnect() {
        if let handle { mvnc_session_stop(handle) }
    }

    // MARK: - Frame

    /// Snapshot of the current remote desktop, or nil before the first frame.
    func makeImage() -> CGImage? {
        guard let handle else { return nil }
        redrawLock.lock(); redrawPending = false; redrawLock.unlock()

        var width: UInt32 = 0, height: UInt32 = 0, stride: UInt32 = 0
        defer { mvnc_unlock_frame(handle) }
        guard let buffer = mvnc_lock_frame(handle, &width, &height, &stride), width > 0, height > 0 else {
            return nil
        }
        let context = CGContext(
            data: UnsafeMutableRawPointer(mutating: buffer),
            width: Int(width), height: Int(height),
            bitsPerComponent: 8, bytesPerRow: Int(stride),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        )
        return context?.makeImage()
    }

    // MARK: - Input

    /// `buttons` is the RFB button mask (MVNC_BUTTON_* / MVNC_WHEEL_*).
    func pointer(x: UInt16, y: UInt16, buttons: UInt8) {
        guard let handle else { return }
        mvnc_send_pointer(handle, x, y, buttons)
    }

    func key(_ keysym: UInt32, down: Bool) {
        guard let handle else { return }
        mvnc_send_key(handle, keysym, down ? 1 : 0)
    }

    // MARK: - Clipboard (text only)

    func setLocalClipboard(text: String?, bmp: Data?) {
        guard let handle, let text, !text.isEmpty,
              text.utf8.count <= Self.clipboardLimit else { return }
        // Servers without the extended clipboard only take Latin-1.
        let latin1 = text.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()
        let latin1Bytes = [UInt8](latin1.filter { $0 != 0 }) + [0]
        latin1Bytes.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { mvnc_send_clipboard(handle, text, $0.baseAddress) }
        }
    }

    func setLocalFiles(_ urls: [URL]) {}

    // MARK: - Helpers

    private static func from(_ userdata: UnsafeMutableRawPointer?) -> VNCSession {
        Unmanaged<VNCSession>.fromOpaque(userdata!).takeUnretainedValue()
    }

    private func onMain(_ body: @escaping (VNCSession) -> Void) {
        DispatchQueue.main.async { body(self) }
    }

    /// Coalesces the many per-rectangle invalidations into one main-queue redraw.
    private func scheduleRedraw() {
        redrawLock.lock()
        let alreadyPending = redrawPending
        redrawPending = true
        redrawLock.unlock()
        guard !alreadyPending else { return }
        onMain { $0.delegate?.vncSessionNeedsDisplay($0) }
    }

    /// Blocks the session thread until the main-queue UI answers.
    private func waitForMain<T>(default fallback: T,
                                _ ask: @escaping (VNCSession, @escaping (T) -> Void) -> Void) -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var answer = fallback
        DispatchQueue.main.async {
            ask(self) { value in
                answer = value
                semaphore.signal()
            }
        }
        semaphore.wait()
        return answer
    }

    private static func copy(_ string: String, into buffer: UnsafeMutablePointer<CChar>, length: Int) {
        let bytes = Array(string.utf8.prefix(length - 1))
        for (i, byte) in bytes.enumerated() { buffer[i] = CChar(bitPattern: byte) }
        buffer[bytes.count] = 0
    }

    /// Copies BGRA (straight alpha) cursor pixels into a CGImage.
    private static func cursorImage(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let data = Data(bytes: pixels, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                                | CGImageAlphaInfo.first.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
