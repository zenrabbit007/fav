import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let favFocusSearch = Notification.Name("favFocusSearch")
}

enum IconCache {
    private static var cache: [String: NSImage] = [:]
    private static let lock = NSLock()

    /// Loading an icon inside a table-view row triggers an AppKit reentrancy
    /// warning, so the common types are resolved before the list ever renders.
    static func prewarm() {
        let extensions = [
            "pdf", "jpg", "jpeg", "png", "gif", "txt", "md", "csv", "json", "xml", "html",
            "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
            "zip", "gz", "tar", "dmg", "iso", "mp3", "m4a", "wav", "mp4", "mkv", "mov",
            "app", "dylib", "sh", "py", "js", "ts", "swift", "go", "rs", "log",
        ]
        for suffix in extensions { _ = icon(isDir: false, name: "x." + suffix) }
        _ = icon(isDir: true, name: "")
    }

    static func icon(isDir: Bool, name: String) -> NSImage {
        let suffix = isDir ? "" : (name as NSString).pathExtension.lowercased()
        let key = isDir ? "\\dir" : suffix
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        let type: UTType
        if isDir {
            type = .folder
        } else {
            type = UTType(filenameExtension: suffix) ?? .data
        }
        let image = NSWorkspace.shared.icon(for: type)
        image.size = NSSize(width: 18, height: 18)
        cache[key] = image
        return image
    }
}

struct ContentView: View {
    @ObservedObject var model: SearchModel
    var onClose: () -> Void

    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            results
            Divider()
            statusBar
        }
        .frame(minWidth: 520, minHeight: 260)
        .background(.regularMaterial)
        .onAppear { searchFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: .favFocusSearch)) { _ in
            searchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .favTypeInSearch)) { note in
            if let text = note.userInfo?["text"] as? String {
                searchFocused = true
                model.query.append(text)
            }
        }
        .onExitCommand { onClose() }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("Search file names", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 21))
                .focused($searchFocused)
                .onSubmit { model.openSelectedOrFirst() }
                .onKeyPress(.downArrow) {
                    guard !model.hits.isEmpty else { return .handled }
                    NotificationCenter.default.post(name: .favFocusResults, object: nil)
                    return .handled
                }
            if model.busy {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    /// The table is a native NSTableView: columns, header-click sorting,
    /// drag-out, and a single-line 22 pt row like Finder's list view.
    private var results: some View {
        ResultsTable(model: model, onEscape: onClose)
            .overlay(alignment: .center) {
                if model.hits.isEmpty && !model.query.isEmpty && !model.busy {
                    Text("No matches").font(.callout).foregroundStyle(.tertiary)
                }
            }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Text(model.status.isEmpty ? "Type to search · space previews · ⌘C copies" : model.status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if model.selected.count > 1 {
                Text("\(model.selected.count) selected")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text("⌥⌘Space")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }
}
