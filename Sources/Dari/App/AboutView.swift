import AppKit
import SwiftUI

/// About Dari: version, the relationship to mRemoteNG, and the licenses of the
/// software bundled with it.
struct AboutView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text(verbatim: AppIdentity.name)
                .font(.system(size: 26, weight: .semibold))
            Text("Version \(AppIdentity.version) (\(AppIdentity.build))")
                .font(.callout)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
            Text("A remote connection manager for RDP, VNC and SSH that reads and writes mRemoteNG connection files.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                Text("Dari is an independent project. It is not affiliated with, endorsed by or supported by the mRemoteNG project. mRemoteNG is named only to describe file compatibility. Please report problems with Dari to Dari, not to mRemoteNG.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
            }

            Text("Dari is free software, licensed under the GNU General Public License, version 3 or later. It comes with no warranty.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Source Code") { NSWorkspace.shared.open(AppIdentity.sourceURL) }
                Button("Licenses…") { openWindow(id: LicensesView.windowID) }
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

/// NOTICE.md, Dari's own license, then the license texts collected when the app was built.
struct LicensesView: View {
    static let windowID = "licenses"

    var body: some View {
        ReadOnlyTextView(text: Self.text)
            .frame(minWidth: 560, minHeight: 480)
    }

    private static var text: String {
        let parts = ["NOTICE.md", "LICENSE", "ThirdPartyLicenses.txt"].compactMap { name -> String? in
            guard let url = Bundle.main.url(forResource: name, withExtension: nil) else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        return parts.isEmpty
            ? String(localized: "The license files are added when the app is built with build-app.sh.")
            : parts.joined(separator: "\n\n")
    }
}

/// A scrolling, selectable text view; long texts are much faster in AppKit.
private struct ReadOnlyTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            view.textContainerInset = NSSize(width: 10, height: 10)
            view.string = text
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
