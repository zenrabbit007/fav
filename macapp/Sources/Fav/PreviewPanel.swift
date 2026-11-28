import AppKit
import Quartz

/// Space-bar Quick Look for the result list.
///
/// The panel is a shared, app-owned window, so every call here has to happen on
/// the main thread; the class is deliberately not actor-isolated because the
/// `QLPreviewPanel` delegate callbacks come in as plain Objective-C messages.
final class PreviewPanel: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = PreviewPanel()

    /// Called when the panel is key and the user steps to the next/previous item.
    var onNavigate: ((Int) -> Void)?

    private var items: [URL] = []

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible ?? false)
    }

    func show(_ urls: [URL]) {
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        items = urls
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    /// Keeps an open panel in step with the selection; a no-op when closed.
    func update(_ urls: [URL]) {
        guard isVisible, !urls.isEmpty else { return }
        items = urls
        QLPreviewPanel.shared()?.reloadData()
    }

    func close() {
        QLPreviewPanel.shared()?.orderOut(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        items.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard items.indices.contains(index) else { return nil }
        return items[index] as NSURL
    }

    /// While the panel is key it owns the keyboard, so arrow/space have to be
    /// forwarded by hand to keep the Finder feel.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.keyCode {
        case 49:  // space
            close()
            return true
        case 125, 124:  // down, right
            onNavigate?(1)
            return true
        case 126, 123:  // up, left
            onNavigate?(-1)
            return true
        default:
            return false
        }
    }
}

/// Lets `QLPreviewPanel` find the data source through the responder chain.
final class PreviewWindow: NSWindow {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = PreviewPanel.shared
        panel.delegate = PreviewPanel.shared
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}
