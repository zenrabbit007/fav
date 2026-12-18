import AppKit
import Combine
import Quartz
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = Settings.shared
    private let model = SearchModel()
    private var window: NSWindow!
    private var configWindow: NSWindow?
    private var helpWindow: NSWindow?
    private var settingsWatcher: AnyCancellable?
    private var visibilityObservers: [Any] = []
    private var libraryTarget = ""
    private var localTarget = ""


    func applicationDidFinishLaunching(_ notification: Notification) {
        favLog("launched: \(CommandLine.arguments)")
        NSApp.setActivationPolicy(.regular)
        favLog("activation policy \(NSApp.activationPolicy().rawValue) (0 = regular app)")
        buildMainMenu()
        applyFirstRunShareDefaults()
        buildWindow()

        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        HotKeyCenter.shared.onTrigger = { [weak self] in
            self?.toggleWindow()
        }
        HotKeyCenter.shared.install()

        IconCache.prewarm()
        // an app launched from a terminal only gets one activation grant at launch
        if CommandLine.arguments.contains("--pacetest") {
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    exit((self?.runPaceTest() ?? false) ? 0 : 1)
                }
            }
        }

        if CommandLine.arguments.contains("--keytest") {
            // a timer (not a dispatch block) so nested run loops keep draining the main queue
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    let ok = self?.runKeyTest() ?? false
                    favLog("keytest: \(ok ? "PASS" : "FAIL")")
                    exit(ok ? 0 : 1)
                }
            }
        }

        if CommandLine.arguments.contains("--copytest")
            || CommandLine.arguments.contains("--keytest")
            || CommandLine.arguments.contains("--resulttest")
            || CommandLine.arguments.contains("--pacetest") { showWindow() }
        model.start()
        refreshHealth()
        observeSettings()
        observeVisibility()

        if let index = CommandLine.arguments.firstIndex(of: "--query"),
           index + 1 < CommandLine.arguments.count {
            model.query = CommandLine.arguments[index + 1]
            favLog("prefill query=\(model.query)")
            showWindow()
        }

        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
           index + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self else { return }
                self.writeSnapshot(of: self.window, to: path)
                exit(0)
            }
        }

        if let index = CommandLine.arguments.firstIndex(of: "--snapshot-help"),
           index + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[index + 1]
            showHelp(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, let window = self.helpWindow else { exit(1) }
                self.writeSnapshot(of: window, to: path)
                exit(0)
            }
        }

        if let index = CommandLine.arguments.firstIndex(of: "--snapshot-settings"),
           index + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[index + 1]
            settingsAction()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, let panel = self.configWindow else { exit(1) }
                self.writeSnapshot(of: panel, to: path)
                exit(0)
            }
        }

        if CommandLine.arguments.contains("--keytest") {
            // a timer (not a dispatch block) so nested run loops keep draining the main queue
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    let ok = self?.runKeyTest() ?? false
                    favLog("keytest: \(ok ? "PASS" : "FAIL")")
                    exit(ok ? 0 : 1)
                }
            }
        }

        if CommandLine.arguments.contains("--copytest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                switch self?.runCopyPasteTest() {
                case .some(true):
                    favLog("copytest: PASS")
                    exit(0)
                case .some(false):
                    favLog("copytest: FAIL")
                    exit(1)
                case .none:
                    exit(2)
                }
            }
        }

        if CommandLine.arguments.contains("--idletest") {
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    let ok = self?.runIdleTest() ?? false
                    favLog("idletest: \(ok ? "PASS" : "FAIL")")
                    exit(ok ? 0 : 1)
                }
            }
        }

        if CommandLine.arguments.contains("--sorttest") {
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    let ok = self?.runSortTest() ?? false
                    favLog("sorttest: \(ok ? "PASS" : "FAIL")")
                    exit(ok ? 0 : 1)
                }
            }
        }

        if CommandLine.arguments.contains("--resulttest") {
            // a timer (not a dispatch block) so nested run loops keep draining the main queue
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    switch self?.runResultTest() {
                    case .some(true):
                        favLog("resulttest: PASS")
                        exit(0)
                    case .some(false):
                        favLog("resulttest: FAIL")
                        exit(1)
                    case .none:
                        exit(2)
                    }
                }
            }
        }
        if launchShowsWindow, !window.isVisible {
            // launching is not an activation grant; hop once so a cold start
            // (Dock click, `open`) brings the window forward on the first try
            DispatchQueue.main.async { [weak self] in self?.showWindow() }
        }
    }

    /// Hidden windows do not need 2 s freshness; showing one syncs immediately.
    private func observeVisibility() {
        let names: [Notification.Name] = [
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePace() }
            }
            visibilityObservers.append(token)
        }
    }

    private func updatePace() {
        let visible = window.isVisible && !window.isMiniaturized && !NSApp.isHidden
        Library.shared.setVisible(visible)
    }

    /// A new host/port/token/root means a different index: rebuild the replica.
    private func observeSettings() {
        libraryTarget = Self.target(of: settings)
        localTarget = Self.localTarget(of: settings)
        settingsWatcher = settings.objectWillChange
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let target = Self.target(of: self.settings)
                if target != self.libraryTarget {
                    self.libraryTarget = target
                    favLog("settings changed, reloading library")
                    Library.shared.restart()
                }
                let localTarget = Self.localTarget(of: self.settings)
                if localTarget != self.localTarget {
                    self.localTarget = localTarget
                    favLog("local index settings changed: \(localTarget)")
                    Library.shared.restartLocal()
                }
            }
    }

    private static func target(of settings: Settings) -> String {
        "\(settings.scheme)://\(settings.host):\(settings.port)|\(settings.token)"
            + "|\(settings.fingerprint)|\(settings.serverRoot)"
    }

    private static func localTarget(of settings: Settings) -> String {
        "\(settings.localHome)|\(settings.localApplications)|\(settings.localExternal)"
            + "|\(settings.localWholeDisk)"
    }

    /// Closing the window keeps the app (and the hotkey) alive; Dock click reopens.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // a Dock click or a second `open` should bring the window back even when
        // it is only minimized or buried behind other apps
        guard window != nil else { return true }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if window.isVisible && window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)  // already in front: do not steal focus from the list
        } else {
            showWindow()
        }
        return true
    }

    /// The login agent starts the app with `--background` and no window; every
    /// other launch is a person asking for it. Test and snapshot runs open or
    /// capture their own window.
    private var launchShowsWindow: Bool {
        guard !CommandLine.arguments.contains("--background") else { return false }
        return !CommandLine.arguments.contains { argument in
            argument.hasSuffix("test") || argument.hasPrefix("--snapshot")
        }
    }

    // MARK: - menu

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Fav")
        appMenu.addItem(
            withTitle: "About Fav",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        let prefs = NSMenuItem(
            title: "Settings…", action: #selector(settingsAction), keyEquivalent: ","
        )
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide Fav", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"
        )
        let hideOthers = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(
            withTitle: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Fav", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
        )
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        let openItem = NSMenuItem(
            title: "Open", action: #selector(openSelection(_:)), keyEquivalent: "o"
        )
        openItem.target = self
        fileMenu.addItem(openItem)
        let previewItem = NSMenuItem(
            title: "Quick Look", action: #selector(togglePreview(_:)), keyEquivalent: "y"
        )
        previewItem.target = self
        fileMenu.addItem(previewItem)
        let revealItem = NSMenuItem(
            title: "Reveal in Finder", action: #selector(revealSelection(_:)), keyEquivalent: "r"
        )
        revealItem.keyEquivalentModifierMask = [.command]
        revealItem.target = self
        fileMenu.addItem(revealItem)
        let trashItem = NSMenuItem(
            title: "Move to Trash", action: #selector(trashSelection(_:)), keyEquivalent: "\u{8}"
        )
        trashItem.keyEquivalentModifierMask = [.command]
        trashItem.target = self
        fileMenu.addItem(trashItem)
        let copyPathItem = NSMenuItem(
            title: "Copy Path", action: #selector(copyPathSelection(_:)), keyEquivalent: "c"
        )
        copyPathItem.keyEquivalentModifierMask = [.command, .option]
        copyPathItem.target = self
        fileMenu.addItem(copyPathItem)
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let moveItem = NSMenuItem(
            title: "Move Item Here", action: #selector(pasteAndMove(_:)), keyEquivalent: "v"
        )
        moveItem.keyEquivalentModifierMask = [.command, .option]
        moveItem.target = self
        editMenu.addItem(moveItem)
        editMenu.addItem(
            withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"
        )
        editItem.submenu = editMenu

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Bring All to Front",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        windowItem.submenu = windowMenu

        let helpItem = NSMenuItem()
        mainMenu.addItem(helpItem)
        let helpMenu = NSMenu(title: "Help")
        let help = NSMenuItem(
            title: "Search Syntax, Filters & Shortcuts…",
            action: #selector(showHelp(_:)),
            keyEquivalent: "?"
        )
        help.keyEquivalentModifierMask = [.command]
        help.target = self
        helpMenu.addItem(help)
        helpItem.submenu = helpMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu
    }

    @objc private func showHelp(_ sender: Any?) {
        if helpWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 660),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Fav Help"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: HelpView())
            window.center()
            helpWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        helpWindow?.makeKeyAndOrderFront(nil)
    }

    private func applyFirstRunShareDefaults() {
        guard settings.host.isEmpty,
              FileManager.default.fileExists(atPath: settings.sharePath) else { return }
        let info = settings.fillFromMount(settings.sharePath)
        if let host = info.host {
            settings.host = host
            favLog("first run: adopted host \(host) from \(settings.sharePath)")
        }
    }

    // MARK: - result actions

    @objc private func openSelection(_ sender: Any?) {
        model.openSelectedOrFirst()
    }

    @objc private func revealSelection(_ sender: Any?) {
        guard let row = model.selectedRow() else { return }
        model.reveal(row)
    }

    @objc private func copyPathSelection(_ sender: Any?) {
        model.copySelectedPaths()
    }

    @objc private func trashSelection(_ sender: Any?) {
        model.trashSelection()
    }

    @objc private func togglePreview(_ sender: Any?) {
        model.previewSelection()
    }

    /// The standard Edit menu actions land here when no text field claims them,
    /// which is exactly when the result list has focus. Copy/paste/move follow
    /// the Finder: there is no file "cut", ⌥⌘V moves what was copied.
    @objc func copy(_ sender: Any?) {
        if !model.copySelection() { NSSound.beep() }
    }

    @objc func paste(_ sender: Any?) {
        model.paste(moving: false)
    }

    @objc func pasteAndMove(_ sender: Any?) {
        model.paste(moving: true)
    }

    @objc func selectAll(_ sender: Any?) {
        model.selectAll()
    }

    // MARK: - copy/paste self test

    private func sendCommand(
        _ key: String, to menu: NSMenu, window: NSWindow,
        modifiers: NSEvent.ModifierFlags = .command
    ) -> Bool {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: key,
            charactersIgnoringModifiers: key,
            isARepeat: false,
            keyCode: 8
        ) else { return false }
        return menu.performKeyEquivalent(with: event)
    }

    private func runCopyPasteTest() -> Bool? {
        guard let menu = NSApp.mainMenu else {
            favLog("copytest: no main menu")
            return false
        }
        // menu key equivalents only reach the key window's responder chain
        showWindow()
        let deadline = Date().addingTimeInterval(6)
        while !(NSApp.isActive && window.isKeyWindow) && Date() < deadline {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        NotificationCenter.default.post(name: .favFocusSearch, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        favLog("copytest: active=\(NSApp.isActive) key=\(window.isKeyWindow)")
        guard NSApp.isActive, window.isKeyWindow else {
            // launched from a terminal, macOS may refuse to hand over focus
            favLog("copytest: SKIP - could not take focus")
            return nil
        }

        guard let editor = window.firstResponder as? NSTextView else {
            favLog("copytest: no field editor")
            return false
        }
        let expected = model.query
        editor.selectAll(nil)
        NSPasteboard.general.clearContents()
        let copyHandled = sendCommand("c", to: menu, window: window)
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        favLog("copytest: copy handled=\(copyHandled) text=\(copied.prefix(30))")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("PASTED-TEXT", forType: .string)
        editor.selectAll(nil)
        let pasteHandled = sendCommand("v", to: menu, window: window)
        favLog(
            "copytest: paste handled=\(pasteHandled) field=\(editor.string.prefix(30)) "
                + "model=\(model.query.prefix(30)) responder=\(String(describing: window.firstResponder))"
        )

        return copyHandled && copied == expected && pasteHandled
            && editor.string.contains("PASTED-TEXT")
    }

    // MARK: - result list self test

    /// Exercises the Finder-style result list actions against the live share:
    /// multi-selection, ⌘C, space preview, ⌘V copy and ⌥⌘V move.
    private func runResultTest() -> Bool? {
        showWindow()
        let deadline = Date().addingTimeInterval(6)
        while !(NSApp.isActive && window.isKeyWindow) && Date() < deadline {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        guard NSApp.isActive, window.isKeyWindow, let menu = NSApp.mainMenu else {
            favLog("resulttest: SKIP - could not take focus")
            return nil
        }

        func wait(_ seconds: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        }
        func path(_ base: String, _ name: String) -> String {
            (base as NSString).appendingPathComponent(name)
        }

        let stamp = ".fav-resulttest-\(getpid())"
        let scratch = path(Settings.shared.macRoot, stamp)
        let destination = path(scratch, "\(stamp)-dest")
        try? FileManager.default.removeItem(atPath: scratch)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        // the watcher only picks up a directory once it has been indexed, so the
        // tree is grown one step at a time instead of in a single burst
        guard (try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)) != nil
        else {
            favLog("resulttest: cannot create \(scratch)")
            return false
        }
        wait(1.0)
        guard
            (try? FileManager.default.createDirectory(
                atPath: destination, withIntermediateDirectories: true)) != nil
        else {
            favLog("resulttest: cannot create \(destination)")
            return false
        }
        wait(0.5)
        let sources = ["a", "b"].map { path(scratch, "\(stamp)-\($0).txt") }
        for (index, file) in sources.enumerated() {
            try? "item \(index)".write(toFile: file, atomically: true, encoding: .utf8)
        }

        func index(of file: String) -> Int? {
            for position in 0..<model.hits.count where model.row(at: position)?.path == file {
                return position
            }
            return nil
        }

        // the share index has to see the scratch files before they can be selected
        model.query = stamp
        var indexed = false
        for attempt in 0..<24 {
            wait(0.7)
            if index(of: sources[0]) != nil, index(of: sources[1]) != nil,
               index(of: destination) != nil {
                indexed = true
                break
            }
            if attempt % 6 == 5 {
                favLog(
                    "resulttest: waiting t=\(attempt) hits=\(model.hits.count) "
                        + "entries=\(Library.shared.entries) status=\(model.status)"
                )
            }
        }
        guard indexed else {
            favLog("resulttest: scratch tree never reached the index (hits=\(model.hits.count))")
            return false
        }

        // focus leaves the search field on the first ↓, the second extends the selection
        NotificationCenter.default.post(name: .favFocusSearch, object: nil)
        wait(0.2)
        sendKey(125, NSDownArrowFunctionKey)
        wait(0.2)
        guard let firstFile = index(of: sources[0]) else { return false }
        model.select(index: firstFile)
        sendKey(125, NSDownArrowFunctionKey, modifiers: .shift)
        wait(0.2)
        let extended = model.selected.count

        NSPasteboard.general.clearContents()
        let copyHandled = sendCommand("c", to: menu, window: window)
        wait(0.4)
        let fileURLs =
            NSPasteboard.general.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? []
        let types = NSPasteboard.general.types?.map(\.rawValue) ?? []

        sendKey(49, 32)  // space
        wait(0.8)
        let previewOpened = PreviewPanel.shared.isVisible
        var previewClosed = false
        if let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ) {
            let handled = PreviewPanel.shared.previewPanel(QLPreviewPanel.shared(), handle: event)
            wait(0.4)
            previewClosed = handled && !PreviewPanel.shared.isVisible
        }
        window.makeKeyAndOrderFront(nil)
        wait(0.3)

        // ⌘V with a folder selected copies the pasteboard files into it
        guard let folderIndex = index(of: destination) else { return false }
        model.select(index: folderIndex)
        let pasteHandled = sendCommand("v", to: menu, window: window)
        wait(3.0)
        let copiedNames = sources.map { path(destination, ($0 as NSString).lastPathComponent) }
        let copied = copiedNames.allSatisfy { FileManager.default.fileExists(atPath: $0) }
        for file in copiedNames { try? FileManager.default.removeItem(atPath: file) }
        wait(0.3)

        // ⌘X is not a file cut on macOS; with the list focused it must do nothing
        NSPasteboard.general.clearContents()
        let cutHandled = sendCommand("x", to: menu, window: window)
        wait(0.2)
        let cutLeftPasteboardEmpty = NSPasteboard.general.types?.isEmpty ?? true

        // ⌘C then ⌥⌘V moves instead of copies, the Finder pair
        guard let sourceA = index(of: sources[0]), let sourceB = index(of: sources[1]),
              let destinationIndex = index(of: destination) else { return false }
        model.select(index: sourceA)
        model.toggle(index: sourceB)
        let copyAgain = sendCommand("c", to: menu, window: window)
        wait(0.3)
        model.select(index: destinationIndex)
        let moveHandled = sendCommand("v", to: menu, window: window, modifiers: [.command, .option])
        wait(3.0)
        let moved = copiedNames.allSatisfy { FileManager.default.fileExists(atPath: $0) }
        let originalsGone = sources.allSatisfy { !FileManager.default.fileExists(atPath: $0) }

        favLog(
            "resulttest: extended=\(extended) copy=\(copyHandled) urls=\(fileURLs.count) "
                + "types=\(types) preview=\(previewOpened)/\(previewClosed) "
                + "paste=\(pasteHandled) copied=\(copied) cut=\(cutHandled)/\(cutLeftPasteboardEmpty) "
                + "copyAgain=\(copyAgain) "
                + "move=\(moveHandled) moved=\(moved) originalsGone=\(originalsGone) "
                + "status=\(model.status)"
        )
        return extended == 2 && copyHandled && fileURLs.count == 2
            && types.contains("public.file-url") && previewOpened && previewClosed
            && pasteHandled && copied && cutLeftPasteboardEmpty && copyAgain && moveHandled
            && moved && originalsGone
    }

    // MARK: - idle refresh self test

    /// With local indexing enabled, unrelated filesystem activity must not bump
    /// the hit list (and so must not reload the table) while idle.
    private func runIdleTest() -> Bool {
        showWindow()
        func wait(_ seconds: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        }
        model.query = "report"
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline && !model.status.contains("watching") {
            wait(0.5)
        }
        guard model.status.contains("watching") else {
            favLog("idletest: local index not watching (status=\(model.status))")
            return false
        }
        wait(1.5)
        let before = model.hitsRevision
        wait(15)
        let after = model.hitsRevision

        func containsFile(_ path: String) -> Bool {
            for index in model.hits.indices {
                if model.row(at: index)?.path == path { return true }
            }
            return false
        }
        let probe = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("report-idletest-\(getpid()).txt")
        try? "x".write(to: probe, atomically: true, encoding: .utf8)
        wait(2.5)
        let afterAdd = model.hitsRevision
        let found = containsFile(probe.path)
        try? FileManager.default.removeItem(at: probe)
        wait(2.5)
        let afterRemove = model.hitsRevision
        let gone = !containsFile(probe.path)
        favLog(
            "idletest: hits=\(model.hits.count) idle=\(before)->\(after) "
                + "add=\(afterAdd) found=\(found) remove=\(afterRemove) gone=\(gone) "
                + "status=\(model.status)"
        )
        return before == after && afterAdd != after && found && afterRemove != afterAdd && gone
    }

    // MARK: - sort self test

    /// Exercises the real table's sort-descriptor delegate for every column.
    private func runSortTest() -> Bool {
        showWindow()
        let deadline = Date().addingTimeInterval(6)
        while !(NSApp.isActive && window.isKeyWindow) && Date() < deadline {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        func wait(_ seconds: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        }
        func findTable(_ view: NSView?) -> NSTableView? {
            guard let view else { return nil }
            if let table = view as? NSTableView { return table }
            for subview in view.subviews {
                if let found = findTable(subview) { return found }
            }
            return nil
        }
        model.query = "report"
        wait(1.5)
        guard let table = findTable(window.contentView), model.hits.count > 5 else {
            favLog("sorttest: no table or no hits (hits=\(model.hits.count))")
            return false
        }
        let dataSource = table.dataSource
        var allOK = true
        for (column, key) in [("size", Replica.SortKey.size), ("date", .mtime), ("name", .name), ("path", .path)] {
            table.sortDescriptors = [NSSortDescriptor(key: column, ascending: true)]
            dataSource?.tableView?(table, sortDescriptorsDidChange: [])
            wait(1.2)
            var inversions = 0
            let sample = min(model.hits.count, 300)
            for index in 1..<max(sample, 1) {
                guard let a = model.row(at: index - 1), let b = model.row(at: index) else { continue }
                let ordered: Bool
                switch key {
                case .size: ordered = a.size <= b.size
                case .mtime: ordered = a.mtimeNs <= b.mtimeNs
                case .name: ordered = a.name.lowercased() <= b.name.lowercased()
                case .path:
                    let af = a.folder.lowercased(), bf = b.folder.lowercased()
                    ordered = af == bf ? a.name.lowercased() <= b.name.lowercased() : af < bf
                case .source:
                    ordered = true
                }
                if !ordered { inversions += 1 }
            }
            let ok = model.sortKey == key && model.sortAscending && inversions == 0
            allOK = allOK && ok
            favLog(
                "sorttest: \(column) key=\(model.sortKey?.rawValue ?? "nil") "
                    + "asc=\(model.sortAscending) sample=\(sample) inversions=\(inversions) "
                    + "status=\(model.status) \(ok ? "ok" : "FAIL")"
            )
        }
        return allOK
    }

    // MARK: - pacing self test

    private func runPaceTest() -> Bool {
        var seen: [TimeInterval] = []

        func sample(_ label: String) {
            let interval = Library.shared.debugInterval
            seen.append(interval)
            favLog("pacetest: \(label) -> \(interval)s")
        }

        showWindow()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        sample("window visible, idle")

        model.query = "re"
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        sample("typing")

        RunLoop.current.run(until: Date().addingTimeInterval(6))
        sample("visible, typing stopped")

        hideWindow()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        sample("window hidden")

        let expected: [TimeInterval] = [2, 0.5, 2, 30]
        let ok = seen == expected
        favLog("pacetest: \(seen) expected \(expected) \(ok ? "PASS" : "FAIL")")
        return ok
    }

    // MARK: - keyboard self test

    private func sendKey(_ keyCode: UInt16, _ scalar: Int, modifiers: NSEvent.ModifierFlags = []) {
        guard let scalarValue = UnicodeScalar(scalar),
              let event = NSEvent.keyEvent(
                  with: .keyDown,
                  location: .zero,
                  modifierFlags: modifiers,
                  timestamp: ProcessInfo.processInfo.systemUptime,
                  windowNumber: window.windowNumber,
                  context: nil,
                  characters: String(Character(scalarValue)),
                  charactersIgnoringModifiers: String(Character(scalarValue)),
                  isARepeat: false,
                  keyCode: keyCode
              ) else { return }
        NSApp.sendEvent(event)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }

    private var keyTestQuery: String {
        guard let index = CommandLine.arguments.firstIndex(of: "--keytest"),
              index + 1 < CommandLine.arguments.count,
              !CommandLine.arguments[index + 1].hasPrefix("--") else { return "report" }
        return CommandLine.arguments[index + 1]
    }

    private func runKeyTest() -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while !(NSApp.isActive && window.isKeyWindow) && Date() < deadline {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        NotificationCenter.default.post(name: .favFocusSearch, object: nil)
        model.query = keyTestQuery
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        let start = model.selectionIndex ?? -1
        let total = model.hits.count
        sendKey(125, NSDownArrowFunctionKey)   // leaves the text field
        sendKey(125, NSDownArrowFunctionKey)
        sendKey(125, NSDownArrowFunctionKey)
        let moved = model.selectionIndex ?? -1
        sendKey(126, NSUpArrowFunctionKey)
        let back = model.selectionIndex ?? -1
        favLog(
            "keytest: hits=\(total) status=\(model.status) ready=\(Library.shared.ready) "
                + "start=\(start) afterDown=\(moved) afterUp=\(back) "
                + "selected=\(model.selectedRow()?.name ?? "none")"
        )
        return total > 5 && moved == start + 2 && back == moved - 1
    }

    // MARK: - windows

    private func buildWindow() {
        let hosting = NSHostingView(
            rootView: ContentView(model: model, onClose: { [weak self] in self?.hideWindow() })
        )
        let window = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 440),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Fav"
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.setFrameAutosaveName("FavWindow")
        window.center()
        self.window = window
    }

    func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .favFocusSearch, object: nil)
        refreshHealth()
        updatePace()
    }

    func hideWindow() {
        PreviewPanel.shared.close()
        window.orderOut(nil)
        updatePace()
    }

    func toggleWindow() {
        if window.isVisible && window.isKeyWindow {
            hideWindow()
        } else {
            showWindow()
        }
    }

    @objc private func settingsAction() {
        if configWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 720),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Fav Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(settings: settings))
            window.center()
            configWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        configWindow?.makeKeyAndOrderFront(nil)
    }

    private func writeSnapshot(of window: NSWindow, to path: String) {
        guard let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            favLog("snapshot failed")
            NSApp.terminate(nil)
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
            favLog("snapshot written to \(path)")
        }
        NSApp.terminate(nil)
    }

    // MARK: - health

    /// Also learns the server's index root, so path mapping needs no manual setup.
    private func refreshHealth() {
        guard let url = settings.healthURL() else { return }
        var request = URLRequest(url: url)
        settings.applyToken(to: &request)
        settings.session.dataTask(with: request) { [weak self] data, _, _ in
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = object["entries"] as? Int else {
                favLog("health: unreachable")
                return
            }
            let root = object["root"] as? String
            let polled = object["polled_dirs"] as? Int ?? 0
            favLog("health: \(entries) entries, \(polled) polled")
            Task { @MainActor in
                guard let self, let root, !root.isEmpty,
                      self.settings.serverRoot != root else { return }
                self.settings.serverRoot = root
                favLog("adopted server root \(root)")
            }
        }.resume()
    }

    // MARK: - Finder service

    /// Finder -> right click a folder -> Quick Actions -> "Search in Fav".
    @objc func searchFromFinder(
        _ pboard: NSPasteboard,
        userData: String,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        let folder = urls.first {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        } ?? urls.first
        guard let folder else {
            favLog("service: no folder in the pasteboard")
            return
        }

        model.query = FinderScope.query(for: folder.path, macRoot: settings.macRoot)
        favLog("service: folder=\(folder.path) query=\(model.query)")
        showWindow()
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .favFocusSearch, object: nil)
        }
    }
}

/// Builds the prefilled query for Finder's "Search in Fav". Folders inside the
/// SMB mount stay on the share with a mount-relative scope; every other folder
/// stays local and uses its absolute path, so the two sources never mix and
/// same-named folders elsewhere are not matched.
enum FinderScope {
    static func query(for path: String, macRoot: String) -> String {
        let folder = trimmed(path)
        let root = trimmed(macRoot)
        if !root.isEmpty, folder == root {
            return "smb: "
        }
        if !root.isEmpty, folder.hasPrefix(root + "/") {
            return scoped("smb", fragment: String(folder.dropFirst(root.count + 1)))
        }
        if folder == "/" || folder.isEmpty {
            return "local: "
        }
        return scoped("local", fragment: folder)
    }

    private static func trimmed(_ path: String) -> String {
        var value = path
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private static func scoped(_ source: String, fragment: String) -> String {
        fragment.isEmpty ? "\(source): " : "\(source): in:\"\(fragment)\" "
    }
}
