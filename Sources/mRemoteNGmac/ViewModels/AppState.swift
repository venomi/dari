import Foundation
import SwiftUI
import UniformTypeIdentifiers

final class AppState: ObservableObject {
    @Published var rootNodes: [ConnectionNode] = []
    @Published var selectedNodeID: String? = nil
    @Published var isLoading = false
    @Published var errorMessage: String? = nil
    @Published var showPasswordPrompt = false
    @Published var showError = false
    @Published var fileURL: URL? = nil
    @Published var encryptionParams = MRNGEncryptionParams()
    @Published var searchText = ""
    @Published var masterPassword = ""
    @Published var isDirty = false
    @Published var confVersion: Double = 2.6
    @Published var renamingNode: ConnectionNode? = nil

    var selectedNode: ConnectionNode? {
        guard let id = selectedNodeID else { return nil }
        return findNode(id: id, in: rootNodes)
    }

    var filteredRoots: [ConnectionNode] {
        if searchText.isEmpty { return rootNodes }
        return rootNodes.compactMap { filter($0, query: searchText.lowercased()) }
    }

    // MARK: - File Loading

    func loadFile(url: URL, password: String = "") {
        fileURL = url
        isLoading = true
        errorMessage = nil

        // Auto-try Keychain password when none is explicitly provided
        let effective = password.isEmpty
            ? (KeychainManager.loadMasterPassword(for: url) ?? "")
            : password
        let fromKeychain = password.isEmpty && !effective.isEmpty

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try MRNGParser.parse(url: url, password: effective)
                DispatchQueue.main.async {
                    self?.rootNodes = result.nodes
                    self?.encryptionParams = result.params
                    self?.masterPassword = effective
                    self?.confVersion = result.confVersion
                    self?.isLoading = false
                    RecentFilesManager.shared.add(url: url)
                    if result.needsPassword && effective.isEmpty {
                        self?.showPasswordPrompt = true
                    }
                }
            } catch MRNGParserError.wrongPassword {
                DispatchQueue.main.async {
                    self?.isLoading = false
                    // Stale Keychain entry — remove it and ask again
                    if fromKeychain { KeychainManager.deleteMasterPassword(for: url) }
                    self?.showPasswordPrompt = true
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isLoading = false
                    self?.errorMessage = error.localizedDescription
                    self?.showError = true
                }
            }
        }
    }

    func retryWithPassword(_ password: String, saveInKeychain: Bool = false) {
        guard let url = fileURL else { return }
        showPasswordPrompt = false
        if saveInKeychain { KeychainManager.saveMasterPassword(password, for: url) }
        loadFile(url: url, password: password)
    }

    // MARK: - Connection Launch

    func connect(_ node: ConnectionNode) {
        do {
            try ConnectionLauncher.launch(node)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    // MARK: - Save

    func save() {
        guard let url = fileURL else { return }
        do {
            let data = try MRNGSerializer.serialize(
                nodes: rootNodes,
                params: encryptionParams,
                password: masterPassword,
                confVersion: confVersion
            )
            try data.write(to: url)
            isDirty = false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    func saveAs(url: URL) {
        do {
            let data = try MRNGSerializer.serialize(
                nodes: rootNodes,
                params: encryptionParams,
                password: masterPassword,
                confVersion: confVersion
            )
            try data.write(to: url)
            fileURL = url
            isDirty = false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    // MARK: - Node Editing

    @discardableResult
    func addConnection(name: String = "New Connection", to parent: ConnectionNode? = nil) -> ConnectionNode {
        let node = ConnectionNode(name: name, isFolder: false)
        node.protocol_ = .RDP
        node.port = MRNGProtocol.RDP.defaultPort
        if let parent = parent {
            parent.children.append(node)
            node.parent = parent
        } else {
            rootNodes.append(node)
        }
        isDirty = true
        return node
    }

    @discardableResult
    func addFolder(name: String = "New Folder", to parent: ConnectionNode? = nil) -> ConnectionNode {
        let node = ConnectionNode(name: name, isFolder: true)
        if let parent = parent {
            parent.children.append(node)
            node.parent = parent
        } else {
            rootNodes.append(node)
        }
        isDirty = true
        return node
    }

    func move(in parent: ConnectionNode?, from: IndexSet, to: Int) {
        if let parent = parent {
            parent.children.move(fromOffsets: from, toOffset: to)
        } else {
            rootNodes.move(fromOffsets: from, toOffset: to)
        }
        isDirty = true
        objectWillChange.send()
    }

    func delete(_ node: ConnectionNode) {
        if let parent = node.parent {
            parent.children.removeAll { $0.id == node.id }
        } else {
            rootNodes.removeAll { $0.id == node.id }
        }
        if selectedNodeID == node.id { selectedNodeID = nil }
        isDirty = true
    }

    func rename(_ node: ConnectionNode, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != node.name else { return }
        node.name = trimmed
        isDirty = true
        // ConnectionNode properties aren't @Published — force the sidebar to redraw
        objectWillChange.send()
    }

    func update(_ node: ConnectionNode) {
        isDirty = true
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

    private func findNode(id: String, in nodes: [ConnectionNode]) -> ConnectionNode? {
        for node in nodes {
            if node.id == id { return node }
            if let found = findNode(id: id, in: node.children) { return found }
        }
        return nil
    }

    // MARK: - Stats

    var totalConnections: Int {
        countConnections(in: rootNodes)
    }

    private func countConnections(in nodes: [ConnectionNode]) -> Int {
        nodes.reduce(0) { sum, node in
            sum + (node.isFolder ? countConnections(in: node.children) : 1)
        }
    }
}
