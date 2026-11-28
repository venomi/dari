import SwiftUI

@main
struct DariApp: App {
    @StateObject private var state = AppState()

    init() {
        AppIdentity.migrateFromLegacyName()
        Self.raiseOpenFileLimit()
        UpdateChecker.checkInBackgroundIfDue()
    }

    /// Apps started from the Finder get a limit of 256 open files. Each RDP session
    /// takes about 60 (FreeRDP's events are pipes), so a fifth one could not open its
    /// socket. Raise the soft limit to what macOS allows a process.
    private static func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(limit.rlim_max, rlim_t(OPEN_MAX))   // OPEN_MAX is 10240
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(state)
        }
        .commands {
            CommandGroup(replacing: .appInfo) { AboutMenuItem() }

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
                RemoteFilesToggle()
                TerminalTextSizeCommands()
            }
        }

        Settings {
            SettingsView()
        }

        Window("About Dari", id: AboutMenuItem.windowID) {
            AboutView()
        }
        .windowResizability(.contentSize)

        Window("Licenses", id: LicensesView.windowID) {
            LicensesView()
        }
    }
}

private struct AboutMenuItem: View {
    static let windowID = "about"
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About Dari") { openWindow(id: Self.windowID) }
        Button("Check for Updates…") { UpdateChecker.checkNow() }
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

/// The file panel beside SSH terminals.
private struct RemoteFilesToggle: View {
    @AppStorage(SSHContainerView.panelVisibleKey) private var visible = true

    var body: some View {
        Toggle("Show Remote Files", isOn: $visible)
            .keyboardShortcut("f", modifiers: [.command, .shift])
    }
}

private struct CapsLockHangulToggle: View {
    @AppStorage(RDPKeyboard.capsLockHangulKey) private var enabled = RDPKeyboard.capsLockSendsHangulDefault

    var body: some View {
        Toggle("Caps Lock Switches Korean/English", isOn: $enabled)
    }
}
