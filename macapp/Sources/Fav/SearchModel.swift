import AppKit
import Combine
import Foundation

@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" {
        didSet {
            guard oldValue != query else { return }  // SwiftUI re-applies the same value
            scheduleSearch()
            Library.shared.noteTyping()
        }
    }
    @Published private(set) var hits: [UInt32] = [] {
        didSet { hitsRevision += 1 }
    }
    @Published private(set) var hitsRevision = 0
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    /// Every highlighted row. A plain click makes this a single entry; ⌘-click
    /// toggles, ⇧-click extends from `anchorIndex`.
    @Published private(set) var selected: Set<UInt32> = []
    /// The row under the cursor: what Quick Look previews and what the list
    /// scrolls to.
    @Published private(set) var selection: UInt32? {
        didSet {
            guard oldValue != selection else { return }
            if let selection {
                selectionIndex = hits.firstIndex(of: selection)
            } else {
                selectionIndex = nil
            }
        }
    }

    private(set) var selectionIndex: Int?
    private var anchorIndex: Int?
    private var revision = 0
    private var sortRevision = 0
    private var searchInFlight = false
    private var pendingSearchText: String?
    private var pendingQuiet = false
    private var unsortedHits: [UInt32] = []
    private var rowCache: [UInt32: RowDescriptor] = [:]

    @Published private(set) var sortKey: Replica.SortKey?
    @Published private(set) var sortAscending = true

    init() {
        Library.shared.onReady = { [weak self] in
            Task { @MainActor in self?.libraryChanged(rerun: true) }
        }
        Library.shared.onSync = { [weak self] in
            Task { @MainActor in self?.libraryChanged(rerun: true) }
        }
        Library.shared.onNote = { [weak self] in
            Task { @MainActor in self?.libraryChanged(rerun: false) }
        }
    }

    func start() {
        Library.shared.start()
        libraryChanged(rerun: false)
    }

    private func libraryChanged(rerun: Bool) {
        rowCache.removeAll(keepingCapacity: true)
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if rerun, !text.isEmpty {
            scheduleSearch(quiet: true)
        } else if text.isEmpty {
            setStatus(Library.shared.syncNote)
        }
    }

    private func setStatus(_ text: String) {
        if status != text { status = text }
    }

    // MARK: - searching

    /// Search on every keystroke. While a scan is in flight, only the latest
    /// text is remembered and run next, so fast typing never queues stale scans.
    /// `quiet` refreshes (sync/index changes) avoid flashing the busy spinner.
    func scheduleSearch(quiet: Bool = false) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            revision += 1
            pendingSearchText = nil
            pendingQuiet = false
            hits = []
            unsortedHits = []
            selection = nil
            selected = []
            anchorIndex = nil
            setStatus("")
            busy = false
            return
        }
        if searchInFlight {
            if pendingSearchText == nil {
                pendingQuiet = quiet
            } else {
                pendingQuiet = pendingQuiet && quiet
            }
            pendingSearchText = text
            return
        }
        performSearch(text, quiet: quiet)
    }

    func performSearch(_ text: String, quiet: Bool = false) {
        revision += 1
        let expected = revision
        searchInFlight = true
        if !quiet { busy = true }
        Library.shared.search(text, limit: Settings.shared.limit) { [weak self] hits, elapsed in
            guard let self else { return }
            self.searchInFlight = false
            if let pending = self.pendingSearchText {
                let pendingQuiet = self.pendingQuiet
                self.pendingSearchText = nil
                self.pendingQuiet = false
                if self.revision != expected || pending != text {
                    self.performSearch(pending, quiet: pendingQuiet)
                    return
                }
            }
            guard self.revision == expected else { return }
            self.apply(hits: hits, elapsed: elapsed)
        }
    }

    private func apply(hits: [UInt32], elapsed: Double) {
        if busy { busy = false }
        let noun = hits.count == 1 ? "match" : "matches"
        setStatus(
            "\(hits.count.formatted()) \(noun) · \(Int(elapsed.rounded())) ms · "
                + Library.shared.syncNote
        )
        // A background refresh that yields the same hits must not reload the
        // table, reset selection/scroll, or re-sort.
        guard hits != unsortedHits else { return }
        unsortedHits = hits
        self.hits = hits
        rowCache.removeAll(keepingCapacity: true)
        if let selection, hits.contains(selection) {
            selectionIndex = hits.firstIndex(of: selection)
            anchorIndex = selectionIndex
        } else {
            anchorIndex = hits.isEmpty ? nil : 0
            selected = hits.first.map { [$0] } ?? []
            selection = hits.first
            selectionIndex = hits.isEmpty ? nil : 0
        }
        applySort()
    }

    // MARK: - sorting

    func setSort(key: Replica.SortKey, ascending: Bool) {
        if sortKey == key, sortAscending == ascending { return }
        sortKey = key
        sortAscending = ascending
        applySort()
        let label: String
        switch key {
        case .name: label = "Name"
        case .path: label = "Path"
        case .size: label = "Size"
        case .mtime: label = "Date Modified"
        case .source: label = "Source"
        }
        setStatus(
            "\(hits.count.formatted()) matches · sorted by \(label)"
                + " \(ascending ? "↑" : "↓") · " + Library.shared.syncNote
        )
    }

    private func applySort() {
        guard let key = sortKey, hits.count > 1 else { return }
        sortRevision += 1
        let expectedSort = sortRevision
        let expectedSearch = revision
        let snapshot = hits
        Library.shared.sort(snapshot, by: key, ascending: sortAscending) { [weak self] sorted in
            guard let self, self.sortRevision == expectedSort, self.revision == expectedSearch
            else { return }
            self.hits = sorted
            if let selection = self.selection {
                self.selectionIndex = sorted.firstIndex(of: selection)
            }
        }
    }

    /// Full selection replacement, used by the table when AppKit changes the
    /// selection (clicks, shift/cmd-click, page keys).
    func setSelection(_ slots: [UInt32], cursor: UInt32?) {
        selected = Set(slots)
        anchorIndex = cursor.flatMap { hits.firstIndex(of: $0) }
        if let cursor {
            selection = cursor
        } else if selection.map({ !selected.contains($0) }) ?? true {
            selection = slots.first
        }
        selectionIndex = selection.flatMap { hits.firstIndex(of: $0) }
        followPreview()
    }

    func row(at index: Int) -> RowDescriptor? {
        guard index >= 0, index < hits.count else { return nil }
        let slot = hits[index]
        if let cached = rowCache[slot] { return cached }
        guard let row = Library.shared.describe(tagged: slot) else { return nil }
        if rowCache.count > 2000 { rowCache.removeAll(keepingCapacity: true) }
        rowCache[slot] = row
        return row
    }

    func selectedRow() -> RowDescriptor? {
        if let selection, let row = Library.shared.describe(tagged: selection) { return row }
        return row(at: 0)
    }

    // MARK: - selection

    func isSelected(_ slot: UInt32) -> Bool {
        selected.contains(slot)
    }

    func select(index: Int) {
        guard hits.indices.contains(index) else { return }
        anchorIndex = index
        selected = [hits[index]]
        moveCursor(to: index)
    }

    func toggle(index: Int) {
        guard hits.indices.contains(index) else { return }
        let slot = hits[index]
        if selected.contains(slot), selected.count > 1 {
            selected.remove(slot)
        } else {
            selected.insert(slot)
        }
        anchorIndex = index
        moveCursor(to: index)
    }

    func extend(to index: Int) {
        guard hits.indices.contains(index) else { return }
        let anchor = anchorIndex ?? index
        anchorIndex = anchor
        selected = Set(hits[min(anchor, index)...max(anchor, index)])
        moveCursor(to: index)
    }

    func selectAll() {
        guard !hits.isEmpty else { return }
        anchorIndex = 0
        selected = Set(hits)
        moveCursor(to: 0)
    }

    private func moveCursor(to index: Int) {
        guard hits.indices.contains(index) else { return }
        selectionIndex = index
        selection = hits[index]
        followPreview()
    }

    func moveSelection(_ delta: Int, extend: Bool = false) {
        guard !hits.isEmpty else { return }
        let current = selectionIndex ?? (delta > 0 ? -1 : hits.count)
        let next = min(max(current + delta, 0), hits.count - 1)
        if extend {
            self.extend(to: next)
        } else {
            select(index: next)
        }
    }

    /// Right-click acts on the whole selection when the clicked row is part of
    /// it, and on just the clicked row otherwise.
    func prepareContextMenu(row: RowDescriptor, index: Int) {
        if !selected.contains(row.slot) { select(index: index) }
    }

    // MARK: - actions

    func open(_ row: RowDescriptor) {
        if FileManager.default.fileExists(atPath: row.path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: row.path))
        } else if let url = Settings.shared.smbURL(forServerPath: row.serverPath) {
            NSWorkspace.shared.open(url)
        }
    }

    func reveal(_ row: RowDescriptor) {
        if FileManager.default.fileExists(atPath: row.path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.path)])
        } else {
            open(row)
        }
    }

    func copyPath(_ row: RowDescriptor) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(row.path, forType: .string)
    }

    func copySelectedPaths() {
        let rows = selectedRows()
        guard !rows.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rows.map(\.path).joined(separator: "\n"), forType: .string)
        status = "Copied \(rows.count) path\(rows.count == 1 ? "" : "s")"
    }

    /// Move to Trash via Finder's mechanism; when the share does not support
    /// it, ask before deleting permanently.
    func trashSelection() {
        let rows = selectedRows()
        guard !rows.isEmpty else { return }
        let urls = rows.map { URL(fileURLWithPath: $0.path) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            status = "Share not mounted at \(Settings.shared.macRoot) — cannot move to Trash"
            return
        }
        var failed: [URL] = []
        for url in urls {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                failed.append(url)
            }
        }
        let noun = "\(urls.count) item\(urls.count == 1 ? "" : "s")"
        if failed.isEmpty {
            status = "Moved \(noun) to Trash"
        } else {
            let alert = NSAlert()
            alert.messageText = "The share does not support the Trash."
            alert.informativeText =
                "\(failed.count) item\(failed.count == 1 ? "" : "s") could not be moved to the Trash."
                + " Delete permanently?"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete Permanently")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                var removed = 0
                for url in failed where (try? FileManager.default.removeItem(at: url)) != nil {
                    removed += 1
                }
                status = "Deleted \(removed) item\(removed == 1 ? "" : "s") permanently"
            } else {
                status = "Left \(failed.count) item\(failed.count == 1 ? "" : "s") in place"
            }
        }
        Task { @MainActor in await refreshAfterTransfer() }
    }

    func openSelectedOrFirst() {
        if let row = selectedRow() { open(row) }
    }

    /// Rows for the current selection, in list order so Quick Look steps through
    /// them the way the eye reads them.
    func selectedRows() -> [RowDescriptor] {
        guard !selected.isEmpty else { return [] }
        var rows: [RowDescriptor] = []
        var remaining = selected
        for slot in hits where remaining.contains(slot) {
            if let row = Library.shared.describe(tagged: slot) { rows.append(row) }
            remaining.remove(slot)
            if remaining.isEmpty { break }
        }
        // selections that survived a re-query but left the result set
        for slot in remaining {
            if let row = Library.shared.describe(tagged: slot) { rows.append(row) }
        }
        return rows
    }

    // MARK: - clipboard

    /// Puts real file URLs on the pasteboard, so ⌘V in Finder (or any other app)
    /// pastes the files themselves rather than a path string.
    @discardableResult
    func copySelection() -> Bool {
        let rows = selectedRows()
        guard !rows.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        // only stat per row for hand-sized selections; 900k round trips over SMB
        // would take minutes, and the mount check below already covers "not mounted"
        let mounted = FileManager.default.fileExists(atPath: Settings.shared.macRoot)
        let existing = rows.filter { row in
            if row.source == .local {
                return rows.count > 200 || FileManager.default.fileExists(atPath: row.path)
            }
            guard mounted else { return false }
            return rows.count > 200 || FileManager.default.fileExists(atPath: row.path)
        }

        guard !existing.isEmpty else {
            pasteboard.setString(rows.map(\.path).joined(separator: "\n"), forType: .string)
            status =
                "Files not available — copied \(rows.count == 1 ? "the path" : "\(rows.count) paths") instead"
            return true
        }

        pasteboard.writeObjects(existing.map { URL(fileURLWithPath: $0.path) as NSURL })
        status = "Copied \(existing.count) item\(existing.count == 1 ? "" : "s")"
        return true
    }

    /// ⌘V copies the pasted files into the selected folder, ⌥⌘V moves them there
    /// — the same pair Finder offers (Edit ▸ Paste / Move Item Here). A file row
    /// pastes into its own folder.
    func paste(moving: Bool) {
        let pasteboard = NSPasteboard.general
        let urls =
            pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? []

        guard !urls.isEmpty else {
            status = "Nothing to paste"
            return
        }
        guard let row = selectedRow() else {
            status = moving ? "Select a folder to move into" : "Select a folder to paste into"
            return
        }

        let folder = row.isDir ? row.path : (row.path as NSString).deletingLastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            status = "Share not mounted at \(Settings.shared.macRoot) — cannot paste"
            return
        }
        guard !urls.contains(where: { $0.path == folder || folder.hasPrefix($0.path + "/") }) else {
            status = "Cannot paste a folder into itself"
            return
        }
        transfer(urls, into: folder, label: row.folder, moving: moving)
    }

    private func transfer(_ urls: [URL], into folder: String, label: String, moving: Bool) {
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        let noun = "\(urls.count) item\(urls.count == 1 ? "" : "s")"
        status = "\(moving ? "Moving" : "Copying") \(noun)…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var moved = 0
            var failed: [String] = []
            for url in urls {
                let destination = directory.appendingPathComponent(url.lastPathComponent)
                do {
                    if moving {
                        try FileManager.default.moveItem(at: url, to: destination)
                    } else {
                        try FileManager.default.copyItem(at: url, to: destination)
                    }
                    moved += 1
                } catch {
                    failed.append(url.lastPathComponent)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                var message =
                    "\(moving ? "Moved" : "Copied") \(moved) item\(moved == 1 ? "" : "s") to \(label)"
                if let first = failed.first {
                    message += " · \(failed.count) failed (\(first))"
                }
                self.status = message
                Task { @MainActor in await self.refreshAfterTransfer() }
            }
        }
    }

    /// The share's index learns about a move through inotify and the replica
    /// through the long poll, so a short wait keeps the list honest.
    private func refreshAfterTransfer() async {
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        Library.shared.syncNow()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { performSearch(text) }
    }

    // MARK: - quick look

    func previewSelection() {
        if PreviewPanel.shared.isVisible {
            PreviewPanel.shared.close()
            return
        }
        let urls = selectedRows()
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else {
            status = "Quick Look needs the file on disk (is the share mounted?)"
            return
        }
        PreviewPanel.shared.onNavigate = { [weak self] delta in
            self?.moveSelection(delta)
        }
        PreviewPanel.shared.show(urls)
    }

    /// Steps the open panel along with the list selection.
    private func followPreview() {
        guard PreviewPanel.shared.isVisible else { return }
        let urls = selectedRows()
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { URL(fileURLWithPath: $0.path) }
        PreviewPanel.shared.update(urls)
    }
}
