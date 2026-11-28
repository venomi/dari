import SwiftUI

// Draft struct for safe editing
struct ConnectionDraft {
    var name: String
    var description: String
    var icon: String
    var panel: String
    var favorite: Bool
    var hostname: String
    var port: String
    var protocol_: MRNGProtocol
    var username: String
    var domain: String
    var password: String
    // RDP
    var colors: RDPColors
    var resolution: RDPResolution
    var rdpAuthLevel: String
    var connectToConsole: Bool
    var useCredSsp: Bool
    var rdpRemoteOS: RDPRemoteOS
    var displayWallpaper: Bool
    var displayThemes: Bool
    var enableFontSmoothing: Bool
    var enableDesktopComposition: Bool
    var redirectClipboard: Bool
    var redirectDiskDrives: Bool
    var redirectPrinters: Bool
    var redirectPorts: Bool
    var redirectSmartCards: Bool
    var redirectSound: RedirectSound
    var startProgram: String
    // Gateway
    var rdGatewayUsage: RDGatewayUsage
    var rdGatewayHostname: String
    var rdGatewayUsername: String
    var rdGatewayPassword: String
    var rdGatewayDomain: String
    // VNC
    var vncAuthMode: String
    var vncViewOnly: Bool
    var automaticResize: Bool
    var vncEncoding: VNCEncoding
    var vncCompression: VNCCompression
    var vncColors: VNCColors
    var vncImageQuality: VNCImageQuality
    // SSH
    var sshOptions: String
    // Misc
    var macAddress: String
    var userField: String

    init(from node: ConnectionNode) {
        name = node.name
        description = node.description
        icon = node.icon
        panel = node.panel
        favorite = node.favorite
        hostname = node.hostname
        port = String(node.port)
        protocol_ = node.protocol_
        username = node.username
        domain = node.domain
        password = node.password
        colors = node.colors
        resolution = node.resolution
        rdpAuthLevel = node.rdpAuthenticationLevel
        connectToConsole = node.connectToConsole
        useCredSsp = node.useCredSsp
        rdpRemoteOS = node.rdpRemoteOS
        displayWallpaper = node.displayWallpaper
        displayThemes = node.displayThemes
        enableFontSmoothing = node.enableFontSmoothing
        enableDesktopComposition = node.enableDesktopComposition
        redirectClipboard = node.redirectClipboard
        redirectDiskDrives = node.redirectDiskDrives
        redirectPrinters = node.redirectPrinters
        redirectPorts = node.redirectPorts
        redirectSmartCards = node.redirectSmartCards
        redirectSound = node.redirectSound
        startProgram = node.startProgram
        rdGatewayUsage = node.rdGatewayUsageMethod
        rdGatewayHostname = node.rdGatewayHostname
        rdGatewayUsername = node.rdGatewayUsername
        rdGatewayPassword = node.rdGatewayPassword
        rdGatewayDomain = node.rdGatewayDomain
        vncAuthMode = node.vncAuthMode
        vncViewOnly = node.vncViewOnly
        automaticResize = node.automaticResize
        vncEncoding = node.vncEncoding
        vncCompression = node.vncCompression
        vncColors = node.vncColors
        vncImageQuality = node.vncImageQuality
        sshOptions = node.sshOptions
        macAddress = node.macAddress
        userField = node.userField
    }

    func apply(to node: ConnectionNode) {
        node.name = name
        node.description = description
        node.icon = icon
        node.panel = panel
        node.favorite = favorite
        node.hostname = hostname
        node.port = Int(port) ?? protocol_.defaultPort
        node.protocol_ = protocol_
        node.username = username
        node.domain = domain
        node.password = password
        node.colors = colors
        node.resolution = resolution
        node.rdpAuthenticationLevel = rdpAuthLevel
        node.connectToConsole = connectToConsole
        node.useCredSsp = useCredSsp
        node.rdpRemoteOS = rdpRemoteOS
        node.displayWallpaper = displayWallpaper
        node.displayThemes = displayThemes
        node.enableFontSmoothing = enableFontSmoothing
        node.enableDesktopComposition = enableDesktopComposition
        node.redirectClipboard = redirectClipboard
        node.redirectDiskDrives = redirectDiskDrives
        node.redirectPrinters = redirectPrinters
        node.redirectPorts = redirectPorts
        node.redirectSmartCards = redirectSmartCards
        node.redirectSound = redirectSound
        node.startProgram = startProgram
        node.rdGatewayUsageMethod = rdGatewayUsage
        node.rdGatewayHostname = rdGatewayHostname
        node.rdGatewayUsername = rdGatewayUsername
        node.rdGatewayPassword = rdGatewayPassword
        node.rdGatewayDomain = rdGatewayDomain
        node.vncAuthMode = vncAuthMode
        node.vncViewOnly = vncViewOnly
        node.automaticResize = automaticResize
        node.vncEncoding = vncEncoding
        node.vncCompression = vncCompression
        node.vncColors = vncColors
        node.vncImageQuality = vncImageQuality
        node.sshOptions = sshOptions
        node.macAddress = macAddress
        node.userField = userField
    }
}

struct ConnectionEditView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var state: AppState

    let request: ConnectionEditRequest
    @State private var draft: ConnectionDraft
    @State private var showPassword = false

    init(request: ConnectionEditRequest) {
        self.request = request
        _draft = State(initialValue: ConnectionDraft(from: request.node))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(request.isNew ? String(localized: "New Connection") : request.node.name)
                .font(.headline)
                .lineLimit(1)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

            Divider()

            // The form scrolls; the title and the buttons stay in view.
            Form {
                generalSection
                connectionSection
                credentialsSection
                if draft.protocol_ == .RDP {
                    rdpSection
                    rdpRedirectSection
                    rdpGatewaySection
                }
                if draft.protocol_ == .VNC || draft.protocol_ == .ARD {
                    vncSection
                }
                if draft.protocol_ == .SSH1 || draft.protocol_ == .SSH2 {
                    sshSection
                }
                advancedSection
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: sheetHeight)
    }

    /// A fixed height keeps the sheet on screen however many sections the protocol has.
    private var sheetHeight: CGFloat {
        let available = (NSScreen.main?.visibleFrame.height ?? 800) - 160
        return max(360, min(640, available))
    }

    // MARK: - Form sections

    private var generalSection: some View {
        Section("General") {
            TextField("Name", text: $draft.name)
            TextField("Description", text: $draft.description)
            Toggle("Favorite", isOn: $draft.favorite)
            TextField("Panel", text: $draft.panel)
        }
    }

    private var connectionSection: some View {
        Section("Connection") {
            Picker("Protocol", selection: $draft.protocol_) {
                ForEach(MRNGProtocol.allCases) { proto in
                    Text(proto.rawValue).tag(proto)
                }
            }
            .onChange(of: draft.protocol_) { newProto in
                draft.port = String(newProto.defaultPort)
            }
            TextField("Hostname", text: $draft.hostname)
            TextField("Port", text: $draft.port)
        }
    }

    private var credentialsSection: some View {
        Section("Credentials") {
            TextField("Username", text: $draft.username)
            TextField("Domain", text: $draft.domain)
            HStack {
                if showPassword {
                    TextField("Password", text: $draft.password)
                } else {
                    SecureField("Password", text: $draft.password)
                }
                Button {
                    showPassword.toggle()
                } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var rdpSection: some View {
        Section("RDP Display") {
            Picker("Colors", selection: $draft.colors) {
                Text("256 Colors").tag(RDPColors.Colors256)
                Text("15-bit").tag(RDPColors.Colors15Bit)
                Text("16-bit").tag(RDPColors.Colors16Bit)
                Text("24-bit").tag(RDPColors.Colors24Bit)
                Text("32-bit").tag(RDPColors.Colors32Bit)
            }
            Picker("Resolution", selection: $draft.resolution) {
                Text("Smart Size").tag(RDPResolution.SmartSize)
                Text("Fit to Window").tag(RDPResolution.FitToWindow)
                Text("Fullscreen").tag(RDPResolution.Fullscreen)
            }
            Picker("Auth Level", selection: $draft.rdpAuthLevel) {
                Text("No Auth").tag("NoAuth")
                Text("Warn").tag("WarnAuth")
                Text("Full Auth").tag("FullAuth")
            }
            Toggle("Connect to Console", isOn: $draft.connectToConsole)
            Toggle("Use CredSSP", isOn: $draft.useCredSsp)
            Picker("Remote OS", selection: $draft.rdpRemoteOS) {
                ForEach(RDPRemoteOS.allCases) { Text($0.title).tag($0) }
            }
            .help("Linux: Han/Eng sends Shift+Space and ⌘C sends Ctrl+Insert, which copies in terminals too. Use for Ubuntu and other GNOME desktops.")
            Toggle("Font Smoothing", isOn: $draft.enableFontSmoothing)
            Toggle("Desktop Composition", isOn: $draft.enableDesktopComposition)
            Toggle("Display Wallpaper", isOn: $draft.displayWallpaper)
            Toggle("Display Themes", isOn: $draft.displayThemes)
            TextField("Remote App", text: $draft.startProgram)
        }
    }

    private var rdpRedirectSection: some View {
        Section("RDP Redirection") {
            Toggle("Clipboard", isOn: $draft.redirectClipboard)
            Toggle("Disk Drives", isOn: $draft.redirectDiskDrives)
                .help("Shares your Mac home folder with the remote computer as drive \"Mac\".")
            Toggle("Printers", isOn: $draft.redirectPrinters)
            Toggle("Ports", isOn: $draft.redirectPorts)
            Toggle("Smart Cards", isOn: $draft.redirectSmartCards)
            Picker("Sound", selection: $draft.redirectSound) {
                Text("Bring to This Computer").tag(RedirectSound.BringToThisComputer)
                Text("Leave at Remote").tag(RedirectSound.LeaveAtRemoteComputer)
                Text("Do Not Play").tag(RedirectSound.DoNotPlay)
            }
        }
    }

    private var rdpGatewaySection: some View {
        Section("RD Gateway") {
            Picker("Usage", selection: $draft.rdGatewayUsage) {
                Text("Never").tag(RDGatewayUsage.Never)
                Text("Always").tag(RDGatewayUsage.Always)
                Text("Auto Detect").tag(RDGatewayUsage.Detect)
            }
            if draft.rdGatewayUsage != .Never {
                TextField("Gateway Host", text: $draft.rdGatewayHostname)
                TextField("Username", text: $draft.rdGatewayUsername)
                TextField("Domain", text: $draft.rdGatewayDomain)
                SecureField("Password", text: $draft.rdGatewayPassword)
            }
        }
    }

    private var vncSection: some View {
        Section("VNC Settings") {
            Toggle("View Only", isOn: $draft.vncViewOnly)
            Toggle("Resize Remote Desktop to Fit the Tab", isOn: $draft.automaticResize)
                .help("For servers that allow it (ExtendedDesktopSize, e.g. TigerVNC). Other servers keep their size and the desktop is scaled to fit.")
            Picker("Auth Mode", selection: $draft.vncAuthMode) {
                Text("VNC Auth").tag("AuthVNC")
                Text("Windows Auth").tag("AuthWin")
            }
            Picker("Image Quality", selection: $draft.vncImageQuality) {
                ForEach(VNCImageQuality.allCases) { Text($0.title).tag($0) }
            }
            .help("JPEG quality of the Tight encoding. Lower is faster on slow connections.")
            Picker("Encoding", selection: $draft.vncEncoding) {
                ForEach(VNCEncoding.allCases) { Text($0.title).tag($0) }
            }
            .help("Automatic picks the best encoding the server offers. Tight suits slow connections, Raw a fast local network.")
            Picker("Compression", selection: $draft.vncCompression) {
                ForEach(VNCCompression.allCases) { Text($0.title).tag($0) }
            }
            .help("Higher levels send less data and use more CPU.")
            Picker("Colors", selection: $draft.vncColors) {
                ForEach(VNCColors.allCases) { Text($0.title).tag($0) }
            }
            .help("Fewer colors send less data. Thousands halves it with little visible loss.")
        }
    }

    private var sshSection: some View {
        Section("SSH Settings") {
            TextField("SSH Options", text: $draft.sshOptions)
                .help("Extra ssh command-line options, for example: -A -o ServerAliveInterval=30")
        }
    }

    private var advancedSection: some View {
        Section("Advanced") {
            TextField("MAC Address (WOL)", text: $draft.macAddress)
            TextField("User Field", text: $draft.userField)
        }
    }

    // MARK: - Save

    private func save() {
        // Finalize in-progress IME composition (e.g. 한글) before reading the draft
        commitPendingTextInput()
        DispatchQueue.main.async {
            draft.apply(to: request.node)
            let node = request.node
            node.name = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if node.name.isEmpty {
                node.name = node.hostname.isEmpty ? String(localized: "New Connection") : node.hostname
            }
            state.commitEdit(request)
            dismiss()
        }
    }
}
