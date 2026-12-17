import AppKit
import Darwin
import Foundation

enum Comparison {
    case lt, le, gt, ge, eq
}

enum EntrySource: String {
    case share
    case local
}

/// Tagged slot ids: local hits carry this bit so both sources share one
/// `[UInt32]` result list (and the same selection sets).
let localSlotBit: UInt32 = 0x8000_0000

/// POSIX extended regex over UTF-8 bytes (case-insensitive by default).
final class CompiledRegex {
    private var compiled = regex_t()
    private let valid: Bool

    init?(pattern: String, ignoreCase: Bool) {
        var flags = REG_EXTENDED | REG_NOSUB
        if ignoreCase { flags |= REG_ICASE }
        valid = regcomp(&compiled, pattern, flags) == 0
        if !valid { return nil }
    }

    deinit {
        if valid { regfree(&compiled) }
    }

    func matches(_ buffer: UnsafePointer<CChar>) -> Bool {
        guard valid else { return false }
        return regexec(&compiled, buffer, 0, nil, 0) == 0
    }
}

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
    let size: UInt64?
    let mtime_ns: UInt64?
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
    let size: UInt64
    let mtimeNs: UInt64
    let source: EntrySource

    var mtime: Date { Date(timeIntervalSince1970: Double(mtimeNs) / 1_000_000_000) }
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

/// In-memory copy of the server index: (parent id, name, metadata) per entry.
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
        var size: UInt64 = 0
        var mtimeNs: UInt64 = 0

        var isLive: Bool { flags & 1 != 0 }
        var isDir: Bool { flags & 2 != 0 }
    }

    enum SortKey: String, Equatable, CaseIterable {
        case name
        case path
        case size
        case mtime
        case source
    }

    enum Predicate {
        case substring([UInt8])
        case prefix([UInt8])
        case suffix([UInt8])
        case exact([UInt8])
        case glob([UInt8])
        case regex(CompiledRegex)
        case ext([[UInt8]])
        case dir(Bool)
        case scope([UInt8])
        case size(Comparison, UInt64)
        case mtime(lo: UInt64, hi: UInt64)
        case mtimeCmp(Comparison, UInt64)
        case never
    }

    struct Clause {
        let negated: Bool
        let predicate: Predicate
    }

    struct ParsedQuery {
        var groups: [[Clause]] = []
        var caseSensitive = false
        /// Bit 0 = share, bit 1 = local; `local:` / `share:` narrow it.
        var sourceMask: UInt8 = 3
    }

    let displayRoot: String
    let serverRootPath: String
    let source: EntrySource

    private(set) var generation = ""
    var seq = 0
    private(set) var root = ""
    private(set) var count = 0

    init(displayRoot: String? = nil, serverRoot: String? = nil, source: EntrySource = .share) {
        self.displayRoot = displayRoot ?? Settings.shared.macRoot
        self.serverRootPath = serverRoot ?? Settings.shared.serverRoot
        self.source = source
    }

    private var slots: [Slot] = [Slot()]
    private var lcArena: [UInt8] = []
    private var dispArena: [UInt8] = []
    private var denseOffsets: [UInt32] = [0]
    private var dispOffsets: [UInt32] = [0]
    private var denseSlots: [UInt32] = []
    private var dirty = true
    private var rowCache: [UInt32: RowDescriptor] = [:]

    // children adjacency, built on first scoped query
    private var childrenStart: [Int32] = []
    private var childrenIds: [UInt32] = []
    private var childrenStale = true
    private var scopeCache: [String: [UInt64]] = [:]

    // MARK: snapshot

    /// Parse the `FAVSNAP2` stream: header record then `<IIHBQQ>name` per entry.
    @discardableResult
    func load(_ data: Data) throws -> SnapshotMeta {
        let meta: SnapshotMeta = try data.withUnsafeBytes { raw in
            guard raw.count > 16, let origin = raw.baseAddress,
                  memcmp(origin, "FAVSNAP2", 8) == 0 else {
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
                        guard pointer + 27 <= end else { break }
                        let eid = pointer.loadUnaligned(as: UInt32.self)
                        let parentID = pointer.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
                        let length = Int(pointer.loadUnaligned(fromByteOffset: 8, as: UInt16.self))
                        let isDir = pointer.load(fromByteOffset: 10, as: UInt8.self)
                        let size = pointer.loadUnaligned(fromByteOffset: 11, as: UInt64.self)
                        let mtime = pointer.loadUnaligned(fromByteOffset: 19, as: UInt64.self)
                        pointer += 27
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
                        slotTable[Int(eid)].size = size
                        slotTable[Int(eid)].mtimeNs = mtime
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
                setSlot(
                    op.id, parent: op.parent ?? 0, name: name, isDir: op.dir ?? false,
                    size: op.size ?? 0, mtimeNs: op.mtime_ns ?? 0
                )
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

    private func setSlot(
        _ id: UInt32, parent: UInt32, name: String, isDir: Bool, size: UInt64, mtimeNs: UInt64
    ) {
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
        slot.size = size
        slot.mtimeNs = mtimeNs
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
        var displayOffsets: [UInt32] = [0]
        var slotsInOrder: [UInt32] = []
        offsets.reserveCapacity(count + 1)
        displayOffsets.reserveCapacity(count + 1)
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
                            displayOffsets.append(UInt32(displayWrite))
                        }
                    }
                }
            }
        }

        lcArena = lower
        dispArena = display
        denseOffsets = offsets
        dispOffsets = displayOffsets
        denseSlots = slotsInOrder
        count = slotsInOrder.count
        dirty = false
        rowCache.removeAll(keepingCapacity: true)
        childrenStale = true
        scopeCache.removeAll(keepingCapacity: true)
    }

    // MARK: search

    private struct CompiledClause {
        let negated: Bool
        let predicate: Predicate
        let scopeMask: [UInt64]?
    }

    func search(_ text: String, limit: Int) -> [UInt32] {
        if dirty { compact() }
        let parsed = Replica.parse(text)
        guard !parsed.groups.isEmpty else { return [] }
        let cap = limit > 0 ? limit : Int.max

        var groups: [[CompiledClause]] = []
        var masks: [[UInt8]: [UInt64]] = [:]
        for group in parsed.groups {
            var compiledGroup: [CompiledClause] = []
            for clause in group {
                var mask: [UInt64]?
                if case .scope(let needle) = clause.predicate {
                    if let cached = masks[needle] {
                        mask = cached
                    } else {
                        let computed = scopeBits(needle)
                        masks[needle] = computed
                        mask = computed
                    }
                }
                compiledGroup.append(
                    CompiledClause(
                        negated: clause.negated, predicate: clause.predicate, scopeMask: mask
                    )
                )
            }
            groups.append(compiledGroup)
        }

        var hits: [UInt32] = []
        hits.reserveCapacity(min(cap, 4096))

        // Single plain substring, case-insensitive: one memmem pass is the fast path.
        if !parsed.caseSensitive, groups.count == 1, groups[0].count == 1,
           !groups[0][0].negated,
           case .substring(let needle) = groups[0][0].predicate, !needle.isEmpty {
            lcArena.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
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

        let arena = parsed.caseSensitive ? dispArena : lcArena
        let offsets = parsed.caseSensitive ? dispOffsets : denseOffsets
        var scratch = [CChar](repeating: 0, count: 1024)
        arena.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            scratch.withUnsafeMutableBufferPointer { cbuf in
                guard let cbase = cbuf.baseAddress else { return }
                for index in 0..<denseSlots.count {
                    let slot = Int(denseSlots[index])
                    let start = base + Int(offsets[index])
                    let length = Int(offsets[index + 1] - offsets[index])
                    var matched = false
                    for group in groups {
                        var all = true
                        for clause in group {
                            let result = matches(
                                clause.predicate, start, length, slot: slot,
                                scopeMask: clause.scopeMask,
                                scratch: cbase, scratchCapacity: cbuf.count
                            )
                            if clause.negated ? result : !result {
                                all = false
                                break
                            }
                        }
                        if all {
                            matched = true
                            break
                        }
                    }
                    if matched {
                        hits.append(denseSlots[index])
                        if hits.count >= cap { return }
                    }
                }
            }
        }
        return hits
    }

    private func matches(
        _ predicate: Predicate,
        _ start: UnsafeRawPointer,
        _ length: Int,
        slot: Int,
        scopeMask: [UInt64]?,
        scratch: UnsafeMutablePointer<CChar>,
        scratchCapacity: Int
    ) -> Bool {
        switch predicate {
        case .never:
            return false
        case .substring(let bytes):
            return Replica.substringMatch(start, length, bytes)
        case .prefix(let bytes):
            guard length >= bytes.count else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                guard let base = needle.baseAddress else { return true }
                return memcmp(start, base, bytes.count) == 0
            }
        case .suffix(let bytes):
            guard length >= bytes.count else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                guard let base = needle.baseAddress else { return true }
                return memcmp(start + (length - bytes.count), base, bytes.count) == 0
            }
        case .exact(let bytes):
            guard length == bytes.count else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                guard let base = needle.baseAddress else { return true }
                return memcmp(start, base, bytes.count) == 0
            }
        case .glob(let pattern):
            return Replica.globMatch(pattern, start, length)
        case .regex(let regex):
            guard length < scratchCapacity else { return false }
            memcpy(scratch, start, length)
            scratch[length] = 0
            return regex.matches(scratch)
        case .ext(let exts):
            return Replica.matchesExtension(start, length, exts)
        case .dir(let want):
            return slots[slot].isDir == want
        case .scope:
            guard let scopeMask else { return false }
            return Replica.isSet(scopeMask, Int(slots[slot].parent))
        case .size(let op, let value):
            return Replica.compare(op, slots[slot].size, value)
        case .mtime(let lo, let hi):
            let mtime = slots[slot].mtimeNs
            return mtime >= lo && mtime < hi
        case .mtimeCmp(let op, let value):
            return Replica.compare(op, slots[slot].mtimeNs, value)
        }
    }

    private static func substringMatch(
        _ start: UnsafeRawPointer, _ length: Int, _ needle: [UInt8]
    ) -> Bool {
        if needle.isEmpty { return true }
        if needle.count > length { return false }
        return needle.withUnsafeBufferPointer { n in
            guard let base = n.baseAddress else { return true }
            return memmem(start, length, base, n.count) != nil
        }
    }

    private static func globMatch(
        _ pattern: [UInt8], _ start: UnsafeRawPointer, _ length: Int
    ) -> Bool {
        let text = start.assumingMemoryBound(to: UInt8.self)
        var p = 0
        var t = 0
        var star = -1
        var mark = 0
        while t < length {
            if p < pattern.count, pattern[p] == 0x3F || pattern[p] == text[t] {
                p += 1
                t += 1
            } else if p < pattern.count, pattern[p] == 0x2A {
                star = p
                mark = t
                p += 1
            } else if star >= 0 {
                p = star + 1
                mark += 1
                t = mark
            } else {
                return false
            }
        }
        while p < pattern.count, pattern[p] == 0x2A { p += 1 }
        return p == pattern.count
    }

    private static func matchesExtension(
        _ start: UnsafeRawPointer, _ length: Int, _ exts: [[UInt8]]
    ) -> Bool {
        let text = start.assumingMemoryBound(to: UInt8.self)
        var dot = length - 1
        while dot > 0, text[dot] != 0x2E { dot -= 1 }
        let hasExtension = length > 1 && dot > 0 && text[dot] == 0x2E
        let extStart = hasExtension ? dot + 1 : length
        let extLength = length - extStart
        for ext in exts where ext.count == extLength {
            var equal = true
            for offset in 0..<extLength where folded(text[extStart + offset]) != ext[offset] {
                equal = false
                break
            }
            if equal { return true }
        }
        return false
    }

    private static func folded(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte + 32 : byte
    }

    private static func compare(_ op: Comparison, _ lhs: UInt64, _ rhs: UInt64) -> Bool {
        switch op {
        case .lt: return lhs < rhs
        case .le: return lhs <= rhs
        case .gt: return lhs > rhs
        case .ge: return lhs >= rhs
        case .eq: return lhs == rhs
        }
    }

    // MARK: scope

    /// `in:`/`path:` and slash terms take a directory fragment; absolute
    /// paths are made relative, so either the server or the client root can
    /// be pasted.
    static func normalizeScope(_ value: String) -> String? {
        var text = value.replacingOccurrences(of: "\\", with: "/").lowercased()
        for prefix in [Settings.shared.serverRoot, Settings.shared.macRoot] {
            var root = prefix.lowercased()
            while root.hasSuffix("/") { root.removeLast() }
            if !root.isEmpty, text == root || text.hasPrefix(root + "/") {
                text = String(text.dropFirst(root.count))
                break
            }
        }
        let parts = text.split(separator: "/").filter { $0 != "." }
        let joined = parts.joined(separator: "/")
        return joined.isEmpty ? nil : joined
    }

    /// One bit per slot: set when that directory's relative path contains
    /// the fragment. Files match through their parent, so only directories
    /// need a bit.
    private func scopeBits(_ needle: [UInt8]) -> [UInt64] {
        let key = String(decoding: needle, as: UTF8.self) + "#" + String(seq) + generation
        if let cached = scopeCache[key] { return cached }
        if childrenStale { buildChildren() }

        var mask = [UInt64](repeating: 0, count: (slots.count + 63) / 64)
        for start in 1..<slots.count
        where slots[start].isLive && slots[start].isDir && slots[start].parent == 0 {
            var buffer: [UInt8] = []
            var stack: [(slot: UInt32, end: Int)] = [(UInt32(start), 0)]
            while let item = stack.popLast() {
                buffer.removeSubrange(min(item.end, buffer.count)..<buffer.count)
                let index = Int(item.slot)
                buffer.append(0x2F)
                let nameStart = Int(slots[index].lcStart)
                buffer.append(
                    contentsOf: lcArena[nameStart..<nameStart + Int(slots[index].lcLen)]
                )
                let inherited = Replica.isSet(mask, Int(slots[index].parent))
                if inherited || Replica.contains(buffer, needle) {
                    Replica.set(&mask, index)
                }
                for child in childRange(item.slot) where slots[Int(childrenIds[child])].isDir {
                    stack.append((childrenIds[child], buffer.count))
                }
            }
        }

        if scopeCache.count > 8 { scopeCache.removeAll(keepingCapacity: true) }
        scopeCache[key] = mask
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

    // MARK: sorting

    /// Returns the hits in the requested column order. Name and path compare
    /// lower-cased bytes (plain lexicographic order, no natural sort) so a
    /// million rows sort without allocating strings per comparison.
    func sorted(_ hits: [UInt32], by key: SortKey, ascending: Bool) -> [UInt32] {
        if dirty { compact() }
        guard hits.count > 1 else { return hits }
        func nameCompare(_ a: UnsafePointer<UInt8>, _ aLen: Int, _ b: UnsafePointer<UInt8>, _ bLen: Int) -> Int {
            let common = min(aLen, bLen)
            if common > 0 {
                let result = memcmp(a, b, common)
                if result != 0 { return result < 0 ? -1 : 1 }
            }
            return aLen == bLen ? 0 : (aLen < bLen ? -1 : 1)
        }

        switch key {
        case .size, .mtime, .name, .source:
            return lcArena.withUnsafeBufferPointer { buffer -> [UInt32] in
                let base = buffer.baseAddress
                return hits.sorted { lhs, rhs in
                    let a = slots[Int(lhs)]
                    let b = slots[Int(rhs)]
                    let order: Int
                    if key == .name || key == .source {
                        if let base {
                            order = nameCompare(
                                base + Int(a.lcStart), Int(a.lcLen),
                                base + Int(b.lcStart), Int(b.lcLen)
                            )
                        } else {
                            order = 0
                        }
                    } else {
                        let av = key == .size ? a.size : a.mtimeNs
                        let bv = key == .size ? b.size : b.mtimeNs
                        order = av == bv ? 0 : (av < bv ? -1 : 1)
                    }
                    if order == 0 { return lhs < rhs }
                    return ascending ? order < 0 : order > 0
                }
            }
        case .path:
            var folderBySlot: [UInt32: UInt32] = [0: 0]
            var folderTable: [[UInt8]] = [[]]
            func folder(of slot: UInt32) -> UInt32 {
                if let known = folderBySlot[slot] { return known }
                var chain: [UInt32] = []
                var current = slot
                while current != 0, folderBySlot[current] == nil, Int(current) < slots.count {
                    chain.append(current)
                    current = slots[Int(current)].parent
                }
                var baseID = folderBySlot[current] ?? 0
                for id in chain.reversed() {
                    var bytes = folderTable[Int(baseID)]
                    let slotValue = slots[Int(id)]
                    if !bytes.isEmpty { bytes.append(0x2F) }
                    let nameStart = Int(slotValue.lcStart)
                    bytes.append(contentsOf: lcArena[nameStart..<nameStart + Int(slotValue.lcLen)])
                    folderTable.append(bytes)
                    baseID = UInt32(folderTable.count - 1)
                    folderBySlot[id] = baseID
                }
                return baseID
            }
            var hitFolders = [UInt32](repeating: 0, count: hits.count)
            for index in 0..<hits.count {
                hitFolders[index] = folder(of: slots[Int(hits[index])].parent)
            }
            return lcArena.withUnsafeBufferPointer { buffer -> [UInt32] in
                let base = buffer.baseAddress
                var order = Array(0..<hits.count)
                order.sort { left, right in
                    let leftFolder = folderTable[Int(hitFolders[left])]
                    let rightFolder = folderTable[Int(hitFolders[right])]
                    var result = 0
                    leftFolder.withUnsafeBufferPointer { lf in
                        rightFolder.withUnsafeBufferPointer { rf in
                            let lb = lf.baseAddress
                            let rb = rf.baseAddress
                            let common = min(leftFolder.count, rightFolder.count)
                            if common > 0, let lb, let rb {
                                let cmp = memcmp(lb, rb, common)
                                if cmp != 0 {
                                    result = cmp < 0 ? -1 : 1
                                    return
                                }
                            }
                            if leftFolder.count != rightFolder.count {
                                result = leftFolder.count < rightFolder.count ? -1 : 1
                            }
                        }
                    }
                    if result == 0, let base {
                        let a = slots[Int(hits[left])]
                        let b = slots[Int(hits[right])]
                        result = nameCompare(
                            base + Int(a.lcStart), Int(a.lcLen),
                            base + Int(b.lcStart), Int(b.lcLen)
                        )
                    }
                    if result == 0 { result = hits[left] < hits[right] ? -1 : 1 }
                    return ascending ? result < 0 : result > 0
                }
                return order.map { hits[$0] }
            }
        }
    }

    // MARK: local index helpers

    func forEachLive(_ body: (UInt32, UInt32, Bool) -> Void) {
        for index in 1..<slots.count where slots[index].isLive {
            body(UInt32(index), slots[index].parent, slots[index].isDir)
        }
    }

    func nameString(of slot: UInt32) -> String? {
        let index = Int(slot)
        guard index > 0, index < slots.count, slots[index].isLive else { return nil }
        return name(at: index)
    }

    func slotInfo(_ slot: UInt32) -> (isDir: Bool, size: UInt64, mtimeNs: UInt64)? {
        let index = Int(slot)
        guard index > 0, index < slots.count, slots[index].isLive else { return nil }
        return (slots[index].isDir, slots[index].size, slots[index].mtimeNs)
    }

    /// Serialize the live entries back to `FAVSNAP2` for the local cache.
    func snapshotData() -> Data {
        if dirty { compact() }
        let headerDict: [String: Any] = [
            "generation": "local",
            "seq": 0,
            "count": count,
            "root": "/",
            "version": "local",
        ]
        let header = (try? JSONSerialization.data(withJSONObject: headerDict)) ?? Data("{}".utf8)
        var data = Data()
        data.reserveCapacity(8 + 4 + header.count + count * 48)
        data.append(contentsOf: Array("FAVSNAP2".utf8))
        Replica.appendLE32(&data, UInt32(header.count))
        data.append(header)
        dispArena.withUnsafeBufferPointer { names in
            guard let base = names.baseAddress else { return }
            for index in 1..<slots.count where slots[index].isLive {
                let slot = slots[index]
                let nameLen = Int(slot.dispLen)
                Replica.appendLE32(&data, UInt32(index))
                Replica.appendLE32(&data, slot.parent)
                Replica.appendLE16(&data, UInt16(nameLen))
                data.append(slot.isDir ? 1 : 0)
                Replica.appendLE64(&data, slot.size)
                Replica.appendLE64(&data, slot.mtimeNs)
                if nameLen > 0 {
                    data.append(base.advanced(by: Int(slot.dispStart)), count: nameLen)
                }
            }
        }
        return data
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendLE64(_ data: inout Data, _ value: UInt64) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    // MARK: merged sorting (share + local)

    private static func compareRaw(
        _ a: UnsafePointer<UInt8>, _ aLen: Int, _ b: UnsafePointer<UInt8>, _ bLen: Int
    ) -> Int {
        let common = min(aLen, bLen)
        if common > 0 {
            let result = memcmp(a, b, common)
            if result != 0 { return result < 0 ? -1 : 1 }
        }
        return aLen == bLen ? 0 : (aLen < bLen ? -1 : 1)
    }

    private static func folderBytes(_ replica: Replica, parent: UInt32) -> [UInt8] {
        var chain: [UInt32] = []
        var current = parent
        var depth = 0
        while current != 0, Int(current) < replica.slots.count, depth < 128 {
            chain.append(current)
            current = replica.slots[Int(current)].parent
            depth += 1
        }
        var root = replica.displayRoot.lowercased()
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        var bytes: [UInt8] = []
        if root != "/" && !root.isEmpty { bytes.append(contentsOf: root.utf8) }
        for id in chain.reversed() {
            let slot = replica.slots[Int(id)]
            bytes.append(0x2F)
            let start = Int(slot.lcStart)
            bytes.append(contentsOf: replica.lcArena[start..<start + Int(slot.lcLen)])
        }
        if bytes.isEmpty { bytes.append(0x2F) }
        return bytes
    }

    /// Sorts tagged hits that may come from both replicas.
    static func mergedSort(
        share: Replica?, local: Replica?, hits: [UInt32], key: SortKey, ascending: Bool
    ) -> [UInt32] {
        guard !hits.isEmpty else { return hits }
        if key == .source {
            let localPart = hits.filter { $0 & localSlotBit != 0 }
            let sharePart = hits.filter { $0 & localSlotBit == 0 }
            let sortedLocal =
                local?.sorted(localPart.map { $0 & ~localSlotBit }, by: .name, ascending: ascending)
                .map { $0 | localSlotBit } ?? []
            let sortedShare = share?.sorted(sharePart, by: .name, ascending: ascending) ?? []
            return ascending ? sortedLocal + sortedShare : sortedShare + sortedLocal
        }
        let onlyLocal = hits.allSatisfy { $0 & localSlotBit != 0 }
        let onlyShare = hits.allSatisfy { $0 & localSlotBit == 0 }
        if onlyShare, let share { return share.sorted(hits, by: key, ascending: ascending) }
        if onlyLocal, let local {
            return local.sorted(hits.map { $0 & ~localSlotBit }, by: key, ascending: ascending)
                .map { $0 | localSlotBit }
        }
        guard let share, let local else {
            return share?.sorted(hits.filter { $0 & localSlotBit == 0 }, by: key, ascending: ascending)
                ?? []
        }
        if share.dirty { share.compact() }
        if local.dirty { local.compact() }

        func slotFor(_ tagged: UInt32) -> (Replica, Slot) {
            let isLocal = tagged & localSlotBit != 0
            let replica = isLocal ? local : share
            return (replica, replica.slots[Int(tagged & ~localSlotBit)])
        }

        if key == .size || key == .mtime {
            var values = [UInt64](repeating: 0, count: hits.count)
            for (index, hit) in hits.enumerated() {
                let (_, slot) = slotFor(hit)
                values[index] = key == .size ? slot.size : slot.mtimeNs
            }
            var order = Array(0..<hits.count)
            order.sort { left, right in
                if values[left] != values[right] {
                    return ascending ? values[left] < values[right] : values[left] > values[right]
                }
                return hits[left] < hits[right]
            }
            return order.map { hits[$0] }
        }

        var nameArena: [UInt8] = []
        nameArena.reserveCapacity(hits.count * 24)
        var nameOffsets = [UInt32](repeating: 0, count: hits.count + 1)
        for (index, hit) in hits.enumerated() {
            let (replica, slot) = slotFor(hit)
            let start = Int(slot.lcStart)
            nameArena.append(contentsOf: replica.lcArena[start..<start + Int(slot.lcLen)])
            nameOffsets[index + 1] = UInt32(nameArena.count)
        }

        if key == .name {
            let order = nameArena.withUnsafeBufferPointer { buffer -> [Int] in
                guard let base = buffer.baseAddress else { return Array(0..<hits.count) }
                var order = Array(0..<hits.count)
                order.sort { left, right in
                    let aStart = Int(nameOffsets[left])
                    let aLen = Int(nameOffsets[left + 1]) - aStart
                    let bStart = Int(nameOffsets[right])
                    let bLen = Int(nameOffsets[right + 1]) - bStart
                    let cmp = compareRaw(
                        base + aStart, aLen, base + bStart, bLen
                    )
                    if cmp != 0 { return ascending ? cmp < 0 : cmp > 0 }
                    return hits[left] < hits[right]
                }
                return order
            }
            return order.map { hits[$0] }
        }

        // .path: compare full displayed folder first, then name.
        var folderArena: [UInt8] = []
        var folderOffsets: [UInt32] = [0]
        var folderIndexByKey: [UInt32: UInt32] = [:]
        var hitFolder = [UInt32](repeating: 0, count: hits.count)
        for (index, hit) in hits.enumerated() {
            let isLocal = hit & localSlotBit != 0
            let replica = isLocal ? local : share
            let slot = replica.slots[Int(hit & ~localSlotBit)]
            let key = isLocal ? (slot.parent | localSlotBit) : slot.parent
            if let known = folderIndexByKey[key] {
                hitFolder[index] = known
                continue
            }
            let bytes = folderBytes(replica, parent: slot.parent)
            folderArena.append(contentsOf: bytes)
            let folderIndex = UInt32(folderOffsets.count - 1)
            folderOffsets.append(UInt32(folderArena.count))
            folderIndexByKey[key] = folderIndex
            hitFolder[index] = folderIndex
        }
        let order = folderArena.withUnsafeBufferPointer { folderBuffer -> [Int] in
            nameArena.withUnsafeBufferPointer { nameBuffer -> [Int] in
                guard let fbase = folderBuffer.baseAddress, let nbase = nameBuffer.baseAddress
                else { return Array(0..<hits.count) }
                var order = Array(0..<hits.count)
                order.sort { left, right in
                    let lf = Int(hitFolder[left])
                    let rf = Int(hitFolder[right])
                    let lfStart = Int(folderOffsets[lf])
                    let lfLen = Int(folderOffsets[lf + 1]) - lfStart
                    let rfStart = Int(folderOffsets[rf])
                    let rfLen = Int(folderOffsets[rf + 1]) - rfStart
                    var cmp = compareRaw(
                        fbase + lfStart, lfLen, fbase + rfStart, rfLen
                    )
                    if cmp == 0 {
                        let lnStart = Int(nameOffsets[left])
                        let lnLen = Int(nameOffsets[left + 1]) - lnStart
                        let rnStart = Int(nameOffsets[right])
                        let rnLen = Int(nameOffsets[right + 1]) - rnStart
                        cmp = compareRaw(nbase + lnStart, lnLen, nbase + rnStart, rnLen)
                    }
                    if cmp != 0 { return ascending ? cmp < 0 : cmp > 0 }
                    return hits[left] < hits[right]
                }
                return order
            }
        }
        return order.map { hits[$0] }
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

    static func parse(_ text: String) -> ParsedQuery {
        var rawGroups: [[RawClause]] = []
        var current: [RawClause] = []
        var caseSensitive = false
        var caseSeen = false
        var sourceMask: UInt8 = 3
        for token in scanTokens(text) {
            if token == "|" {
                if !current.isEmpty {
                    rawGroups.append(current)
                    current = []
                }
                continue
            }
            let atom = parseAtom(token)
            if let flag = atom.caseSensitive {
                caseSensitive = flag
                caseSeen = true
            }
            if let mask = atom.sourceMask { sourceMask &= mask }
            current.append(contentsOf: atom.clauses)
        }
        if !current.isEmpty { rawGroups.append(current) }
        guard caseSeen || !rawGroups.isEmpty || sourceMask != 3 else { return ParsedQuery() }

        var query = ParsedQuery()
        query.caseSensitive = caseSensitive
        query.sourceMask = sourceMask
        query.groups = rawGroups.map { group in
            group.map { clause in
                Clause(
                    negated: clause.negated,
                    predicate: finalize(clause.predicate, caseSensitive: caseSensitive)
                )
            }
        }
        return query
    }

    private enum RawPredicate {
        case substring(String)
        case prefix(String)
        case suffix(String)
        case exact(String)
        case glob(String)
        case regex(String)
        case ext([String])
        case dir(Bool)
        case scope(String)
        case size(Comparison, UInt64)
        case mtime(UInt64, UInt64)
        case mtimeCmp(Comparison, UInt64)
        case never
    }

    private struct RawClause {
        let negated: Bool
        let predicate: RawPredicate
    }

    private struct AtomParse {
        var clauses: [RawClause] = []
        var caseSensitive: Bool?
        var sourceMask: UInt8?
    }

    private static let categories: [String: [String]] = [
        "audio": [
            "mp3", "m4a", "m4b", "aac", "flac", "wav", "aiff", "aif", "ogg", "opus",
            "wma", "alac", "mid", "midi",
        ],
        "video": [
            "mp4", "m4v", "mkv", "mov", "avi", "wmv", "flv", "webm", "mpg", "mpeg",
            "ts", "m2ts", "3gp", "ogv",
        ],
        "pic": [
            "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif",
            "raw", "cr2", "cr3", "nef", "arw", "dng", "svg", "psd", "icns", "ico",
        ],
        "doc": [
            "pdf", "doc", "docx", "rtf", "rtfd", "txt", "md", "markdown", "pages",
            "numbers", "key", "xls", "xlsx", "ppt", "pptx", "csv", "tsv", "json",
            "xml", "html", "htm", "epub", "mobi", "odt", "ods", "odp", "yaml", "yml",
            "log",
        ],
        "exe": [
            "exe", "msi", "app", "com", "bat", "cmd", "ps1", "sh", "bash", "zsh",
            "bin", "run", "deb", "rpm", "dmg", "pkg", "jar", "apk", "dll", "so",
            "dylib",
        ],
    ]

    private static let onValues: Set<String> = ["", "1", "yes", "true", "on"]

    private static func isKnownKey(_ key: String) -> Bool {
        ["ext", "is", "in", "path", "size", "dm", "regex", "case", "folder",
         "local", "share", "smb"].contains(key) || categories[key] != nil
    }

    private static func scanTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        let chars = Array(text)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char.isWhitespace {
                index += 1
                continue
            }
            if char == "|" {
                tokens.append("|")
                index += 1
                continue
            }
            var token = ""
            var quoted = false
            while index < chars.count {
                let current = chars[index]
                if current == "\"" {
                    quoted.toggle()
                    token.append(current)
                    index += 1
                } else if !quoted && (current.isWhitespace || current == "|") {
                    break
                } else {
                    token.append(current)
                    index += 1
                }
            }
            tokens.append(token)
        }
        return tokens
    }

    private static func parseAtom(_ atom: String) -> AtomParse {
        var result = AtomParse()
        var text = atom
        var negated = false
        if text.count > 1, text.hasPrefix("!") {
            negated = true
            text.removeFirst()
        }
        guard !text.isEmpty else { return result }

        if let colon = text.firstIndex(of: ":"), colon != text.startIndex {
            let keyPart = String(text[..<colon])
            let key = keyPart.lowercased()
            if keyPart.allSatisfy({ $0.isLetter }) && isKnownKey(key) {
                var value = String(text[text.index(after: colon)...])
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value.removeFirst()
                    value.removeLast()
                }
                let lowered = value.lowercased()
                switch key {
                case "case":
                    if ["on", "yes", "true", "1"].contains(lowered) {
                        result.caseSensitive = true
                    } else if ["off", "no", "false", "0"].contains(lowered) {
                        result.caseSensitive = false
                    } else if lowered.isEmpty {
                        result.caseSensitive = true
                    } else {
                        result.caseSensitive = true
                        result.clauses.append(contentsOf: plainClauses(value, negated: negated))
                    }
                case "ext":
                    let exts = value.split(separator: ";").map { part -> String in
                        var ext = part.trimmingCharacters(in: .whitespaces).lowercased()
                        while ext.hasPrefix(".") { ext.removeFirst() }
                        return ext
                    }.filter { !$0.isEmpty }
                    if !exts.isEmpty {
                        result.clauses.append(RawClause(negated: negated, predicate: .ext(exts)))
                    }
                case "is":
                    if ["dir", "dirs", "folder"].contains(lowered) {
                        result.clauses.append(RawClause(negated: negated, predicate: .dir(true)))
                    } else if ["file", "files"].contains(lowered) {
                        result.clauses.append(RawClause(negated: negated, predicate: .dir(false)))
                    }
                case "in", "path":
                    if let scope = normalizeScope(value) {
                        result.clauses.append(
                            RawClause(negated: negated, predicate: .scope(scope))
                        )
                    }
                case "size":
                    result.clauses.append(
                        RawClause(negated: negated, predicate: sizePredicate(value))
                    )
                case "dm":
                    result.clauses.append(
                        RawClause(negated: negated, predicate: mtimePredicate(value))
                    )
                case "regex":
                    if !value.isEmpty {
                        result.clauses.append(
                            RawClause(negated: negated, predicate: .regex(value))
                        )
                    }
                case "folder":
                    if onValues.contains(lowered) {
                        result.clauses.append(RawClause(negated: negated, predicate: .dir(true)))
                    }
                case "local", "share", "smb":
                    let positive = onValues.contains(lowered)
                    let negative = ["off", "no", "false", "0"].contains(lowered)
                    if positive || negative {
                        let exclude = negated != negative
                        let isLocal = key == "local"
                        let keepLocal = isLocal ? !exclude : exclude
                        result.sourceMask = keepLocal ? 2 : 1
                    }
                default:
                    if let exts = categories[key], onValues.contains(lowered) {
                        result.clauses.append(
                            RawClause(negated: negated, predicate: .ext(exts))
                        )
                    }
                }
                return result
            }
        }

        if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") {
            let inner = String(text.dropFirst().dropLast())
            result.clauses.append(RawClause(negated: negated, predicate: .exact(inner)))
            return result
        }

        if text.contains("/") || text.contains("\\") {
            let path = text.replacingOccurrences(of: "\\", with: "/")
            if path.hasSuffix("/") {
                if let scope = normalizeScope(path) {
                    result.clauses.append(RawClause(negated: negated, predicate: .scope(scope)))
                }
            } else {
                let split = path.split(separator: "/", omittingEmptySubsequences: false)
                let tail = split.last.map(String.init) ?? ""
                let head = split.dropLast().joined(separator: "/")
                if let scope = normalizeScope(head) {
                    result.clauses.append(RawClause(negated: negated, predicate: .scope(scope)))
                }
                if let plain = plainPredicate(tail) {
                    result.clauses.append(RawClause(negated: negated, predicate: plain))
                }
            }
            return result
        }

        if let plain = plainPredicate(text) {
            result.clauses.append(RawClause(negated: negated, predicate: plain))
        }
        return result
    }

    private static func plainClauses(_ text: String, negated: Bool) -> [RawClause] {
        var value = text
        var inverse = negated
        if value.count > 1, value.hasPrefix("!") {
            inverse.toggle()
            value.removeFirst()
        }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            return [
                RawClause(
                    negated: inverse, predicate: .exact(String(value.dropFirst().dropLast()))
                )
            ]
        }
        if let plain = plainPredicate(value) {
            return [RawClause(negated: inverse, predicate: plain)]
        }
        return []
    }

    private static func plainPredicate(_ text: String) -> RawPredicate? {
        guard !text.isEmpty else { return nil }
        if text.contains("*") || text.contains("?") {
            return .glob(text)
        }
        var value = text
        let prefix = value.hasPrefix("^") && value.count > 1
        if prefix { value.removeFirst() }
        let suffix = value.hasSuffix("$") && value.count > 1
        if suffix { value.removeLast() }
        guard !value.isEmpty else { return nil }
        if prefix && suffix { return .exact(value) }
        if prefix { return .prefix(value) }
        if suffix { return .suffix(value) }
        return .substring(value)
    }

    private static func finalize(_ raw: RawPredicate, caseSensitive: Bool) -> Predicate {
        func bytes(_ text: String) -> [UInt8] {
            Array((caseSensitive ? text : text.lowercased()).utf8)
        }
        switch raw {
        case .substring(let text): return .substring(bytes(text))
        case .prefix(let text): return .prefix(bytes(text))
        case .suffix(let text): return .suffix(bytes(text))
        case .exact(let text): return .exact(bytes(text))
        case .glob(let text): return .glob(bytes(text))
        case .regex(let pattern):
            guard let compiled = CompiledRegex(pattern: pattern, ignoreCase: !caseSensitive) else {
                return .never
            }
            return .regex(compiled)
        case .ext(let exts): return .ext(exts.map { Array($0.utf8) })
        case .dir(let want): return .dir(want)
        case .scope(let fragment): return .scope(Array(fragment.utf8))
        case .size(let op, let value): return .size(op, value)
        case .mtime(let lo, let hi): return .mtime(lo: lo, hi: hi)
        case .mtimeCmp(let op, let value): return .mtimeCmp(op, value)
        case .never: return .never
        }
    }

    private static func sizePredicate(_ text: String) -> RawPredicate {
        var value = text.trimmingCharacters(in: .whitespaces).lowercased()
        let op: Comparison
        if value.hasPrefix(">=") {
            op = .ge
            value.removeFirst(2)
        } else if value.hasPrefix("<=") {
            op = .le
            value.removeFirst(2)
        } else if value.hasPrefix(">") {
            op = .gt
            value.removeFirst()
        } else if value.hasPrefix("<") {
            op = .lt
            value.removeFirst()
        } else if value.hasPrefix("=") {
            op = .eq
            value.removeFirst()
        } else {
            op = .eq
        }
        var number = ""
        var unit = ""
        for char in value.trimmingCharacters(in: .whitespaces) {
            if unit.isEmpty && (char.isNumber || (char == "." && !number.isEmpty)) {
                number.append(char)
            } else {
                unit.append(char)
            }
        }
        let units: [String: Double] = [
            "": 1, "b": 1,
            "k": 1024, "kb": 1024,
            "m": 1_048_576, "mb": 1_048_576,
            "g": 1_073_741_824, "gb": 1_073_741_824,
            "t": 1_099_511_627_776, "tb": 1_099_511_627_776,
        ]
        guard let amount = Double(number), let multiplier = units[unit] else { return .never }
        return .size(op, UInt64(amount * multiplier))
    }

    private static func mtimePredicate(_ value: String) -> RawPredicate {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .current
        let now = Date()
        func ns(_ date: Date) -> UInt64 {
            UInt64(max(0, (date.timeIntervalSince1970 * 1_000_000_000).rounded()))
        }
        func day(_ offset: Int) -> Date {
            calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)) ?? now
        }
        let lowered = value.lowercased()
        switch lowered {
        case "today":
            return .mtime(ns(day(0)), ns(day(1)))
        case "yesterday":
            return .mtime(ns(day(-1)), ns(day(0)))
        case "thisweek", "lastweek":
            guard let interval = calendar.dateInterval(of: .weekOfYear, for: now) else {
                return .never
            }
            let shift = lowered == "thisweek" ? 0 : -7
            let start = calendar.date(byAdding: .day, value: shift, to: interval.start)
                ?? interval.start
            let end = calendar.date(byAdding: .day, value: 7, to: start) ?? start
            return .mtime(ns(start), ns(end))
        case "thismonth", "lastmonth":
            let anchor =
                lowered == "thismonth"
                ? now : (calendar.date(byAdding: .month, value: -1, to: now) ?? now)
            guard let interval = calendar.dateInterval(of: .month, for: anchor) else {
                return .never
            }
            return .mtime(ns(interval.start), ns(interval.end))
        case "thisyear":
            guard let interval = calendar.dateInterval(of: .year, for: now) else { return .never }
            return .mtime(ns(interval.start), ns(interval.end))
        default:
            break
        }
        for op in [">=", "<=", ">", "<"] where lowered.hasPrefix(op) {
            guard let date = parseDay(String(lowered.dropFirst(op.count)), calendar: calendar)
            else { return .never }
            let comparison: Comparison =
                op == ">=" ? .ge : op == "<=" ? .le : op == ">" ? .gt : .lt
            return .mtimeCmp(comparison, ns(date))
        }
        guard let date = parseDay(lowered, calendar: calendar) else { return .never }
        let next = calendar.date(byAdding: .day, value: 1, to: date) ?? date
        return .mtime(ns(date), ns(next))
    }

    private static func parseDay(_ text: String, calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-")
        guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
              let day = Int(parts[2]), (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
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
        let macRoot = displayRoot
        let serverRoot = serverRootPath
        let trimmedRoot = macRoot.hasSuffix("/") ? String(macRoot.dropLast()) : macRoot
        let trimmedServer = serverRoot.hasSuffix("/") ? String(serverRoot.dropLast()) : serverRoot
        let folder: String
        if relative.isEmpty {
            folder = trimmedRoot.isEmpty ? "/" : trimmedRoot
        } else {
            folder = trimmedRoot + "/" + relative
        }
        let path = relative.isEmpty ? trimmedRoot + "/" + name : folder + "/" + name
        let serverPath = relative.isEmpty
            ? trimmedServer + "/" + name : trimmedServer + "/" + relative + "/" + name
        let row = RowDescriptor(
            slot: slotID,
            name: name,
            folder: folder,
            isDir: slots[index].isDir,
            path: path,
            serverPath: serverPath,
            size: slots[index].size,
            mtimeNs: slots[index].mtimeNs,
            source: source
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
    private lazy var local = LocalIndex(cacheDirectory: cacheDirectory, queue: queue) {
        [weak self] in self?.localDidChange()
    }
    private var timer: DispatchSourceTimer?
    private var syncInFlight = false
    private var snapshotInFlight = false
    private var isVisible = false
    private var typingUntil = Date.distantPast
    private var scheduledInterval: TimeInterval = 0
    private(set) var lastSync = Date.distantPast
    private(set) var noteText = ""
    private let formatVersion = "2"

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
            self.local.applySettings()
            guard self.timer == nil else {
                self.syncNow()
                return
            }
            if !self.loadFromCache() { self.fetchSnapshot() }
            self.startTimer()
            if self.replica != nil { self.syncOnce() }
        }
    }

    func restartLocal() {
        queue.async { self.local.restart() }
    }

    private func localDidChange() {
        DispatchQueue.main.async { [weak self] in
            self?.onSync?()
            self?.onNote?()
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
            let started = CFAbsoluteTimeGetCurrent()
            let parsed = Replica.parse(text)
            let mask = parsed.sourceMask
            let cap = limit > 0 ? limit : 0
            var localHits: [UInt32] = []
            var shareHits: [UInt32] = []
            if mask & 2 != 0, self.local.ready, let localReplica = self.local.replica {
                localHits = localReplica.search(text, limit: cap).map { $0 | localSlotBit }
            }
            if mask & 1 != 0, let replica = self.replica {
                shareHits = replica.search(text, limit: cap)
            }
            var combined: [UInt32]
            if localHits.isEmpty {
                combined = shareHits
            } else if shareHits.isEmpty {
                combined = localHits
            } else {
                combined = localHits
                combined.append(contentsOf: shareHits)
                if cap > 0, combined.count > cap {
                    combined.removeLast(combined.count - cap)
                }
            }
            let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000
            DispatchQueue.main.async { completion(combined, elapsed) }
        }
    }

    func sort(
        _ hits: [UInt32], by key: Replica.SortKey, ascending: Bool,
        completion: @escaping ([UInt32]) -> Void
    ) {
        queue.async {
            let sorted = Replica.mergedSort(
                share: self.replica, local: self.local.replica, hits: hits, key: key,
                ascending: ascending
            )
            DispatchQueue.main.async { completion(sorted) }
        }
    }

    func describe(_ slot: UInt32) -> RowDescriptor? {
        onQueue { replica?.describe(slot) }
    }

    /// Resolves a tagged hit id (share slots have no tag, local slots carry
    /// `localSlotBit`).
    func describe(tagged id: UInt32) -> RowDescriptor? {
        onQueue {
            if id & localSlotBit != 0 {
                guard let localReplica = self.local.replica,
                      let row = localReplica.describe(id & ~localSlotBit) else { return nil }
                return RowDescriptor(
                    slot: id, name: row.name, folder: row.folder, isDir: row.isDir,
                    path: row.path, serverPath: row.serverPath, size: row.size,
                    mtimeNs: row.mtimeNs, source: row.source
                )
            }
            return self.replica?.describe(id)
        }
    }

    var syncNote: String {
        onQueue {
            let localNote = local.note
            func withLocal(_ base: String) -> String {
                localNote.isEmpty ? base : base + " · " + localNote
            }
            if !noteText.isEmpty { return withLocal(noteText) }
            guard let replica else { return withLocal("library loading…") }
            guard lastSync > Date(timeIntervalSince1970: 0) else {
                return withLocal("\(replica.count.formatted()) files · syncing…")
            }
            let age = Int(Date().timeIntervalSince(lastSync))
            return withLocal("\(replica.count.formatted()) files · synced \(max(age, 0))s ago")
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
