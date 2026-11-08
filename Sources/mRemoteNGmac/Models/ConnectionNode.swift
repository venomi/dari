import Foundation

enum MRNGProtocol: String, CaseIterable, Identifiable {
    case RDP, VNC, SSH1, SSH2, Telnet, Rlogin, RAW, HTTP, HTTPS, PowerShell, ARD, Terminal, WSL, AnyDesk, IntApp

    var id: String { rawValue }

    var defaultPort: Int {
        switch self {
        case .RDP: return 3389
        case .VNC: return 5900
        case .SSH1, .SSH2: return 22
        case .Telnet, .RAW: return 23
        case .Rlogin: return 513
        case .HTTP: return 80
        case .HTTPS: return 443
        default: return 0
        }
    }

    var icon: String {
        switch self {
        case .RDP: return "desktopcomputer"
        case .VNC, .ARD: return "tv"
        case .SSH1, .SSH2: return "terminal"
        case .Telnet, .Rlogin, .RAW: return "terminal.fill"
        case .HTTP: return "globe"
        case .HTTPS: return "lock.shield"
        case .PowerShell: return "terminal.fill"
        default: return "network"
        }
    }
}

enum RDPColors: String { case Colors256, Colors15Bit, Colors16Bit, Colors24Bit, Colors32Bit }
enum RDPResolution: String { case SmartSize, FitToWindow, Fullscreen }
enum RDGatewayUsage: String { case Never, Always, Detect }
enum RedirectSound: String { case BringToThisComputer, LeaveAtRemoteComputer, DoNotPlay }

final class ConnectionNode: ObservableObject, Identifiable {
    let id: String
    var name: String
    var description: String
    var icon: String
    var panel: String
    var isFolder: Bool
    var isExpanded: Bool
    var isRootGroup: Bool
    var children: [ConnectionNode]

    // Connection details
    var hostname: String
    var protocol_: MRNGProtocol
    var port: Int
    var username: String
    var password: String  // decrypted at load time
    var domain: String

    // RDP
    var colors: RDPColors
    var resolution: RDPResolution
    var automaticResize: Bool
    var displayWallpaper: Bool
    var displayThemes: Bool
    var enableFontSmoothing: Bool
    var enableDesktopComposition: Bool
    var cacheBitmaps: Bool
    var connectToConsole: Bool
    var useCredSsp: Bool
    var rdpAuthenticationLevel: String
    var loadBalanceInfo: String
    var redirectDiskDrives: Bool
    var redirectPorts: Bool
    var redirectPrinters: Bool
    var redirectClipboard: Bool
    var redirectSmartCards: Bool
    var redirectSound: RedirectSound
    var redirectKeys: Bool

    // RDP Gateway
    var rdGatewayUsageMethod: RDGatewayUsage
    var rdGatewayHostname: String
    var rdGatewayUsername: String
    var rdGatewayPassword: String
    var rdGatewayDomain: String

    // VNC
    var vncAuthMode: String
    var vncViewOnly: Bool
    var vncProxyType: String
    var vncProxyIP: String
    var vncProxyPort: Int

    // SSH
    var puttySession: String
    var sshOptions: String

    // Misc
    var macAddress: String
    var userField: String
    var preExtApp: String
    var postExtApp: String
    var startProgram: String
    var favorite: Bool

    weak var parent: ConnectionNode?

    init(
        id: String = UUID().uuidString,
        name: String = "",
        isFolder: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = ""
        self.icon = "mRemoteNG"
        self.panel = "General"
        self.isFolder = isFolder
        self.isExpanded = true
        self.isRootGroup = false
        self.children = []

        self.hostname = ""
        self.protocol_ = .RDP
        self.port = MRNGProtocol.RDP.defaultPort
        self.username = ""
        self.password = ""
        self.domain = ""

        self.colors = .Colors32Bit
        self.resolution = .FitToWindow
        self.automaticResize = true
        self.displayWallpaper = false
        self.displayThemes = false
        self.enableFontSmoothing = true
        self.enableDesktopComposition = false
        self.cacheBitmaps = false
        self.connectToConsole = false
        self.useCredSsp = true
        self.rdpAuthenticationLevel = "WarnAuth"
        self.loadBalanceInfo = ""
        self.redirectDiskDrives = false
        self.redirectPorts = false
        self.redirectPrinters = false
        self.redirectClipboard = true
        self.redirectSmartCards = false
        self.redirectSound = .BringToThisComputer
        self.redirectKeys = false

        self.rdGatewayUsageMethod = .Never
        self.rdGatewayHostname = ""
        self.rdGatewayUsername = ""
        self.rdGatewayPassword = ""
        self.rdGatewayDomain = ""

        self.vncAuthMode = "AuthVNC"
        self.vncViewOnly = false
        self.vncProxyType = "ProxyNone"
        self.vncProxyIP = ""
        self.vncProxyPort = 0

        self.puttySession = "Default Settings"
        self.sshOptions = ""

        self.macAddress = ""
        self.userField = ""
        self.preExtApp = ""
        self.postExtApp = ""
        self.startProgram = ""
        self.favorite = false
    }
}
