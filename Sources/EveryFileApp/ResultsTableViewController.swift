import AppKit
import EveryFileCore
import Foundation
import UniformTypeIdentifiers

/// Pure AppKit virtualized `NSTableView` capable of smooth 120Hz scrolling across 1,000,000+ rows.
@MainActor
final class ResultsTableViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let appState: AppState
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()

    private var iconCache: [String: NSImage] = [:]
    private var rowCache: [UInt32: ResolvedEntry] = [:]
    private var dateStringCache: [Int64: String] = [:]
    private let folderIcon: NSImage = {
        let img = NSWorkspace.shared.icon(for: .folder)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()

    private let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    var onSelectionChanged: ((URL?) -> Void)?
    var onRequestBatchRename: (([String]) -> Void)?

    init(appState: AppState) {
        self.appState = appState
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = 22
        tableView.intercellSpacing = NSSize(width: 8, height: 2)
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openSelectedFiles)
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)

        addColumn(id: "name", title: "Name", width: 280, sortKey: "name")
        addColumn(id: "path", title: "Path", width: 420, sortKey: "path")
        addColumn(id: "size", title: "Size", width: 90, sortKey: "size", alignment: .right)
        addColumn(id: "dateModified", title: "Date Modified", width: 140, sortKey: "dateModified")
        addColumn(id: "dateCreated", title: "Date Created", width: 140, sortKey: "dateCreated")
        addColumn(id: "fileExtension", title: "Ext", width: 64, sortKey: "fileExtension")

        let menu = NSMenu()
        menu.addItem(withTitle: "Open", action: #selector(openSelectedFiles), keyEquivalent: "")
        menu.addItem(withTitle: "Reveal in Finder", action: #selector(revealInFinder), keyEquivalent: "")
        menu.addItem(withTitle: "Open Parent in Terminal", action: #selector(openInTerminal), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Copy Full Path", action: #selector(copyFullPaths), keyEquivalent: "")
        menu.addItem(withTitle: "Copy File", action: #selector(copyFilesToPasteboard), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Batch Rename Selected…", action: #selector(requestBatchRename), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Move to Trash", action: #selector(moveSelectedToTrash), keyEquivalent: "")
        tableView.menu = menu

        scrollView.documentView = tableView
        self.view = scrollView
    }

    private func addColumn(
        id: String,
        title: String,
        width: CGFloat,
        sortKey: String,
        alignment: NSTextAlignment = .left
    ) {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        col.title = title
        col.width = width
        col.minWidth = 50
        col.headerCell.alignment = alignment
        col.sortDescriptorPrototype = NSSortDescriptor(key: sortKey, ascending: true)
        tableView.addTableColumn(col)
    }

    func reloadResults() {
        rowCache.removeAll(keepingCapacity: true)
        tableView.reloadData()
        if !appState.matchedIDs.isEmpty {
            tableView.scrollRowToVisible(0)
        }
        appState.updateSelection([])
        onSelectionChanged?(nil)
    }

    func focusTable() {
        view.window?.makeFirstResponder(tableView)
        if tableView.selectedRowIndexes.isEmpty && !appState.matchedIDs.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        appState.matchedIDs.count
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let desc = tableView.sortDescriptors.first,
              let key = desc.key,
              let col = SortColumn(rawValue: key) else { return }
        appState.sortSpec = SortSpec(column: col, ascending: desc.ascending, foldersFirst: true)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row < appState.matchedIDs.count else { return nil }
        let entry = appState.indexManager.resolve(appState.matchedIDs[row])
        return URL(fileURLWithPath: entry.fullPath) as NSURL
    }

    // MARK: - NSTableViewDelegate

    private func cachedEntry(for entryId: UInt32) -> ResolvedEntry {
        if let hit = rowCache[entryId] { return hit }
        if rowCache.count >= 512 { rowCache.removeAll(keepingCapacity: true) }
        let resolved = appState.indexManager.resolve(entryId)
        rowCache[entryId] = resolved
        return resolved
    }

    private func cachedDateString(epochSeconds: Int64) -> String {
        guard epochSeconds > 0 else { return "—" }
        let minuteKey = epochSeconds / 60
        if let hit = dateStringCache[minuteKey] { return hit }
        if dateStringCache.count >= 1024 { dateStringCache.removeAll(keepingCapacity: true) }
        let formatted = dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(epochSeconds)))
        dateStringCache[minuteKey] = formatted
        return formatted
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let colId = tableColumn?.identifier, row < appState.matchedIDs.count else { return nil }
        let entry = cachedEntry(for: appState.matchedIDs[row])

        if colId.rawValue == "name" {
            let cellId = NSUserInterfaceItemIdentifier("NameCell")
            let cell: NSTableCellView
            if let existing = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView {
                cell = existing
            } else {
                cell = NSTableCellView()
                cell.identifier = cellId
                let img = NSImageView()
                img.translatesAutoresizingMaskIntoConstraints = false
                let tf = NSTextField(labelWithString: "")
                tf.translatesAutoresizingMaskIntoConstraints = false
                tf.lineBreakMode = .byTruncatingMiddle
                tf.font = .systemFont(ofSize: 12.5)
                cell.addSubview(img)
                cell.addSubview(tf)
                cell.imageView = img
                cell.textField = tf
                NSLayoutConstraint.activate([
                    img.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    img.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    img.widthAnchor.constraint(equalToConstant: 16),
                    img.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            cell.imageView?.image = icon(for: entry)
            let displayName = entry.isDatalessCloud ? "\(entry.name) ☁" : entry.name
            cell.textField?.stringValue = displayName
            cell.textField?.textColor = (entry.isHidden || entry.isOfflineVolume) ? .secondaryLabelColor : .labelColor
            return cell
        }

        let cellId = NSUserInterfaceItemIdentifier("TextCell_\(colId.rawValue)")
        let cell: NSTableCellView
        if let existing = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView {
            cell = existing
        } else {
            cell = NSTableCellView()
            cell.identifier = cellId
            let tf = NSTextField(labelWithString: "")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.lineBreakMode = .byTruncatingMiddle
            tf.font = (colId.rawValue == "size" || colId.rawValue == "dateModified" || colId.rawValue == "dateCreated")
                ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                : .systemFont(ofSize: 12)
            tf.textColor = .secondaryLabelColor
            if colId.rawValue == "size" { tf.alignment = .right }
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }

        switch colId.rawValue {
        case "path":
            cell.textField?.stringValue = entry.parentPath
        case "size":
            cell.textField?.stringValue = entry.isDirectory ? "—" : byteFormatter.string(fromByteCount: Int64(entry.size))
        case "dateModified":
            cell.textField?.stringValue = cachedDateString(epochSeconds: entry.dateModified)
        case "dateCreated":
            cell.textField?.stringValue = cachedDateString(epochSeconds: entry.dateCreated)
        case "fileExtension":
            cell.textField?.stringValue = entry.fileExtension
        default:
            cell.textField?.stringValue = ""
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let rows = tableView.selectedRowIndexes
        let ids = rows.compactMap { row -> UInt32? in
            row < appState.matchedIDs.count ? appState.matchedIDs[row] : nil
        }
        appState.updateSelection(ids)
        onSelectionChanged?(appState.primarySelectedURL)
    }

    private func icon(for entry: ResolvedEntry) -> NSImage {
        if entry.isDirectory { return folderIcon }
        let ext = entry.fileExtension
        if let cached = iconCache[ext] { return cached }
        let utType = UTType(filenameExtension: ext) ?? .data
        let img = NSWorkspace.shared.icon(for: utType)
        img.size = NSSize(width: 16, height: 16)
        iconCache[ext] = img
        return img
    }

    private func selectedEntries() -> [ResolvedEntry] {
        let rows: IndexSet
        if tableView.clickedRow >= 0 && !tableView.selectedRowIndexes.contains(tableView.clickedRow) {
            rows = IndexSet(integer: tableView.clickedRow)
        } else {
            rows = tableView.selectedRowIndexes
        }
        return rows.compactMap { row in
            row < appState.matchedIDs.count ? appState.indexManager.resolve(appState.matchedIDs[row]) : nil
        }
    }

    // MARK: - Actions

    @objc func openSelectedFiles() {
        for entry in selectedEntries() {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry.fullPath))
        }
    }

    @objc func revealInFinder() {
        let urls = selectedEntries().map { URL(fileURLWithPath: $0.fullPath) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc func copyFullPaths() {
        let joined = selectedEntries().map { $0.fullPath }.joined(separator: "\n")
        guard !joined.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(joined, forType: .string)
    }

    @objc func copyFilesToPasteboard() {
        let urls = selectedEntries().map { URL(fileURLWithPath: $0.fullPath) as NSURL }
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls)
    }

    @objc func openInTerminal() {
        guard let first = selectedEntries().first else { return }
        let dirPath = first.isDirectory ? first.fullPath : first.parentPath
        let dirURL = URL(fileURLWithPath: dirPath)
        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([dirURL], withApplicationAt: terminalURL, configuration: config)
        }
    }

    @objc func moveSelectedToTrash() {
        let urls = selectedEntries().map { URL(fileURLWithPath: $0.fullPath) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.recycle(urls) { _, _ in }
    }

    @objc private func requestBatchRename() {
        let paths = appState.selectedIDs.map { appState.indexManager.resolve($0).fullPath }
        guard !paths.isEmpty else { return }
        onRequestBatchRename?(paths)
    }
}
