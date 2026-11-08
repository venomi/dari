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
        Group {
            if node.isFolder {
                DisclosureGroup {
                    SidebarNodeList(nodes: node.children, parent: node, movable: movable)
                } label: {
                    NodeRow(node: node)
                }
            } else {
                NodeRow(node: node)
            }
        }
        .contextMenu { nodeContextMenu }
    }

    @ViewBuilder
    private var nodeContextMenu: some View {
        if !node.isFolder {
            Button("Connect") { state.connect(node) }
            Button("Edit") {
                state.selectedNodeID = node.id
                NotificationCenter.default.post(name: .openEditForSelected, object: nil)
            }
            Divider()
            Button("Copy Hostname") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.hostname, forType: .string)
            }
            Divider()
        }
        if node.isFolder {
            Button("Add Connection") {
                let new = state.addConnection(name: "New Connection", to: node)
                state.selectedNodeID = new.id
                NotificationCenter.default.post(name: .openEditForSelected, object: nil)
            }
            Button("Add Folder") {
                let new = state.addFolder(name: "New Folder", to: node)
                state.selectedNodeID = new.id
                state.renamingNode = new
            }
            Divider()
        }
        Button("Rename…") { state.renamingNode = node }
        Divider()
        Button("Delete", role: .destructive) { state.delete(node) }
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

extension ConnectionNode {
    var optionalChildren: [ConnectionNode]? {
        isFolder ? (children.isEmpty ? [] : children) : nil
    }
}
