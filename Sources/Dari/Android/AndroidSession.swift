import Darwin
import Foundation
import IOSurface

/// The scrcpy server that Android sessions run on the phone. build-app.sh puts
/// it in the app's Resources (scripts/fetch-scrcpy-server.sh downloads it). The
/// server only works with a client speaking the same protocol version, so the
/// version here and in that script must stay the same.
enum AndroidServer {
    static let version = "5.1"
    static var fileName: String { "scrcpy-server-v\(version)" }
    static let devicePath = "/data/local/tmp/scrcpy-server.jar"

    static var localURL: URL? {
        if let url = Bundle.main.url(forResource: fileName, withExtension: nil) { return url }
        // A `swift build` run: <repository>/vendor/scrcpy/, above the executable.
        var folder = Bundle.main.executableURL?.deletingLastPathComponent()
        while let current = folder, current.pathComponents.count > 1 {
            let candidate = current.appendingPathComponent("vendor/scrcpy/\(fileName)")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            folder = current.deletingLastPathComponent()
        }
        return nil
    }
}

/// Android input constants (android/input.h and android/keycodes.h).
enum AndroidInput {
    enum KeyAction: UInt8 { case down = 0, up = 1 }
    enum MotionAction: UInt8 { case down = 0, up = 1, move = 2 }

    static let buttonPrimary: UInt32 = 1

    // Pointer ids the scrcpy server knows.
    static let pointerMouse = UInt64.max            // -1
    static let pointerFinger = UInt64.max - 1       // -2
    static let pointerVirtualFinger = UInt64.max - 2  // -3

    enum Meta {
        static let shift: UInt32 = 0x01 | 0x40
        static let alt: UInt32 = 0x02 | 0x10
        static let ctrl: UInt32 = 0x1000 | 0x2000
    }

    enum Keycode {
        static let home: UInt32 = 3
        static let back: UInt32 = 4
        static let digit0: UInt32 = 7
        static let dpadUp: UInt32 = 19
        static let dpadDown: UInt32 = 20
        static let dpadLeft: UInt32 = 21
        static let dpadRight: UInt32 = 22
        static let volumeUp: UInt32 = 24
        static let volumeDown: UInt32 = 25
        static let power: UInt32 = 26
        static let a: UInt32 = 29
        static let tab: UInt32 = 61
        static let space: UInt32 = 62
        static let enter: UInt32 = 66
        static let del: UInt32 = 67
        static let pageUp: UInt32 = 92
        static let pageDown: UInt32 = 93
        static let escape: UInt32 = 111
        static let forwardDel: UInt32 = 112
        static let moveHome: UInt32 = 122
        static let moveEnd: UInt32 = 123
        static let f1: UInt32 = 131
        static let appSwitch: UInt32 = 187
    }
}

protocol AndroidSessionDelegate: AnyObject {
    func androidSession(_ session: AndroidSession, didConnectTo deviceName: String)
    func androidSessionNeedsDisplay(_ session: AndroidSession)
    /// nil after a requested disconnect.
    func androidSession(_ session: AndroidSession, didDisconnectWithError message: String?)
}

/// One mirrored Android phone, using the scrcpy server: adb finds the phone,
/// pushes the server and starts it; the server sends the screen (H.264 or H.265)
/// and sound over adb, and takes touches, keys and clipboard text back.
final class AndroidSession: ClipboardSession {
    struct Settings {
        var host: String
        var port: Int
        var deviceID: String
        var maxSize: Int
        var bitRate: Int          // Mbit/s
        var codec: AndroidVideoCodec
        var audio: Bool
        var control: Bool
        var clipboard: Bool
        var screenOff: Bool

        init(node: ConnectionNode) {
            host = node.hostname.trimmingCharacters(in: .whitespaces)
            port = node.port
            // "192.168.0.12:41234" as the phone shows it, or "[fe80::1]:5555".
            if host.filter({ $0 == ":" }).count == 1 || host.hasPrefix("["),
               let (address, explicitPort) = ADB.splitAddress(host) {
                host = address
                port = explicitPort
            }
            deviceID = node.androidDeviceID
            maxSize = node.androidMaxSize
            bitRate = node.androidBitRate
            codec = node.androidVideoCodec
            audio = node.androidAudio
            control = !node.vncViewOnly
            clipboard = node.redirectClipboard && !node.vncViewOnly
            screenOff = node.androidScreenOff && !node.vncViewOnly
        }
    }

    weak var delegate: AndroidSessionDelegate?
    var onRemoteClipboard: ((RDPClipboardContent) -> Void)?
    let settings: Settings
    var canControl: Bool { settings.control }
    private(set) var deviceName = ""

    private let decoder: AndroidVideoDecoder
    private var audioPlayer: AndroidAudioPlayer?
    private let controlQueue = DispatchQueue(label: "io.github.venomi.dari.android.control")
    private var lastPaste = Date.distantPast
    private var lastClipboardSent: String?
    /// Text this Mac put on the phone's clipboard lately (main thread). The phone
    /// reports its clipboard changing to it, which must not reach the Mac's: typed
    /// Korean is pasted a syllable at a time.
    private var recentlySet: [(text: String, time: Date)] = []

    // Shared between the threads; guarded by `lock`.
    private let lock = NSLock()
    private var stopped = false
    private var finished = false
    private var serial: String?
    private var forwardPort: Int?
    private var serverProcess: Process?
    private var serverExited = false
    private var serverLog: [String] = []
    private var sockets: [Int32] = []
    private var controlSocket: Int32 = -1
    private var videoSize: (width: Int, height: Int)?
    private var displayPending = false

    private static let codecH264: UInt32 = 0x6832_3634
    private static let codecH265: UInt32 = 0x6832_3635
    private static let codecRaw: UInt32 = 0x0072_6177

    init(node: ConnectionNode) {
        settings = Settings(node: node)
        decoder = AndroidVideoDecoder(codec: settings.codec == .h265 ? .h265 : .h264)
        decoder.onFrame = { [weak self] in self?.frameReady() }
    }

    deinit { teardown() }

    func start() {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "Android session"
        thread.start()
    }

    func disconnect() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        lock.unlock()
        if !wasStopped { teardown() }
    }

    func frameSurface() -> IOSurfaceRef? { decoder.latestSurface() }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    // MARK: - Connecting

    private struct Cancelled: Error {}

    private func run() {
        do {
            try connect()
        } catch is Cancelled {
            finish(nil)
        } catch ADB.TransportError.cancelled {
            finish(nil)
        } catch {
            finish(describe(error))
        }
    }

    private func connect() throws {
        let serial = try ADB.transport(host: settings.host, port: settings.port, deviceID: settings.deviceID,
                                       isCancelled: { isStopped })
        try store { self.serial = serial }

        guard let server = AndroidServer.localURL else {
            throw ADB.Failure.failed(String(localized: "The scrcpy server is missing from the app. Build Dari with build-app.sh, or run scripts/fetch-scrcpy-server.sh."))
        }
        let push = try ADB.run(["-s", serial, "push", server.path, AndroidServer.devicePath], timeout: 60)
        guard push.ok else { throw ADB.Failure.failed(push.message) }

        // The server listens on an abstract socket named after a random id, so two
        // Macs (or two tabs) can mirror the same phone.
        let scid = String(format: "%08x", UInt32.random(in: 0..<0x7FFF_FFFF))
        let forward = try ADB.run(["-s", serial, "forward", "tcp:0", "localabstract:scrcpy_\(scid)"], timeout: 10)
        guard forward.ok, let port = Int(forward.message.split(whereSeparator: \.isNewline).last ?? "") else {
            throw ADB.Failure.failed(forward.message)
        }
        try store { self.forwardPort = port }

        var parameters = [
            "scid=\(scid)", "log_level=info", "tunnel_forward=true",
            "video_codec=\(settings.codec.rawValue)",
            "video_bit_rate=\(max(1, settings.bitRate) * 1_000_000)",
            "audio=\(settings.audio)", "control=\(settings.control)",
        ]
        if settings.audio { parameters.append("audio_codec=raw") }
        if settings.maxSize > 0 { parameters.append("max_size=\(settings.maxSize)") }
        if !settings.clipboard { parameters.append("clipboard_autosync=false") }
        let process = try ADB.spawn(
            ["-s", serial, "shell", "CLASSPATH=\(AndroidServer.devicePath)", "app_process", "/",
             "com.genymobile.scrcpy.Server", AndroidServer.version] + parameters,
            onLine: { [weak self] line in self?.serverPrinted(line) },
            onExit: { [weak self] status in self?.serverEnded(status) })
        do {
            try store { self.serverProcess = process }
        } catch {
            process.terminate()
            throw error
        }

        // Sockets open in order: video, audio, control. Over an adb forward the
        // first connection succeeds even before the server listens, so it counts
        // only once the server's first byte arrives.
        let video = try openFirstSocket(port: UInt16(port))
        let audio = settings.audio ? try openSocket(port: UInt16(port)) : -1
        let control = settings.control ? try openSocket(port: UInt16(port)) : -1
        if control >= 0 {
            Socket.setNoDelay(control)
            // Written on the control queue, which closes it again in teardown().
            controlQueue.sync {
                lock.lock()
                if !stopped { controlSocket = control }
                lock.unlock()
            }
        }

        guard let meta = Socket.read(video, 64) else { throw serverFailure() }
        deviceName = String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self)
        guard let codecBytes = Socket.read(video, 4) else { throw serverFailure() }
        let codec = Self.u32(codecBytes, 0)
        guard codec == Self.codecH264 || codec == Self.codecH265 else { throw serverFailure() }
        Socket.setReceiveTimeout(video, seconds: 0)   // the picture may pause for long

        let name = deviceName
        onMain { $0.delegate?.androidSession($0, didConnectTo: name) }

        startThread("Android video") { [weak self] in self?.readVideo(video) }
        if audio >= 0 { startThread("Android audio") { [weak self] in self?.readAudio(audio) } }
        if control >= 0 { startThread("Android control") { [weak self] in self?.readControl(control) } }
        if settings.screenOff { setDisplayPower(false) }
    }

    /// Records state for teardown, unless the session was stopped meanwhile.
    private func store(_ change: () -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        if stopped { throw Cancelled() }
        change()
    }

    private func adopt(_ fd: Int32) throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if stopped {
            Darwin.close(fd)
            throw Cancelled()
        }
        sockets.append(fd)
        return fd
    }

    private func openFirstSocket(port: UInt16) throws -> Int32 {
        for _ in 0..<100 {
            if isStopped { throw Cancelled() }
            lock.lock(); let exited = serverExited; lock.unlock()
            if exited { throw serverFailure() }
            if let fd = Socket.connect(port: port) {
                Socket.setReceiveTimeout(fd, seconds: 10)
                if Socket.read(fd, 1) != nil { return try adopt(fd) }
                Darwin.close(fd)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw serverFailure()
    }

    private func openSocket(port: UInt16) throws -> Int32 {
        guard let fd = Socket.connect(port: port) else { throw serverFailure() }
        return try adopt(fd)
    }

    private func startThread(_ name: String, _ body: @escaping () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    // MARK: - Streams

    private func readVideo(_ fd: Int32) {
        while let header = Socket.read(fd, 12) {
            if header[0] & 0x80 != 0 {
                // Session packet: a new capture (the phone rotated, or started).
                let size = (Int(Self.u32(header, 4)), Int(Self.u32(header, 8)))
                lock.lock(); videoSize = size; lock.unlock()
                continue
            }
            let flags = Self.u64(header, 0)
            let length = Int(Self.u32(header, 8))
            guard length > 0, length < 64 << 20, let packet = Socket.read(fd, length) else { break }
            decoder.decode(packet, pts: flags & ((1 << 61) - 1))
        }
        finish(isStopped ? nil : serverEndedMessage())
    }

    private func readAudio(_ fd: Int32) {
        defer { audioPlayer?.stop() }
        // 0: the phone cannot capture sound (before Android 11); keep the picture.
        guard let codecBytes = Socket.read(fd, 4), Self.u32(codecBytes, 0) == Self.codecRaw else { return }
        do {
            audioPlayer = try AndroidAudioPlayer()
        } catch {
            ADB.log.error("Audio output failed: \(error.localizedDescription, privacy: .public)")
        }
        while let header = Socket.read(fd, 12) {
            let length = Int(Self.u32(header, 8))
            guard length < 1 << 20, let packet = length > 0 ? Socket.read(fd, length) : [] else { break }
            let isConfig = header[0] & 0x40 != 0
            if !isConfig, !packet.isEmpty { audioPlayer?.enqueue(Data(packet)) }
        }
    }

    /// Device messages: the phone's clipboard (0), clipboard acknowledgements (1)
    /// and HID output (2).
    private func readControl(_ fd: Int32) {
        loop: while let type = Socket.read(fd, 1)?.first {
            switch type {
            case 0:
                guard let lengthBytes = Socket.read(fd, 4) else { break loop }
                let length = Int(Self.u32(lengthBytes, 0))
                guard length < 1 << 20, let text = length > 0 ? Socket.read(fd, length) : [] else { break loop }
                let string = String(decoding: text, as: UTF8.self)
                onMain { session in
                    guard !session.isOwnClipboardEcho(string) else { return }
                    session.lastClipboardSent = string   // do not send it straight back
                    session.onRemoteClipboard?(.text(string))
                }
            case 1:
                guard Socket.read(fd, 8) != nil else { break loop }
            case 2:
                guard let head = Socket.read(fd, 4) else { break loop }
                let size = Int(head[2]) << 8 | Int(head[3])
                guard size == 0 || Socket.read(fd, size) != nil else { break loop }
            default:
                break loop
            }
        }
    }

    private func frameReady() {
        lock.lock()
        let schedule = !displayPending
        displayPending = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.displayPending = false; self.lock.unlock()
            if !self.isStopped { self.delegate?.androidSessionNeedsDisplay(self) }
        }
    }

    // MARK: - Ending

    private func serverPrinted(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        ADB.log.log("server: \(trimmed, privacy: .public)")
        lock.lock()
        serverLog.append(trimmed)
        if serverLog.count > 30 { serverLog.removeFirst() }
        lock.unlock()
    }

    private func serverEnded(_ status: Int32) {
        lock.lock(); serverExited = true; lock.unlock()
        ADB.log.log("server exited: \(status)")
    }

    /// What the server said went wrong, for a failed start.
    private func serverFailure() -> Error {
        ADB.Failure.failed(serverEndedMessage())
    }

    private func serverEndedMessage() -> String {
        lock.lock()
        let log = serverLog
        lock.unlock()
        let errors = log.filter { $0.contains("ERROR") || $0.contains("Exception") || $0.contains("Aborted") }
            .map { $0.replacingOccurrences(of: "[server] ", with: "") }
        let base = String(localized: "The connection to the phone ended.")
        return errors.isEmpty ? base : base + "\n\n" + errors.suffix(3).joined(separator: "\n")
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// Ends the session once, telling the delegate unless it was asked for.
    private func finish(_ message: String?) {
        lock.lock()
        let first = !finished
        finished = true
        let requested = stopped
        stopped = true
        lock.unlock()
        guard first else { return }
        teardown()
        let report = requested ? nil : (message ?? String(localized: "The connection to the phone ended."))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.androidSession(self, didDisconnectWithError: report)
        }
    }

    /// Closes the sockets (which ends the stream threads), stops the server and
    /// removes the adb forward. Safe to call more than once.
    private func teardown() {
        lock.lock()
        let fds = sockets
        sockets.removeAll()
        let process = serverProcess
        serverProcess = nil
        let forward = forwardPort.map { ($0, serial) }
        forwardPort = nil
        lock.unlock()

        for fd in fds { Darwin.shutdown(fd, SHUT_RDWR) }
        // Close on the control queue, after any write already queued.
        controlQueue.async { [weak self] in
            self?.controlSocket = -1
            fds.forEach { Darwin.close($0) }
        }
        process?.terminate()
        if let (port, serial) = forward, let serial {
            DispatchQueue.global(qos: .utility).async {
                _ = try? ADB.run(["-s", serial, "forward", "--remove", "tcp:\(port)"], timeout: 5)
            }
        }
    }

    private func onMain(_ body: @escaping (AndroidSession) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isStopped else { return }
            body(self)
        }
    }

    // MARK: - Control messages

    private func send(_ message: [UInt8]) {
        guard settings.control else { return }
        controlQueue.async { [weak self] in
            guard let self, self.controlSocket >= 0 else { return }
            if !Socket.write(self.controlSocket, message) {
                ADB.log.error("Control message not sent")
            }
        }
    }

    /// A key press: down, then up.
    func pressKey(_ keycode: UInt32, meta: UInt32 = 0) {
        key(keycode, action: .down, meta: meta)
        key(keycode, action: .up, meta: meta)
    }

    func key(_ keycode: UInt32, action: AndroidInput.KeyAction, meta: UInt32 = 0, repeatCount: UInt32 = 0) {
        var m = Message(0)
        m.u8(action.rawValue); m.u32(keycode); m.u32(repeatCount); m.u32(meta)
        send(m.bytes)
    }

    /// Types text. The phone types only what its keyboard map has (ASCII);
    /// anything else is pasted through the phone's clipboard.
    func type(_ text: String) {
        var ascii = ""
        var other = ""
        func flush() {
            if !ascii.isEmpty { injectText(ascii); ascii = "" }
            if !other.isEmpty { setClipboard(other, paste: true); other = "" }
        }
        for character in text {
            if character.isASCII {
                if !other.isEmpty { flush() }
                ascii.append(character)
            } else {
                if !ascii.isEmpty { flush() }
                other.append(character)
            }
        }
        flush()
    }

    private func injectText(_ text: String) {
        // At most 300 bytes per message.
        var chunk = ""
        for character in text {
            if chunk.utf8.count + character.utf8.count > 300 {
                sendText(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { sendText(chunk) }
    }

    private func sendText(_ text: String) {
        var m = Message(1)
        m.string32(text)
        send(m.bytes)
    }

    /// A touch or mouse event. `point` is normalized (0...1) over the picture.
    func touch(_ action: AndroidInput.MotionAction, pointer: UInt64, at point: CGPoint,
               pressure: Float, actionButton: UInt32 = 0, buttons: UInt32 = 0) {
        guard let position = position(point) else { return }
        var m = Message(2)
        m.u8(action.rawValue)
        m.u64(pointer)
        m.bytes += position
        m.u16(pressure >= 1 ? 0xFFFF : UInt16(max(0, pressure) * 65536))
        m.u32(actionButton)
        m.u32(buttons)
        send(m.bytes)
    }

    /// Scrolls by wheel notches; positive is up and right.
    func scroll(at point: CGPoint, horizontal: Float, vertical: Float) {
        guard let position = position(point) else { return }
        func fixed(_ value: Float) -> UInt16 {
            let normalized = min(max(value / 16, -1), 1)
            return UInt16(bitPattern: Int16(clamping: Int32(normalized * 32768)))
        }
        var m = Message(3)
        m.bytes += position
        m.u16(fixed(horizontal))
        m.u16(fixed(vertical))
        m.u32(0)
        send(m.bytes)
    }

    /// Back, or Power when the screen is off.
    func backOrScreenOn(_ action: AndroidInput.KeyAction) {
        var m = Message(4)
        m.u8(action.rawValue)
        send(m.bytes)
    }

    func expandNotificationPanel() { send(Message(5).bytes) }
    func collapsePanels() { send(Message(7).bytes) }

    /// Presses the phone's Copy (1) or Cut (2) key; the phone's clipboard then
    /// comes back as a device message.
    func copyOnPhone(cut: Bool) {
        var m = Message(8)
        m.u8(cut ? 2 : 1)
        send(m.bytes)
    }

    func setClipboard(_ text: String, paste: Bool) {
        let now = Date()
        recentlySet.removeAll { now.timeIntervalSince($0.time) > 3 }
        recentlySet.append((text, now))
        var m = Message(9)
        m.u64(0)   // no acknowledgement
        m.u8(paste ? 1 : 0)
        m.string32(text, limit: (1 << 18) - 14)
        let bytes = m.bytes
        guard settings.control else { return }
        controlQueue.async { [weak self] in
            guard let self, self.controlSocket >= 0 else { return }
            if paste {
                // The phone reads its clipboard when the paste key arrives; a
                // second text set too soon could be pasted in place of the first.
                let wait = 0.15 - Date().timeIntervalSince(self.lastPaste)
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                self.lastPaste = Date()
            }
            _ = Socket.write(self.controlSocket, bytes)
        }
    }

    /// Turns the phone's screen off (or on) while mirroring continues.
    func setDisplayPower(_ on: Bool) {
        var m = Message(10)
        m.u8(on ? 1 : 0)
        send(m.bytes)
    }

    func rotate() { send(Message(11).bytes) }

    /// x, y (i32), width, height (u16) in the current video size.
    private func position(_ point: CGPoint) -> [UInt8]? {
        lock.lock()
        let size = videoSize
        lock.unlock()
        guard let size, size.width > 0, size.height > 0 else { return nil }
        let x = Int32(min(max(point.x, 0), 1) * CGFloat(size.width - 1))
        let y = Int32(min(max(point.y, 0), 1) * CGFloat(size.height - 1))
        var m = Message()
        m.u32(UInt32(bitPattern: x)); m.u32(UInt32(bitPattern: y))
        m.u16(UInt16(clamping: size.width)); m.u16(UInt16(clamping: size.height))
        return m.bytes
    }

    private func isOwnClipboardEcho(_ text: String) -> Bool {
        let now = Date()
        recentlySet.removeAll { now.timeIntervalSince($0.time) > 3 }
        // Not removed on a match: the phone may report one change more than once.
        return recentlySet.contains { $0.text == text }
    }

    // MARK: - ClipboardSession

    func setLocalClipboard(text: String?, bmp: Data?) {
        guard settings.clipboard, let text, !text.isEmpty, text != lastClipboardSent else { return }
        lastClipboardSent = text
        setClipboard(text, paste: false)
    }

    func setLocalFiles(_ urls: [URL]) {}

    // MARK: - Bytes

    private static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        bytes[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        bytes[at..<at + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// A control message being written, big endian.
private struct Message {
    var bytes: [UInt8] = []

    init() {}
    init(_ type: UInt8) { bytes = [type] }

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes += [UInt8(v >> 8), UInt8(v & 0xFF)] }
    mutating func u32(_ v: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8(v >> UInt32(shift) & 0xFF)) } }
    mutating func u64(_ v: UInt64) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(v >> UInt64(shift) & 0xFF)) } }

    /// Length (u32) and UTF-8 text, cut at a character boundary.
    mutating func string32(_ text: String, limit: Int = 300) {
        var utf8 = Array(text.utf8)
        if utf8.count > limit {
            var end = limit
            while end > 0 && utf8[end] & 0xC0 == 0x80 { end -= 1 }
            utf8 = Array(utf8[..<end])
        }
        u32(UInt32(utf8.count))
        bytes += utf8
    }
}

/// Blocking TCP sockets to adb's forward on localhost.
private enum Socket {
    static func connect(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    /// 0 waits for ever.
    static func setReceiveTimeout(_ fd: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func setNoDelay(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Exactly `count` bytes, or nil at the end of the stream.
    static func read(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var ok = true
        let bytes = [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in
            var got = 0
            while got < count {
                let n = recv(fd, buffer.baseAddress! + got, count - got, 0)
                if n > 0 {
                    got += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    ok = false
                    break
                }
            }
            initialized = ok ? count : 0
        }
        return ok ? bytes : nil
    }

    static func write(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
