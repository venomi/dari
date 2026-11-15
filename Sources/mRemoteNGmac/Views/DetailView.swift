import SwiftUI

struct DetailView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var sessions = SessionManager.shared

    var body: some View {
        VStack(spacing: 0) {
            if !sessions.tabs.isEmpty {
                SessionTabBar(manager: sessions)
            }
            GeometryReader { proxy in
                Group {
                    if let tab = sessions.activeTab {
                        SessionTabContentView(tab: tab, manager: sessions)
                    } else {
                        selectionDetail
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .onAppear { recordSessionArea(proxy.size) }
                .onChange(of: proxy.size) { recordSessionArea($0) }
            }
        }
        // Selecting a connected node jumps to its session; anything else shows info.
        .onChange(of: state.selectedNodeID) { _ in
            guard let node = state.selectedNode else { return }
            sessions.activeTabID = sessions.tab(for: node)?.id
        }
    }

    private func recordSessionArea(_ size: CGSize) {
        // The tab bar appears once the first session opens, so reserve it up front.
        let reserved = sessions.tabs.isEmpty ? SessionTabBar.height : 0
        sessions.sessionAreaSize = CGSize(width: size.width, height: size.height - reserved)
    }

    @ViewBuilder
    private var selectionDetail: some View {
        if let node = state.selectedNode, !node.isFolder {
            ConnectionDetailView(node: node)
        } else if let folder = state.selectedNode, folder.isFolder {
            FolderDetailView(folder: folder)
        } else {
            EmptyDetailView()
        }
    }
}

// MARK: - Connection Detail

struct ConnectionDetailView: View {
    @EnvironmentObject var state: AppState
    let node: ConnectionNode
    @State private var showPassword = false
    @State private var launchError: String? = nil
    @State private var showLaunchError = false
    @State private var showEdit = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Header
                headerSection

                Divider().padding(.horizontal)

                // Core info
                infoSection

                // Protocol-specific
                if [.RDP].contains(node.protocol_) {
                    Divider().padding(.horizontal)
                    rdpSection
                }

                if [.VNC, .ARD].contains(node.protocol_) {
                    Divider().padding(.horizontal)
                    vncSection
                }

                if node.rdGatewayUsageMethod != .Never {
                    Divider().padding(.horizontal)
                    gatewaySection
                }

                if !node.description.isEmpty {
                    Divider().padding(.horizontal)
                    noteSection
                }
            }
            .padding(.bottom, 20)
        }
        .sheet(isPresented: $showEdit) {
            ConnectionEditView(node: node).environmentObject(state)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    showEdit = true
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .keyboardShortcut("e")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    state.connect(node)
                } label: {
                    Label("Connect", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return)
                .disabled(node.hostname.isEmpty && !localProtocol)
            }
        }
        .alert("Launch Error", isPresented: $showLaunchError, presenting: launchError) { _ in
            Button("OK") {}
        } message: { err in
            Text(err)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openEditForSelected)) { _ in
            showEdit = true
        }
    }

    private var localProtocol: Bool {
        [MRNGProtocol.PowerShell, .Terminal, .WSL].contains(node.protocol_)
    }

    // MARK: - Sections

    private var headerSection: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(protocolColor.opacity(0.15))
                    .frame(width: 56, height: 56)
                Image(systemName: node.protocol_.icon)
                    .font(.system(size: 28))
                    .foregroundColor(protocolColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(node.name)
                    .font(.title2.bold())

                HStack {
                    ProtocolBadge(protocol_: node.protocol_)
                    if node.favorite {
                        Label("Favorite", systemImage: "star.fill")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                }
            }
            Spacer()
        }
        .padding()
    }

    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("Connection")

            if !node.hostname.isEmpty {
                InfoRow(label: "Host", value: "\(node.hostname):\(node.port)")
            }
            if !node.username.isEmpty {
                InfoRow(label: "Username", value: node.domain.isEmpty ? node.username : "\(node.domain)\\\(node.username)")
            }
            if !node.password.isEmpty {
                HStack {
                    Text("Password")
                        .frame(width: 110, alignment: .trailing)
                        .foregroundColor(.secondary)
                        .font(.callout)
                    Text(showPassword ? node.password : String(repeating: "•", count: min(node.password.count, 12)))
                        .font(.callout.monospaced())
                    Button {
                        showPassword.toggle()
                        if showPassword {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                                showPassword = false
                            }
                        }
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(showPassword ? "Hide password" : "Show password")

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(node.password, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy password")
                }
                .padding(.horizontal)
                .padding(.vertical, 5)
            }
            if !node.panel.isEmpty && node.panel != "General" {
                InfoRow(label: "Panel", value: node.panel)
            }
        }
    }

    private var rdpSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("RDP Settings")
            InfoRow(label: "Resolution", value: node.resolution.rawValue)
            InfoRow(label: "Colors", value: node.colors.rawValue)
            InfoRow(label: "Auth Level", value: node.rdpAuthenticationLevel)
            InfoRow(label: "Console Session", value: node.connectToConsole ? "Yes" : "No")
            InfoRow(label: "CredSSP", value: node.useCredSsp ? "Yes" : "No")

            SectionSubHeader("Redirection")
            HStack(spacing: 16) {
                RedirectBadge(label: "Clipboard", enabled: node.redirectClipboard)
                RedirectBadge(label: "Drives", enabled: node.redirectDiskDrives)
                RedirectBadge(label: "Printers", enabled: node.redirectPrinters)
                RedirectBadge(label: "Ports", enabled: node.redirectPorts)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            InfoRow(label: "Sound", value: node.redirectSound.rawValue)

            if !node.startProgram.isEmpty {
                InfoRow(label: "Remote App", value: node.startProgram)
            }
        }
    }

    private var vncSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("VNC Settings")
            InfoRow(label: "Auth Mode", value: node.vncAuthMode)
            InfoRow(label: "View Only", value: node.vncViewOnly ? "Yes" : "No")
            InfoRow(label: "Image Quality", value: node.vncImageQuality.rawValue)
            InfoRow(label: "Encoding", value: node.vncEncoding.title)
            InfoRow(label: "Compression", value: node.vncCompression.title)
            InfoRow(label: "Colors", value: node.vncColors.title)
            if node.vncProxyType != "ProxyNone" {
                InfoRow(label: "Proxy", value: "\(node.vncProxyType): \(node.vncProxyIP):\(node.vncProxyPort)")
            }
        }
    }

    private var gatewaySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("RD Gateway")
            InfoRow(label: "Gateway Host", value: node.rdGatewayHostname)
            InfoRow(label: "Usage", value: node.rdGatewayUsageMethod.rawValue)
            if !node.rdGatewayUsername.isEmpty {
                InfoRow(label: "Username", value: node.rdGatewayUsername)
            }
        }
    }

    private var noteSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("Notes")
            Text(node.description)
                .font(.callout)
                .foregroundColor(.secondary)
                .padding(.horizontal)
                .padding(.vertical, 8)
        }
    }

    private var protocolColor: Color {
        switch node.protocol_ {
        case .RDP: return .blue
        case .VNC, .ARD: return .purple
        case .SSH1, .SSH2: return .green
        case .HTTP: return .orange
        case .HTTPS: return .teal
        default: return .secondary
        }
    }
}

// MARK: - Folder Detail

struct FolderDetailView: View {
    @EnvironmentObject var state: AppState
    let folder: ConnectionNode

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "folder.fill")
                .font(.system(size: 56))
                .foregroundColor(.yellow)
            Text(folder.name)
                .font(.title2.bold())
            Text("\(connectionCount) connection\(connectionCount == 1 ? "" : "s")")
                .foregroundColor(.secondary)
            Button {
                state.renamingNode = folder
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var connectionCount: Int {
        countConnections(in: folder.children)
    }

    private func countConnections(in nodes: [ConnectionNode]) -> Int {
        nodes.reduce(0) { $0 + ($1.isFolder ? countConnections(in: $1.children) : 1) }
    }
}

// MARK: - Empty Detail

struct EmptyDetailView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var recents = RecentFilesManager.shared

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            // Hero area
            VStack(spacing: 16) {
                Image(systemName: "network")
                    .font(.system(size: 56))
                    .foregroundColor(.secondary.opacity(0.35))

                if state.rootNodes.isEmpty {
                    Text("No connections loaded")
                        .font(.title3.bold())
                        .foregroundColor(.secondary)
                    Text("Open a mRemoteNG confCons.xml or backup file")
                        .foregroundColor(.secondary)
                        .font(.callout)
                    Button("Open File…") {
                        NotificationCenter.default.post(name: .openFilePicker, object: nil)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                } else {
                    Text("Select a connection")
                        .font(.title3.bold())
                        .foregroundColor(.secondary)
                    Text("\(state.totalConnections) connections loaded")
                        .foregroundColor(.secondary)
                        .font(.callout)
                }
            }

            // Recent files
            if state.rootNodes.isEmpty && !recents.files.isEmpty {
                Divider()
                    .padding(.vertical, 24)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Recent Files")
                            .font(.headline)
                            .foregroundColor(.primary)
                        Spacer()
                        Button("Clear") { recents.clear() }
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 6)

                    ForEach(recents.files) { file in
                        RecentFileRow(file: file, state: state)
                    }
                }
                .frame(maxWidth: 440)
            }

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RecentFileRow: View {
    let file: RecentFileEntry
    let state: AppState
    @ObservedObject private var recents = RecentFilesManager.shared
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .foregroundColor(.accentColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(file.displayName)
                    .font(.callout.bold())
                    .lineLimit(1)
                Text(file.directoryPath)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text(file.lastOpened, style: .relative)
                .font(.caption)
                .foregroundColor(.secondary)

            Button {
                recents.remove(id: file.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? Color.accentColor.opacity(0.1) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            state.loadFile(url: file.url)
        }
        .contextMenu {
            Button("Open") { state.loadFile(url: file.url) }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            }
            Divider()
            Button("Remove from Recent") { recents.remove(id: file.id) }
        }
    }
}

// MARK: - Reusable components

struct SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.caption.bold())
            .foregroundColor(.secondary)
            .padding(.horizontal)
            .padding(.top, 16)
            .padding(.bottom, 4)
    }
}

struct SectionSubHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.horizontal)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }
}

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .frame(width: 110, alignment: .trailing)
                .foregroundColor(.secondary)
                .font(.callout)
            Text(value)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 5)
    }
}

struct ProtocolBadge: View {
    let protocol_: MRNGProtocol

    var body: some View {
        Text(protocol_.rawValue)
            .font(.caption.bold())
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(badgeColor))
    }

    private var badgeColor: Color {
        switch protocol_ {
        case .RDP: return .blue
        case .VNC, .ARD: return .purple
        case .SSH1, .SSH2: return .green
        case .HTTP: return .orange
        case .HTTPS: return .teal
        default: return .gray
        }
    }
}

struct RedirectBadge: View {
    let label: String
    let enabled: Bool

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: enabled ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundColor(enabled ? .green : .secondary)
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }
}

extension Notification.Name {
    static let openFilePicker      = Notification.Name("openFilePicker")
    static let openEditForSelected = Notification.Name("openEditForSelected")
    static let showSavePanel       = Notification.Name("showSavePanel")
    static let openRecentFile      = Notification.Name("openRecentFile")
}
