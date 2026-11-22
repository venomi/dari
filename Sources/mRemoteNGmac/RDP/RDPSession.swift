import Foundation
import CoreGraphics
import CFreeRDPBridge

struct RDPCertificateInfo {
    let host: String
    let port: UInt16
    let commonName: String
    let subject: String
    let issuer: String
    let fingerprint: String
    let changed: Bool
}

enum RDPCertificateDecision {
    case reject, acceptPermanently, acceptOnce

    fileprivate var cValue: mrdp_cert_decision {
        switch self {
        case .reject: return MRDP_CERT_REJECT
        case .acceptPermanently: return MRDP_CERT_ACCEPT_PERMANENT
        case .acceptOnce: return MRDP_CERT_ACCEPT_ONCE
        }
    }
}

/// Remote clipboard contents fetched from the server.
enum RDPClipboardContent {
    case text(String)
    case bmp(Data)
    /// The server copied files; list them with `RDPSession.remoteFiles()`.
    case files
}

/// One entry of the files the server copied.
struct RDPRemoteFile {
    let index: UInt32
    /// Relative path with "/" separators.
    let path: String
    let size: UInt64?
    let isDirectory: Bool
    let modified: Date?
}

/// Desktop size in pixels plus the Windows scale factors that go with it.
struct RDPDisplayMetrics: Equatable {
    static let highDPIKey = "RDPUseRetinaResolution"

    let width: Int
    let height: Int
    let desktopScale: UInt32   // percent, 100-500
    let deviceScale: UInt32    // 100, 140 or 180

    /// Whether sessions render at the display's native (Retina) pixel density.
    static var highDPIEnabled: Bool {
        UserDefaults.standard.object(forKey: highDPIKey) as? Bool ?? true
    }

    /// Metrics for a session area of `points`, on a display with `backingScale`.
    init(points: CGSize, backingScale: CGFloat, highDPI: Bool = RDPDisplayMetrics.highDPIEnabled) {
        let scale = highDPI ? max(1, backingScale) : 1
        let w = max(640, Int((points.width * scale).rounded()))
        let h = max(480, Int((points.height * scale).rounded()))
        width = min(8192, (w / 2) * 2)   // even widths keep servers' codecs happy
        height = min(8192, h)
        desktopScale = UInt32(min(500, max(100, (scale * 100).rounded())))
        deviceScale = desktopScale >= 180 ? 180 : (desktopScale >= 140 ? 140 : 100)
    }
}

struct RDPCredentials {
    var username: String
    var password: String
    var domain: String
}

/// All delegate calls arrive on the main queue.
protocol RDPSessionDelegate: AnyObject {
    func rdpSessionDidConnect(_ session: RDPSession, width: Int, height: Int)
    func rdpSessionNeedsDisplay(_ session: RDPSession)
    func rdpSessionDidResize(_ session: RDPSession, width: Int, height: Int)
    func rdpSession(_ session: RDPSession, didDisconnectWithError message: String?)
    func rdpSession(_ session: RDPSession, verifyCertificate info: RDPCertificateInfo,
                    completion: @escaping (RDPCertificateDecision) -> Void)
    func rdpSession(_ session: RDPSession, needsCredentialsForGateway gateway: Bool,
                    current: RDPCredentials, completion: @escaping (RDPCredentials?) -> Void)
    func rdpSession(_ session: RDPSession, didChangeCursor cursor: RemoteCursor)
}

/// Swift owner of one embedded FreeRDP connection. The FreeRDP event loop runs on
/// its own thread; this object keeps itself alive until that thread has finished.
final class RDPSession: ClipboardSession {
    weak var delegate: RDPSessionDelegate?
    /// Connection name, for messages about this session.
    let displayName: String
    private(set) var isConnected = false
    /// Called on the main queue when the server's clipboard changes.
    var onRemoteClipboard: ((RDPClipboardContent) -> Void)?
    /// Called on the main queue when the server answers a clipboard offer:
    /// the offer's serial and whether the server accepted it.
    var onLocalClipboardAnswered: ((UInt32, Bool) -> Void)?

    /// FreeRDP error code of the disconnect, 0 for a normal end. Valid from the
    /// disconnect delegate call on.
    private(set) var disconnectCode: UInt32 = 0
    /// The session reached the remote desktop at some point.
    private(set) var everConnected = false
    /// The colour depth this session asked for.
    let colorDepth: UInt32

    private var handle: OpaquePointer?
    private var keepAlive: RDPSession?
    private let redrawLock = NSLock()
    private var redrawPending = false

    /// `forceTrueColor` asks for 32-bit colour whatever the connection says.
    init?(node: ConnectionNode, metrics: RDPDisplayMetrics, dynamicResolution: Bool,
          forceTrueColor: Bool = false) {
        displayName = node.name.isEmpty ? node.hostname : node.name
        colorDepth = forceTrueColor ? 32 : RDPSession.colorDepth(node.colors)
        var callbacks = mrdp_callbacks()
        callbacks.userdata = Unmanaged.passUnretained(self).toOpaque()
        callbacks.on_connected = { ud, w, h in
            RDPSession.from(ud).onMain { $0.isConnected = true; $0.everConnected = true
                $0.delegate?.rdpSessionDidConnect($0, width: Int(w), height: Int(h)) }
        }
        callbacks.on_invalidate = { ud, _, _, _, _ in
            RDPSession.from(ud).scheduleRedraw()
        }
        callbacks.on_resize = { ud, w, h in
            RDPSession.from(ud).onMain { $0.delegate?.rdpSessionDidResize($0, width: Int(w), height: Int(h)) }
        }
        callbacks.on_disconnected = { ud, code, message in
            let text = code == 0 ? nil : (message.map { String(cString: $0) } ?? "Error 0x\(String(code, radix: 16))")
            RDPSession.from(ud).onMain { session in
                session.isConnected = false
                session.disconnectCode = code
                session.delegate?.rdpSession(session, didDisconnectWithError: text)
                session.keepAlive = nil
            }
        }
        callbacks.on_verify_certificate = { ud, host, port, cn, subject, issuer, fingerprint, changed in
            let info = RDPCertificateInfo(
                host: host.map { String(cString: $0) } ?? "",
                port: port,
                commonName: cn.map { String(cString: $0) } ?? "",
                subject: subject.map { String(cString: $0) } ?? "",
                issuer: issuer.map { String(cString: $0) } ?? "",
                fingerprint: fingerprint.map { String(cString: $0) } ?? "",
                changed: changed != 0
            )
            return RDPSession.from(ud).waitForMain(default: .reject) { session, done in
                session.delegate?.rdpSession(session, verifyCertificate: info, completion: done) ?? done(.reject)
            }.cValue
        }
        callbacks.on_authenticate = { ud, gateway, user, userLen, pass, passLen, domain, domainLen in
            guard let user, let pass, let domain else { return 0 }
            let current = RDPCredentials(username: String(cString: user),
                                         password: String(cString: pass),
                                         domain: String(cString: domain))
            let result: RDPCredentials? = RDPSession.from(ud).waitForMain(default: nil) { session, done in
                session.delegate?.rdpSession(session, needsCredentialsForGateway: gateway != 0,
                                             current: current, completion: done) ?? done(nil)
            }
            guard let result else { return 0 }
            RDPSession.copy(result.username, into: user, length: userLen)
            RDPSession.copy(result.password, into: pass, length: passLen)
            RDPSession.copy(result.domain, into: domain, length: domainLen)
            return 1
        }

        callbacks.on_cursor = { ud, kind, pixels, w, h, hotX, hotY in
            let cursor: RemoteCursor
            switch kind {
            case MRDP_CURSOR_HIDDEN: cursor = .hidden
            case MRDP_CURSOR_IMAGE:
                guard let pixels, let image = RDPSession.cursorImage(pixels, width: Int(w), height: Int(h)) else {
                    cursor = .arrow
                    break
                }
                cursor = .image(image, hotSpot: CGPoint(x: Int(hotX), y: Int(hotY)))
            default: cursor = .arrow
            }
            RDPSession.from(ud).onMain { $0.delegate?.rdpSession($0, didChangeCursor: cursor) }
        }
        callbacks.on_remote_clipboard = { ud, kind, bytes, length in
            if kind == MRDP_CLIP_FILES {
                RDPSession.from(ud).onMain { $0.onRemoteClipboard?(.files) }
                return
            }
            guard let bytes, length > 0 else { return }
            let data = Data(bytes: bytes, count: length)
            let content: RDPClipboardContent
            if kind == MRDP_CLIP_TEXT {
                guard let text = String(data: data, encoding: .utf8) else { return }
                content = .text(text)
            } else {
                content = .bmp(data)
            }
            RDPSession.from(ud).onMain { $0.onRemoteClipboard?(content) }
        }

        callbacks.on_local_clipboard_answered = { ud, serial, accepted in
            RDPSession.from(ud).onMain { $0.onLocalClipboardAnswered?(serial, accepted != 0) }
        }

        let created: OpaquePointer? = RDPSession.withConfig(node: node, metrics: metrics,
                                                            dynamicResolution: dynamicResolution,
                                                            colorDepth: colorDepth) { config in
            withUnsafePointer(to: &callbacks) { mrdp_session_new(config, $0) }
        }
        guard let created else { return nil }
        handle = created
    }

    deinit {
        if let handle { mrdp_session_free(handle) }
    }

    func start() -> Bool {
        guard let handle else { return false }
        keepAlive = self
        if mrdp_session_start(handle) == 0 {
            keepAlive = nil
            return false
        }
        return true
    }

    func disconnect() {
        if let handle { mrdp_session_stop(handle) }
    }

    // MARK: - Frame

    /// Snapshot of the current remote desktop, or nil before the first frame.
    func makeImage() -> CGImage? {
        guard let handle else { return nil }
        redrawLock.lock(); redrawPending = false; redrawLock.unlock()

        var width: UInt32 = 0, height: UInt32 = 0, stride: UInt32 = 0
        defer { mrdp_unlock_frame(handle) }
        guard let buffer = mrdp_lock_frame(handle, &width, &height, &stride), width > 0, height > 0 else {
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

    func mouseMove(x: UInt16, y: UInt16) {
        guard let handle else { return }
        mrdp_send_mouse_move(handle, x, y)
    }

    func mouseButton(_ button: mrdp_mouse_button, down: Bool, x: UInt16, y: UInt16) {
        guard let handle else { return }
        mrdp_send_mouse_button(handle, button, down ? 1 : 0, x, y)
    }

    func mouseWheel(horizontal: Bool, delta: Int32, x: UInt16, y: UInt16) {
        guard let handle else { return }
        mrdp_send_mouse_wheel(handle, horizontal ? 1 : 0, delta, x, y)
    }

    func key(macKeyCode: UInt16, down: Bool, isRepeat: Bool = false) {
        guard let handle else { return }
        mrdp_send_key(handle, macKeyCode, down ? 1 : 0, isRepeat ? 1 : 0)
    }

    func scancode(_ code: UInt32, down: Bool) {
        guard let handle else { return }
        mrdp_send_scancode(handle, code, down ? 1 : 0)
    }

    // MARK: - Display and clipboard

    /// Asks the server to resize its desktop; ignored when dynamic resolution is off.
    func requestResize(_ metrics: RDPDisplayMetrics) {
        guard let handle else { return }
        _ = mrdp_request_resize(handle, UInt32(metrics.width), UInt32(metrics.height),
                                metrics.desktopScale, metrics.deviceScale)
    }

    /// Replaces what this session offers the server's clipboard.
    func setLocalClipboard(text: String?, bmp: Data?) {
        guard let handle else { return }
        if let text {
            mrdp_set_local_clipboard(handle, text, nil, 0)
        } else if let bmp {
            bmp.withUnsafeBytes { raw in
                mrdp_set_local_clipboard(handle, nil, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
            }
        } else {
            mrdp_set_local_clipboard(handle, nil, nil, 0)
        }
    }

    /// Offers Mac files to the server. Folders are sent with their contents.
    func setLocalFiles(_ urls: [URL]) {
        offerFiles(urls)
    }

    /// Offers Mac files to the server and returns the offer's serial, matched by
    /// `onLocalClipboardAnswered`; 0 when the clipboard channel is not up yet.
    @discardableResult
    func offerFiles(_ urls: [URL]) -> UInt32 {
        guard let handle else { return 0 }
        let list = urls.map { RDPSession.fileURI(for: $0) + "\r\n" }.joined()
        return mrdp_set_local_files(handle, list)
    }

    /// A file:// URI that winpr can find. winpr matches the last path component
    /// byte for byte against the directory listing, but URL.absoluteString
    /// decomposes Hangul and other composed characters (NFD), so a name stored
    /// composed (NFC) on disk would not be found. The name is taken from the
    /// listing as stored, and the path is percent-encoded by hand.
    static func fileURI(for url: URL) -> String {
        var path = url.path
        // winpr cannot enumerate a folder URL that ends in "/", as Finder's do.
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        var bytes = Array(parent.utf8)
        if bytes.last != UInt8(ascii: "/") { bytes.append(UInt8(ascii: "/")) }
        bytes += storedName(of: name, in: parent) ?? Array(name.utf8)
        return "file://" + percentEncoded(bytes)
    }

    /// The bytes of `name` as the directory listing spells it.
    private static func storedName(of name: String, in directory: String) -> [UInt8]? {
        guard let dir = opendir(directory) else { return nil }
        defer { closedir(dir) }
        let wanted = name.precomposedStringWithCanonicalMapping
        while let entry = readdir(dir) {
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                Array(raw.prefix(Int(entry.pointee.d_namlen)))
            }
            guard let entryName = String(bytes: bytes, encoding: .utf8) else { continue }
            if entryName.precomposedStringWithCanonicalMapping == wanted { return bytes }
        }
        return nil
    }

    private static func percentEncoded(_ bytes: [UInt8]) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/".utf8)
        return bytes.map { unreserved.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }
            .joined()
    }

    /// Lists the files the server copied. Waits for the server (a short round trip).
    func remoteFiles() -> [RDPRemoteFile]? {
        guard let handle else { return nil }
        var list: UnsafeMutablePointer<mrdp_remote_file>?
        let count = mrdp_remote_files_fetch(handle, &list)
        guard count >= 0, let list else { return nil }
        defer { mrdp_remote_files_free(list, count) }
        return (0..<Int(count)).compactMap { i in
            let entry = list[i]
            guard let name = entry.name else { return nil }
            return RDPRemoteFile(
                index: UInt32(i),
                path: String(cString: name),
                size: entry.has_size != 0 ? entry.size : nil,
                isDirectory: entry.is_directory != 0,
                modified: entry.has_modified != 0
                    ? Date(timeIntervalSince1970: TimeInterval(entry.modified)) : nil)
        }
    }

    /// Reads part of a server file into `buffer`. Blocks until the server answers;
    /// not for the main thread. Returns the byte count, or nil on failure.
    func readRemoteFile(_ index: UInt32, offset: UInt64,
                        into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        guard let handle, let base = buffer.baseAddress, buffer.count > 0 else { return nil }
        let n = mrdp_remote_file_read(handle, index, offset,
                                      base.assumingMemoryBound(to: UInt8.self), UInt32(buffer.count))
        return n >= 0 ? Int(n) : nil
    }

    /// Asks the server for a file's size. Blocking, like `readRemoteFile`.
    func remoteFileSize(_ index: UInt32) -> UInt64? {
        guard let handle else { return nil }
        var size: UInt64 = 0
        return mrdp_remote_file_size(handle, index, &size) != 0 ? size : nil
    }

    /// Makes a waiting `readRemoteFile` fail right away.
    func cancelRemoteFileRead() {
        guard let handle else { return }
        mrdp_remote_file_cancel(handle)
    }

    // MARK: - Helpers

    private static func from(_ userdata: UnsafeMutableRawPointer?) -> RDPSession {
        Unmanaged<RDPSession>.fromOpaque(userdata!).takeUnretainedValue()
    }

    private func onMain(_ body: @escaping (RDPSession) -> Void) {
        DispatchQueue.main.async { body(self) }
    }

    /// Coalesces the many per-update invalidations into one main-queue redraw.
    private func scheduleRedraw() {
        redrawLock.lock()
        let alreadyPending = redrawPending
        redrawPending = true
        redrawLock.unlock()
        guard !alreadyPending else { return }
        onMain { $0.delegate?.rdpSessionNeedsDisplay($0) }
    }

    /// Blocks the RDP thread until the main-queue UI answers.
    private func waitForMain<T>(default fallback: T,
                                _ ask: @escaping (RDPSession, @escaping (T) -> Void) -> Void) -> T {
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

    private static func withConfig<R>(node: ConnectionNode, metrics: RDPDisplayMetrics,
                                      dynamicResolution: Bool, colorDepth: UInt32,
                                      _ body: (UnsafePointer<mrdp_config>) -> R) -> R {
        let strings = [node.hostname, node.username, node.password, node.domain,
                       node.rdGatewayHostname, node.rdGatewayUsername, node.rdGatewayPassword,
                       node.rdGatewayDomain, node.loadBalanceInfo, node.startProgram]
        let cStrings = strings.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }

        var config = mrdp_config()
        config.hostname = UnsafePointer(cStrings[0])
        config.port = UInt16(clamping: node.port)
        config.username = UnsafePointer(cStrings[1])
        config.password = UnsafePointer(cStrings[2])
        config.domain = UnsafePointer(cStrings[3])
        config.width = UInt32(metrics.width)
        config.height = UInt32(metrics.height)
        config.desktop_scale = metrics.desktopScale
        config.device_scale = metrics.deviceScale
        config.dynamic_resolution = dynamicResolution ? 1 : 0
        config.color_depth = colorDepth
        config.keyboard_layout = RDPKeyboard.remoteLayout
        config.console_session = node.connectToConsole ? 1 : 0
        config.use_nla = node.useCredSsp ? 1 : 0
        config.ignore_certificate = 0
        config.smart_sizing = node.resolution == .SmartSize ? 1 : 0
        config.redirect_clipboard = node.redirectClipboard ? 1 : 0
        config.redirect_home_drive = node.redirectDiskDrives ? 1 : 0
        switch node.redirectSound {
        case .BringToThisComputer: config.audio_mode = 0
        case .LeaveAtRemoteComputer: config.audio_mode = 1
        case .DoNotPlay: config.audio_mode = 2
        }
        config.disable_wallpaper = node.displayWallpaper ? 0 : 1
        config.disable_themes = node.displayThemes ? 0 : 1
        config.font_smoothing = node.enableFontSmoothing ? 1 : 0
        config.desktop_composition = node.enableDesktopComposition ? 1 : 0
        config.bitmap_cache_persist = node.cacheBitmaps ? 1 : 0
        switch node.rdGatewayUsageMethod {
        case .Never: config.gateway_usage = MRDP_GATEWAY_NEVER
        case .Always: config.gateway_usage = MRDP_GATEWAY_ALWAYS
        case .Detect: config.gateway_usage = MRDP_GATEWAY_DETECT
        }
        config.gateway_hostname = UnsafePointer(cStrings[4])
        config.gateway_username = UnsafePointer(cStrings[5])
        config.gateway_password = UnsafePointer(cStrings[6])
        config.gateway_domain = UnsafePointer(cStrings[7])
        config.load_balance_info = UnsafePointer(cStrings[8])
        config.remote_program = UnsafePointer(cStrings[9])
        return withUnsafePointer(to: &config, body)
    }

    private static func colorDepth(_ colors: RDPColors) -> UInt32 {
        switch colors {
        case .Colors256: return 8
        case .Colors15Bit: return 15
        case .Colors16Bit: return 16
        case .Colors24Bit: return 24
        case .Colors32Bit: return 32
        }
    }
}
