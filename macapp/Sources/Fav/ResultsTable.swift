import AppKit
import SwiftUI

extension Notification.Name {
    static let favFocusResults = Notification.Name("favFocusResults")
    static let favTypeInSearch = Notification.Name("favTypeInSearch")
}

/// Keyboard handling for the result table: Space/Return/Esc/⌘⌫ act on the
/// selection, and printable keys are handed back to the search field so the
/// user never has to click back into it.
@MainActor
final class FavTableView: NSTableView {
    var onPreview: (() -> Void)?
    var onOpen: (() -> Void)?
    var onReveal: (() -> Void)?
    var onEscape: (() -> Void)?
    var onTrash: (() -> Void)?
    var onType: ((String) -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 49:  // space
            if flags.isEmpty {
                onPreview?()
                return
            }
        case 36, 76:  // return, enter
            if flags == .command {
                onReveal?()
                return
            }
            if flags.isEmpty {
                onOpen?()
                return
            }
        case 53:  // escape
            if flags.isEmpty {
                onEscape?()
                return
            }
        case 51, 117:  // delete, forward delete
            if flags == .command {
                onTrash?()
                return
            }
        default:
            break
        }
        if flags.isEmpty || flags == .shift,
           let characters = event.characters, !characters.isEmpty,
           characters.unicodeScalars.allSatisfy({
               $0.value >= 32 && $0.value < 0xF700 && $0.value != 127
           }) {
            onType?(characters)
            return
        }
        super.keyDown(with: event)
    }
}

struct ResultsTable: NSViewRepresentable {
    @ObservedObject var model: SearchModel
    var onEscape: () -> Void

    static func sortKey(forColumn identifier: String) -> Replica.SortKey? {
        switch identifier {
        case "name": return .name
        case "path": return .path
        case "size": return .size
        case "date", "mtime": return .mtime
        case "source": return .source
        default: return nil
        }
    }

    static func columnIdentifier(for key: Replica.SortKey) -> String {
        switch key {
        case .name: return "name"
        case .path: return "path"
        case .size: return "size"
        case .mtime: return "date"
        case .source: return "source"
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onEscape: onEscape)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = FavTableView()
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = false
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 6, height: 1)
        table.usesAlternatingRowBackgroundColors = false
        table.selectionHighlightStyle = .regular
        table.style = .plain
        table.focusRingType = .none
        table.gridStyleMask = []
        table.autosaveName = "FavResultsTableV2"
        table.frame = NSRect(x: 0, y: 0, width: 760, height: 0)
        table.autoresizingMask = [.width]
        table.setDraggingSourceOperationMask(.copy, forLocal: false)

        let columns: [(String, String, CGFloat, CGFloat)] = [
            ("name", "Name", 210, 110),
            ("path", "Path", 230, 100),
            ("source", "Source", 62, 54),
            ("size", "Size", 75, 56),
            ("date", "Date Modified", 145, 84),
        ]
        for (identifier, title, width, minWidth) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            column.minWidth = minWidth
            column.resizingMask = [.userResizingMask, .autoresizingMask]
            column.sortDescriptorPrototype = NSSortDescriptor(key: identifier, ascending: true)
            table.addTableColumn(column)
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        coordinator.attach(table: table)
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.sync()
        context.coordinator.fitColumnsIfNeeded(in: scrollView)
    }
}

extension ResultsTable {
    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        private let model: SearchModel
        private let onEscape: () -> Void
        private weak var tableView: FavTableView?
        private var isSyncing = false
        private var syncedHitsRevision = -1
        private var syncedSelected: Set<UInt32> = []
        private var syncedCursor: UInt32?
        private var observers: [NSObjectProtocol] = []
        private var didFitColumns = false

        private static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter
        }()

        init(model: SearchModel, onEscape: @escaping () -> Void) {
            self.model = model
            self.onEscape = onEscape
            super.init()
        }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func attach(table: FavTableView) {
            tableView = table
            table.onPreview = { [weak self] in self?.model.previewSelection() }
            table.onOpen = { [weak self] in self?.model.openSelectedOrFirst() }
            table.onReveal = { [weak self] in
                guard let self, let row = self.model.selectedRow() else { return }
                self.model.reveal(row)
            }
            table.onEscape = { [weak self] in self?.onEscape() }
            table.onTrash = { [weak self] in self?.model.trashSelection() }
            table.onType = { text in
                NotificationCenter.default.post(
                    name: .favTypeInSearch, object: nil, userInfo: ["text": text]
                )
            }
            let menu = NSMenu()
            menu.delegate = self
            table.menu = menu

            let observer = NotificationCenter.default.addObserver(
                forName: .favFocusResults, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.focusResults() }
            }
            observers.append(observer)
        }

        /// Let the Date column absorb the spare width once the view has a real
        /// size, the way Finder's last column does.
        func fitColumnsIfNeeded(in scrollView: NSScrollView) {
            guard !didFitColumns, scrollView.bounds.width > 0, let table = tableView else { return }
            didFitColumns = true
            table.sizeLastColumnToFit()
        }

        private func focusResults() {
            guard let table = tableView else { return }
            table.window?.makeFirstResponder(table)
            if let index = model.selectionIndex {
                table.scrollRowToVisible(index)
            }
        }

        func sync() {
            guard let table = tableView else { return }
            let hitsChanged = syncedHitsRevision != model.hitsRevision
            if hitsChanged {
                syncedHitsRevision = model.hitsRevision
                table.reloadData()
            }
            if let key = model.sortKey {
                let existing = table.sortDescriptors.first
                let existingKey = existing?.key.flatMap(ResultsTable.sortKey(forColumn:))
                if existingKey != key || existing?.ascending != model.sortAscending {
                    table.sortDescriptors = [
                        NSSortDescriptor(
                            key: ResultsTable.columnIdentifier(for: key),
                            ascending: model.sortAscending
                        )
                    ]
                }
            }
            guard hitsChanged || syncedSelected != model.selected || syncedCursor != model.selection
            else { return }
            syncedSelected = model.selected
            syncedCursor = model.selection

            let target = selectedRowIndexes()
            if table.selectedRowIndexes != target {
                isSyncing = true
                table.selectRowIndexes(target, byExtendingSelection: false)
                isSyncing = false
            }
            if let cursor = model.selection, let index = model.selectionIndex,
               index < model.hits.count, model.hits[index] == cursor {
                table.scrollRowToVisible(index)
            }
        }

        private func selectedRowIndexes() -> IndexSet {
            guard !model.selected.isEmpty else { return IndexSet() }
            var indexes = IndexSet()
            for (index, slot) in model.hits.enumerated() where model.selected.contains(slot) {
                indexes.insert(index)
            }
            return indexes
        }

        // MARK: data source / delegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            model.hits.count
        }

        func tableView(
            _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
        ) -> NSView? {
            guard let tableColumn, let descriptor = model.row(at: row) else { return nil }
            let cell = cellView(for: tableColumn.identifier, in: tableView)
            guard let field = cell.textField else { return cell }
            switch tableColumn.identifier.rawValue {
            case "name":
                cell.imageView?.image = IconCache.icon(isDir: descriptor.isDir, name: descriptor.name)
                field.stringValue = descriptor.name
                field.font = .systemFont(ofSize: 12, weight: .medium)
                field.textColor = .labelColor
                field.alignment = .left
            case "path":
                field.stringValue = descriptor.folder
                field.font = .systemFont(ofSize: 12)
                field.textColor = .secondaryLabelColor
                field.alignment = .left
            case "source":
                field.stringValue = descriptor.source == .local ? "Local" : "SMB"
                field.font = .systemFont(ofSize: 12, weight: .medium)
                field.textColor = descriptor.source == .local
                    ? .systemTeal : .secondaryLabelColor
                field.alignment = .left
            case "size":
                field.stringValue =
                    descriptor.isDir
                    ? ""
                    : ByteCountFormatter.string(
                        fromByteCount: Int64(min(descriptor.size, UInt64(Int64.max))),
                        countStyle: .file
                    )
                field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                field.textColor = .secondaryLabelColor
                field.alignment = .right
            case "date":
                field.stringValue =
                    descriptor.mtimeNs == 0
                    ? "" : Coordinator.dateFormatter.string(from: descriptor.mtime)
                field.font = .systemFont(ofSize: 12)
                field.textColor = .secondaryLabelColor
                field.alignment = .left
            default:
                break
            }
            cell.toolTip = descriptor.path
            return cell
        }

        private func cellView(
            for identifier: NSUserInterfaceItemIdentifier, in tableView: NSTableView
        ) -> NSTableCellView {
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self)
                as? NSTableCellView
            {
                return reused
            }
            let cell = NSTableCellView()
            cell.identifier = identifier
            let field = NSTextField(labelWithString: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.lineBreakMode = .byTruncatingMiddle
            field.cell?.truncatesLastVisibleLine = true
            cell.addSubview(field)
            cell.textField = field

            if identifier.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                image.imageScaling = .scaleProportionallyDown
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16),
                    image.heightAnchor.constraint(equalToConstant: 16),
                    field.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
                    field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            } else {
                NSLayoutConstraint.activate([
                    field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing, let table = tableView else { return }
            let indexes = table.selectedRowIndexes
            var slots: [UInt32] = []
            slots.reserveCapacity(indexes.count)
            for index in indexes where index < model.hits.count {
                slots.append(model.hits[index])
            }
            let row = table.selectedRow
            let cursor: UInt32? =
                row >= 0 && row < model.hits.count ? model.hits[row] : slots.first
            model.setSelection(slots, cursor: cursor)
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard let descriptor = tableView.sortDescriptors.first,
                  let identifier = descriptor.key,
                  let key = ResultsTable.sortKey(forColumn: identifier)
            else { return }
            model.setSort(key: key, ascending: descriptor.ascending)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard row >= 0, row < model.hits.count, let descriptor = model.row(at: row),
                  FileManager.default.fileExists(atPath: descriptor.path) else { return nil }
            return URL(fileURLWithPath: descriptor.path) as NSURL
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table = tableView else { return }
            let row = table.clickedRow
            guard row >= 0, row < model.hits.count, let descriptor = model.row(at: row) else { return }
            model.select(index: row)
            model.open(descriptor)
        }

        // MARK: context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table = tableView else { return }
            let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
            guard row >= 0, row < model.hits.count else { return }
            let slot = model.hits[row]
            if !model.selected.contains(slot) {
                model.setSelection([slot], cursor: slot)
            }
            let isDirectory = model.row(at: row)?.isDir == true
            addItem(menu, isDirectory ? "Open Folder" : "Open", #selector(menuOpen))
            addItem(menu, "Quick Look", #selector(menuQuickLook))
            addItem(menu, "Reveal in Finder", #selector(menuReveal))
            menu.addItem(.separator())
            addItem(menu, "Copy", #selector(menuCopy))
            addItem(menu, "Paste Into Folder", #selector(menuPaste))
            addItem(menu, "Move Into Folder", #selector(menuMove))
            addItem(menu, "Copy Path", #selector(menuCopyPath))
            menu.addItem(.separator())
            addItem(menu, "Move to Trash", #selector(menuTrash))
        }

        private func addItem(_ menu: NSMenu, _ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        @objc private func menuOpen() {
            if let row = model.selectedRow() { model.open(row) }
        }

        @objc private func menuQuickLook() {
            model.previewSelection()
        }

        @objc private func menuReveal() {
            if let row = model.selectedRow() { model.reveal(row) }
        }

        @objc private func menuCopy() {
            _ = model.copySelection()
        }

        @objc private func menuPaste() {
            model.paste(moving: false)
        }

        @objc private func menuMove() {
            model.paste(moving: true)
        }

        @objc private func menuCopyPath() {
            model.copySelectedPaths()
        }

        @objc private func menuTrash() {
            model.trashSelection()
        }
    }
}
