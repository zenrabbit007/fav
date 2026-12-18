import AppKit

if let index = CommandLine.arguments.firstIndex(of: "--qsort") {
    let rest = Array(CommandLine.arguments.dropFirst(index + 1))
    guard rest.count >= 2 else { exit(2) }
    exit(QuerySortTest.run(path: rest[0], query: rest[1]))
}

if let index = CommandLine.arguments.firstIndex(of: "--qtest") {
    let rest = Array(CommandLine.arguments.dropFirst(index + 1))
    guard let path = rest.first else {
        print("usage: Fav --qtest <snapshot> [query...]")
        exit(2)
    }
    exit(QueryTest.run(path: path, queries: Array(rest.dropFirst())))
}

if let index = CommandLine.arguments.firstIndex(of: "--bench") {
    let rest = CommandLine.arguments.dropFirst(index + 1)
    let repeats = Int(rest.last ?? "") ?? 12
    let queries = rest.filter { Int($0) == nil }
    exit(Bench.run(queries: Array(queries), repeats: max(repeats, 3)))
}

if let index = CommandLine.arguments.firstIndex(of: "--synctest") {
    let query = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : "report"
    let seconds = index + 2 < CommandLine.arguments.count
        ? (Double(CommandLine.arguments[index + 2]) ?? 20) : 20
    exit(SyncTest.run(query: query, seconds: seconds))
}

if CommandLine.arguments.contains("--libtest") {
    exit(LibraryTest.run())
}

if CommandLine.arguments.contains("--scopetest") {
    exit(FinderScopeTest.run())
}

if let index = CommandLine.arguments.firstIndex(of: "--selftest") {
    let query = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : "report"
    exit(SelfTest.run(query: query))
}

// Only one normal instance: launchd + a manual launch otherwise leave two
// menu-bar icons and a stolen hotkey. The agent's launch counts too — at login
// the user may already have started the app from the Dock.
let startsInBackground = CommandLine.arguments.contains("--background")
if CommandLine.arguments.count == 1 || startsInBackground {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.max.fav")
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if let existing = others.first {
        if !startsInBackground { existing.activate() }
        exit(0)
    }
}

// Top-level code already runs on the main thread; tell the compiler so the
// @MainActor app delegate can be created here.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
