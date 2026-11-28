import SwiftUI
import AppKit

// MARK: - Tab bar

/// mRemoteNG-style tab strip above the detail pane: an info tab for the selected
/// connection followed by one tab per open session.
struct SessionTabBar: View {
    @ObservedObject var manager: SessionManager

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        TabButton(title: "Info", systemImage: "info.circle",
                                  isActive: manager.activeTabID == nil) {
                            manager.activeTabID = nil
                        }
                        ForEach(manager.tabs) { tab in
                            SessionTabButton(tab: tab, isActive: manager.activeTabID == tab.id,
                                             select: { manager.activeTabID = tab.id },
                                             close: { manager.close(tab) })
                                .id(tab.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                // Tabs past the right edge are otherwise out of sight: keep the
                // active one, including a newly opened one, scrolled into view.
                .onChange(of: manager.activeTabID) { id in reveal(id, with: proxy) }
                .onChange(of: manager.tabs.count) { _ in reveal(manager.activeTabID, with: proxy) }
            }

            if !manager.tabs.isEmpty {
                Divider().frame(height: 18)
                tabListMenu
            }
        }
        .frame(height: SessionTabBar.height)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func reveal(_ id: String?, with proxy: ScrollViewProxy) {
        guard let id else { return }
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
        }
    }

    /// Every open session, for switching when the strip is too narrow to show them all.
    private var tabListMenu: some View {
        Menu {
            ForEach(manager.tabs) { tab in
                Button {
                    manager.activeTabID = tab.id
                } label: {
                    if manager.activeTabID == tab.id {
                        Label(tab.title, systemImage: "checkmark")
                    } else {
                        Text(tab.title)
                    }
                }
            }
        } label: {
            Label("\(manager.tabs.count)", systemImage: "rectangle.stack")
                .labelStyle(.titleAndIcon)
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 8)
        .help("All open sessions")
    }

    static let height: CGFloat = 32
}

private struct TabButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.callout)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(isActive ? Color.accentColor.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SessionTabButton: View {
    @ObservedObject var tab: SessionTab
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            // Shortened by hand: the strip scrolls, so it never asks the text to fit.
            Text(Self.shortened(tab.title))
                .font(.callout)
                .lineLimit(1)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovering || isActive ? 1 : 0.4)
            .help("Disconnect and close tab (⌘W)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 24)
        .background(isActive ? Color.accentColor.opacity(0.18) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .help(tab.node.hostname)
    }

    static func shortened(_ title: String, limit: Int = 28) -> String {
        guard title.count > limit else { return title }
        let head = (limit - 1) / 2
        return title.prefix(head) + "…" + title.suffix(limit - 1 - head)
    }

    private var statusColor: Color {
        switch tab.status {
        case .connecting: return .orange
        case .connected: return .green
        case .disconnected: return .red
        }
    }
}

// MARK: - Session content

struct SessionTabContentView: View {
    @ObservedObject var tab: SessionTab
    let manager: SessionManager

    var body: some View {
        ZStack(alignment: tab.noticeAlignment) {
            SessionViewContainer(view: tab.view)
                .id(tab.id)

            switch tab.status {
            case .connecting:
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Connecting to \(tab.node.hostname)…")
                        .foregroundColor(.secondary)
                }
            case .connected:
                EmptyView()
            case .disconnected(let message):
                VStack(spacing: 12) {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Disconnected from \(tab.node.hostname)")
                        .font(.headline)
                    Text(message)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    HStack {
                        Button("Reconnect") { try? tab.reconnect() }
                            .buttonStyle(.borderedProminent)
                        Button("Close Tab") { manager.close(tab) }
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(16)
            }
        }
        .background(Color.black)
    }
}

/// Hosts a session's long-lived NSView; the view is owned by its SessionTab so it
/// survives switching between tabs.
struct SessionViewContainer: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
