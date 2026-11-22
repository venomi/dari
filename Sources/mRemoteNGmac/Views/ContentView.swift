import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var sessions = SessionManager.shared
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

        // Password for a protected file being imported
        .sheet(item: $state.importPasswordRequest) { request in
            ImportPasswordView(request: request).environmentObject(state)
        }

        // Password and destination for an export
        .sheet(item: $state.exportRequest) { request in
            ExportPasswordView(request: request).environmentObject(state)
        }

        // New / edit connection sheet
        .sheet(item: $state.editRequest) { request in
            ConnectionEditView(request: request).environmentObject(state)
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
                        Text("Importing connections…")
                            .foregroundColor(.white)
                            .font(.callout)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .ignoresSafeArea()
            }
        }

        // Import file picker
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.xml, .item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    _ = url.startAccessingSecurityScopedResource()
                    state.beginImport(url: url)
                }
            case .failure(let error):
                state.errorMessage = error.localizedDescription
                state.showError = true
            }
        }

        // Dropping a connections file imports it. Not while a session is showing:
        // files dropped there go to the remote computer.
        .onDrop(of: sessions.activeTab == nil ? [.fileURL] : [], isTargeted: nil) { providers in
            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                if let url = url {
                    DispatchQueue.main.async {
                        state.beginImport(url: url)
                    }
                }
            }
            return true
        }

        // Import triggered from the menu or the empty view
        .onReceive(NotificationCenter.default.publisher(for: .importConnections)) { _ in
            showFilePicker = true
        }

        // Drag & drop hint
        .overlay(alignment: .bottom) {
            if state.rootNodes.isEmpty && !state.isLoading {
                dropHint
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var sidebarToolbar: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            Menu {
                Button("New Connection…") { state.beginNewConnection(in: state.selectedContainer) }
                Button("New Folder") { state.beginNewFolder(in: state.selectedContainer) }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .help("Add a connection or folder")
        }

        ToolbarItem(placement: .automatic) {
            Button {
                showFilePicker = true
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .help("Import connections from a confCons.xml or backup file")
        }

        ToolbarItem(placement: .automatic) {
            Button {
                state.beginExport()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .disabled(state.rootNodes.isEmpty)
            .help("Export all connections to a password-protected file")
        }

        if !state.rootNodes.isEmpty {
            ToolbarItem(placement: .automatic) {
                Text("\(state.totalConnections) connections")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Drop hint

    private var dropHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
            Text("Drop a confCons.xml or backup file here to import it")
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
