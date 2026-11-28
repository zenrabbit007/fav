import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = Settings.shared
    private let model = SearchModel()
    private var window: NSWindow!
    private var configWindow: NSWindow?
    private var settingsWatcher: AnyCancellable?
    private var visibilityObservers: [Any] = []
    private var libraryTarget = ""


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
        settingsWatcher = settings.objectWillChange
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let target = Self.target(of: self.settings)
                guard target != self.libraryTarget else { return }
                self.libraryTarget = target
                favLog("settings changed, reloading library")
                Library.shared.restart()
            }
    }

    private static func target(of settings: Settings) -> String {
        "\(settings.scheme)://\(settings.host):\(settings.port)|\(settings.token)"
            + "|\(settings.fingerprint)|\(settings.serverRoot)"
    }

    /// Closing the window keeps the app (and the hotkey) alive; Dock click reopens.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWindow() }
        return true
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

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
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

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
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

    // MARK: - copy/paste self test

    private func sendCommand(_ key: String, to menu: NSMenu, window: NSWindow) -> Bool {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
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

    private func sendKey(_ keyCode: UInt16, _ scalar: Int) {
        guard let scalarValue = UnicodeScalar(scalar),
              let event = NSEvent.keyEvent(
                  with: .keyDown,
                  location: .zero,
                  modifierFlags: [],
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
        let window = NSWindow(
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
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 600),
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

        let fragment = FinderScope.fragment(for: folder.path, macRoot: settings.macRoot)
        model.query = fragment.isEmpty ? "" : "in:\"\(fragment)\" "
        favLog("service: folder=\(folder.path) query=\(model.query)")
        showWindow()
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .favFocusSearch, object: nil)
        }
    }
}

/// Turns a Finder folder into an `in:` fragment: relative to the mount when the
/// folder is inside it, otherwise the folder's own name.
enum FinderScope {
    static func fragment(for path: String, macRoot: String) -> String {
        var root = macRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        if !root.isEmpty, path == root { return "" }
        if !root.isEmpty, path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return (path as NSString).lastPathComponent
    }
}
