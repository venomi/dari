import Foundation

struct SFTPError: LocalizedError {
    let message: String
    var code: UInt32? = nil
    var errorDescription: String? { message }

    static let cancelled = SFTPError(message: String(localized: "Cancelled."))
    var isCancellation: Bool { message == Self.cancelled.message && code == nil }
}

struct SFTPAttributes {
    var size: UInt64?
    var permissions: UInt32?
    var modified: Date?

    private var fileType: UInt32 { (permissions ?? 0) & 0o170000 }
    var isDirectory: Bool { fileType == 0o040000 }
    var isSymlink: Bool { fileType == 0o120000 }
}

struct SFTPName {
    let name: String
    let attributes: SFTPAttributes
}

/// A minimal SFTP version 3 client (draft-ietf-secsh-filexfer-02), the version
/// OpenSSH's server speaks. It talks to `ssh -s … sftp` over that process's pipes,
/// so the SSH side (here, a shared control connection) is ssh's business.
///
/// Not thread-safe: use each client from one queue at a time.
final class SFTPClient {
    private enum Packet: UInt8 {
        case initialize = 1, version = 2, open = 3, close = 4, read = 5, write = 6
        case lstat = 7, fstat = 8, opendir = 11, readdir = 12, remove = 13, mkdir = 14
        case realpath = 16, stat = 17
        case status = 101, handle = 102, data = 103, name = 104, attrs = 105
    }

    private enum Status: UInt32 {
        case ok = 0, eof = 1, noSuchFile = 2, permissionDenied = 3
    }

    private struct OpenFlags: OptionSet {
        let rawValue: UInt32
        static let read = OpenFlags(rawValue: 0x01)
        static let write = OpenFlags(rawValue: 0x02)
        static let create = OpenFlags(rawValue: 0x08)
        static let truncate = OpenFlags(rawValue: 0x10)
    }

    /// Request size and how many requests may be in flight: what OpenSSH's sftp uses.
    static let chunkSize = 32 * 1024
    static let window = 64

    private let process = Process()
    private let stdinFD: Int32
    private let stdoutFD: Int32
    private let stderrPipe = Pipe()
    private var nextID: UInt32 = 1
    private var closed = false

    init(executable: String, arguments: [String]) throws {
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = stderrPipe
        stdinFD = input.fileHandleForWriting.fileDescriptor
        stdoutFD = output.fileHandleForReading.fileDescriptor
        // A write after ssh exits must fail with EPIPE, not kill the app.
        _ = fcntl(stdinFD, F_SETNOSIGPIPE, 1)
        try process.run()

        do {
            var w = Writer()
            w.u32(3)
            try send(.initialize, w.data)
            let (type, _) = try readPacket()
            guard type == Packet.version.rawValue else {
                throw SFTPError(message: String(localized: "The server did not start SFTP."))
            }
        } catch {
            throw failure(error)
        }
    }

    deinit { close() }

    func close() {
        guard !closed else { return }
        closed = true
        if process.isRunning { process.terminate() }
    }

    /// ssh's own complaint is the useful part when the channel never comes up.
    private func failure(_ error: Error) -> Error {
        close()
        process.waitUntilExit()
        let text = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return SFTPError(message: text) }
        return error
    }

    // MARK: - Operations

    func realpath(_ path: String) throws -> String {
        let (type, r) = try request(.realpath) { $0.string(path) }
        let names = try parseNames(type, r)
        guard let first = names.first else { throw SFTPError(message: String(localized: "No path was returned.")) }
        return first.name
    }

    func stat(_ path: String) throws -> SFTPAttributes {
        let (type, r) = try request(.stat) { $0.string(path) }
        return try parseAttrs(type, r)
    }

    /// Nil when nothing exists at `path`.
    func statIfExists(_ path: String) throws -> SFTPAttributes? {
        do { return try stat(path) } catch let e as SFTPError where e.code == Status.noSuchFile.rawValue {
            return nil
        }
    }

    func list(_ path: String) throws -> [SFTPName] {
        let (type, r) = try request(.opendir) { $0.string(path) }
        let handle = try parseHandle(type, r)
        defer { try? closeHandle(handle) }
        var all: [SFTPName] = []
        while true {
            let (type, r) = try request(.readdir) { $0.bytes(handle) }
            if type == Packet.status.rawValue {
                var r = r
                if try r.u32() == Status.eof.rawValue { break }
            }
            all += try parseNames(type, r).filter { $0.name != "." && $0.name != ".." }
        }
        return all
    }

    func mkdir(_ path: String) throws {
        let (type, r) = try request(.mkdir) { w in w.string(path); w.u32(0) }
        try expectOK(type, r)
    }

    func remove(_ path: String) throws {
        let (type, r) = try request(.remove) { $0.string(path) }
        try expectOK(type, r)
    }

    // MARK: - Transfers

    /// Copies a remote file to `local`, keeping up to `window` reads in flight.
    func download(_ remote: String, to local: URL,
                  progress: (Int) -> Void, isCancelled: () -> Bool) throws {
        let handle = try open(remote, .read)
        defer { try? closeHandle(handle) }
        let size = (try? fstat(handle))?.size

        guard FileManager.default.createFile(atPath: local.path, contents: nil) else {
            throw SFTPError(message: String(localized: "Could not create \(local.path)."))
        }
        let file = try FileHandle(forWritingTo: local)
        defer { try? file.close() }

        var outstanding: [UInt32: (offset: UInt64, length: UInt32)] = [:]
        var next: UInt64 = 0
        var eof = false
        var pendingError: Error?

        func issue(_ offset: UInt64, _ length: UInt32) throws {
            var w = Writer()
            w.bytes(handle); w.u64(offset); w.u32(length)
            outstanding[try send(.read, body: w.data)] = (offset, length)
        }

        while true {
            while !eof && pendingError == nil && !isCancelled() && outstanding.count < Self.window
                    && (size == nil || next < size!) {
                try issue(next, UInt32(Self.chunkSize))
                next += UInt64(Self.chunkSize)
            }
            if outstanding.isEmpty { break }
            let (type, id, r) = try readResponse()
            guard let req = outstanding.removeValue(forKey: id) else { continue }
            var reader = r
            if type == Packet.data.rawValue {
                let data = try reader.bytes()
                try file.seek(toOffset: req.offset)
                file.write(data)
                progress(data.count)
                // A short read: ask again for the rest of that range.
                if data.count < req.length && !data.isEmpty && pendingError == nil && !isCancelled() {
                    try issue(req.offset + UInt64(data.count), req.length - UInt32(data.count))
                }
            } else if type == Packet.status.rawValue {
                let code = try reader.u32()
                if code == Status.eof.rawValue { eof = true }
                else if pendingError == nil { pendingError = statusError(code, &reader) }
            }
        }
        if let pendingError { throw pendingError }
        if isCancelled() { throw SFTPError.cancelled }
    }

    /// Copies `local` to a remote file, replacing it, keeping up to `window` writes in flight.
    func upload(_ local: URL, to remote: String,
                progress: (Int) -> Void, isCancelled: () -> Bool) throws {
        let file = try FileHandle(forReadingFrom: local)
        defer { try? file.close() }
        let handle = try open(remote, [.write, .create, .truncate])
        defer { try? closeHandle(handle) }

        var outstanding: [UInt32: Int] = [:]
        var offset: UInt64 = 0
        var done = false
        var pendingError: Error?

        while true {
            while !done && pendingError == nil && !isCancelled() && outstanding.count < Self.window {
                let chunk = file.readData(ofLength: Self.chunkSize)
                if chunk.isEmpty { done = true; break }
                var w = Writer()
                w.bytes(handle); w.u64(offset); w.bytes(chunk)
                outstanding[try send(.write, body: w.data)] = chunk.count
                offset += UInt64(chunk.count)
            }
            if outstanding.isEmpty { break }
            let (type, id, r) = try readResponse()
            guard let length = outstanding.removeValue(forKey: id) else { continue }
            var reader = r
            guard type == Packet.status.rawValue else { continue }
            let code = try reader.u32()
            if code == Status.ok.rawValue { progress(length) }
            else if pendingError == nil { pendingError = statusError(code, &reader) }
        }
        if let pendingError { throw pendingError }
        if isCancelled() { throw SFTPError.cancelled }
    }

    // MARK: - Handles

    private func open(_ path: String, _ flags: OpenFlags) throws -> Data {
        let (type, r) = try request(.open) { w in w.string(path); w.u32(flags.rawValue); w.u32(0) }
        return try parseHandle(type, r)
    }

    private func fstat(_ handle: Data) throws -> SFTPAttributes {
        let (type, r) = try request(.fstat) { $0.bytes(handle) }
        return try parseAttrs(type, r)
    }

    private func closeHandle(_ handle: Data) throws {
        let (type, r) = try request(.close) { $0.bytes(handle) }
        try expectOK(type, r)
    }

    // MARK: - Responses

    private func expectOK(_ type: UInt8, _ r: Reader) throws {
        var r = r
        guard type == Packet.status.rawValue else { throw unexpected() }
        let code = try r.u32()
        if code != Status.ok.rawValue { throw statusError(code, &r) }
    }

    private func parseHandle(_ type: UInt8, _ r: Reader) throws -> Data {
        var r = r
        if type == Packet.handle.rawValue { return try r.bytes() }
        throw try errorFrom(type, &r)
    }

    private func parseAttrs(_ type: UInt8, _ r: Reader) throws -> SFTPAttributes {
        var r = r
        if type == Packet.attrs.rawValue { return try r.attributes() }
        throw try errorFrom(type, &r)
    }

    private func parseNames(_ type: UInt8, _ r: Reader) throws -> [SFTPName] {
        var r = r
        guard type == Packet.name.rawValue else { throw try errorFrom(type, &r) }
        let count = try r.u32()
        var names: [SFTPName] = []
        for _ in 0..<count {
            let name = String(decoding: try r.bytes(), as: UTF8.self)
            _ = try r.bytes()   // longname
            names.append(SFTPName(name: name, attributes: try r.attributes()))
        }
        return names
    }

    private func errorFrom(_ type: UInt8, _ r: inout Reader) throws -> Error {
        guard type == Packet.status.rawValue else { return unexpected() }
        return statusError(try r.u32(), &r)
    }

    private func statusError(_ code: UInt32, _ r: inout Reader) -> SFTPError {
        let text = (try? r.bytes()).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let message: String
        switch Status(rawValue: code) {
        case .noSuchFile: message = String(localized: "No such file or folder.")
        case .permissionDenied: message = String(localized: "Permission denied.")
        default: message = text.isEmpty ? String(localized: "The server reported error \(code).") : text
        }
        return SFTPError(message: message, code: code)
    }

    private func unexpected() -> SFTPError {
        SFTPError(message: String(localized: "The server sent an unexpected reply."))
    }

    // MARK: - Wire

    /// Sends one request and reads its reply. Only for use with nothing else in flight.
    private func request(_ type: Packet, _ build: (inout Writer) -> Void) throws -> (UInt8, Reader) {
        var w = Writer()
        build(&w)
        let id = try send(type, body: w.data)
        while true {
            let (replyType, replyID, reader) = try readResponse()
            if replyID == id { return (replyType, reader) }
        }
    }

    @discardableResult
    private func send(_ type: Packet, body: Data) throws -> UInt32 {
        let id = nextID
        nextID &+= 1
        var w = Writer()
        w.u32(id)
        w.data.append(body)
        try send(type, w.data)
        return id
    }

    private func send(_ type: Packet, _ payload: Data) throws {
        var w = Writer()
        w.u32(UInt32(payload.count + 1))
        w.u8(type.rawValue)
        w.data.append(payload)
        try w.data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(stdinFD, raw.baseAddress! + sent, raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SFTPError(message: String(localized: "The SFTP connection closed."))
                }
                sent += n
            }
        }
    }

    private func readResponse() throws -> (UInt8, UInt32, Reader) {
        let (type, payload) = try readPacket()
        var r = Reader(data: payload)
        return (type, try r.u32(), r)
    }

    private func readPacket() throws -> (UInt8, Data) {
        let header = try readExactly(4)
        let length = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard length >= 1, length < 16 * 1024 * 1024 else {
            throw SFTPError(message: String(localized: "The server sent a malformed packet."))
        }
        let body = try readExactly(Int(length))
        return (body[body.startIndex], body.dropFirst())
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var got = 0
        try data.withUnsafeMutableBytes { raw in
            while got < count {
                let n = Darwin.read(stdoutFD, raw.baseAddress! + got, count - got)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { throw SFTPError(message: String(localized: "The SFTP connection closed.")) }
                got += n
            }
        }
        return data
    }
}

// MARK: - Encoding

private struct Writer {
    var data = Data()

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func bytes(_ v: Data) { u32(UInt32(v.count)); data.append(v) }
    mutating func string(_ v: String) { bytes(Data(v.utf8)) }
}

private struct Reader {
    let data: Data
    var offset: Int

    init(data: Data) {
        self.data = data
        offset = data.startIndex
    }

    private mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, offset + n <= data.endIndex else {
            throw SFTPError(message: String(localized: "The server sent a truncated reply."))
        }
        defer { offset += n }
        return data[offset..<offset + n]
    }

    mutating func u32() throws -> UInt32 {
        try take(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func u64() throws -> UInt64 {
        try take(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func bytes() throws -> Data {
        Data(try take(Int(try u32())))
    }

    mutating func attributes() throws -> SFTPAttributes {
        let flags = try u32()
        var a = SFTPAttributes()
        if flags & 0x1 != 0 { a.size = try u64() }
        if flags & 0x2 != 0 { _ = try u32(); _ = try u32() }   // uid, gid
        if flags & 0x4 != 0 { a.permissions = try u32() }
        if flags & 0x8 != 0 {
            _ = try u32()   // atime
            a.modified = Date(timeIntervalSince1970: TimeInterval(try u32()))
        }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try u32()) { _ = try bytes(); _ = try bytes() }
        }
        return a
    }
}
