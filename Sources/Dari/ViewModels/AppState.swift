import Foundation
import SwiftUI
import AppKit

/// A connection being created or edited in the edit sheet.
struct ConnectionEditRequest: Identifiable {
    let id = UUID()
    let node: ConnectionNode
    /// Only meaningful for a new connection, which is inserted when the sheet is saved.
    let parent: ConnectionNode?
    let isNew: Bool
}

/// An import waiting for the file's password.
struct ImportPasswordRequest: Identifiable {
    let id = UUID()
    let url: URL
}

/// Connections waiting for an export password and destination.
struct ExportRequest: Identifiable {
    let id = UUID()
    let nodes: [ConnectionNode]
    let suggestedName: String
    /// What is being exported, as the subject of a sentence.
    let summary: String
}

enum ImportOutcome {
    case imported(Int)
    case needsPassword
    case failed(String)
}

final class AppState: ObservableObject {
    @Published var rootNodes: [ConnectionNode] = []
    @Published var selectedNodeID: String? = nil
    @Published var isLoading = false
    @Published var errorMessage: String? = nil
    @Published var showError = false
    @Published var searchText = ""
    @Published var renamingNode: ConnectionNode? = nil
    @Published var editRequest: ConnectionEditRequest? = nil
    @Published var importPasswordRequest: ImportPasswordRequest? = nil
    @Published var exportRequest: ExportRequest? = nil

    /// False when the saved connections exist but could not be read; saving then
    /// would replace them with whatever is on screen.
    private var canPersist = true

    init() {
        loadStore()
    }

    var selectedNode: ConnectionNode? {
        guard let id = selectedNodeID else { return nil }
        return findNode(id: id, in: rootNodes)
    }

    func node(id: String) -> ConnectionNode? {
        findNode(id: id, in: rootNodes)
    }

    /// Where new items go: the selected folder, or the folder holding the selected connection.
    var selectedContainer: ConnectionNode? {
        guard let node = selectedNode else { return nil }
        return node.isFolder ? node : node.parent
    }

    var filteredRoots: [ConnectionNode] {
        if searchText.isEmpty { return rootNodes }
        return rootNodes.compactMap { filter($0, query: searchText.lowercased()) }
    }

    // MARK: - Connection store

    private func loadStore() {
        do {
            rootNodes = try ConnectionStore.load()
        } catch {
            canPersist = false
            report(error.localizedDescription + "\n\n" + String(localized: "The file was left untouched at \(ConnectionStore.fileURL.path). Changes made in this session will not be saved."))
        }
    }

    /// Writes the whole tree to the encrypted store. Called after every change.
    private func persist() {
        objectWillChange.send()
        guard canPersist else { return }
        do {
            try ConnectionStore.save(rootNodes)
        } catch {
            report(String(localized: "Could not save connections: \(error.localizedDescription)"))
        }
    }

    private func report(_ message: String) {
        errorMessage = message
        showError = true
    }

    // MARK: - Import

    /// Imports a connections file, asking for its password if it has one.
    func beginImport(url: URL) {
        importFile(url: url, password: "") { [weak self] outcome in
            switch outcome {
            case .imported:
                break
            case .needsPassword:
                self?.importPasswordRequest = ImportPasswordRequest(url: url)
            case .failed(let message):
                self?.report(message)
            }
        }
    }

    /// Parses `url` and appends its connections to the store. `completion` runs on the main queue.
    func importFile(url: URL, password: String, completion: @escaping (ImportOutcome) -> Void) {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: ImportOutcome
            var imported: [ConnectionNode] = []
            do {
                imported = try MRNGParser.parse(url: url, password: password).nodes
                outcome = .imported(Self.countConnections(in: imported))
            } catch MRNGParserError.wrongPassword {
                outcome = .needsPassword
            } catch {
                outcome = .failed(String(localized: "Could not import \(url.lastPathComponent): \(error.localizedDescription)"))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isLoading = false
                if case .imported = outcome {
                    // The same file may be imported twice; ids must stay unique in the tree.
                    Self.assignFreshIDs(imported)
                    self.rootNodes.append(contentsOf: imported)
                    self.selectedNodeID = imported.first?.id
                    self.persist()
                }
                completion(outcome)
            }
        }
    }

    // MARK: - Export

    /// Exports one node (a folder goes with its contents), or everything when `node` is nil.
    func beginExport(_ node: ConnectionNode? = nil) {
        if let node = node.flatMap(liveNode) {
            let name = node.name.replacingOccurrences(of: "/", with: "-")
            exportRequest = ExportRequest(
                nodes: [node],
                suggestedName: "\(name).xml",
                summary: node.isFolder ? String(localized: "The folder “\(node.name)”") : String(localized: "The connection “\(node.name)”"))
        } else if !rootNodes.isEmpty {
            let count = totalConnections
            exportRequest = ExportRequest(
                nodes: rootNodes,
                suggestedName: "confCons.xml",
                summary: String(localized: "All connections (\(count))"))
        }
    }

    /// Writes an mRemoteNG connections file, fully encrypted with `password`.
    func export(_ nodes: [ConnectionNode], to url: URL, password: String) throws {
        let data = try MRNGSerializer.serialize(
            nodes: nodes,
            params: MRNGEncryptionParams(),
            password: password
        )
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Connection Launch

    func connect(_ node: ConnectionNode) {
        do {
            try ConnectionLauncher.launch(node)
        } catch {
            report(error.localizedDescription)
        }
    }

    // MARK: - Node Editing

    /// Opens the edit sheet for a connection that is added only if the sheet is saved.
    func beginNewConnection(in parent: ConnectionNode? = nil) {
        let node = ConnectionNode(name: "", isFolder: false)
        editRequest = ConnectionEditRequest(node: node, parent: parent.flatMap(liveNode), isNew: true)
    }

    func beginEdit(_ node: ConnectionNode) {
        guard let node = liveNode(node), !node.isFolder else { return }
        editRequest = ConnectionEditRequest(node: node, parent: node.parent, isNew: false)
    }

    /// Called by the edit sheet once the draft has been applied to the request's node.
    func commitEdit(_ request: ConnectionEditRequest) {
        if request.isNew {
            insert(request.node, into: request.parent)
            selectedNodeID = request.node.id
        }
        persist()
    }

    func beginNewFolder(in parent: ConnectionNode? = nil) {
        let node = ConnectionNode(name: String(localized: "New Folder"), isFolder: true)
        insert(node, into: parent.flatMap(liveNode))
        selectedNodeID = node.id
        persist()
        renamingNode = node
    }

    private func insert(_ node: ConnectionNode, into parent: ConnectionNode?) {
        if let parent {
            parent.children.append(node)
            node.parent = parent
        } else {
            rootNodes.append(node)
        }
    }

    /// Moves the node with `nodeID` into `destination` (nil is the top level), before
    /// the item at `index`, or at the end when `index` is nil. Returns false when the
    /// move is not allowed: a folder cannot go inside itself or one of its subfolders.
    @discardableResult
    func move(nodeID: String, into destination: ConnectionNode?, at index: Int? = nil) -> Bool {
        guard let node = findNode(id: nodeID, in: rootNodes) else { return false }
        let target = destination.flatMap(liveNode)
        if destination != nil && target == nil { return false }
        var ancestor = target
        while let current = ancestor {
            if current === node { return false }
            ancestor = current.parent
        }

        let oldSiblings = node.parent?.children ?? rootNodes
        let oldIndex = oldSiblings.firstIndex { $0 === node }
        let sameParent = node.parent === target
        var insertAt = index ?? (target?.children.count ?? rootNodes.count)
        // Removing the node first shifts the later items up by one.
        if sameParent, let oldIndex, oldIndex < insertAt { insertAt -= 1 }
        if sameParent && oldIndex == insertAt { return false }

        if let parent = node.parent {
            parent.children.removeAll { $0 === node }
        } else {
            rootNodes.removeAll { $0 === node }
        }
        if let target {
            target.children.insert(node, at: min(max(insertAt, 0), target.children.count))
            node.parent = target
            target.objectWillChange.send()
        } else {
            rootNodes.insert(node, at: min(max(insertAt, 0), rootNodes.count))
            node.parent = nil
        }
        selectedNodeID = node.id
        persist()
        return true
    }

    /// Asks first, then removes exactly this node (a folder goes with its contents).
    func confirmDelete(_ node: ConnectionNode) {
        guard let node = liveNode(node) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if node.isFolder {
            let count = Self.countConnections(in: node.children)
            alert.messageText = String(localized: "Delete the folder “\(node.name)”?")
            alert.informativeText = count == 0
                ? String(localized: "This cannot be undone.")
                : String(localized: "The folder and everything in it will be deleted (connections: \(count)). This cannot be undone.")
        } else {
            alert.messageText = String(localized: "Delete the connection “\(node.name)”?")
            alert.informativeText = String(localized: "This cannot be undone.")
        }
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        delete(node)
    }

    private func delete(_ node: ConnectionNode) {
        if let parent = node.parent {
            parent.children.removeAll { $0 === node }
        } else {
            rootNodes.removeAll { $0 === node }
        }
        if let selected = selectedNodeID, selected == node.id || findNode(id: selected, in: node.children) != nil {
            selectedNodeID = nil
        }
        persist()
    }

    func rename(_ node: ConnectionNode, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let node = liveNode(node), !trimmed.isEmpty, trimmed != node.name else { return }
        node.name = trimmed
        persist()
    }

    // MARK: - Search / Tree Utilities

    private func filter(_ node: ConnectionNode, query: String) -> ConnectionNode? {
        if node.isFolder {
            let filteredChildren = node.children.compactMap { filter($0, query: query) }
            if !filteredChildren.isEmpty {
                let copy = ConnectionNode(id: node.id, name: node.name, isFolder: true)
                copy.children = filteredChildren
                return copy
            }
            if node.name.lowercased().contains(query) { return node }
            return nil
        } else {
            let matches = node.name.lowercased().contains(query) ||
                          node.hostname.lowercased().contains(query) ||
                          node.username.lowercased().contains(query) ||
                          node.description.lowercased().contains(query)
            return matches ? node : nil
        }
    }

    /// The node in the real tree. Search results show trimmed copies of folders,
    /// which share the id but not the parent link or the full child list.
    private func liveNode(_ node: ConnectionNode) -> ConnectionNode? {
        findNode(id: node.id, in: rootNodes)
    }

    private func findNode(id: String, in nodes: [ConnectionNode]) -> ConnectionNode? {
        for node in nodes {
            if node.id == id { return node }
            if let found = findNode(id: id, in: node.children) { return found }
        }
        return nil
    }

    private static func assignFreshIDs(_ nodes: [ConnectionNode]) {
        for node in nodes {
            node.id = UUID().uuidString
            assignFreshIDs(node.children)
        }
    }

    // MARK: - Stats

    var totalConnections: Int {
        Self.countConnections(in: rootNodes)
    }

    private static func countConnections(in nodes: [ConnectionNode]) -> Int {
        nodes.reduce(0) { sum, node in
            sum + (node.isFolder ? countConnections(in: node.children) : 1)
        }
    }
}
