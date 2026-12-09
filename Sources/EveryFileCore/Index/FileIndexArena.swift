import Foundation

/// Ultra-compact Data-Oriented Structure-of-Arrays (SoA) file catalog arena.
/// Holds 1,000,000+ file entries in ~42 MB RAM with zero Foundation.URL or per-entry String allocations:
/// - Single UTF-8 name buffer (no duplicate folded copy; ASCII folding happens branchlessly in registers)
/// - Sentinel-terminated `nameOffsets` (count + 1) eliminates `nameLengths` column
/// - Compact `UInt32` Unix timestamps (valid through year 2106)
/// - Compact `UInt32` sizes + sparse overflow table for files >= 4 GiB
/// - Compact `UInt8` flags
public final class FileIndexArena: @unchecked Sendable {
    // Contiguous UTF-8 storage for original names (ASCII case folding done on the fly)
    public internal(set) var nameBytes: [UInt8] = []

    // Sentinel-terminated offsets: count + 1 entries; length(i) = nameOffsets[i + 1] - nameOffsets[i]
    public internal(set) var nameOffsets: [UInt32] = [0]
    public internal(set) var parentIds: [Int32] = []
    public internal(set) var sizesCompact: [UInt32] = []
    public internal(set) var largeSizes: [UInt32: UInt64] = [:]
    public internal(set) var datesModified: [UInt32] = []
    public internal(set) var datesCreated: [UInt32] = []
    public internal(set) var extensionIds: [UInt16] = []
    public internal(set) var flags: [UInt8] = []
    public internal(set) var volumeIds: [UInt8] = []

    // Interned lowercase extension table (index 0 = "")
    public internal(set) var extensionTable: [String] = [""]
    private var extensionLookup: [String: UInt16] = ["": 0]
    // Zero-allocation packed ASCII fast-path lookup for extensions <= 8 bytes (99.9% of all files)
    private var fastExtLookup: [UInt64: UInt16] = [:]

    // Volume registry
    public internal(set) var volumes: [VolumeInfo] = []

    public var count: Int { parentIds.count }

    public init(estimatedCapacity: Int = 65_536) {
        reserveCapacity(estimatedCapacity)
    }

    public func reserveCapacity(_ capacity: Int) {
        guard capacity > 0 else { return }
        nameBytes.reserveCapacity(capacity * 22)
        nameOffsets.reserveCapacity(capacity + 1)
        parentIds.reserveCapacity(capacity)
        sizesCompact.reserveCapacity(capacity)
        datesModified.reserveCapacity(capacity)
        datesCreated.reserveCapacity(capacity)
        extensionIds.reserveCapacity(capacity)
        flags.reserveCapacity(capacity)
        volumeIds.reserveCapacity(capacity)
    }

    /// Releases geometric Array growth slack after a full volume scan finishes,
    /// leaving small headroom for live FSEvents appends without triggering 2x doubling.
    public func trimToFit() {
        let extraEntries = 4_096
        let extraBytes = 128 * 1024
        nameBytes = Self.exactCopy(nameBytes, extraCapacity: extraBytes)
        nameOffsets = Self.exactCopy(nameOffsets, extraCapacity: extraEntries)
        parentIds = Self.exactCopy(parentIds, extraCapacity: extraEntries)
        sizesCompact = Self.exactCopy(sizesCompact, extraCapacity: extraEntries)
        datesModified = Self.exactCopy(datesModified, extraCapacity: extraEntries)
        datesCreated = Self.exactCopy(datesCreated, extraCapacity: extraEntries)
        extensionIds = Self.exactCopy(extensionIds, extraCapacity: extraEntries)
        flags = Self.exactCopy(flags, extraCapacity: extraEntries)
        volumeIds = Self.exactCopy(volumeIds, extraCapacity: extraEntries)
    }

    private static func exactCopy<T>(_ source: [T], extraCapacity: Int) -> [T] {
        var copy: [T] = []
        copy.reserveCapacity(source.count + extraCapacity)
        copy.append(contentsOf: source)
        return copy
    }

    @inline(__always)
    public func nameLength(at index: Int) -> Int {
        Int(nameOffsets[index + 1] &- nameOffsets[index])
    }

    @inline(__always)
    public func size(of index: Int) -> UInt64 {
        let compact = sizesCompact[index]
        if compact == UInt32.max {
            return largeSizes[UInt32(index)] ?? UInt64(UInt32.max)
        }
        return UInt64(compact)
    }

    @inline(__always)
    private static func clampTimestamp(_ ts: Int64) -> UInt32 {
        if ts <= 0 { return 0 }
        if ts >= Int64(UInt32.max) { return UInt32.max }
        return UInt32(ts)
    }

    @discardableResult
    public func registerVolume(_ volume: VolumeInfo) -> UInt8 {
        if let idx = volumes.firstIndex(where: { $0.uuid == volume.uuid }) {
            volumes[idx] = volume
            return volumes[idx].id
        }
        let nextId = UInt8(volumes.count)
        var v = volume
        v.id = nextId
        volumes.append(v)
        return nextId
    }

    public func internExtension(_ rawExt: String) -> UInt16 {
        guard !rawExt.isEmpty else { return 0 }
        let lower = rawExt.lowercased()
        if let existing = extensionLookup[lower] {
            return existing
        }
        guard extensionTable.count < Int(UInt16.max) else { return 0 }
        let id = UInt16(extensionTable.count)
        extensionTable.append(lower)
        extensionLookup[lower] = id
        return id
    }

    public func extensionId(for lowercasedExt: String) -> UInt16? {
        extensionLookup[lowercasedExt]
    }

    public func extensionString(for id: UInt16) -> String {
        let idx = Int(id)
        return idx < extensionTable.count ? extensionTable[idx] : ""
    }

    @discardableResult
    public func appendEntry(
        nameUTF8: UnsafeBufferPointer<UInt8>,
        parentId: Int32,
        size: UInt64,
        dateModified: Int64,
        dateCreated: Int64,
        flags entryFlags: EntryFlags,
        volumeId: UInt8
    ) -> UInt32 {
        let id = UInt32(parentIds.count)
        let length = min(nameUTF8.count, Int(UInt16.max))

        nameBytes.append(contentsOf: nameUTF8.prefix(length))
        nameOffsets.append(UInt32(nameBytes.count))

        let extId: UInt16
        if entryFlags.contains(.isDirectory) {
            extId = 0
        } else {
            extId = extractAndInternExtension(from: nameUTF8, length: length)
        }

        parentIds.append(parentId)
        if size >= UInt64(UInt32.max) {
            sizesCompact.append(UInt32.max)
            largeSizes[id] = size
        } else {
            sizesCompact.append(UInt32(size))
        }
        datesModified.append(Self.clampTimestamp(dateModified))
        datesCreated.append(Self.clampTimestamp(dateCreated))
        extensionIds.append(extId)
        flags.append(entryFlags.rawValue)
        volumeIds.append(volumeId)

        return id
    }

    @discardableResult
    public func appendEntry(
        name: String,
        parentId: Int32,
        size: UInt64 = 0,
        dateModified: Int64 = 0,
        dateCreated: Int64 = 0,
        flags: EntryFlags = [],
        volumeId: UInt8 = 0
    ) -> UInt32 {
        var copy = name
        return copy.withUTF8 { buf in
            appendEntry(
                nameUTF8: buf,
                parentId: parentId,
                size: size,
                dateModified: dateModified,
                dateCreated: dateCreated,
                flags: flags,
                volumeId: volumeId
            )
        }
    }

    private func extractAndInternExtension(from buf: UnsafeBufferPointer<UInt8>, length: Int) -> UInt16 {
        guard length > 1 else { return 0 }
        var dotIdx = -1
        var i = length &- 1
        while i >= 1 {
            if buf[i] == 46 { // '.'
                dotIdx = i
                break
            }
            i &-= 1
        }
        guard dotIdx > 0 else { return 0 }
        let extStart = dotIdx &+ 1
        let extLen = length &- extStart
        guard extLen > 0 else { return 0 }

        // Fast path: pack <= 8 ASCII bytes into UInt64 with zero String allocations
        if extLen <= 8 {
            var key: UInt64 = UInt64(extLen) << 56
            var isASCII = true
            var k = 0
            while k < extLen {
                var b = buf[extStart &+ k]
                if b >= 128 { isASCII = false; break }
                if b >= 65 && b <= 90 { b |= 32 }
                key |= UInt64(b) << UInt64(k &* 8)
                k &+= 1
            }
            if isASCII {
                if let cached = fastExtLookup[key] {
                    return cached
                }
                let extSlice = buf[extStart..<length]
                let id = internExtension(String(decoding: extSlice, as: UTF8.self))
                fastExtLookup[key] = id
                return id
            }
        }

        let extSlice = buf[extStart..<length]
        if let str = String(bytes: extSlice, encoding: .utf8) {
            return internExtension(str)
        }
        return 0
    }

    public func name(of entryId: UInt32) -> String {
        let i = Int(entryId)
        let off = Int(nameOffsets[i])
        let end = Int(nameOffsets[i + 1])
        guard end > off else { return "" }
        return String(decoding: nameBytes[off..<end], as: UTF8.self)
    }

    public func parentPath(of entryId: UInt32) -> String {
        let parent = parentIds[Int(entryId)]
        if parent < 0 {
            return ""
        }
        return fullPath(of: UInt32(parent))
    }

    public func fullPath(of entryId: UInt32) -> String {
        var components: [Range<Int>] = []
        components.reserveCapacity(8)
        var current = Int32(entryId)
        var guardDepth = 0
        while current >= 0 && guardDepth < 128 {
            let idx = Int(current)
            let off = Int(nameOffsets[idx])
            let end = Int(nameOffsets[idx + 1])
            components.append(off..<end)
            current = parentIds[idx]
            guardDepth += 1
        }
        guard !components.isEmpty else { return "/" }
        var totalBytes = 0
        for r in components { totalBytes += r.count + 1 }
        var out: [UInt8] = []
        out.reserveCapacity(totalBytes)
        for idx in stride(from: components.count - 1, through: 0, by: -1) {
            let r = components[idx]
            if r.count == 1 && nameBytes[r.lowerBound] == 47 { // "/" root
                if out.isEmpty { out.append(47) }
                continue
            }
            if out.isEmpty {
                if r.count > 0 && nameBytes[r.lowerBound] != 47 {
                    out.append(47)
                }
            } else if out.last != 47 {
                out.append(47)
            }
            out.append(contentsOf: nameBytes[r])
        }
        return out.isEmpty ? "/" : String(decoding: out, as: UTF8.self)
    }

    public func pathDepth(of entryId: UInt32) -> Int {
        var depth = 0
        var current = parentIds[Int(entryId)]
        while current >= 0 && depth < 128 {
            depth += 1
            current = parentIds[Int(current)]
        }
        return depth
    }

    public func resolve(_ entryId: UInt32) -> ResolvedEntry {
        let i = Int(entryId)
        let n = name(of: entryId)
        let pPath = parentPath(of: entryId)
        let fPath: String
        if pPath.isEmpty {
            fPath = n
        } else if pPath == "/" {
            fPath = "/" + n
        } else {
            fPath = pPath + "/" + n
        }
        return ResolvedEntry(
            entryId: entryId,
            name: n,
            parentPath: pPath,
            fullPath: fPath,
            size: size(of: i),
            dateModified: Int64(datesModified[i]),
            dateCreated: Int64(datesCreated[i]),
            fileExtension: extensionString(for: extensionIds[i]),
            flags: EntryFlags(rawValue: flags[i]),
            volumeId: volumeIds[i]
        )
    }

    /// Approximate in-memory footprint in bytes of all compact SoA buffers (~42 B/entry).
    public var estimatedMemoryBytes: Int {
        let n = count
        return nameBytes.count
            + (n + 1) * 4
            + n * (4 + 4 + 4 + 4 + 2 + 1 + 1)
            + largeSizes.count * 24
    }

    /// Rebuilds the internal extension lookup dictionary after binary snapshot deserialization.
    public func rebuildExtensionLookup() {
        extensionLookup.removeAll(keepingCapacity: true)
        fastExtLookup.removeAll(keepingCapacity: true)
        for (idx, ext) in extensionTable.enumerated() {
            let id = UInt16(idx)
            extensionLookup[ext] = id
            let bytes = Array(ext.utf8)
            if !bytes.isEmpty && bytes.count <= 8 && bytes.allSatisfy({ $0 < 128 }) {
                var key: UInt64 = UInt64(bytes.count) << 56
                for (k, b) in bytes.enumerated() {
                    key |= UInt64(b) << UInt64(k &* 8)
                }
                fastExtLookup[key] = id
            }
        }
    }

    /// Marks an entry deleted in-place (O(1)) without invalidating existing EntryIDs.
    public func markDeleted(_ entryId: UInt32) {
        let i = Int(entryId)
        guard i < flags.count else { return }
        flags[i] |= EntryFlags.isDeleted.rawValue
    }

    /// Updates omission flags across all entries matching omitted directory/name patterns.
    public func applyOmissionPatterns(_ patterns: [String]) {
        let lowerPatterns = patterns.map { Array($0.lowercased().utf8) }.filter { !$0.isEmpty }
        let omittedBit = EntryFlags.isOmitted.rawValue
        guard !lowerPatterns.isEmpty else {
            for i in 0..<flags.count {
                flags[i] &= ~omittedBit
            }
            return
        }
        var omittedDir = Array(repeating: false, count: count)
        nameBytes.withUnsafeBufferPointer { nb in
            for i in 0..<count {
                if (flags[i] & EntryFlags.isDeleted.rawValue) != 0 { continue }
                let off = Int(nameOffsets[i])
                let len = Int(nameOffsets[i + 1] &- nameOffsets[i])
                var isHit = false
                for pat in lowerPatterns where pat.count == len {
                    var eq = true
                    for k in 0..<len {
                        var b = nb[off + k]
                        if b >= 65 && b <= 90 { b |= 32 }
                        if b != pat[k] { eq = false; break }
                    }
                    if eq { isHit = true; break }
                }
                if !isHit {
                    let p = parentIds[i]
                    if p >= 0 && Int(p) < count && omittedDir[Int(p)] {
                        isHit = true
                    }
                }
                if isHit {
                    flags[i] |= omittedBit
                    if (flags[i] & EntryFlags.isDirectory.rawValue) != 0 {
                        omittedDir[i] = true
                    }
                } else {
                    flags[i] &= ~omittedBit
                }
            }
        }
    }
}
