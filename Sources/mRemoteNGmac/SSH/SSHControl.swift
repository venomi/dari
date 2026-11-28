import Foundation

/// One SSH tab's shared connection. The terminal's ssh becomes an OpenSSH control
/// master, and file transfers ride on it as extra channels: no second sign-in, and
/// the same keys, agent and ~/.ssh/config.
///
/// ControlPersist moves the master to the background once signed in, so the
/// terminal's own ssh is a client like the others and ends with the remote shell
/// even while the file panel is open. The tab ends the master itself; the timeout
/// only covers the app quitting without doing so.
struct SSHControl {
    let socketPath: String
    let hostname: String
    let username: String
    let port: Int

    static let sshPath = "/usr/bin/ssh"

    /// A new, unused socket path. Unix socket paths are limited to 104 bytes, so it
    /// lives in a short per-user folder rather than the app's caches.
    init(node: ConnectionNode) {
        let folder = "/tmp/mremoteng-\(getuid())"
        mkdir(folder, 0o700)
        chmod(folder, 0o700)
        let name = UUID().uuidString.prefix(8).lowercased()
        socketPath = "\(folder)/\(name)"
        unlink(socketPath)
        hostname = node.hostname
        username = node.username
        port = node.port
    }

    /// Options for the terminal's ssh.
    var masterOptions: [String] {
        ["-o", "ControlMaster=auto",
         "-o", "ControlPath=\(socketPath)",
         "-o", "ControlPersist=30"]
    }

    /// Options for a client that must use the master and never prompt.
    private func clientArguments(_ extra: [String]) -> [String] {
        var args = ["-S", socketPath, "-o", "ControlMaster=no", "-o", "BatchMode=yes", "-T"]
        if port > 0 && port != 22 { args += ["-p", String(port)] }
        if !username.isEmpty { args += ["-l", username] }
        return args + extra
    }

    var sftpArguments: [String] { clientArguments(["-s", "--", hostname, "sftp"]) }

    func openSFTP() throws -> SFTPClient {
        try SFTPClient(executable: Self.sshPath, arguments: sftpArguments)
    }

    /// True once the sign-in is done and the master accepts clients.
    func isReady() -> Bool {
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        return run(["-S", socketPath, "-O", "check", "--", hostname]).status == 0
    }

    /// The remote machine's own name, to tell its OSC 7 reports from those of a
    /// machine reached from it with a nested ssh.
    func remoteHostName() -> String? {
        let result = run(clientArguments(["--", hostname, "uname -n"]))
        let name = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0 && !name.isEmpty ? name : nil
    }

    /// Ends the master, and with it every channel on it.
    func exit() {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        _ = run(["-S", socketPath, "-O", "exit", "--", hostname])
        unlink(socketPath)
    }

    private func run(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.sshPath)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "") }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// Paths on the server are POSIX paths, whatever the Mac's conventions.
enum RemotePath {
    static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    static func parent(of path: String) -> String {
        guard path != "/" else { return "/" }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<slash])
        return parent.isEmpty ? "/" : parent
    }

    static func name(of path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
