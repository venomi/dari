import SwiftUI

@main
struct mRemoteNGmacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(state)
                .onAppear {
                    appDelegate.isDirty = { state.isDirty }
                    appDelegate.fileURL = { state.fileURL }
                    appDelegate.save    = { state.save() }
                    appDelegate.saveAs  = { url in state.saveAs(url: url) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .openRecentFile)) { note in
                    guard let url = note.object as? URL else { return }
                    state.loadFile(url: url)
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Connections File…") {
                    NotificationCenter.default.post(name: .openFilePicker, object: nil)
                }
                .keyboardShortcut("o")
            }

            // "Open Recent" submenu — driven by RecentFilesManager singleton
            CommandGroup(after: .newItem) {
                RecentFilesMenuContent()
                Divider()
            }

            CommandGroup(after: .saveItem) {
                Button("Save As…") {
                    NotificationCenter.default.post(name: .showSavePanel, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }

            CommandMenu("Session") {
                RetinaResolutionToggle()
                CapsLockHangulToggle()
            }
        }
    }
}

// Separate View so it can observe RecentFilesManager as @ObservedObject inside commands
private struct RecentFilesMenuContent: View {
    @ObservedObject private var recents = RecentFilesManager.shared

    var body: some View {
        Menu("Open Recent") {
            ForEach(recents.files) { file in
                Button(file.displayName) {
                    NotificationCenter.default.post(name: .openRecentFile, object: file.url)
                }
                .help(file.path)
            }
            if !recents.files.isEmpty {
                Divider()
                Button("Clear Recent Files") {
                    recents.clear()
                }
            }
        }
        .disabled(recents.files.isEmpty)
    }
}

/// Renders RDP sessions at the display's native pixel density with matching
/// Windows scaling. Off sends one remote pixel per point (sharper on old servers,
/// less bandwidth).
private struct RetinaResolutionToggle: View {
    @AppStorage(RDPDisplayMetrics.highDPIKey) private var enabled = true

    var body: some View {
        Toggle("Use Retina Resolution", isOn: $enabled)
    }
}

private struct CapsLockHangulToggle: View {
    @AppStorage(RDPKeyboard.capsLockHangulKey) private var enabled = RDPKeyboard.capsLockSendsHangulDefault

    var body: some View {
        Toggle("Caps Lock Switches Korean/English", isOn: $enabled)
    }
}
