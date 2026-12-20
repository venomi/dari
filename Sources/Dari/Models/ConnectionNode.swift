import Foundation

enum MRNGProtocol: String, CaseIterable, Identifiable {
    case RDP, VNC, SSH1, SSH2, Android, Telnet, Rlogin, RAW, HTTP, HTTPS, PowerShell, ARD, Terminal, WSL, AnyDesk, IntApp

    var id: String { rawValue }

    /// The `Protocol` attribute written to files. mRemoteNG has no Android
    /// protocol and would refuse the file, so Android connections are saved as RAW
    /// with a `DariProtocol` attribute that this app reads back.
    var fileValue: String { self == .Android ? MRNGProtocol.RAW.rawValue : rawValue }

    var defaultPort: Int {
        switch self {
        case .RDP: return 3389
        case .VNC, .ARD: return 5900
        case .SSH1, .SSH2: return 22
        case .Telnet, .RAW: return 23
        case .Rlogin: return 513
        case .Android: return 5555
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
        case .Android: return "smartphone"
        default: return "network"
        }
    }
}

enum RDPColors: String { case Colors256, Colors15Bit, Colors16Bit, Colors24Bit, Colors32Bit }
enum RDPResolution: String { case SmartSize, FitToWindow, Fullscreen }
enum RDGatewayUsage: String { case Never, Always, Detect }
/// The desktop an RDP session connects to, for the keys that differ between
/// Windows and Linux (GNOME Remote Desktop):
/// - Han/Eng (right ⌘ tapped alone, the Korean keyboard's Han/Eng key, Caps Lock
///   when set to switch). Windows takes right Alt with the Korean keyboard it is
///   told about; GNOME Remote Desktop does not pass right Alt or the Hangul key on
///   to ibus-hangul, whose other default switch is Shift+Space.
/// - ⌘C. Ctrl+C copies on Windows, but in a Linux terminal it stops the running
///   command; Ctrl+Insert copies in terminals and in other Linux apps.
/// Not part of mRemoteNG's file format.
enum RDPRemoteOS: String, CaseIterable, Identifiable {
    case Windows, Linux

    var id: String { rawValue }
    var title: String {
        switch self {
        case .Windows: return "Windows"
        case .Linux: return "Linux (GNOME)"
        }
    }
}

/// Video codec of an Android session. Not part of mRemoteNG's file format.
enum AndroidVideoCodec: String, CaseIterable, Identifiable {
    case h264, h265

    var id: String { rawValue }
    var title: String {
        switch self {
        case .h264: return "H.264"
        case .h265: return String(localized: "H.265 (sharper, needs a newer phone)")
        }
    }
}

/// Choices offered for an Android session's picture.
enum AndroidSettings {
    /// Longest side in pixels; 0 is the phone's own resolution.
    static let maxSizes = [0, 2560, 1920, 1600, 1280, 1024, 800]
    /// Mbit/s.
    static let bitRates = [2, 4, 8, 16, 24, 32]

    static func maxSizeTitle(_ size: Int) -> String {
        size == 0 ? String(localized: "Phone's Resolution") : String(localized: "Up to \(size) px")
    }
}

enum RedirectSound: String { case BringToThisComputer, LeaveAtRemoteComputer, DoNotPlay }

/// mRemoteNG's VNC compression setting. `CompNone` leaves the level to the engine.
enum VNCCompression: String, CaseIterable, Identifiable {
    case CompNone, Comp0, Comp1, Comp2, Comp3, Comp4, Comp5, Comp6, Comp7, Comp8, Comp9

    var id: String { rawValue }
    /// Compression level 0-9, or nil for the default.
    var level: Int? { self == .CompNone ? nil : Int(rawValue.dropFirst(4)) }
    var title: String { level.map { String(localized: "Level \($0)") } ?? String(localized: "Default") }
}

/// mRemoteNG's VNC encoding setting. `EncHextile` is the value every connection
/// has unless it was changed, so it means "pick the best the server offers".
enum VNCEncoding: String, CaseIterable, Identifiable {
    case EncHextile, EncTight, EncZRLE, EncZlib, EncZLibHex, EncCorre, EncRRE, EncRaw

    var id: String { rawValue }
    /// LibVNCClient's name for the preferred encoding, or nil for automatic.
    var engineName: String? {
        switch self {
        case .EncHextile: return nil
        case .EncTight: return "tight"
        case .EncZRLE: return "zrle"
        case .EncZlib: return "zlib"
        case .EncZLibHex: return "zlibhex"
        case .EncCorre: return "corre"
        case .EncRRE: return "rre"
        case .EncRaw: return "raw"
        }
    }
    var title: String {
        switch self {
        case .EncHextile: return String(localized: "Automatic")
        case .EncTight: return "Tight"
        case .EncZRLE: return "ZRLE"
        case .EncZlib: return "Zlib"
        case .EncZLibHex: return "ZlibHex"
        case .EncCorre: return "CoRRE"
        case .EncRRE: return "RRE"
        case .EncRaw: return "Raw"
        }
    }
}

/// VNC colour depth. mRemoteNG only knows `ColNormal` and `Col8Bit`; `Col16Bit`
/// is this app's own and is saved as `ColNormal` plus a `VNC16BitColor` attribute.
enum VNCColors: String, CaseIterable, Identifiable {
    case ColNormal, Col16Bit, Col8Bit

    var id: String { rawValue }
    /// Bits per pixel asked of the server.
    var depth: Int {
        switch self {
        case .ColNormal: return 32
        case .Col16Bit: return 16
        case .Col8Bit: return 8
        }
    }
    var title: String {
        switch self {
        case .ColNormal: return String(localized: "Full Color")
        case .Col16Bit: return String(localized: "Thousands (16-bit)")
        case .Col8Bit: return String(localized: "256 Colors")
        }
    }
    /// The value mRemoteNG's `VNCColors` attribute takes.
    var fileValue: String { self == .Col8Bit ? "Col8Bit" : "ColNormal" }
}

/// JPEG quality of the Tight encoding. Not part of mRemoteNG's file format.
enum VNCImageQuality: String, CaseIterable, Identifiable {
    case Fast, Balanced, High

    var id: String { rawValue }
    /// Tight JPEG quality level, 0-9.
    var jpegQuality: Int {
        switch self {
        case .Fast: return 2
        case .Balanced: return 5
        case .High: return 8
        }
    }
    var title: String {
        switch self {
        case .Fast: return String(localized: "Fast")
        case .Balanced: return String(localized: "Balanced")
        case .High: return String(localized: "High")
        }
    }
}

final class ConnectionNode: ObservableObject, Identifiable {
    var id: String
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
    var rdpRemoteOS: RDPRemoteOS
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
    var vncCompression: VNCCompression
    var vncEncoding: VNCEncoding
    var vncColors: VNCColors
    var vncImageQuality: VNCImageQuality

    // SSH
    var puttySession: String
    var sshOptions: String

    // Android (this app's own attributes). View Only and Clipboard use the VNC
    // and RDP settings of the same name.
    /// The guid a paired phone advertises over mDNS ("adb-<serial>-<random>"),
    /// which finds it after its address or port changed.
    var androidDeviceID: String
    /// Longest side of the picture in pixels; 0 keeps the phone's resolution.
    var androidMaxSize: Int
    /// Video bit rate in Mbit/s.
    var androidBitRate: Int
    var androidVideoCodec: AndroidVideoCodec
    var androidAudio: Bool
    /// Turns the phone's own screen off while it is mirrored.
    var androidScreenOff: Bool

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
        self.rdpRemoteOS = .Windows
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
        self.vncCompression = .CompNone
        self.vncEncoding = .EncHextile
        self.vncColors = .ColNormal
        self.vncImageQuality = .High

        self.puttySession = "Default Settings"
        self.sshOptions = ""

        self.androidDeviceID = ""
        self.androidMaxSize = 0
        self.androidBitRate = 8
        self.androidVideoCodec = .h264
        self.androidAudio = true
        self.androidScreenOff = false

        self.macAddress = ""
        self.userField = ""
        self.preExtApp = ""
        self.postExtApp = ""
        self.startProgram = ""
        self.favorite = false
    }
}

extension ConnectionNode {
    /// Whether there is something to connect to: a host, or a paired Android phone.
    var hasConnectionTarget: Bool {
        !hostname.isEmpty || (protocol_ == .Android && !androidDeviceID.isEmpty)
    }
}
