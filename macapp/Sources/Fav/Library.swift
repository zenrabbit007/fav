import AppKit
import Foundation

// MARK: - wire types

struct SnapshotMeta: Decodable {
    let generation: String
    let seq: Int
    let count: Int
    let root: String
    let version: String?
}

struct ChangeOp: Decodable {
    let op: String
    let id: UInt32
    let parent: UInt32?
    let name: String?
    let dir: Bool?
}

struct ChangeSet: Decodable {
    let generation: String
    let seq: Int
    let more: Bool
    let ops: [ChangeOp]
}

struct RowDescriptor {
    let slot: UInt32
    let name: String
    let folder: String
    let isDir: Bool
    let path: String
    let serverPath: String
}

enum LibraryError: LocalizedError {
    case badSnapshot(String)

    var errorDescription: String? {
        switch self {
        case .badSnapshot(let why): return "malformed snapshot (\(why))"
        }
    }
}

// MARK: - replica

/// In-memory copy of the server index: (parent id, name) per entry, nothing else.
/// Names live in two arenas — lower-cased for matching, original for display —
/// both kept dense and in slot order whenever `compact()` has run, which is what
/// makes a query a single `memmem` pass over ~20 MB (~10 ms for 937k names).
final class Replica {
    struct Slot {
        var parent: UInt32 = 0
        var lcStart: UInt32 = 0
        var dispStart: UInt32 = 0
        var lcLen: UInt16 = 0
        var dispLen: UInt16 = 0
        var flags: UInt8 = 0

        var isLive: Bool { flags & 1 != 0 }
        var isDir: Bool { flags & 2 != 0 }
    }

    struct Term {
        let bytes: [UInt8]
        let prefix: Bool
        let suffix: Bool
    }

    struct ParsedQuery {
        var terms: [Term] = []
        var ext: String?
        var dirsOnly: Bool?
        /// `in:<fragment>`: lowercase bytes of a directory path fragment.
        var scope: [UInt8]?
    }

    private(set) var generation = ""
    var seq = 0
    private(set) var root = ""
    private(set) var count = 0

    private var slots: [Slot] = [Slot()]
    private var lcArena: [UInt8] = []
    private var dispArena: [UInt8] = []
    private var denseOffsets: [UInt32] = [0]
    private var denseSlots: [UInt32] = []
    private var dirty = true
    private var rowCache: [UInt32: RowDescriptor] = [:]

    // children adjacency, built on first scoped query
    private var childrenStart: [Int32] = []
    private var childrenIds: [UInt32] = []
    private var childrenStale = true
    private var scopeCache: (key: String, mask: [UInt64])?

    // MARK: snapshot

    /// Parse the `FAVSNAP1` stream: header record then `<IIHB>name` per entry.
    @discardableResult
    func load(_ data: Data) throws -> SnapshotMeta {
        let meta: SnapshotMeta = try data.withUnsafeBytes { raw in
            guard raw.count > 16, let origin = raw.baseAddress,
                  memcmp(origin, "FAVSNAP1", 8) == 0 else {
                throw LibraryError.badSnapshot("magic")
            }
            var pointer = origin + 8
            let headerLength = Int(pointer.loadUnaligned(as: UInt32.self))
            pointer += 4
            guard headerLength > 2, headerLength < raw.count else {
                throw LibraryError.badSnapshot("header length")
            }
            let header = Data(bytes: pointer, count: headerLength)
            pointer += headerLength
            let meta = try JSONDecoder().decode(SnapshotMeta.self, from: header)

            let end = origin + raw.count
            var slotTable = [Slot](repeating: Slot(), count: max(meta.count, 1) + 1)
            var lower = [UInt8](repeating: 0, count: raw.count)
            var display = [UInt8](repeating: 0, count: raw.count)
            var lowerUsed = 0
            var displayUsed = 0
            var failure: String?
            let lowerCapacity = lower.count

            display.withUnsafeMutableBufferPointer { displayBuffer in
                lower.withUnsafeMutableBufferPointer { lowerBuffer in
                    guard let displayBase = displayBuffer.baseAddress,
                          let lowerBase = lowerBuffer.baseAddress else { return }
                    while pointer < end {
                        guard pointer + 11 <= end else { break }
                        let eid = pointer.loadUnaligned(as: UInt32.self)
                        let parentID = pointer.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
                        let length = Int(pointer.loadUnaligned(fromByteOffset: 8, as: UInt16.self))
                        let isDir = pointer.load(fromByteOffset: 10, as: UInt8.self)
                        pointer += 11
                        guard pointer + length <= end,
                              lowerUsed + length <= lowerCapacity else { break }
                        guard Int(eid) <= meta.count + 1_000_000 else {
                            failure = "slot \(eid)"
                            break
                        }
                        if Int(eid) >= slotTable.count {
                            slotTable.append(
                                contentsOf: [Slot](
                                    repeating: Slot(), count: Int(eid) - slotTable.count + 1
                                )
                            )
                        }
                        UnsafeMutableRawPointer(displayBase).advanced(by: displayUsed)
                            .copyMemory(from: pointer, byteCount: length)
                        let written = Replica.lowercase(
                            pointer,
                            length,
                            into: UnsafeMutableRawPointer(lowerBase).advanced(by: lowerUsed),
                            capacity: lowerCapacity - lowerUsed
                        )
                        slotTable[Int(eid)].parent = parentID
                        slotTable[Int(eid)].dispStart = UInt32(displayUsed)
                        slotTable[Int(eid)].dispLen = UInt16(length)
                        slotTable[Int(eid)].lcStart = UInt32(lowerUsed)
                        slotTable[Int(eid)].lcLen = UInt16(written)
                        slotTable[Int(eid)].flags = 1 | (isDir != 0 ? 2 : 0)
                        displayUsed += length
                        lowerUsed += written
                        pointer += length
                    }
                }
            }

            if let failure { throw LibraryError.badSnapshot(failure) }
            display.removeLast(display.count - displayUsed)
            lower.removeLast(lower.count - lowerUsed)
            self.slots = slotTable
            self.dispArena = display
            self.lcArena = lower
            self.generation = meta.generation
            self.seq = meta.seq
            self.root = meta.root
            self.dirty = true
            return meta
        }
        return meta
    }

    // MARK: changes

    func apply(_ ops: [ChangeOp]) {
        var droppedDirectory = false
        for op in ops {
            if op.op == "d" {
                let index = Int(op.id)
                guard index > 0, index < slots.count, slots[index].isLive else { continue }
                droppedDirectory = droppedDirectory || slots[index].isDir
                slots[index].flags &= ~1
                dirty = true
            } else if let name = op.name {
                setSlot(op.id, parent: op.parent ?? 0, name: name, isDir: op.dir ?? false)
            }
        }
        if droppedDirectory { cascadeDeletions() }
    }

    /// Parents always precede children in id order; two sweeps catch stragglers.
    private func cascadeDeletions() {
        for _ in 0..<2 {
            for index in 1..<slots.count where slots[index].isLive {
                let parent = Int(slots[index].parent)
                if parent > 0, parent < slots.count, !slots[parent].isLive {
                    slots[index].flags &= ~1
                }
            }
        }
    }

    private func setSlot(_ id: UInt32, parent: UInt32, name: String, isDir: Bool) {
        let index = Int(id)
        guard index > 0 else { return }
        if index >= slots.count {
            slots.append(contentsOf: [Slot](repeating: Slot(), count: index - slots.count + 1))
        }
        let display = Array(name.utf8)
        let lower = Replica.lowercasedBytes(display)
        var slot = slots[index]
        slot.parent = parent
        slot.dispStart = UInt32(dispArena.count)
        slot.dispLen = UInt16(min(display.count, Int(UInt16.max)))
        slot.lcStart = UInt32(lcArena.count)
        slot.lcLen = UInt16(min(lower.count, Int(UInt16.max)))
        slot.flags = 1 | (isDir ? 2 : 0)
        slots[index] = slot
        dispArena.append(contentsOf: display)
        lcArena.append(contentsOf: lower)
        dirty = true
    }

    // MARK: compaction

    /// Rewrite both arenas with only live names, in slot order. Cost: one
    /// 20 MB copy, which is cheaper than every query paying for the garbage.
    func compact() {
        var lowerBytes = 0
        var displayBytes = 0
        for slot in slots where slot.isLive {
            lowerBytes += Int(slot.lcLen)
            displayBytes += Int(slot.dispLen)
        }
        var lower = [UInt8](repeating: 0, count: lowerBytes)
        var display = [UInt8](repeating: 0, count: displayBytes)
        var offsets: [UInt32] = [0]
        var slotsInOrder: [UInt32] = []
        offsets.reserveCapacity(count + 1)
        slotsInOrder.reserveCapacity(count)

        display.withUnsafeMutableBufferPointer { displayNew in
            lower.withUnsafeMutableBufferPointer { lowerNew in
                dispArena.withUnsafeBytes { displayOld in
                    lcArena.withUnsafeBytes { lowerOld in
                        guard let displayNewBase = displayNew.baseAddress,
                              let lowerNewBase = lowerNew.baseAddress,
                              let displayOldBase = displayOld.baseAddress,
                              let lowerOldBase = lowerOld.baseAddress else { return }
                        var lowerWrite = 0
                        var displayWrite = 0
                        let lowerNewRaw = UnsafeMutableRawPointer(lowerNewBase)
                        let displayNewRaw = UnsafeMutableRawPointer(displayNewBase)
                        for index in 1..<slots.count where slots[index].isLive {
                            let lcCount = Int(slots[index].lcLen)
                            lowerNewRaw.advanced(by: lowerWrite).copyMemory(
                                from: lowerOldBase + Int(slots[index].lcStart), byteCount: lcCount
                            )
                            slots[index].lcStart = UInt32(lowerWrite)
                            lowerWrite += lcCount
                            let displayCount = Int(slots[index].dispLen)
                            displayNewRaw.advanced(by: displayWrite).copyMemory(
                                from: displayOldBase + Int(slots[index].dispStart),
                                byteCount: displayCount
                            )
                            slots[index].dispStart = UInt32(displayWrite)
                            displayWrite += displayCount
                            slotsInOrder.append(UInt32(index))
                            offsets.append(UInt32(lowerWrite))
                        }
                    }
                }
            }
        }

        lcArena = lower
        dispArena = display
        denseOffsets = offsets
        denseSlots = slotsInOrder
        count = slotsInOrder.count
        dirty = false
        rowCache.removeAll(keepingCapacity: true)
        childrenStale = true
        scopeCache = nil
    }

    // MARK: search

    func search(_ text: String, limit: Int) -> [UInt32] {
        if dirty { compact() }
        let parsed = Replica.parse(text)
        guard !parsed.terms.isEmpty || parsed.ext != nil || parsed.dirsOnly != nil
            || parsed.scope != nil
        else {
            return []
        }
        let cap = limit > 0 ? limit : Int.max
        var hits: [UInt32] = []
        hits.reserveCapacity(min(cap, 4096))

        if parsed.scope == nil, parsed.terms.count == 1, parsed.ext == nil,
           parsed.dirsOnly == nil,
           !parsed.terms[0].prefix, !parsed.terms[0].suffix {
            let needle = parsed.terms[0].bytes
            lcArena.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, !needle.isEmpty else { return }
                var slotIndex = 0
                var from = 0
                while from < raw.count, hits.count < cap {
                    guard let hit = memmem(base + from, raw.count - from, needle, needle.count)
                    else { break }
                    let offset = UnsafeRawPointer(hit) - base
                    while slotIndex + 1 < denseOffsets.count,
                          Int(denseOffsets[slotIndex + 1]) <= offset {
                        slotIndex += 1
                    }
                    if slotIndex < denseSlots.count { hits.append(denseSlots[slotIndex]) }
                    let next = slotIndex + 1 < denseOffsets.count
                        ? Int(denseOffsets[slotIndex + 1]) : raw.count
                    from = max(next, offset + 1)
                }
            }
            return hits
        }

        let extensionBytes = parsed.ext.map { Array($0.utf8) }
        let dirsOnly = parsed.dirsOnly
        let terms = parsed.terms
        let scope = parsed.scope.map { scopeBits($0) }
        lcArena.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for index in 0..<denseSlots.count {
                let slot = Int(denseSlots[index])
                if let dirsOnly, slots[slot].isDir != dirsOnly { continue }
                if let scope, !Replica.isSet(scope, Int(slots[slot].parent)) { continue }
                let start = base + Int(denseOffsets[index])
                let length = Int(denseOffsets[index + 1] - denseOffsets[index])
                if let extensionBytes,
                   !Replica.hasExtension(start, length, extensionBytes) { continue }
                var matched = true
                for term in terms where !Replica.matches(start, length, term) {
                    matched = false
                    break
                }
                if matched {
                    hits.append(denseSlots[index])
                    if hits.count >= cap { return }
                }
            }
        }
        return hits
    }

    private static func matches(_ start: UnsafeRawPointer, _ length: Int, _ term: Term) -> Bool {
        let size = term.bytes.count
        if size == 0 { return true }
        return term.bytes.withUnsafeBufferPointer { needle in
            guard let bytes = needle.baseAddress else { return true }
            if term.prefix && term.suffix {
                return length == size && memcmp(start, bytes, size) == 0
            }
            if term.prefix { return length >= size && memcmp(start, bytes, size) == 0 }
            if term.suffix {
                return length >= size && memcmp(start + (length - size), bytes, size) == 0
            }
            return memmem(start, length, bytes, size) != nil
        }
    }

    // MARK: scope

    /// `in:` value → a lowercase, slash-separated fragment. Absolute paths are
    /// made relative, so either the server or the client path can be pasted.
    static func normalizeScope(_ value: String) -> String? {
        var text = value.replacingOccurrences(of: "\\", with: "/").lowercased()
        for prefix in [Settings.shared.serverRoot, Settings.shared.macRoot] {
            var root = prefix.lowercased()
            while root.hasSuffix("/") { root.removeLast() }
            if !root.isEmpty, text.hasPrefix(root + "/") {
                text = String(text.dropFirst(root.count + 1))
                break
            }
        }
        let parts = text.split(separator: "/").filter { $0 != "." }
        let joined = parts.joined(separator: "/")
        return joined.isEmpty ? nil : joined
    }

    /// One bit per slot: set when that directory's path contains the fragment.
    /// Files are matched through their parent, so only directories need a bit.
    private func scopeBits(_ needle: [UInt8]) -> [UInt64] {
        let key = String(decoding: needle, as: UTF8.self) + "#" + String(seq) + generation
        if let cached = scopeCache, cached.key == key { return cached.mask }
        if childrenStale { buildChildren() }

        var mask = [UInt64](repeating: 0, count: (slots.count + 63) / 64)
        var macRoot = Settings.shared.macRoot.lowercased()
        while macRoot.hasSuffix("/") { macRoot.removeLast() }
        let prefix = Array(macRoot.utf8)

        // Entries with parent 0 live directly under the mount point, which is
        // exactly how describe() builds their paths.
        for start in 1..<slots.count
        where slots[start].isLive && slots[start].isDir && slots[start].parent == 0 {
            var buffer = prefix
            var stack: [(slot: UInt32, end: Int)] = [(UInt32(start), prefix.count)]
            while let item = stack.popLast() {
                buffer.removeSubrange(min(item.end, buffer.count)..<buffer.count)
                let index = Int(item.slot)
                buffer.append(0x2F)
                let nameStart = Int(slots[index].lcStart)
                buffer.append(contentsOf: lcArena[nameStart..<nameStart + Int(slots[index].lcLen)])
                let inherited = Replica.isSet(mask, Int(slots[index].parent))
                if inherited || Replica.contains(buffer, needle) {
                    Replica.set(&mask, index)
                }
                for child in childRange(item.slot) where slots[Int(childrenIds[child])].isDir {
                    stack.append((childrenIds[child], buffer.count))
                }
            }
        }

        scopeCache = (key, mask)
        return mask
    }

    private static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        return haystack.withUnsafeBufferPointer { h in
            needle.withUnsafeBufferPointer { n in
                guard let hb = h.baseAddress, let nb = n.baseAddress else { return false }
                return memmem(hb, h.count, nb, n.count) != nil
            }
        }
    }

    private static func isSet(_ mask: [UInt64], _ index: Int) -> Bool {
        let word = index / 64
        guard index >= 0, word < mask.count else { return false }
        return mask[word] & (1 << UInt64(index % 64)) != 0
    }

    private static func set(_ mask: inout [UInt64], _ index: Int) {
        let word = index / 64
        guard index >= 0, word < mask.count else { return }
        mask[word] |= (1 << UInt64(index % 64))
    }

    // MARK: adjacency

    private func buildChildren() {
        childrenStart = [Int32](repeating: 0, count: slots.count + 1)
        var total = 0
        for index in 1..<slots.count where slots[index].isLive {
            childrenStart[Int(slots[index].parent) + 1] += 1
            total += 1
        }
        for index in 1..<childrenStart.count {
            childrenStart[index] += childrenStart[index - 1]
        }
        childrenIds = [UInt32](repeating: 0, count: total)
        var cursor = childrenStart
        for index in 1..<slots.count where slots[index].isLive {
            let parent = Int(slots[index].parent)
            childrenIds[Int(cursor[parent])] = UInt32(index)
            cursor[parent] += 1
        }
        childrenStale = false
    }

    private func childRange(_ slot: UInt32) -> Range<Int> {
        let base = Int(slot)
        guard base + 1 < childrenStart.count else { return 0..<0 }
        return Int(childrenStart[base])..<Int(childrenStart[base + 1])
    }

    private static func hasExtension(
        _ start: UnsafeRawPointer, _ length: Int, _ wanted: [UInt8]
    ) -> Bool {
        let bytes = start.assumingMemoryBound(to: UInt8.self)
        var index = length - 1
        while index > 0 {
            if bytes[index] == 0x2E {
                let size = length - index - 1
                guard size == wanted.count else { return false }
                return size == 0 || memcmp(start + index + 1, wanted, size) == 0
            }
            index -= 1
        }
        return wanted.isEmpty
    }

    static func parse(_ text: String) -> ParsedQuery {
        var parsed = ParsedQuery()
        var body = text
        if let quoted = quotedScope(in: text) {
            if let scope = Replica.normalizeScope(quoted.inner) {
                parsed.scope = Array(scope.utf8)
            }
            body.removeSubrange(quoted.outer)
        }
        for token in body.split(whereSeparator: { $0.isWhitespace }) {
            var word = String(token)
            if let colon = word.firstIndex(of: ":") {
                let key = word[word.startIndex..<colon].lowercased()
                var value = String(word[word.index(after: colon)...]).lowercased()
                if key == "ext" {
                    if value.hasPrefix(".") { value.removeFirst() }
                    parsed.ext = value
                    continue
                }
                if key == "is" {
                    if ["dir", "dirs", "folder"].contains(value) {
                        parsed.dirsOnly = true
                        continue
                    }
                    if ["file", "files"].contains(value) {
                        parsed.dirsOnly = false
                        continue
                    }
                }
                if key == "in" {
                    if let scope = Replica.normalizeScope(value) {
                        parsed.scope = Array(scope.utf8)
                    }
                    continue
                }
            }
            var prefix = false
            var suffix = false
            if word.hasPrefix("^"), word.count > 1 {
                prefix = true
                word.removeFirst()
            }
            if word.hasSuffix("$"), word.count > 1 {
                suffix = true
                word.removeLast()
            }
            let lower = word.lowercased()
            if !lower.isEmpty {
                parsed.terms.append(Term(bytes: Array(lower.utf8), prefix: prefix, suffix: suffix))
            }
        }
        return parsed
    }

    /// `in:"My Folder/2024"` — the quoted form survives spaces in folder names.
    private static func quotedScope(
        in text: String
    ) -> (outer: Range<String.Index>, inner: String)? {
        var searchFrom = text.startIndex
        while let open = text.range(
            of: "in:\"", options: .caseInsensitive, range: searchFrom..<text.endIndex
        ) {
            let contentStart = open.upperBound
            if let close = text[contentStart...].firstIndex(of: "\"") {
                return (open.lowerBound..<text.index(after: close), String(text[contentStart..<close]))
            }
            searchFrom = open.upperBound
        }
        return nil
    }

    // MARK: rows

    func describe(_ slotID: UInt32) -> RowDescriptor? {
        let index = Int(slotID)
        guard index > 0, index < slots.count, slots[index].isLive else { return nil }
        if let cached = rowCache[slotID] { return cached }
        if rowCache.count > 4096 { rowCache.removeAll(keepingCapacity: true) }

        var chain: [String] = []
        var current = index
        var depth = 0
        while current > 0, current < slots.count, depth < 64 {
            chain.append(name(at: current))
            current = Int(slots[current].parent)
            depth += 1
        }
        guard let name = chain.first else { return nil }
        let relative = chain.dropFirst().reversed().joined(separator: "/")
        let macRoot = Settings.shared.macRoot
        let serverRoot = Settings.shared.serverRoot
        let trimmedRoot = macRoot.hasSuffix("/") ? String(macRoot.dropLast()) : macRoot
        let trimmedServer = serverRoot.hasSuffix("/") ? String(serverRoot.dropLast()) : serverRoot
        let folder = relative.isEmpty ? trimmedRoot : trimmedRoot + "/" + relative
        let path = relative.isEmpty ? trimmedRoot + "/" + name : folder + "/" + name
        let serverPath = relative.isEmpty
            ? trimmedServer + "/" + name : trimmedServer + "/" + relative + "/" + name
        let row = RowDescriptor(
            slot: slotID,
            name: name,
            folder: folder,
            isDir: slots[index].isDir,
            path: path,
            serverPath: serverPath
        )
        rowCache[slotID] = row
        return row
    }

    private func name(at index: Int) -> String {
        let slot = slots[index]
        guard slot.dispLen > 0 else { return "" }
        let start = Int(slot.dispStart)
        let end = start + Int(slot.dispLen)
        return dispArena.withUnsafeBytes { raw -> String in
            guard end <= raw.count else { return "" }
            return String(decoding: raw[start..<end], as: UTF8.self)
        }
    }

    // MARK: helpers

    private static func lowercase(
        _ source: UnsafeRawPointer, _ length: Int, into target: UnsafeMutableRawPointer,
        capacity: Int
    ) -> Int {
        let input = source.assumingMemoryBound(to: UInt8.self)
        let output = target.assumingMemoryBound(to: UInt8.self)
        var ascii = true
        for index in 0..<length {
            let byte = input[index]
            if byte >= 0x80 {
                ascii = false
                break
            }
            output[index] = (byte >= 0x41 && byte <= 0x5A) ? byte + 32 : byte
        }
        if ascii { return min(length, capacity) }

        let original = String(decoding: UnsafeRawBufferPointer(start: source, count: length), as: UTF8.self)
        let lowered = Array(original.lowercased().utf8)
        let count = min(lowered.count, capacity)
        lowered.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                target.copyMemory(from: base, byteCount: count)
            }
        }
        return count
    }

    private static func lowercasedBytes(_ bytes: [UInt8]) -> [UInt8] {
        var ascii = true
        for byte in bytes where byte >= 0x80 {
            ascii = false
            break
        }
        if ascii {
            return bytes.map { ($0 >= 0x41 && $0 <= 0x5A) ? $0 + 32 : $0 }
        }
        return Array(String(decoding: bytes, as: UTF8.self).lowercased().utf8)
    }
}

// MARK: - library

/// Owns the replica, keeps it in sync with the server, and answers queries.
final class Library {
    static let shared = Library()

    private let queue = DispatchQueue(label: "fav.library", qos: .userInitiated)
    private let specific = DispatchSpecificKey<Void>()
    private var replica: Replica?
    private var timer: DispatchSourceTimer?
    private var syncInFlight = false
    private var snapshotInFlight = false
    private var isVisible = false
    private var typingUntil = Date.distantPast
    private var scheduledInterval: TimeInterval = 0
    private(set) var lastSync = Date.distantPast
    private(set) var noteText = ""
    private let formatVersion = "1"

    /// Main queue callbacks.
    var onReady: (() -> Void)?
    var onSync: (() -> Void)?
    var onNote: (() -> Void)?

    private var session: PinnedSession { Settings.shared.session }

    init() {
        queue.setSpecific(key: specific, value: ())
    }

    var ready: Bool { onQueue { replica != nil } }
    var entries: Int { onQueue { replica?.count ?? 0 } }
    var seq: Int { onQueue { replica?.seq ?? -1 } }
    var debugInterval: TimeInterval { onQueue { wantedInterval } }

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: specific) != nil { return body() }
        return queue.sync(execute: body)
    }

    private func setNote(_ text: String) {
        noteText = text
        DispatchQueue.main.async { self.onNote?() }
    }

    // MARK: lifecycle

    func start() {
        queue.async {
            guard self.timer == nil else {
                self.syncNow()
                return
            }
            if !self.loadFromCache() { self.fetchSnapshot() }
            self.startTimer()
            if self.replica != nil { self.syncOnce() }
        }
    }

    /// Settings changed: drop the replica and start over.
    func restart() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.replica = nil
            self.lastSync = .distantPast
            if !self.loadFromCache() { self.fetchSnapshot() }
            self.startTimer()
            if self.replica != nil { self.syncOnce() }
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.syncOnce()
            self.rescheduleIfNeeded()
        }
        timer.resume()
        self.timer = timer
        rescheduleIfNeeded(force: true)
    }

    // MARK: pacing

    /// Freshness costs one tiny request, so spend it only when someone is
    /// looking: 0.5 s while typing, 2 s with the window up, 30 s in the
    /// background (showing the window syncs immediately anyway).
    func noteTyping() {
        queue.async {
            self.typingUntil = Date().addingTimeInterval(5)
            self.rescheduleIfNeeded()
        }
    }

    func setVisible(_ visible: Bool) {
        queue.async {
            guard self.isVisible != visible else { return }
            self.isVisible = visible
            self.rescheduleIfNeeded()
            if visible { self.syncNow() }
        }
    }

    private var wantedInterval: TimeInterval {
        guard isVisible else { return 30 }
        return Date() < typingUntil ? 0.5 : 2
    }

    private func rescheduleIfNeeded(force: Bool = false) {
        guard let timer else { return }
        let interval = wantedInterval
        guard force || abs(interval - scheduledInterval) > 0.01 else { return }
        scheduledInterval = interval
        timer.schedule(deadline: .now() + interval, repeating: interval)
        favLog("library: sync every \(interval)s")
    }

    /// Catch up right away (window shown, or a settings change).
    func syncNow() {
        queue.async {
            guard !self.syncInFlight, !self.snapshotInFlight else { return }
            self.syncOnce()
        }
    }

    // MARK: queries

    func search(_ text: String, limit: Int, completion: @escaping ([UInt32], Double) -> Void) {
        queue.async {
            guard let replica = self.replica else {
                DispatchQueue.main.async { completion([], 0) }
                return
            }
            let started = CFAbsoluteTimeGetCurrent()
            let hits = replica.search(text, limit: limit)
            let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000
            DispatchQueue.main.async { completion(hits, elapsed) }
        }
    }

    func describe(_ slot: UInt32) -> RowDescriptor? {
        onQueue { replica?.describe(slot) }
    }

    var syncNote: String {
        onQueue {
            if !noteText.isEmpty { return noteText }
            guard let replica else { return "library loading…" }
            guard lastSync > Date(timeIntervalSince1970: 0) else {
                return "\(replica.count.formatted()) files · syncing…"
            }
            let age = Int(Date().timeIntervalSince(lastSync))
            return "\(replica.count.formatted()) files · synced \(max(age, 0))s ago"
        }
    }

    // MARK: sync

    private func snapshotURL() -> URL? {
        guard var components = URLComponents(url: baseURL(), resolvingAgainstBaseURL: false)
        else { return nil }
        components.path = "/snapshot"
        return components.url
    }

    private func changesURL(generation: String, since: Int) -> URL? {
        guard var components = URLComponents(url: baseURL(), resolvingAgainstBaseURL: false)
        else { return nil }
        components.path = "/changes"
        components.queryItems = [
            URLQueryItem(name: "generation", value: generation),
            URLQueryItem(name: "since", value: String(since)),
            URLQueryItem(name: "limit", value: "5000"),
        ]
        return components.url
    }

    private func baseURL() -> URL {
        var components = URLComponents()
        components.scheme = Settings.shared.scheme
        components.host = Settings.shared.host
        components.port = Settings.shared.port
        return components.url ?? URL(string: "http://localhost:8737")!
    }

    private func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        Settings.shared.applyToken(to: &request)
        return request
    }

    private func syncOnce() {
        guard !syncInFlight, !snapshotInFlight else { return }
        guard let replica, let url = changesURL(generation: replica.generation, since: replica.seq)
        else {
            fetchSnapshot()
            return
        }
        syncInFlight = true
        session.dataTask(with: request(for: url)) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                self.syncInFlight = false
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 409 {
                    self.fetchSnapshot()
                    return
                }
                guard code == 200, let data, error == nil else {
                    self.setNote("sync failed: \(error?.localizedDescription ?? "HTTP \(code)")")
                    return
                }
                guard let changes = try? JSONDecoder().decode(ChangeSet.self, from: data) else {
                    favLog("library: decode failed, \(data.count) bytes: "
                        + String(decoding: data.prefix(160), as: UTF8.self))
                    self.setNote("sync: unreadable response")
                    return
                }
                guard let current = self.replica else { return }
                if changes.generation != current.generation {
                    self.fetchSnapshot()
                    return
                }
                if !changes.ops.isEmpty {
                    current.apply(changes.ops)
                    favLog("library: applied \(changes.ops.count) ops, seq \(changes.seq)")
                    self.lastSync = Date()
                    DispatchQueue.main.async { self.onSync?() }
                }
                current.seq = changes.seq
                self.lastSync = Date()
                if !self.noteText.isEmpty { self.setNote("") }
                if changes.more { self.syncOnce() }
            }
        }.resume()
    }

    private func fetchSnapshot() {
        guard !snapshotInFlight, let url = snapshotURL() else { return }
        snapshotInFlight = true
        let started = Date()
        session.dataTask(with: request(for: url)) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                self.snapshotInFlight = false
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data, error == nil else {
                    self.setNote("snapshot failed: \(error?.localizedDescription ?? "HTTP \(code)")")
                    return
                }
                let replica = Replica()
                do {
                    try replica.load(data)
                } catch {
                    self.setNote("snapshot: \(error.localizedDescription)")
                    return
                }
                replica.compact()
                self.replica = replica
                self.lastSync = Date()
                self.saveCache(data, replica: replica)
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                favLog(
                    "library: loaded \(replica.count) entries at seq \(replica.seq) "
                        + "in \(elapsed) ms (generation \(replica.generation.prefix(8)))"
                )
                self.noteText = ""
                DispatchQueue.main.async {
                    self.onReady?()
                    self.onSync?()
                    self.onNote?()
                }
            }
        }.resume()
    }

    // MARK: cache

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = base.appendingPathComponent("Fav", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private var snapshotFile: URL { cacheDirectory.appendingPathComponent("library.snap") }
    private var metaFile: URL { cacheDirectory.appendingPathComponent("library.json") }

    private struct CacheMeta: Codable {
        let generation: String
        let seq: Int
        let root: String
        let version: String
    }

    private static func trimmed(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    @discardableResult
    private func loadFromCache() -> Bool {
        let root = Library.trimmed(Settings.shared.serverRoot)
        guard let metaData = try? Data(contentsOf: metaFile),
              let meta = try? JSONDecoder().decode(CacheMeta.self, from: metaData),
              meta.version == formatVersion, meta.root == root,
              let data = try? Data(contentsOf: snapshotFile) else { return false }
        let replica = Replica()
        do {
            try replica.load(data)
        } catch {
            return false
        }
        guard replica.generation == meta.generation else { return false }
        replica.compact()
        self.replica = replica
        self.lastSync = Date()
        favLog("library: cache hit \(replica.count) entries at seq \(replica.seq)")
        DispatchQueue.main.async { self.onReady?() }
        return true
    }

    private func saveCache(_ data: Data, replica: Replica) {
        let meta = CacheMeta(
            generation: replica.generation,
            seq: replica.seq,
            root: Library.trimmed(Settings.shared.serverRoot),
            version: formatVersion
        )
        do {
            try data.write(to: snapshotFile, options: .atomic)
            try JSONEncoder().encode(meta).write(to: metaFile, options: .atomic)
        } catch {
            favLog("library: cache write failed: \(error.localizedDescription)")
        }
    }
}
