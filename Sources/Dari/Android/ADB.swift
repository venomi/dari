import Foundation
import os

/// The adb client that Android sessions and pairing drive. The app bundle carries
/// its own copy (Contents/Helpers/adb, put there by build-app.sh); a debug build
/// run from `swift build` falls back to an installed one.
enum ADB {
    struct Result {
        let status: Int32
        let output: String
        var ok: Bool { status == 0 }
        /// The output, trimmed, for error messages.
        var message: String { output.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// A device as `adb devices -l` lists it.
    struct Device {
        /// The transport's serial: a USB serial, "ip:port", or an mDNS service name.
        let serial: String
        /// "device" when usable; also "unauthorized", "offline", "authorizing"…
        let state: String
        let model: String?

        var isUSB: Bool { !serial.contains(":") && !serial.contains("._adb-tls-connect.") }
    }

    /// A service the phone advertises over mDNS, as `adb mdns services` lists it.
    struct Service {
        /// For a phone that is ready to connect, "adb-<serial>-<random>": the guid
        /// `adb pair` reports, which stays the same while the IP address and port change.
        let instance: String
        let type: String
        let host: String
        let port: Int

        var isPairing: Bool { type.contains("_adb-tls-pairing") }
        var isConnect: Bool { type.contains("_adb-tls-connect") }
        var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    }

    enum Failure: Error, LocalizedError {
        case notInstalled
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return String(localized: "adb was not found. Build Dari with build-app.sh, or install it: brew install --cask android-platform-tools")
            case .failed(let message): return message
            }
        }
    }

    static let log = Logger(subsystem: "io.github.venomi.dari", category: "android")

    /// Path of the adb executable, or nil when there is none.
    static let executableURL: URL? = {
        var candidates = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/adb")]
        candidates += ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"].map { URL(fileURLWithPath: $0) }
        candidates.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Android/sdk/platform-tools/adb"))
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }()

    // MARK: - Running

    /// Runs adb and waits for it, at most `timeout` seconds. Call off the main thread.
    @discardableResult
    static func run(_ arguments: [String], timeout: TimeInterval = 20) throws -> Result {
        guard let executableURL else { throw Failure.notInstalled }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Read as it comes: `adb start-server` leaves a daemon behind that may hold
        // the pipe open for a moment, so waiting for end-of-file could stall.
        let collected = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collected.append(data) }
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 2)
            pipe.fileHandleForReading.readabilityHandler = nil
            throw Failure.failed(String(localized: "adb did not answer in time (\(arguments.first ?? ""))."))
        }
        // Let the last of the output arrive.
        Thread.sleep(forTimeInterval: 0.02)
        pipe.fileHandleForReading.readabilityHandler = nil
        return Result(status: process.terminationStatus, output: collected.string)
    }

    /// Starts adb without waiting. Each line it prints goes to `onLine`, from a
    /// background queue; `onExit` follows once it has ended.
    static func spawn(_ arguments: [String], onLine: @escaping (String) -> Void,
                      onExit: @escaping (Int32) -> Void) throws -> Process {
        guard let executableURL else { throw Failure.notInstalled }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let lines = LineSplitter(onLine)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { lines.append(data) }
        }
        process.terminationHandler = { process in
            Thread.sleep(forTimeInterval: 0.05)
            pipe.fileHandleForReading.readabilityHandler = nil
            lines.flush()
            onExit(process.terminationStatus)
        }
        try process.run()
        return process
    }

    // MARK: - Queries

    static func startServer() throws {
        let result = try run(["start-server"], timeout: 15)
        guard result.ok else { throw Failure.failed(result.message) }
    }

    static func devices() throws -> [Device] {
        let result = try run(["devices", "-l"], timeout: 10)
        guard result.ok else { throw Failure.failed(result.message) }
        return result.output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, !line.hasPrefix("List of"), !line.hasPrefix("*") else { return nil }
            let model = fields.dropFirst(2).first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }
            return Device(serial: fields[0], state: fields[1], model: model?.replacingOccurrences(of: "_", with: " "))
        }
    }

    static func services() throws -> [Service] {
        let result = try run(["mdns", "services"], timeout: 10)
        guard result.ok else { throw Failure.failed(result.message) }
        return result.output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 3, let type = fields.first(where: { $0.contains("._tcp") }),
                  let (host, port) = splitAddress(fields[fields.count - 1]) else { return nil }
            return Service(instance: fields[0], type: type, host: host, port: port)
        }
    }

    /// Splits "192.168.0.5:5555" or "[fe80::1]:5555".
    static func splitAddress(_ text: String) -> (String, Int)? {
        guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]),
              port > 0 else { return nil }
        var host = String(text[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.isEmpty ? nil : (host, port)
    }

    /// "host:port", with brackets around an IPv6 address.
    static func address(_ host: String, _ port: Int) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Pairs with a phone's "Wireless debugging" pairing service. Returns the
    /// phone's guid ("adb-<serial>-<random>"), the name it advertises for connecting.
    static func pair(address: String, code: String) throws -> String {
        let result = try run(["pair", address, code], timeout: 30)
        // "Successfully paired to 192.168.0.5:37123 [guid=adb-R5CR1234-AbCdEf]"
        guard result.output.contains("Successfully paired") else {
            throw Failure.failed(result.message.isEmpty
                ? String(localized: "Pairing failed.")
                : result.message.replacingOccurrences(of: "Failed: ", with: ""))
        }
        if let range = result.output.range(of: "guid=") {
            return String(result.output[range.upperBound...].prefix { $0 != "]" && !$0.isWhitespace })
        }
        return ""
    }

    /// `adb connect`; true once the transport exists (it may still need authorising).
    static func connect(_ address: String) throws -> Result {
        try run(["connect", address], timeout: 10)
    }

    /// The phone's model name, for naming a new connection.
    static func model(serial: String) -> String? {
        guard let result = try? run(["-s", serial, "shell", "getprop", "ro.product.model"], timeout: 8),
              result.ok else { return nil }
        let model = result.message
        return model.isEmpty ? nil : model
    }

    // MARK: - Finding a saved phone

    enum TransportError: Error, LocalizedError {
        case unauthorized
        case notFound(String?)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .unauthorized:
                return String(localized: "The phone has not allowed this Mac yet. Unlock it and accept \"Allow debugging\".")
            case .notFound(let detail):
                let hint = String(localized: "The phone was not found. Check that it is on the same network and that Wireless debugging is on (Settings ▸ Developer options ▸ Wireless debugging).")
                guard let detail, !detail.isEmpty else { return hint }
                return hint + "\n\n" + detail
            case .cancelled: return nil
            }
        }
    }

    /// Finds the adb transport of a saved phone, connecting to it when needed, and
    /// returns the serial to pass with `-s`.
    ///
    /// A phone using Wireless debugging (Android 11 and later) gets a new port, and
    /// often a new address, whenever Wireless debugging is turned on; `deviceID` is
    /// the guid it advertises over mDNS, which does not change. `host` is an IP
    /// address (a port of its own for `adb tcpip` phones), or the serial of a phone
    /// connected by USB.
    static func transport(host: String, port: Int, deviceID: String,
                          isCancelled: () -> Bool) throws -> String {
        try startServer()
        let direct = host.isEmpty ? nil : address(host, port > 0 ? port : 5555)
        var tried: Set<String> = []
        var connected: Set<String> = []
        var lastError: String?
        var disconnectedOffline: Set<String> = []
        let deadline = Date().addingTimeInterval(20)

        func matches(_ device: Device) -> Bool {
            if device.serial == host || device.serial == direct || connected.contains(device.serial) { return true }
            return !deviceID.isEmpty && device.serial.hasPrefix(deviceID)
        }

        while Date() < deadline {
            if isCancelled() { throw TransportError.cancelled }
            for device in try devices() where matches(device) {
                switch device.state {
                case "device":
                    return device.serial
                case "unauthorized":
                    throw TransportError.unauthorized
                case "offline":
                    // A transport left over from before Wireless debugging restarted.
                    if !disconnectedOffline.contains(device.serial) {
                        disconnectedOffline.insert(device.serial)
                        _ = try? run(["disconnect", device.serial], timeout: 5)
                        tried.remove(device.serial)
                    }
                default:
                    break   // authorizing, connecting: wait
                }
            }

            // Where the phone can be reached: its mDNS service first, since the
            // saved port goes stale, then the saved address.
            var targets: [String] = []
            if !deviceID.isEmpty, let services = try? services() {
                targets += services.filter { $0.isConnect && $0.instance == deviceID }.map(\.address)
            }
            if let direct { targets.append(direct) }
            for target in targets where !tried.contains(target) {
                tried.insert(target)
                guard let result = try? connect(target) else {
                    lastError = String(localized: "No answer from \(target).")
                    continue
                }
                if result.output.contains("connected to") {
                    connected.insert(target)
                } else {
                    lastError = result.message
                    log.log("adb connect \(target, privacy: .public): \(result.message, privacy: .public)")
                }
            }
            // Without a paired phone to look for over mDNS, nothing more can turn up.
            if deviceID.isEmpty, connected.isEmpty, !targets.isEmpty, targets.allSatisfy(tried.contains) {
                throw TransportError.notFound(lastError)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw TransportError.notFound(lastError)
    }

    // MARK: - USB to Wi-Fi (Android 10 and earlier)

    /// The phone's Wi-Fi IPv4 address, asked over its USB connection.
    static func wifiAddress(serial: String) -> String? {
        for command in [["ip", "-f", "inet", "addr", "show", "wlan0"], ["ip", "route"]] {
            guard let result = try? run(["-s", serial, "shell"] + command, timeout: 8), result.ok else { continue }
            for line in result.output.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
                if let i = fields.firstIndex(of: "inet"), i + 1 < fields.count {
                    return String(fields[i + 1].prefix { $0 != "/" })
                }
                if line.contains("wlan"), let i = fields.firstIndex(of: "src"), i + 1 < fields.count {
                    return fields[i + 1]
                }
            }
        }
        return nil
    }
}

/// Bytes collected from a pipe on its reading queue.
private final class OutputBuffer {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock(); data.append(chunk); lock.unlock()
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Turns pipe output into lines.
private final class LineSplitter {
    private let lock = NSLock()
    private var pending = Data()
    private let onLine: (String) -> Void

    init(_ onLine: @escaping (String) -> Void) { self.onLine = onLine }

    func append(_ chunk: Data) {
        lock.lock()
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            lines.append(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        lock.unlock()
        lines.forEach(onLine)
    }

    func flush() {
        lock.lock()
        let rest = pending
        pending.removeAll()
        lock.unlock()
        if !rest.isEmpty { onLine(String(decoding: rest, as: UTF8.self)) }
    }
}
