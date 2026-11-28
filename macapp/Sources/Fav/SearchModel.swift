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
    @Published private(set) var hits: [UInt32] = []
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
    private var debounce: DispatchWorkItem?
    private var revision = 0
    private var rowCache: [UInt32: RowDescriptor] = [:]
    /// Files put on the pasteboard by ⌘X, plus the pasteboard revision that made
    /// them "cut" — a later copy from anywhere else invalidates the move.
    private var cutSources: Set<String>?
    private var cutChangeCount = -1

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
            // debounced: a sync can land mid-layout, and a rescan per change is wasteful
            scheduleSearch()
        } else if text.isEmpty {
            status = Library.shared.syncNote
        }
    }

    // MARK: - searching

    func scheduleSearch() {
        debounce?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            revision += 1
            hits = []
            selection = nil
            selected = []
            anchorIndex = nil
            status = ""
            busy = false
            return
        }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.performSearch(text) }
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func performSearch(_ text: String) {
        revision += 1
        let expected = revision
        busy = true
        Library.shared.search(text, limit: Settings.shared.limit) { [weak self] hits, elapsed in
            guard let self, self.revision == expected else { return }
            self.hits = hits
            self.busy = false
            self.rowCache.removeAll(keepingCapacity: true)
            let noun = hits.count == 1 ? "match" : "matches"
            self.status =
                "\(hits.count.formatted()) \(noun) · \(Int(elapsed.rounded())) ms · "
                + Library.shared.syncNote
            if let selection = self.selection, hits.contains(selection) {
                self.selectionIndex = hits.firstIndex(of: selection)
                self.anchorIndex = self.selectionIndex
            } else {
                self.anchorIndex = hits.isEmpty ? nil : 0
                self.selected = hits.first.map { [$0] } ?? []
                self.selection = hits.first
                self.selectionIndex = hits.isEmpty ? nil : 0
            }
        }
    }

    func row(at index: Int) -> RowDescriptor? {
        guard index >= 0, index < hits.count else { return nil }
        let slot = hits[index]
        if let cached = rowCache[slot] { return cached }
        guard let row = Library.shared.describe(slot) else { return nil }
        if rowCache.count > 2000 { rowCache.removeAll(keepingCapacity: true) }
        rowCache[slot] = row
        return row
    }

    func selectedRow() -> RowDescriptor? {
        if let selection, let row = Library.shared.describe(selection) { return row }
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
            if let row = Library.shared.describe(slot) { rows.append(row) }
            remaining.remove(slot)
            if remaining.isEmpty { break }
        }
        // selections that survived a re-query but left the result set
        for slot in remaining {
            if let row = Library.shared.describe(slot) { rows.append(row) }
        }
        return rows
    }

    // MARK: - clipboard

    /// Puts real file URLs on the pasteboard, so ⌘V in Finder (or any other app)
    /// pastes the files themselves rather than a path string.
    @discardableResult
    func copySelection(cut: Bool) -> Bool {
        let rows = selectedRows()
        guard !rows.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        // only stat per row for hand-sized selections; 900k round trips over SMB
        // would take minutes, and the mount check below already covers "not mounted"
        let mounted = FileManager.default.fileExists(atPath: Settings.shared.macRoot)
        let local =
            mounted
            ? (rows.count <= 200 ? rows.filter { FileManager.default.fileExists(atPath: $0.path) } : rows)
            : []

        guard !local.isEmpty else {
            pasteboard.setString(rows.map(\.path).joined(separator: "\n"), forType: .string)
            cutSources = nil
            status =
                "Share not mounted — copied \(rows.count == 1 ? "the path" : "\(rows.count) paths") instead"
            return true
        }

        pasteboard.writeObjects(local.map { URL(fileURLWithPath: $0.path) as NSURL })
        let noun = "\(local.count) item\(local.count == 1 ? "" : "s")"
        if cut {
            cutSources = Set(local.map(\.path))
            cutChangeCount = pasteboard.changeCount
            status = "Cut \(noun) · ⌘V with a folder selected to move"
        } else {
            cutSources = nil
            status = "Copied \(noun) · ⌘V in Finder to paste"
        }
        return true
    }

    /// ⌘V: moves what was cut into the selected folder, otherwise copies whatever
    /// the pasteboard holds. A file row pastes into its own folder, like Finder.
    func paste() {
        let pasteboard = NSPasteboard.general
        let moving = cutSources != nil && pasteboard.changeCount == cutChangeCount
        let urls =
            pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? []

        guard !urls.isEmpty else {
            status = "Nothing to paste"
            return
        }
        guard let row = selectedRow() else {
            status = "Select a folder to paste into"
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
        if moving { cutSources = nil }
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
            status = "Quick Look needs the share mounted at \(Settings.shared.macRoot)"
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
