import Darwin
import Foundation

// MARK: - filesystem support

struct LocalScanEntry {
    let name: String
    let isDir: Bool
    let size: UInt64
    let mtimeNs: UInt64
}

enum LocalSupport {
    struct Rules {
        let excludedPrefixes: [String]
        let excludedNames: Set<String>
    }

    struct BuildResult {
        let count: Int
        let dirs: Int
        let files: Int
        let denied: Int
    }

    private static let excludedDirectoryNames: Set<String> = [
        ".git", "node_modules", ".venv", "__pycache__",
        ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems",
        ".DocumentRevisions-V100", ".MobileBackups", ".vol", ".PKInstallSandboxManager",
        "Backups.backupdb", ".com.apple.timemachine.donotpresent",
    ]

    static func normalized(_ path: String) -> String {
        if path == "/" { return path }
        var value = path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func parentPath(_ path: String) -> String {
        let clean = normalized(path)
        if clean == "/" { return "/" }
        let parent = (clean as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    static func childPath(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }

    static func lstatAt(_ path: String) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info
    }

    static func isDirectory(_ path: String) -> Bool {
        guard let info = lstatAt(path) else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    static func exists(_ path: String) -> Bool {
        lstatAt(path) != nil
    }

    static func externalVolumes() -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: "/Volumes") else { return [] }
        var volumes: [String] = []
        for name in names where !name.hasPrefix(".") {
            let path = "/Volumes/" + name
            let url = URL(fileURLWithPath: path)
            guard let values = try? url.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isVolumeKey, .volumeIsLocalKey, .volumeURLForRemountingKey,
            ]) else { continue }
            if values.isSymbolicLink == true { continue }
            guard values.isVolume == true, values.volumeIsLocal == true,
                  values.volumeURLForRemounting == nil else { continue }
            volumes.append(path)
        }
        return volumes
    }

    /// Opt-in roots from Settings. Whole disk covers home and /Applications,
    /// while external volumes are always listed separately (the whole-disk
    /// scan skips /Volumes so they are never indexed twice).
    static func resolvedRoots(_ settings: Settings) -> [String] {
        var roots: [String] = []
        let home = normalized(FileManager.default.homeDirectoryForCurrentUser.path)
        if settings.localWholeDisk {
            roots.append("/")
        } else {
            if settings.localHome, exists(home) { roots.append(home) }
            if settings.localApplications, exists("/Applications") { roots.append("/Applications") }
        }
        if settings.localExternal {
            for volume in externalVolumes() {
                roots.append(volume)
            }
        }
        let unique = Array(Set(roots.map(normalized)))
        var filtered: [String] = []
        for root in unique.sorted(by: { $0.count < $1.count }) {
            if root != "/", filtered.contains(where: { ancestor in
                ancestor != "/" && (root == ancestor || root.hasPrefix(ancestor + "/"))
            }) { continue }
            filtered.append(root)
        }
        return filtered.sorted()
    }

    static func makeRules(cacheDirectory: String = "") -> Rules {
        let home = normalized(FileManager.default.homeDirectoryForCurrentUser.path)
        var prefixes = [
            "/System", "/private/var/vm", "/private/var/folders", "/private/var/db",
            "/private/var/log", "/private/var/tmp", "/private/tmp", "/dev", "/net",
            "/home", "/cores", "/.vol", "/Library/Caches",
        ]
        if !home.isEmpty {
            prefixes.append(home + "/Library/Caches")
            prefixes.append(home + "/Library/Developer")
            prefixes.append(home + "/Library/Logs")
            // Fav's own cache (local snapshot, token) must never be indexed or
            // watched: saving the cache would otherwise dirty the index again
            // and loop every few seconds.
            prefixes.append(home + "/Library/Application Support/Fav")
        }
        if !cacheDirectory.isEmpty {
            prefixes.append(normalized(cacheDirectory))
        }
        return Rules(excludedPrefixes: prefixes, excludedNames: excludedDirectoryNames)
    }

    static func isExcluded(path: String, name: String, isDir: Bool, rules: Rules) -> Bool {
        if !isDir { return name == ".DS_Store" }
        if rules.excludedNames.contains(name) { return true }
        return rules.excludedPrefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Fast rejection for FSEvents paths (any component may be excluded).
    static func isExcludedPath(_ path: String, rules: Rules) -> Bool {
        if path.hasSuffix("/.DS_Store") { return true }
        for prefix in rules.excludedPrefixes where path == prefix || path.hasPrefix(prefix + "/") {
            return true
        }
        for component in path.split(separator: "/") {
            if rules.excludedNames.contains(String(component)) { return true }
        }
        return false
    }

    static func listing(_ path: String, rules: Rules) -> [LocalScanEntry]? {
        guard let directory = opendir(path) else { return nil }
        defer { closedir(directory) }
        var entries: [LocalScanEntry] = []
        while let raw = readdir(directory) {
            let name = withUnsafePointer(to: raw.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: 1024) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            let child = childPath(path, name)
            guard let info = lstatAt(child) else { continue }
            let mode = info.st_mode & S_IFMT
            let isLink = mode == S_IFLNK
            let isDir = mode == S_IFDIR
            if isExcluded(path: child, name: name, isDir: isDir, rules: rules) { continue }
            if path == "/" && name == "Volumes" { continue }
            let size = isDir ? 0 : UInt64(max(0, info.st_size))
            let seconds = UInt64(max(0, info.st_mtimespec.tv_sec))
            let nanos = UInt64(max(0, info.st_mtimespec.tv_nsec))
            entries.append(
                LocalScanEntry(
                    name: name, isDir: isDir && !isLink, size: size,
                    mtimeNs: seconds * 1_000_000_000 + nanos
                )
            )
        }
        return entries
    }

    // MARK: initial full scan

    static func build(
        roots: [String], rules: Rules, snapshotURL: URL, bodyURL: URL
    ) throws -> BuildResult {
        let fm = FileManager.default
        try? fm.removeItem(at: bodyURL)
        guard fm.createFile(atPath: bodyURL.path, contents: nil) else {
            throw NSError(
                domain: "fav.local", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "cannot create local snapshot temp file"]
            )
        }
        let handle = try FileHandle(forWritingTo: bodyURL)
        var buffer = Data()
        buffer.reserveCapacity(1 << 20)
        var nextID: UInt32 = 1
        var dirIDs: [String: UInt32] = ["/": 0]
        var count = 0
        var dirs = 0
        var files = 0
        var denied = 0

        func appendLE16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { buffer.append(contentsOf: $0) }
        }
        func appendLE32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { buffer.append(contentsOf: $0) }
        }
        func appendLE64(_ value: UInt64) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { buffer.append(contentsOf: $0) }
        }
        func flushIfNeeded() {
            if buffer.count >= 1 << 20 {
                handle.write(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        func emit(parent: UInt32, name: String, isDir: Bool, size: UInt64, mtime: UInt64) {
            let id = nextID
            nextID += 1
            let encoded = Array(name.utf8)
            appendLE32(id)
            appendLE32(parent)
            appendLE16(UInt16(min(encoded.count, Int(UInt16.max))))
            buffer.append(isDir ? 1 : 0)
            appendLE64(size)
            appendLE64(mtime)
            buffer.append(contentsOf: encoded.prefix(Int(UInt16.max)))
            count += 1
            if isDir { dirs += 1 } else { files += 1 }
            flushIfNeeded()
        }
        func ensureAncestors(_ root: String) -> UInt32 {
            let components = root.split(separator: "/")
            var current = ""
            var parent: UInt32 = 0
            for component in components.dropLast() {
                current += "/" + component
                if let known = dirIDs[current] {
                    parent = known
                } else {
                    let id = nextID
                    nextID += 1
                    let name = String(component)
                    let encoded = Array(name.utf8)
                    appendLE32(id)
                    appendLE32(parent)
                    appendLE16(UInt16(min(encoded.count, Int(UInt16.max))))
                    buffer.append(1)
                    appendLE64(0)
                    appendLE64(0)
                    buffer.append(contentsOf: encoded.prefix(Int(UInt16.max)))
                    count += 1
                    dirs += 1
                    flushIfNeeded()
                    dirIDs[current] = id
                    parent = id
                }
            }
            return parent
        }

        var stack: [(String, UInt32)] = []
        for root in roots {
            if root == "/" {
                dirIDs["/"] = 0
                stack.append(("/", 0))
                continue
            }
            guard let info = lstatAt(root), (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            let parent = ensureAncestors(root)
            let name = (root as NSString).lastPathComponent
            let id = nextID
            nextID += 1
            let encoded = Array(name.utf8)
            appendLE32(id)
            appendLE32(parent)
            appendLE16(UInt16(min(encoded.count, Int(UInt16.max))))
            buffer.append(1)
            appendLE64(0)
            let seconds = UInt64(max(0, info.st_mtimespec.tv_sec))
            let nanos = UInt64(max(0, info.st_mtimespec.tv_nsec))
            appendLE64(seconds * 1_000_000_000 + nanos)
            buffer.append(contentsOf: encoded.prefix(Int(UInt16.max)))
            count += 1
            dirs += 1
            flushIfNeeded()
            dirIDs[root] = id
            stack.append((root, id))
        }

        while let (directory, directoryID) = stack.popLast() {
            guard let entries = listing(directory, rules: rules) else {
                if directory != "/" && exists(directory) { denied += 1 }
                continue
            }
            for entry in entries {
                let child = childPath(directory, entry.name)
                let id = nextID
                nextID += 1
                let encoded = Array(entry.name.utf8)
                appendLE32(id)
                appendLE32(directoryID)
                appendLE16(UInt16(min(encoded.count, Int(UInt16.max))))
                buffer.append(entry.isDir ? 1 : 0)
                appendLE64(entry.size)
                appendLE64(entry.mtimeNs)
                buffer.append(contentsOf: encoded.prefix(Int(UInt16.max)))
                count += 1
                if entry.isDir { dirs += 1 } else { files += 1 }
                flushIfNeeded()
                if entry.isDir {
                    dirIDs[child] = id
                    stack.append((child, id))
                }
            }
        }
        if !buffer.isEmpty { handle.write(buffer) }
        try handle.close()
        let bodySize = (try? fm.attributesOfItem(atPath: bodyURL.path)[.size] as? NSNumber)?.intValue ?? 0
        let headerDict: [String: Any] = [
            "generation": "local",
            "seq": 0,
            "count": count,
            "root": "/",
            "version": "local",
        ]
        let header = (try? JSONSerialization.data(withJSONObject: headerDict)) ?? Data("{}".utf8)
        var final = Data()
        final.reserveCapacity(12 + header.count + bodySize)
        final.append(contentsOf: Array("FAVSNAP2".utf8))
        var headerLength = UInt32(header.count).littleEndian
        withUnsafeBytes(of: &headerLength) { final.append(contentsOf: $0) }
        final.append(header)
        if let reader = try? FileHandle(forReadingFrom: bodyURL) {
            while true {
                let chunk = reader.readData(ofLength: 1 << 20)
                if chunk.isEmpty { break }
                final.append(chunk)
            }
            try? reader.close()
        }
        try final.write(to: snapshotURL, options: .atomic)
        try? fm.removeItem(at: bodyURL)
        return BuildResult(count: count, dirs: dirs, files: files, denied: denied)
    }
}

// MARK: - FSEvents watcher

private let localDroppedEventFlags: FSEventStreamEventFlags =
    FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
    | FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)
    | FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)
    | FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)
    | FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)

final class LocalWatcher {
    private var stream: FSEventStreamRef?
    private let handler: ([String], Bool, FSEventStreamEventId) -> Void

    init(
        roots: [String], sinceWhen: FSEventStreamEventId, queue: DispatchQueue,
        handler: @escaping ([String], Bool, FSEventStreamEventId) -> Void
    ) {
        self.handler = handler
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, eventIds in
            guard let info, numEvents > 0 else { return }
            let watcher = Unmanaged<LocalWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            var dropped = false
            var last: FSEventStreamEventId = 0
            for index in 0..<numEvents {
                if eventFlags[index] & localDroppedEventFlags != 0 {
                    dropped = true
                }
                last = max(last, eventIds[index])
            }
            if last == 0 { last = watcher.latestEventID }
            watcher.handler(paths, dropped, last)
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagWatchRoot
        )
        let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, roots as CFArray, sinceWhen, 0.4, flags
        )
        if let created {
            FSEventStreamSetDispatchQueue(created, queue)
            FSEventStreamStart(created)
            stream = created
        }
    }

    var latestEventID: FSEventStreamEventId {
        guard let stream else { return 0 }
        return FSEventStreamGetLatestEventId(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        self.stream = nil
    }

    deinit {
        stop()
    }
}

// MARK: - local index state

/// State for the local Mac index. Every property is touched only on the
/// library queue; filesystem scans and cache writes run on their own queues.
final class LocalIndex {
    private let queue: DispatchQueue
    private let onChange: () -> Void
    private let snapshotURL: URL
    private let metaURL: URL
    private let bodyURL: URL
    private let cachePath: String
    private let watcherQueue = DispatchQueue(label: "fav.local.fsevents")
    private let buildQueue = DispatchQueue(label: "fav.local.build", qos: .utility)
    private let writeQueue = DispatchQueue(label: "fav.local.cache", qos: .utility)

    private(set) var replica: Replica?
    private(set) var roots: [String] = []
    private(set) var ready = false
    private var rules: LocalSupport.Rules?
    private var watcher: LocalWatcher?
    private var statusText = ""
    private var deniedCount = 0
    private var lastEventID: FSEventStreamEventId = 0
    private var buildGeneration = 0
    private var building = false
    private var pendingPaths: Set<String> = []
    private var pendingOverflow = false
    private var buildBaselineEventID: FSEventStreamEventId = 0

    private var dirIDs: [String: UInt32] = [:]
    private var dirPathByID: [UInt32: String] = [:]
    private var children: [UInt32: [UInt32]] = [:]
    private var nextID: UInt32 = 1
    private var snapshotDirty = false
    private var saveWork: DispatchWorkItem?
    private var notifyWork: DispatchWorkItem?

    private struct CacheMeta: Codable {
        let version: Int
        let roots: [String]
        let eventID: UInt64
        let count: Int
        let denied: Int
        let builtAt: Double
    }

    init(cacheDirectory: URL, queue: DispatchQueue, onChange: @escaping () -> Void) {
        self.queue = queue
        self.onChange = onChange
        self.snapshotURL = cacheDirectory.appendingPathComponent("local.snap")
        self.metaURL = cacheDirectory.appendingPathComponent("local.json")
        self.bodyURL = cacheDirectory.appendingPathComponent("local.snap.body")
        self.cachePath = LocalSupport.normalized(cacheDirectory.path)
    }

    var count: Int { replica?.count ?? 0 }

    var note: String {
        if roots.isEmpty { return "" }
        if !ready { return "local indexing…" }
        var text = "local \(count.formatted())"
        if deniedCount > 0 { text += " · \(deniedCount) skipped" }
        return text + (building ? " · reindexing" : " · watching")
    }

    // MARK: lifecycle (library queue)

    private func notifyNow() {
        notifyWork?.cancel()
        notifyWork = nil
        onChange()
    }

    /// Coalesce bursts of filesystem activity into one search refresh.
    private func scheduleChangeNotification() {
        notifyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.notifyWork = nil
            self?.onChange()
        }
        notifyWork = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func applySettings() {
        let resolved = LocalSupport.resolvedRoots(Settings.shared)
        if resolved == roots && (replica != nil || building) { return }
        configure(roots: resolved)
    }

    func restart() {
        configure(roots: LocalSupport.resolvedRoots(Settings.shared))
    }

    func shutdown() {
        stopWatcher()
        buildGeneration += 1
        building = false
        saveWork?.cancel()
        notifyWork?.cancel()
        notifyWork = nil
    }

    private func configure(roots: [String]) {
        stopWatcher()
        buildGeneration += 1
        building = false
        saveWork?.cancel()
        notifyWork?.cancel()
        notifyWork = nil
        pendingPaths.removeAll()
        pendingOverflow = false
        self.roots = roots
        self.rules = roots.isEmpty ? nil : LocalSupport.makeRules(cacheDirectory: cachePath)
        clearReplica()
        guard !roots.isEmpty else {
            statusText = ""
            notifyNow()
            return
        }
        if loadCache(roots: roots) {
            ready = true
            statusText = "local \(count.formatted())"
            startWatcher(sinceWhen: lastEventID)
        } else {
            ready = false
            statusText = "indexing local files…"
            startWatcher(sinceWhen: FSEventStreamEventId(kFSEventStreamEventIdSinceNow))
            buildBaselineEventID = watcher?.latestEventID ?? 0
            startBuild(roots: roots)
        }
        notifyNow()
    }

    private func clearReplica() {
        replica = nil
        ready = false
        dirIDs.removeAll(keepingCapacity: true)
        dirPathByID.removeAll(keepingCapacity: true)
        children.removeAll(keepingCapacity: true)
        nextID = 1
        deniedCount = 0
        snapshotDirty = false
    }

    private func stopWatcher() {
        watcher?.stop()
        watcher = nil
    }

    private func startWatcher(sinceWhen: FSEventStreamEventId) {
        watcher = LocalWatcher(
            roots: roots, sinceWhen: sinceWhen, queue: watcherQueue
        ) { [weak self] paths, dropped, lastID in
            guard let self else { return }
            self.queue.async {
                self.handleEvents(paths: paths, dropped: dropped, lastID: lastID)
            }
        }
    }

    // MARK: cache load / build

    private func loadCache(roots: [String]) -> Bool {
        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(CacheMeta.self, from: metaData),
              meta.version == 1, meta.roots == roots,
              let data = try? Data(contentsOf: snapshotURL) else { return false }
        let replica = Replica(displayRoot: "/", serverRoot: "/", source: .local)
        do {
            try replica.load(data)
        } catch {
            return false
        }
        replica.compact()
        self.replica = replica
        lastEventID = FSEventStreamEventId(meta.eventID)
        deniedCount = meta.denied
        rebuildMaps()
        return true
    }

    private func startBuild(roots: [String]) {
        building = true
        let generation = buildGeneration
        let rules = self.rules ?? LocalSupport.makeRules(cacheDirectory: cachePath)
        let snapshotURL = self.snapshotURL
        let bodyURL = self.bodyURL
        buildQueue.async { [weak self] in
            let result: Result<LocalSupport.BuildResult, Error>
            do {
                result = .success(
                    try LocalSupport.build(
                        roots: roots, rules: rules, snapshotURL: snapshotURL, bodyURL: bodyURL
                    )
                )
            } catch {
                result = .failure(error)
            }
            self?.queue.async {
                self?.finishBuild(generation: generation, result: result)
            }
        }
    }

    private func finishBuild(
        generation: Int, result: Result<LocalSupport.BuildResult, Error>
    ) {
        guard generation == buildGeneration else { return }
        building = false
        switch result {
        case .failure(let error):
            if replica == nil { statusText = "local index failed: \(error.localizedDescription)" }
            favLog("local index: build failed: \(error.localizedDescription)")
            notifyNow()
        case .success(let info):
            guard let data = try? Data(contentsOf: snapshotURL) else {
                statusText = "local index unreadable"
                notifyNow()
                return
            }
            let fresh = Replica(displayRoot: "/", serverRoot: "/", source: .local)
            do {
                try fresh.load(data)
            } catch {
                statusText = "local index malformed"
                notifyNow()
                return
            }
            fresh.compact()
            replica = fresh
            deniedCount = info.denied
            rebuildMaps()
            ready = true
            statusText = "local \(fresh.count.formatted())"
            let baseline = buildBaselineEventID
            saveMeta(eventID: baseline, count: fresh.count, denied: info.denied)
            if pendingOverflow {
                pendingOverflow = false
                pendingPaths.removeAll()
                scheduleRebuild()
            } else if !pendingPaths.isEmpty {
                let paths = pendingPaths
                pendingPaths.removeAll()
                _ = processPaths(Array(paths))
                scheduleSave()
            }
            favLog("local index: built \(info.count) entries (dirs \(info.dirs), denied \(info.denied))")
            notifyNow()
        }
    }

    private func scheduleRebuild() {
        guard !roots.isEmpty, !building else { return }
        buildGeneration += 1
        stopWatcher()
        pendingPaths.removeAll()
        pendingOverflow = false
        startWatcher(sinceWhen: FSEventStreamEventId(kFSEventStreamEventIdSinceNow))
        buildBaselineEventID = watcher?.latestEventID ?? 0
        startBuild(roots: roots)
        notifyNow()
    }

    // MARK: events / reconcile

    private func handleEvents(paths: [String], dropped: Bool, lastID: FSEventStreamEventId) {
        if lastID > 0 { lastEventID = max(lastEventID, lastID) }
        guard !roots.isEmpty else { return }
        if building {
            if dropped { pendingOverflow = true }
            for path in paths where pendingPaths.count < 20_000 {
                pendingPaths.insert(LocalSupport.normalized(path))
            }
            if pendingPaths.count >= 20_000 {
                pendingOverflow = true
                pendingPaths.removeAll()
            }
            return
        }
        let resolved = LocalSupport.resolvedRoots(Settings.shared)
        if resolved != roots {
            configure(roots: resolved)
            return
        }
        if dropped {
            scheduleRebuild()
            return
        }
        guard ready, let rules else { return }
        var fresh: [String] = []
        fresh.reserveCapacity(paths.count)
        let hasVolumeRoot = roots.contains { $0 == "/Volumes" || $0.hasPrefix("/Volumes/") }
        for path in paths {
            let clean = LocalSupport.normalized(path)
            if LocalSupport.isExcludedPath(clean, rules: rules) { continue }
            if (clean == "/Volumes" || clean.hasPrefix("/Volumes/")) && !hasVolumeRoot { continue }
            fresh.append(clean)
        }
        guard !fresh.isEmpty else { return }
        if fresh.count > 4000 {
            scheduleRebuild()
            return
        }
        let changed = processPaths(fresh)
        if changed {
            scheduleSave()
            scheduleChangeNotification()
        }
    }

    private func processPaths(_ paths: [String]) -> Bool {
        var targets = Set<String>()
        for path in paths {
            if let ancestor = nearestIndexedAncestor(for: path) {
                targets.insert(ancestor)
            }
        }
        var changed = false
        for directory in targets.sorted(by: { $0.count < $1.count }) {
            if let id = dirIDs[directory] {
                if reconcileDirectory(directory, dirID: id) { changed = true }
            }
        }
        return changed
    }

    private func nearestIndexedAncestor(for path: String) -> String? {
        var current = path
        if !LocalSupport.isDirectory(current) {
            current = LocalSupport.parentPath(current)
        }
        var depth = 0
        while depth < 128 {
            if dirIDs[current] != nil { return current }
            if current == "/" { return nil }
            let up = LocalSupport.parentPath(current)
            if up == current { return nil }
            current = up
            depth += 1
        }
        return nil
    }

    private func reconcileDirectory(_ path: String, dirID: UInt32) -> Bool {
        guard let rules, let replica else { return false }
        guard let actual = LocalSupport.listing(path, rules: rules) else { return false }
        var changed = false
        let existingIDs = children[dirID] ?? []
        var existingByName: [String: UInt32] = [:]
        existingByName.reserveCapacity(existingIDs.count)
        for id in existingIDs {
            if let name = replica.nameString(of: id) { existingByName[name] = id }
        }
        var actualByName: [String: LocalScanEntry] = [:]
        actualByName.reserveCapacity(actual.count)
        for entry in actual { actualByName[entry.name] = entry }

        for (name, id) in existingByName where actualByName[name] == nil {
            removeEntry(id: id, name: name, parentPath: path, parentID: dirID)
            changed = true
        }
        for entry in actual {
            let childPath = LocalSupport.childPath(path, entry.name)
            if let id = existingByName[entry.name] {
                guard let info = replica.slotInfo(id) else { continue }
                if info.isDir != entry.isDir {
                    removeEntry(id: id, name: entry.name, parentPath: path, parentID: dirID)
                    addEntry(entry, childPath: childPath, parentPath: path, parentID: dirID)
                    changed = true
                } else if info.size != entry.size || info.mtimeNs != entry.mtimeNs {
                    replica.apply([
                        ChangeOp(
                            op: "u", id: id, parent: dirID, name: entry.name, dir: entry.isDir,
                            size: entry.size, mtime_ns: entry.mtimeNs
                        )
                    ])
                    changed = true
                    snapshotDirty = true
                }
            } else {
                addEntry(entry, childPath: childPath, parentPath: path, parentID: dirID)
                changed = true
            }
        }
        return changed
    }

    private func addEntry(
        _ entry: LocalScanEntry, childPath: String, parentPath: String, parentID: UInt32
    ) {
        guard let replica else { return }
        let id = nextID
        nextID += 1
        replica.apply([
            ChangeOp(
                op: "a", id: id, parent: parentID, name: entry.name, dir: entry.isDir,
                size: entry.size, mtime_ns: entry.mtimeNs
            )
        ])
        children[parentID, default: []].append(id)
        if entry.isDir {
            dirIDs[childPath] = id
            dirPathByID[id] = childPath
            children[id] = []
            _ = reconcileDirectory(childPath, dirID: id)
        }
        snapshotDirty = true
    }

    private func removeEntry(id: UInt32, name: String, parentPath: String, parentID: UInt32) {
        guard let replica, replica.slotInfo(id) != nil else { return }
        let childPath = LocalSupport.childPath(parentPath, name)
        if let list = children[parentID] {
            children[parentID] = list.filter { $0 != id }
        }
        removeSubtreeMaps(id: id, path: childPath)
        replica.apply([
            ChangeOp(op: "d", id: id, parent: nil, name: nil, dir: nil, size: nil, mtime_ns: nil)
        ])
        snapshotDirty = true
    }

    private func removeSubtreeMaps(id: UInt32, path: String) {
        if let list = children.removeValue(forKey: id) {
            for child in list {
                let childName = replica?.nameString(of: child) ?? ""
                let childPath = LocalSupport.childPath(path, childName)
                removeSubtreeMaps(id: child, path: childPath)
            }
        }
        if let known = dirPathByID.removeValue(forKey: id) {
            dirIDs.removeValue(forKey: known)
        }
        dirIDs.removeValue(forKey: path)
    }

    private func rebuildMaps() {
        dirIDs.removeAll(keepingCapacity: true)
        dirPathByID.removeAll(keepingCapacity: true)
        children.removeAll(keepingCapacity: true)
        nextID = 1
        guard let replica else { return }
        dirIDs["/"] = 0
        var pathByID: [UInt32: String] = [:]
        replica.forEachLive { id, parent, isDir in
            children[parent, default: []].append(id)
            if id >= nextID { nextID = id + 1 }
            if isDir {
                let name = replica.nameString(of: id) ?? ""
                let parentPath = parent == 0 ? "" : (pathByID[parent] ?? "")
                let path = parentPath + "/" + name
                pathByID[id] = path
                dirIDs[path] = id
                dirPathByID[id] = path
            }
        }
        snapshotDirty = false
    }

    // MARK: cache writes

    private func scheduleSave() {
        guard ready, replica != nil else { return }
        snapshotDirty = true
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveSnapshot()
        }
        saveWork = work
        queue.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    private func saveSnapshot() {
        guard ready, let replica, snapshotDirty else { return }
        snapshotDirty = false
        let eventID = lastEventID
        let data = replica.snapshotData()
        let meta = CacheMeta(
            version: 1, roots: roots, eventID: UInt64(eventID), count: replica.count,
            denied: deniedCount, builtAt: Date().timeIntervalSince1970
        )
        writeCache(snapshot: data, meta: meta)
    }

    private func saveMeta(eventID: FSEventStreamEventId, count: Int, denied: Int) {
        let meta = CacheMeta(
            version: 1, roots: roots, eventID: UInt64(eventID), count: count,
            denied: denied, builtAt: Date().timeIntervalSince1970
        )
        let metaURL = self.metaURL
        writeQueue.async {
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: metaURL, options: .atomic)
            }
        }
    }

    private func writeCache(snapshot: Data, meta: CacheMeta) {
        let snapshotURL = self.snapshotURL
        let metaURL = self.metaURL
        writeQueue.async {
            do {
                try snapshot.write(to: snapshotURL, options: .atomic)
                try JSONEncoder().encode(meta).write(to: metaURL, options: .atomic)
            } catch {
                favLog("local index: cache write failed: \(error.localizedDescription)")
            }
        }
    }
}
