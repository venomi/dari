import Foundation
import AppKit

enum LaunchError: Error, LocalizedError {
    case noHostname
    case unsupportedProtocol(String)
    case appNotInstalled(String)
    case scriptFailed(String)

    var errorDescription: String? {
        switch self {
        case .noHostname: return "No hostname specified"
        case .unsupportedProtocol(let p): return "Protocol \(p) is not supported on macOS"
        case .appNotInstalled(let a): return "\(a) is not installed"
        case .scriptFailed(let e): return "Launch failed: \(e)"
        }
    }
}

struct ConnectionLauncher {

    static func launch(_ node: ConnectionNode) throws {
        guard !node.hostname.isEmpty || localProtocol(node.protocol_) else {
            throw LaunchError.noHostname
        }

        switch node.protocol_ {
        case .RDP:
            try launchRDP(node)
        case .VNC, .ARD:
            try launchVNC(node)
        case .SSH2, .SSH1:
            try launchSSH(node)
        case .Telnet:
            try launchTelnet(node)
        case .Rlogin:
            try launchRlogin(node)
        case .HTTP:
            try openInBrowser("http://\(node.hostname):\(node.port)")
        case .HTTPS:
            try openInBrowser("https://\(node.hostname):\(node.port)")
        case .PowerShell:
            try launchPowerShell(node)
        case .Terminal, .WSL:
            try launchTerminal(node)
        case .RAW:
            try launchRaw(node)
        case .AnyDesk:
            try launchAnyDesk(node)
        case .IntApp:
            throw LaunchError.unsupportedProtocol("IntApp")
        }
    }

    // MARK: - RDP

    private static func launchRDP(_ node: ConnectionNode) throws {
        // Sessions run inside the app via the embedded FreeRDP engine.
        try RDPSessionManager.shared.connect(node)
    }

    /// Hands the connection to Microsoft's Windows App via a generated .rdp file.
    static func launchRDPInWindowsApp(_ node: ConnectionNode) throws {
        let rdpContent = buildRDPFile(node)
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mremote_\(node.id).rdp")

        try rdpContent.write(to: tmpURL, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(tmpURL)
        // Clean up after a short delay so the app has time to read the file
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    private static func buildRDPFile(_ node: ConnectionNode) -> String {
        var lines: [String] = []
        lines.append("full address:s:\(node.hostname):\(node.port)")

        if !node.username.isEmpty {
            let user = node.domain.isEmpty ? node.username : "\(node.domain)\\\(node.username)"
            lines.append("username:s:\(user)")
        }

        lines.append("authentication level:i:\(rdpAuthLevel(node.rdpAuthenticationLevel))")
        lines.append("prompt for credentials:i:0")
        lines.append("negotiate security layer:i:1")
        lines.append("administrative session:i:\(node.connectToConsole ? 1 : 0)")
        lines.append("enablecredsspsupport:i:\(node.useCredSsp ? 1 : 0)")

        // Display
        switch node.resolution {
        case .Fullscreen:
            lines.append("screen mode id:i:2")
        case .FitToWindow, .SmartSize:
            lines.append("screen mode id:i:1")
            lines.append("smart sizing:i:1")
        }

        // Redirection
        lines.append("redirectclipboard:i:\(node.redirectClipboard ? 1 : 0)")
        lines.append("redirectdrives:i:\(node.redirectDiskDrives ? 1 : 0)")
        lines.append("redirectprinters:i:\(node.redirectPrinters ? 1 : 0)")
        lines.append("redirectcomports:i:\(node.redirectPorts ? 1 : 0)")
        lines.append("redirectsmartcards:i:\(node.redirectSmartCards ? 1 : 0)")

        // Audio
        switch node.redirectSound {
        case .BringToThisComputer: lines.append("audiomode:i:0")
        case .LeaveAtRemoteComputer: lines.append("audiomode:i:1")
        case .DoNotPlay: lines.append("audiomode:i:2")
        }

        // Gateway
        if node.rdGatewayUsageMethod != .Never, !node.rdGatewayHostname.isEmpty {
            lines.append("gatewayhostname:s:\(node.rdGatewayHostname)")
            lines.append("gatewayusagemethod:i:\(node.rdGatewayUsageMethod == .Always ? 1 : 2)")
            lines.append("gatewaycredentialssource:i:0")
            if !node.rdGatewayUsername.isEmpty {
                lines.append("gatewayusername:s:\(node.rdGatewayUsername)")
            }
            if !node.rdGatewayDomain.isEmpty {
                lines.append("gatewaydomain:s:\(node.rdGatewayDomain)")
            }
        }

        // Load balancing
        if !node.loadBalanceInfo.isEmpty {
            lines.append("loadbalanceinfo:s:\(node.loadBalanceInfo)")
        }

        // Remote app
        if !node.startProgram.isEmpty {
            lines.append("remoteapplicationprogram:s:\(node.startProgram)")
            lines.append("remoteapplicationmode:i:1")
        }

        // Performance
        lines.append("disable wallpaper:i:\(node.displayWallpaper ? 0 : 1)")
        lines.append("allow desktop composition:i:\(node.enableDesktopComposition ? 1 : 0)")
        lines.append("allow font smoothing:i:\(node.enableFontSmoothing ? 1 : 0)")
        lines.append("disable themes:i:\(node.displayThemes ? 0 : 1)")
        lines.append("bitmapcachepersistenable:i:\(node.cacheBitmaps ? 1 : 0)")

        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func rdpAuthLevel(_ level: String) -> Int {
        switch level {
        case "FullAuth": return 2
        case "NoAuth": return 0
        default: return 1  // WarnAuth
        }
    }

    // MARK: - VNC / ARD

    private static func launchVNC(_ node: ConnectionNode) throws {
        // macOS has built-in VNC via Screen Sharing (vnc:// URL)
        let urlString = "vnc://\(node.hostname):\(node.port)"
        try openURL(urlString)
    }

    // MARK: - SSH

    private static func launchSSH(_ node: ConnectionNode) throws {
        var cmd = "ssh"
        if node.port != 22 { cmd += " -p \(node.port)" }
        if !node.username.isEmpty { cmd += " \(shellEscape(node.username))@\(shellEscape(node.hostname))" }
        else { cmd += " \(shellEscape(node.hostname))" }
        if !node.sshOptions.isEmpty { cmd = "\(node.sshOptions) \(cmd)" }

        try openInTerminal(cmd)
    }

    // MARK: - Telnet

    private static func launchTelnet(_ node: ConnectionNode) throws {
        let cmd = "telnet \(shellEscape(node.hostname)) \(node.port)"
        try openInTerminal(cmd)
    }

    // MARK: - Rlogin

    private static func launchRlogin(_ node: ConnectionNode) throws {
        var cmd = "rlogin \(shellEscape(node.hostname))"
        if !node.username.isEmpty { cmd += " -l \(shellEscape(node.username))" }
        try openInTerminal(cmd)
    }

    // MARK: - RAW socket

    private static func launchRaw(_ node: ConnectionNode) throws {
        let cmd = "nc \(shellEscape(node.hostname)) \(node.port)"
        try openInTerminal(cmd)
    }

    // MARK: - PowerShell

    private static func launchPowerShell(_ node: ConnectionNode) throws {
        // Check for pwsh (PowerShell 7+)
        if FileManager.default.fileExists(atPath: "/usr/local/bin/pwsh") ||
           FileManager.default.fileExists(atPath: "/opt/homebrew/bin/pwsh") {
            let cmd = "pwsh"
            try openInTerminal(cmd)
        } else {
            throw LaunchError.appNotInstalled("PowerShell (pwsh) — install via Homebrew: brew install --cask powershell")
        }
    }

    // MARK: - Terminal (local)

    private static func launchTerminal(_ node: ConnectionNode) throws {
        try openInTerminal("")
    }

    // MARK: - AnyDesk

    private static func launchAnyDesk(_ node: ConnectionNode) throws {
        let anyDeskURL = URL(fileURLWithPath: "/Applications/AnyDesk.app")
        guard FileManager.default.fileExists(atPath: anyDeskURL.path) else {
            throw LaunchError.appNotInstalled("AnyDesk")
        }
        NSWorkspace.shared.open(anyDeskURL)
    }

    // MARK: - Helpers

    static func openInTerminal(_ command: String) throws {
        let script: String
        if command.isEmpty {
            script = """
            tell application "Terminal"
                activate
                do script ""
            end tell
            """
        } else {
            let escaped = command.replacingOccurrences(of: "\"", with: "\\\"")
            script = """
            tell application "Terminal"
                activate
                do script "\(escaped)"
            end tell
            """
        }

        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let err = error {
            throw LaunchError.scriptFailed(err.description)
        }
    }

    private static func openInBrowser(_ urlString: String) throws {
        try openURL(urlString)
    }

    private static func openURL(_ urlString: String) throws {
        guard let url = URL(string: urlString) else {
            throw LaunchError.scriptFailed("Invalid URL: \(urlString)")
        }
        NSWorkspace.shared.open(url)
    }

    private static func localProtocol(_ proto: MRNGProtocol) -> Bool {
        [MRNGProtocol.PowerShell, .Terminal, .WSL].contains(proto)
    }

    private static func shellEscape(_ s: String) -> String {
        "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
