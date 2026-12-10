import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The file panel beside an SSH terminal: browse the server, drag files out to
/// download them, drag files in to upload them.
struct RemoteFilesPanel: View {
    @ObservedObject var files: RemoteFiles
    @State private var showSetup = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            if !files.transfers.isEmpty {
                Divider()
                TransferList(files: files)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 4) {
            Button { files.goUp() } label: { Image(systemName: "arrow.up") }
                .help("Enclosing Folder")
                .disabled(files.path.isEmpty || files.path == "/")
            Text(files.path.isEmpty ? String(localized: "Remote Files") : files.path)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(files.path)
            if files.isLoading { ProgressView().controlSize(.small) }
            Button { files.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh")
                .disabled(files.connection != .ready)
            Menu {
                Toggle("Follow Terminal Folder", isOn: $files.followsTerminal)
                Toggle("Show Hidden Files", isOn: $files.showHidden)
                Divider()
                Button("Go to Home Folder") { files.goHome() }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(files.path, forType: .string)
                }
                .disabled(files.path.isEmpty)
                Divider()
                Button("Report Terminal Folder…") { showSetup = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .frame(height: 30)
        .popover(isPresented: $showSetup, arrowEdge: .bottom) { FolderReportSetup() }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch files.connection {
        case .waiting:
            notice {
                ProgressView().controlSize(.small)
                Text("Waiting for the SSH sign-in…")
            }
        case .unavailable(let reason):
            notice {
                Image(systemName: "folder.badge.questionmark").font(.title2)
                Text(reason)
            }
        case .ready:
            VStack(spacing: 0) {
                RemoteFileTable(files: files)
                if let message = files.listError {
                    footnote("\(message)", systemImage: "exclamationmark.triangle")
                } else if let host = files.terminalElsewhere {
                    footnote("The terminal is on \(host). Files dropped on it go to the folder shown here.",
                             systemImage: "arrow.triangle.branch")
                } else if !files.shellReportsFolder {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "info.circle")
                        Text("Files dropped on the terminal go to the folder shown here.")
                        Button("Follow the shell…") { showSetup = true }
                            .buttonStyle(.link)
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func notice<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 8, content: content)
            .font(.callout)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func footnote(_ text: LocalizedStringKey, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shell folder setup

/// Most shells do not report their folder over SSH. One line in the server's
/// shell startup file makes them send OSC 7, which the panel follows.
private struct FolderReportSetup: View {
    static let bash = #"PROMPT_COMMAND='printf "\033]7;file://%s%s\033\\" "$HOSTNAME" "$PWD"'"${PROMPT_COMMAND:+;$PROMPT_COMMAND}""#
    static let zsh = #"_osc7() { printf '\e]7;file://%s%s\e\\' "$HOST" "$PWD" }; autoload -Uz add-zsh-hook; add-zsh-hook precmd _osc7"#

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Follow the Terminal's Folder").font(.headline)
            Text("Add one line to your shell's startup file on the server, then sign in again. The panel then follows `cd` in the terminal, and files dropped on the terminal go to its current folder.")
                .fixedSize(horizontal: false, vertical: true)
            snippet("bash — ~/.bashrc", Self.bash)
            snippet("zsh — ~/.zshrc", Self.zsh)
        }
        .font(.callout)
        .padding(14)
        .frame(width: 420)
    }

    private func snippet(_ title: String, _ code: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
                .controlSize(.small)
            }
            Text(code)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
        }
    }
}

// MARK: - Transfers

private struct TransferList: View {
    @ObservedObject var files: RemoteFiles

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(files.transfers) { TransferRow(transfer: $0, files: files) }
            }
            .padding(8)
        }
        .frame(maxHeight: 150)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct TransferRow: View {
    @ObservedObject var transfer: FileTransfer
    let files: RemoteFiles

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: transfer.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundColor(iconColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.name).font(.caption).lineLimit(1).truncationMode(.middle)
                if transfer.state == .running || transfer.state == .queued {
                    ProgressView(value: transfer.fraction).controlSize(.small)
                }
                Text(detail).font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Button { files.dismiss(transfer) } label: {
                Image(systemName: transfer.isActive ? "xmark.circle.fill" : "xmark")
            }
            .buttonStyle(.borderless)
            .help(transfer.isActive ? String(localized: "Cancel") : String(localized: "Remove"))
        }
    }

    private var iconColor: Color {
        switch transfer.state {
        case .failed: return .red
        case .finished: return .green
        default: return .accentColor
        }
    }

    private var detail: String {
        let target = String(localized: "to \(transfer.destination)")
        switch transfer.state {
        case .queued: return String(localized: "Waiting · \(target)")
        case .running:
            let f = ByteCountFormatter()
            return String(localized: "\(f.string(fromByteCount: transfer.done)) of \(f.string(fromByteCount: transfer.total)) · \(target)")
        case .finished: return String(localized: "Done · \(target)")
        case .cancelled: return String(localized: "Cancelled")
        case .failed(let message): return message
        }
    }
}

// MARK: - File table

/// How the file list is ordered. Folders stay above files either way, as in the
/// Finder's "Keep folders on top"; ties fall back to the name, A to Z.
struct RemoteSortOrder: Equatable {
    enum Key: String { case name, size, date }

    var key: Key
    var ascending: Bool

    static let storageKey = "remoteFilesSortOrder"
    static let `default` = RemoteSortOrder(key: .name, ascending: true)

    /// The order last chosen in any SSH tab.
    static var saved: RemoteSortOrder {
        let parts = (UserDefaults.standard.string(forKey: storageKey) ?? "").split(separator: ":")
        guard parts.count == 2, let key = Key(rawValue: String(parts[0])) else { return .default }
        return RemoteSortOrder(key: key, ascending: parts[1] != "desc")
    }

    func save() {
        UserDefaults.standard.set("\(key.rawValue):\(ascending ? "asc" : "desc")", forKey: Self.storageKey)
    }

    init(key: Key, ascending: Bool) {
        self.key = key
        self.ascending = ascending
    }

    init?(descriptor: NSSortDescriptor) {
        guard let raw = descriptor.key, let key = Key(rawValue: raw) else { return nil }
        self.init(key: key, ascending: descriptor.ascending)
    }

    var descriptor: NSSortDescriptor { NSSortDescriptor(key: key.rawValue, ascending: ascending) }

    func sorted(_ entries: [RemoteEntry]) -> [RemoteEntry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let byName = a.name.localizedStandardCompare(b.name)
            let order: ComparisonResult
            switch key {
            case .name:
                order = byName
            case .size:
                order = Self.compare(a.size, b.size)
            case .date:
                order = Self.compare(a.modified, b.modified)
            }
            if order == .orderedSame { return byName == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    /// Missing values (a folder's size, an unknown date) count as the smallest.
    private static func compare<T: Comparable>(_ a: T?, _ b: T?) -> ComparisonResult {
        switch (a, b) {
        case let (x?, y?): return x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedAscending
        case (_, nil): return .orderedDescending
        }
    }
}

/// AppKit's table, for file promises: Finder asks for a dragged file only once it
/// is dropped, and says where to put it.
struct RemoteFileTable: NSViewRepresentable {
    @ObservedObject var files: RemoteFiles

    func makeCoordinator() -> Coordinator { Coordinator(files: files) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = RemoteTableView()
        table.coordinator = context.coordinator
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.rowHeight = 20
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        let name = NSTableColumn(identifier: .init("name"))
        name.title = String(localized: "Name")
        name.minWidth = 100
        let size = NSTableColumn(identifier: .init("size"))
        size.title = String(localized: "Size")
        size.width = 64
        size.minWidth = 50
        let date = NSTableColumn(identifier: .init("date"))
        date.title = String(localized: "Modified")
        date.width = 110
        date.minWidth = 60
        [name, size, date].forEach(table.addTableColumn)
        // Clicking a header sorts by it; clicking again reverses the order.
        for column in [name, size, date] {
            column.sortDescriptorPrototype = NSSortDescriptor(key: column.identifier.rawValue, ascending: true)
        }

        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular
        context.coordinator.table = table
        table.sortDescriptors = [context.coordinator.sortOrder.descriptor]

        let scroll = ColumnFittingScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(entries: files.entries, path: files.path)
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate {
        let files: RemoteFiles
        weak var table: NSTableView?
        /// The rows as shown: the folder's entries in the chosen order.
        private(set) var entries: [RemoteEntry] = []
        /// The entries as the model lists them.
        private var listed: [RemoteEntry] = []
        private var path = ""
        private(set) var sortOrder = RemoteSortOrder.saved
        private let promiseQueue: OperationQueue = {
            let q = OperationQueue()
            q.qualityOfService = .userInitiated
            return q
        }()
        private static let dateFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .short
            f.timeStyle = .short
            return f
        }()

        init(files: RemoteFiles) { self.files = files }

        func update(entries: [RemoteEntry], path: String) {
            guard entries != listed || path != self.path else { return }
            let folderChanged = path != self.path
            listed = entries
            self.path = path
            showSorted(keepSelection: !folderChanged)
            if folderChanged { table?.scrollRowToVisible(0) }
        }

        /// Re-sorts the rows, keeping the selected entries selected.
        private func showSorted(keepSelection: Bool) {
            let selected = keepSelection
                ? Set(table?.selectedRowIndexes.compactMap { entry(at: $0)?.path } ?? [])
                : []
            entries = sortOrder.sorted(listed)
            table?.reloadData()
            let rows = IndexSet(entries.indices.filter { selected.contains(entries[$0].path) })
            if !rows.isEmpty { table?.selectRowIndexes(rows, byExtendingSelection: false) }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let order = tableView.sortDescriptors.first.flatMap(RemoteSortOrder.init(descriptor:)),
                  order != sortOrder else { return }
            sortOrder = order
            order.save()
            showSorted(keepSelection: true)
        }

        func entry(at row: Int) -> RemoteEntry? {
            entries.indices.contains(row) ? entries[row] : nil
        }

        /// The clicked row if it is part of the selection, else the selection.
        func targetEntries() -> [RemoteEntry] {
            guard let table else { return [] }
            let clicked = table.clickedRow
            if clicked >= 0 && !table.selectedRowIndexes.contains(clicked) {
                return entry(at: clicked).map { [$0] } ?? []
            }
            return table.selectedRowIndexes.compactMap(entry(at:))
        }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let column = tableColumn, let entry = entry(at: row) else { return nil }
            let id = column.identifier
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
            switch id.rawValue {
            case "name":
                cell.textField?.stringValue = entry.name
                cell.imageView?.image = icon(for: entry)
                cell.toolTip = entry.isSymlink ? "\(entry.name) (link)" : entry.name
            case "size":
                cell.textField?.stringValue = entry.size.map {
                    ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
                } ?? "—"
            default:
                cell.textField?.stringValue = entry.modified.map(Self.dateFormatter.string(from:)) ?? ""
            }
            return cell
        }

        private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            var leading = cell.leadingAnchor
            if id.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16),
                    image.heightAnchor.constraint(equalToConstant: 16),
                ])
                leading = image.trailingAnchor
            } else {
                text.textColor = .secondaryLabelColor
                if id.rawValue == "size" { text.alignment = .right }
            }
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: leading, constant: 4),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        private func icon(for entry: RemoteEntry) -> NSImage {
            if entry.isDirectory { return NSWorkspace.shared.icon(for: .folder) }
            let ext = (entry.name as NSString).pathExtension
            return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }

        // MARK: Actions

        @objc func doubleClicked(_ sender: NSTableView) {
            guard let entry = entry(at: sender.clickedRow) else { return }
            if entry.isDirectory { files.open(entry) } else { downloadToDownloads([entry]) }
        }

        func downloadToDownloads(_ entries: [RemoteEntry]) {
            guard !entries.isEmpty,
                  let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            else { return }
            files.download(entries, into: folder)
        }

        func downloadChoosingFolder(_ entries: [RemoteEntry]) {
            guard !entries.isEmpty else { return }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Download Here")
            panel.message = entries.count == 1 ? String(localized: "Download “\(entries[0].name)” to:") : String(localized: "Download the selected items (\(entries.count)) to:")
            let handle: (NSApplication.ModalResponse) -> Void = { [files] response in
                guard response == .OK, let url = panel.url else { return }
                files.download(entries, into: url)
            }
            if let window = table?.window { panel.beginSheetModal(for: window, completionHandler: handle) }
            else { handle(panel.runModal()) }
        }

        // MARK: Drag out (download)

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard let entry = entry(at: row) else { return nil }
            let type = entry.isDirectory ? UTType.folder : (UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = entry
            return provider
        }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            (provider.userInfo as? RemoteEntry)?.name ?? "file"
        }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            // Called on promiseQueue, after the drop; waits for the download.
            guard let entry = provider.userInfo as? RemoteEntry else {
                completionHandler(SFTPError(message: String(localized: "Nothing to download.")))
                return
            }
            let done = DispatchSemaphore(value: 0)
            var failure: Error?
            DispatchQueue.main.async {
                self.files.download(entry, to: url) { error in
                    failure = error
                    done.signal()
                }
            }
            done.wait()
            completionHandler(failure)
        }

        func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            promiseQueue
        }

        // MARK: Drop in (upload)

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            // Our own rows being dragged are promises, not local files.
            guard info.draggingSource as? NSTableView !== tableView, files.connection == .ready,
                  !fileURLs(info).isEmpty else { return [] }
            if op == .on, let entry = entry(at: row), entry.isDirectory { return .copy }
            // Anywhere else means the folder being shown.
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let urls = fileURLs(info)
            guard !urls.isEmpty else { return false }
            var folder = path
            if row >= 0, dropOperation == .on, let entry = entry(at: row), entry.isDirectory { folder = entry.path }
            guard !folder.isEmpty else { return false }
            files.upload(urls, to: folder, from: tableView.window)
            return true
        }

        private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }
    }
}

/// Hides the Modified, then the Size column when the panel is too narrow for
/// them, so the names never need horizontal scrolling.
final class ColumnFittingScrollView: NSScrollView {
    static let sizeColumnMinWidth: CGFloat = 200
    static let dateColumnMinWidth: CGFloat = 320

    override func tile() {
        super.tile()
        guard let table = documentView as? NSTableView else { return }
        let width = contentSize.width
        for column in table.tableColumns {
            switch column.identifier.rawValue {
            case "size": column.isHidden = width < Self.sizeColumnMinWidth
            case "date": column.isHidden = width < Self.dateColumnMinWidth
            default: break
            }
        }
        // Name takes whatever the other visible columns leave.
        guard let name = table.tableColumns.first(where: { $0.identifier.rawValue == "name" }) else { return }
        let others = table.tableColumns.filter { $0 !== name && !$0.isHidden }
        let spacing = table.intercellSpacing.width * CGFloat(others.count + 1)
        name.width = max(name.minWidth, width - others.reduce(0) { $0 + $1.width } - spacing)
    }
}

/// The table with a context menu for the clicked rows.
final class RemoteTableView: NSTableView {
    weak var coordinator: RemoteFileTable.Coordinator?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        if row >= 0 && !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        guard let coordinator else { return nil }
        let entries = selectedRowIndexes.compactMap(coordinator.entry(at:))
        let menu = NSMenu()
        if entries.count == 1, entries[0].isDirectory {
            menu.addItem(ClosureMenuItem(String(localized: "Open")) { coordinator.files.open(entries[0]) })
            menu.addItem(.separator())
        }
        if !entries.isEmpty {
            menu.addItem(ClosureMenuItem(String(localized: "Download to Downloads")) { coordinator.downloadToDownloads(entries) })
            menu.addItem(ClosureMenuItem(String(localized: "Download To…")) { coordinator.downloadChoosingFolder(entries) })
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(String(localized: "Copy Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entries.map(\.path).joined(separator: "\n"), forType: .string)
            })
        }
        menu.addItem(ClosureMenuItem(String(localized: "Refresh")) { coordinator.files.refresh() })
        return menu
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func fire() { handler() }
}
