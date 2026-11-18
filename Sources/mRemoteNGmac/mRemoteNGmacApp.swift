import SwiftUI

@main
struct mRemoteNGmacApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(state)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { state.beginNewConnection(in: state.selectedContainer) }
                    .keyboardShortcut("n")
                Button("New Folder") { state.beginNewFolder(in: state.selectedContainer) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Import Connections…") {
                    NotificationCenter.default.post(name: .importConnections, object: nil)
                }
                .keyboardShortcut("o")
                Button("Export Connections…") { state.beginExport() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(state.rootNodes.isEmpty)
            }

            CommandMenu("Session") {
                RetinaResolutionToggle()
                CapsLockHangulToggle()
                Divider()
                TerminalTextSizeCommands()
            }
        }

        Settings {
            SettingsView()
        }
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
