import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var state: AppState

    private var isSearching: Bool { !state.searchText.isEmpty }

    var body: some View {
        List(selection: $state.selectedNodeID) {
            SidebarNodeList(
                nodes: isSearching ? state.filteredRoots : state.rootNodes,
                parent: nil,
                movable: !isSearching
            )
        }
        .listStyle(.sidebar)
        .frame(minWidth: 220)
    }
}

// MARK: - Recursive list level

struct SidebarNodeList: View {
    @EnvironmentObject var state: AppState
    let nodes: [ConnectionNode]
    let parent: ConnectionNode?
    let movable: Bool

    var body: some View {
        ForEach(nodes) { node in
            SidebarNodeRow(node: node, movable: movable)
        }
        .onMove { from, to in
            guard movable else { return }
            state.move(in: parent, from: from, to: to)
        }
    }
}

// MARK: - Single row

struct SidebarNodeRow: View {
    @EnvironmentObject var state: AppState
    let node: ConnectionNode
    let movable: Bool

    var body: some View {
        if node.isFolder {
            DisclosureGroup {
                SidebarNodeList(nodes: node.children, parent: node, movable: movable)
            } label: {
                label
            }
        } else {
            label
        }
    }

    // The menu belongs to the row's own label. On the DisclosureGroup it would
    // also cover every row inside the folder, and act on the folder instead.
    private var label: some View {
        NodeRow(node: node)
            .contentShape(Rectangle())
            .contextMenu { nodeContextMenu }
    }

    @ViewBuilder
    private var nodeContextMenu: some View {
        if node.isFolder {
            Button("New Connection…") { state.beginNewConnection(in: node) }
            Button("New Folder") { state.beginNewFolder(in: node) }
            Divider()
        } else {
            Button("Connect") { state.connect(node) }
            Button("Edit…") {
                state.selectedNodeID = node.id
                state.beginEdit(node)
            }
            Divider()
            Button("Copy Hostname") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.hostname, forType: .string)
            }
            Divider()
        }
        Button("Rename…") { state.renamingNode = node }
        Button("Export…") { state.beginExport(node) }
        Divider()
        Button("Delete…", role: .destructive) {
            // Let the menu close before the alert takes over.
            DispatchQueue.main.async { state.confirmDelete(node) }
        }
    }
}

// MARK: - Row content

struct NodeRow: View {
    @EnvironmentObject var state: AppState
    let node: ConnectionNode

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: node.isFolder ? "folder.fill" : node.protocol_.icon)
                .foregroundColor(node.isFolder ? .yellow : protocolColor)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(node.name)
                    .font(.body)
                    .lineLimit(1)

                if !node.isFolder && !node.hostname.isEmpty {
                    Text(node.hostname)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if node.favorite {
                Image(systemName: "star.fill")
                    .foregroundColor(.yellow)
                    .font(.caption)
            }
        }
        .padding(.vertical, 1)
    }

    private var protocolColor: Color {
        switch node.protocol_ {
        case .RDP: return .blue
        case .VNC, .ARD: return .purple
        case .SSH1, .SSH2: return .green
        case .HTTP: return .orange
        case .HTTPS: return .teal
        case .Telnet, .Rlogin, .RAW: return .gray
        default: return .secondary
        }
    }
}
