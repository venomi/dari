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
}

/// Swift owner of one embedded FreeRDP connection. The FreeRDP event loop runs on
/// its own thread; this object keeps itself alive until that thread has finished.
final class RDPSession {
    weak var delegate: RDPSessionDelegate?
    private(set) var isConnected = false

    private var handle: OpaquePointer?
    private var keepAlive: RDPSession?
    private let redrawLock = NSLock()
    private var redrawPending = false

    init?(node: ConnectionNode, width: Int, height: Int) {
        var callbacks = mrdp_callbacks()
        callbacks.userdata = Unmanaged.passUnretained(self).toOpaque()
        callbacks.on_connected = { ud, w, h in
            RDPSession.from(ud).onMain { $0.isConnected = true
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

        let created: OpaquePointer? = RDPSession.withConfig(node: node, width: width, height: height) { config in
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

    private static func withConfig<R>(node: ConnectionNode, width: Int, height: Int,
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
        config.width = UInt32(width)
        config.height = UInt32(height)
        config.color_depth = colorDepth(node.colors)
        config.console_session = node.connectToConsole ? 1 : 0
        config.use_nla = node.useCredSsp ? 1 : 0
        config.ignore_certificate = 0
        config.smart_sizing = node.resolution == .SmartSize ? 1 : 0
        config.redirect_clipboard = node.redirectClipboard ? 1 : 0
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
