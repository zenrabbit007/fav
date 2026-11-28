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
    @Published var selection: UInt32? {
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
    private var debounce: DispatchWorkItem?
    private var revision = 0
    private var rowCache: [UInt32: RowDescriptor] = [:]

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
            } else {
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

    func select(index: Int) {
        guard hits.indices.contains(index) else { return }
        selectionIndex = index
        selection = hits[index]
    }

    func moveSelection(_ delta: Int) {
        guard !hits.isEmpty else { return }
        let current = selectionIndex ?? -1
        let next = min(max(current + delta, 0), hits.count - 1)
        selectionIndex = next
        selection = hits[next]
    }
}
