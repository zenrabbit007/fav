import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let favFocusSearch = Notification.Name("favFocusSearch")
}

enum FocusArea: Hashable {
    case search
    case results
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

    @FocusState private var focus: FocusArea?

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
        .onAppear { focus = .search }
        .onReceive(NotificationCenter.default.publisher(for: .favFocusSearch)) { _ in
            focus = .search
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
                .focused($focus, equals: .search)
                .onSubmit { model.openSelectedOrFirst() }
                .onKeyPress(.downArrow) {
                    focus = model.hits.isEmpty ? .search : .results
                    return .handled
                }
            if model.busy {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    /// Rows are addressed by index into a `[UInt32]` of slots, so a query with
    /// hundreds of thousands of matches costs no more memory than the id list.
    /// A LazyVStack keeps this virtualized; `List` warns about reentrant
    /// AppKit table operations once the row count gets large.
    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.hits.indices, id: \.self) { index in
                        row(at: index).id(index)
                    }
                }
                .padding(.vertical, 2)
            }
            .focusable()
            .focused($focus, equals: .results)
            .onKeyPress(keys: [.downArrow, .upArrow], phases: .down) { press in
                let step = press.key == .downArrow ? 1 : -1
                model.moveSelection(step, extend: press.modifiers.contains(.shift))
                return .handled
            }
            .onKeyPress(.space) {
                model.previewSelection()
                return .handled
            }
            .onKeyPress(.return) {
                model.openSelectedOrFirst()
                return .handled
            }
            .onKeyPress(.pageDown) {
                model.moveSelection(12)
                return .handled
            }
            .onKeyPress(.pageUp) {
                model.moveSelection(-12)
                return .handled
            }
            .onChange(of: model.selection) { _, _ in
                if let index = model.selectionIndex {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .overlay(alignment: .center) {
                if model.hits.isEmpty && !model.query.isEmpty && !model.busy {
                    Text("No matches").font(.callout).foregroundStyle(.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func row(at index: Int) -> some View {
        if let row = model.row(at: index) {
            HStack(spacing: 9) {
                Image(nsImage: IconCache.icon(isDir: row.isDir, name: row.name))
                    .resizable()
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(row.folder)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                model.isSelected(row.slot)
                    ? Color.accentColor.opacity(0.18) : Color.clear
            )
            .overlay(alignment: .bottom) {
                Divider().opacity(0.35)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                focus = .results
                model.select(index: index)
                model.open(row)
            }
            .onTapGesture {
                focus = .results
                if NSEvent.modifierFlags.contains(.shift) {
                    model.extend(to: index)
                } else if NSEvent.modifierFlags.contains(.command) {
                    model.toggle(index: index)
                } else {
                    model.select(index: index)
                }
            }
            .contextMenu {
                Button("Open") {
                    model.prepareContextMenu(row: row, index: index)
                    model.open(row)
                }
                Button("Quick Look") {
                    model.prepareContextMenu(row: row, index: index)
                    model.previewSelection()
                }
                Button("Reveal in Finder") {
                    model.prepareContextMenu(row: row, index: index)
                    model.reveal(row)
                }
                Divider()
                Button("Copy") {
                    model.prepareContextMenu(row: row, index: index)
                    model.copySelection()
                }
                Button(row.isDir ? "Paste Into Folder" : "Paste Into Enclosing Folder") {
                    model.prepareContextMenu(row: row, index: index)
                    model.paste(moving: false)
                }
                Button(row.isDir ? "Move Into Folder" : "Move Into Enclosing Folder") {
                    model.prepareContextMenu(row: row, index: index)
                    model.paste(moving: true)
                }
                Divider()
                Button("Copy Path") {
                    model.prepareContextMenu(row: row, index: index)
                    model.copyPath(row)
                }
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
