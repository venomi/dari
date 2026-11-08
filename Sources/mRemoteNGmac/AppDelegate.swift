import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate {

    // Wired up in mRemoteNGmacApp.onAppear
    var isDirty: () -> Bool = { false }
    var fileURL: () -> URL? = { nil }
    var save: () -> Void = {}
    var saveAs: (URL) -> Void = { _ in }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard isDirty() else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = "Unsaved Changes"
        alert.informativeText = "You have unsaved changes. Do you want to save before quitting?"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        switch alert.runModal() {
        case .alertFirstButtonReturn:   // Save
            if fileURL() != nil {
                save()
            } else {
                // No file yet — prompt for location
                if let url = runSavePanel(defaultName: "confCons.xml") {
                    saveAs(url)
                }
            }
            return .terminateNow

        case .alertSecondButtonReturn:  // Don't Save
            return .terminateNow

        default:                        // Cancel
            return .terminateCancel
        }
    }

    // Called from ContentView via notification
    func runSaveAsFromUI() {
        guard let url = runSavePanel(defaultName: fileURL()?.lastPathComponent ?? "confCons.xml") else { return }
        saveAs(url)
    }

    private func runSavePanel(defaultName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.xml]
        panel.nameFieldStringValue = defaultName
        panel.title = "Save Connections File"
        panel.prompt = "Save"
        return panel.runModal() == .OK ? panel.url : nil
    }
}
