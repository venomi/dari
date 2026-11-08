import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @State private var showFilePicker = false
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationTitle("mRemoteNG")
                .toolbar { sidebarToolbar }
                .searchable(text: $state.searchText, prompt: "Search connections…")
        } detail: {
            DetailView()
        }
        .frame(minWidth: 720, minHeight: 480)

        // Password sheet
        .sheet(isPresented: $state.showPasswordPrompt) {
            PasswordPromptView()
        }

        // Rename sheet
        .sheet(item: $state.renamingNode) { node in
            RenameNodeView(node: node).environmentObject(state)
        }

        // Error alert
        .alert("Error", isPresented: $state.showError, presenting: state.errorMessage) { _ in
            Button("OK") { state.errorMessage = nil }
        } message: { msg in
            Text(msg)
        }

        // Loading overlay
        .overlay {
            if state.isLoading {
                ZStack {
                    Color.black.opacity(0.25)
                    VStack(spacing: 12) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Loading connections…")
                            .foregroundColor(.white)
                            .font(.callout)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .ignoresSafeArea()
            }
        }

        // File picker
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.xml, .item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    _ = url.startAccessingSecurityScopedResource()
                    state.loadFile(url: url)
                }
            case .failure(let error):
                state.errorMessage = error.localizedDescription
                state.showError = true
            }
        }

        // Drop target
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                if let url = url {
                    DispatchQueue.main.async {
                        state.loadFile(url: url)
                    }
                }
            }
            return true
        }

        // Notification-based open
        .onReceive(NotificationCenter.default.publisher(for: .openFilePicker)) { _ in
            showFilePicker = true
        }

        // Save As triggered from menu
        .onReceive(NotificationCenter.default.publisher(for: .showSavePanel)) { _ in
            showSavePanel()
        }

        // Drag & drop hint
        .overlay(alignment: .bottom) {
            if state.rootNodes.isEmpty && !state.isLoading {
                dropHint
            }
        }
    }

    // MARK: - Save Panel

    private func showSavePanel() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.xml]
        panel.nameFieldStringValue = state.fileURL?.lastPathComponent ?? "confCons.xml"
        panel.title = "Save Connections File"
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.saveAs(url: url)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var sidebarToolbar: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            Button {
                showFilePicker = true
            } label: {
                Label("Open File", systemImage: "folder.badge.plus")
            }
            .help("Open confCons.xml or backup file")
        }

        ToolbarItem(placement: .automatic) {
            Button {
                state.save()
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
            }
            .keyboardShortcut("s")
            .disabled(!state.isDirty || state.fileURL == nil)
            .help("Save connections file (⌘S)")
        }

        ToolbarItem(placement: .automatic) {
            Button {
                showSavePanel()
            } label: {
                Label("Save As", systemImage: "square.and.arrow.down.on.square")
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(state.rootNodes.isEmpty)
            .help("Save to a new file (⌘⇧S)")
        }

        ToolbarItem(placement: .automatic) {
            Menu {
                Button("New Connection") {
                    let parent = selectedFolder
                    let new = state.addConnection(name: "New Connection", to: parent)
                    state.selectedNodeID = new.id
                    NotificationCenter.default.post(name: .openEditForSelected, object: nil)
                }
                Button("New Folder") {
                    let parent = selectedFolder
                    let new = state.addFolder(name: "New Folder", to: parent)
                    state.selectedNodeID = new.id
                    state.renamingNode = new
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .help("Add new connection or folder")
        }

        if !state.rootNodes.isEmpty {
            ToolbarItem(placement: .automatic) {
                Text("\(state.totalConnections) connections")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Helpers

    private var selectedFolder: ConnectionNode? {
        guard let node = state.selectedNode else { return nil }
        return node.isFolder ? node : node.parent
    }

    // MARK: - Drop hint

    private var dropHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
            Text("Drop confCons.xml or backup file here, or use File > Open")
        }
        .font(.callout)
        .foregroundColor(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .padding(.bottom, 20)
        .allowsHitTesting(false)
    }
}
