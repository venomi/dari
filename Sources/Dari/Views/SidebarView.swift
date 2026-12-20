import SwiftUI
import UniformTypeIdentifiers

/// Sidebar drags carry the node id with a prefix, so text dragged in from other
/// apps is never taken for a connection.
enum SidebarDrag {
    static let prefix = "dari-node:"
    static let types: [UTType] = [.utf8PlainText]

    static func provider(for node: ConnectionNode) -> NSItemProvider {
        NSItemProvider(object: (prefix + node.id) as NSString)
    }

    /// Reads the dragged node id and hands it over on the main queue.
    static func loadNodeID(from providers: [NSItemProvider], _ handler: @escaping (String) -> Void) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            return false
        }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, text.hasPrefix(prefix) else { return }
            let id = String(text.dropFirst(prefix.count))
            DispatchQueue.main.async { handler(id) }
        }
        return true
    }
}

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
        // A List-level menu keeps single-click selection working; its primary
        // action is the double-click.
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.count == 1, let id = ids.first, let node = state.node(id: id) {
                NodeContextMenu(node: node)
            }
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first, let node = state.node(id: id) else { return }
            if !node.isFolder {
                state.selectedNodeID = node.id
                state.connect(node)
            }
        }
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
        // Dropping between rows places the item there, at this folder's level.
        .onInsert(of: movable ? SidebarDrag.types : []) { index, providers in
            _ = SidebarDrag.loadNodeID(from: providers) { id in
                state.move(nodeID: id, into: parent, at: index)
            }
        }
    }
}

// MARK: - Single row

struct SidebarNodeRow: View {
    @EnvironmentObject var state: AppState
    let node: ConnectionNode
    let movable: Bool
    @State private var isDropTarget = false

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

    private var label: some View {
        NodeRow(node: node)
            // List's own drag hook; .onDrag would take the click and stop selection.
            .itemProvider { movable ? SidebarDrag.provider(for: node) : nil }
            // Dropping onto a folder puts the item at the end of that folder.
            .onDrop(of: node.isFolder && movable ? SidebarDrag.types : [], isTargeted: $isDropTarget) { providers in
                SidebarDrag.loadNodeID(from: providers) { id in
                    state.move(nodeID: id, into: node)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.accentColor.opacity(isDropTarget ? 0.25 : 0))
            )
    }
}

// MARK: - Context menu

struct NodeContextMenu: View {
    @EnvironmentObject var state: AppState
    let node: ConnectionNode

    var body: some View {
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
        case .Android: return .mint
        case .HTTP: return .orange
        case .HTTPS: return .teal
        case .Telnet, .Rlogin, .RAW: return .gray
        default: return .secondary
        }
    }
}
