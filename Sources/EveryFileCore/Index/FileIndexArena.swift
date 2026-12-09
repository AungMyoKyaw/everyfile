import Foundation

/// Data-Oriented Structure-of-Arrays (SoA) file catalog arena.
/// Holds 1,000,000+ file entries in < 120 MB RAM with zero Foundation.URL or per-entry Swift String allocations.
public final class FileIndexArena: @unchecked Sendable {
    // Contiguous UTF-8 storage for original names and pre-lowercased search names
    public internal(set) var nameBytes: [UInt8] = []
    public internal(set) var foldedBytes: [UInt8] = []

    // Parallel SoA metadata columns indexed by EntryID (0 ..< count)
    public internal(set) var nameOffsets: [UInt32] = []
    public internal(set) var nameLengths: [UInt16] = []
    public internal(set) var parentIds: [Int32] = []
    public internal(set) var sizes: [UInt64] = []
    public internal(set) var datesModified: [Int64] = []
    public internal(set) var datesCreated: [Int64] = []
    public internal(set) var extensionIds: [UInt16] = []
    public internal(set) var flags: [UInt16] = []
    public internal(set) var volumeIds: [UInt8] = []

    // Interned lowercase extension table (index 0 = "")
    public internal(set) var extensionTable: [String] = [""]
    private var extensionLookup: [String: UInt16] = ["": 0]

    // Volume registry
    public internal(set) var volumes: [VolumeInfo] = []

    public var count: Int { nameOffsets.count }

    public init(estimatedCapacity: Int = 65_536) {
        reserveCapacity(estimatedCapacity)
    }

    public func reserveCapacity(_ capacity: Int) {
        nameBytes.reserveCapacity(capacity * 24)
        foldedBytes.reserveCapacity(capacity * 24)
        nameOffsets.reserveCapacity(capacity)
        nameLengths.reserveCapacity(capacity)
        parentIds.reserveCapacity(capacity)
        sizes.reserveCapacity(capacity)
        datesModified.reserveCapacity(capacity)
        datesCreated.reserveCapacity(capacity)
        extensionIds.reserveCapacity(capacity)
        flags.reserveCapacity(capacity)
        volumeIds.reserveCapacity(capacity)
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
        let id = UInt32(nameOffsets.count)
        let offset = UInt32(nameBytes.count)
        let length = UInt16(min(nameUTF8.count, Int(UInt16.max)))

        nameBytes.append(contentsOf: nameUTF8.prefix(Int(length)))
        // Fold ASCII uppercase to lowercase in parallel arena for fast case-insensitive scans
        let startFold = foldedBytes.count
        foldedBytes.append(contentsOf: nameUTF8.prefix(Int(length)))
        for idx in startFold..<(startFold + Int(length)) {
            let b = foldedBytes[idx]
            if b >= 65 && b <= 90 {
                foldedBytes[idx] = b &+ 32
            }
        }

        let extId: UInt16
        if entryFlags.contains(.isDirectory) {
            extId = 0
        } else {
            extId = extractAndInternExtension(from: nameUTF8, length: Int(length))
        }

        nameOffsets.append(offset)
        nameLengths.append(length)
        parentIds.append(parentId)
        sizes.append(size)
        datesModified.append(dateModified)
        datesCreated.append(dateCreated)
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
        // Find last '.' after index 0 (so ".bashrc" has no extension)
        var dotIdx = -1
        for i in stride(from: length - 1, through: 1, by: -1) {
            if buf[i] == 46 { // '.'
                dotIdx = i
                break
            }
        }
        guard dotIdx > 0, dotIdx + 1 < length else { return 0 }
        let extSlice = buf[(dotIdx + 1)..<length]
        if let str = String(bytes: extSlice, encoding: .utf8) {
            return internExtension(str)
        }
        return 0
    }

    public func name(of entryId: UInt32) -> String {
        let i = Int(entryId)
        let off = Int(nameOffsets[i])
        let len = Int(nameLengths[i])
        guard len > 0 else { return "" }
        return String(decoding: nameBytes[off..<(off + len)], as: UTF8.self)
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
            let len = Int(nameLengths[idx])
            components.append(off..<(off + len))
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
            size: sizes[i],
            dateModified: datesModified[i],
            dateCreated: datesCreated[i],
            fileExtension: extensionString(for: extensionIds[i]),
            flags: EntryFlags(rawValue: flags[i]),
            volumeId: volumeIds[i]
        )
    }

    /// Approximate in-memory footprint in bytes of all SoA buffers.
    public var estimatedMemoryBytes: Int {
        let n = count
        return nameBytes.count
            + foldedBytes.count
            + n * (4 + 2 + 4 + 8 + 8 + 8 + 2 + 2 + 1)
    }

    /// Rebuilds the internal extension lookup dictionary after binary snapshot deserialization.
    public func rebuildExtensionLookup() {
        extensionLookup.removeAll(keepingCapacity: true)
        for (idx, ext) in extensionTable.enumerated() {
            extensionLookup[ext] = UInt16(idx)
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
        let lowerPatterns = patterns.map { $0.lowercased() }.filter { !$0.isEmpty }
        let omittedBit = EntryFlags.isOmitted.rawValue
        guard !lowerPatterns.isEmpty else {
            for i in 0..<flags.count {
                flags[i] &= ~omittedBit
            }
            return
        }
        // First mark direct matches, then propagate down parent chains
        var omittedDir = Array(repeating: false, count: count)
        for i in 0..<count {
            if (flags[i] & EntryFlags.isDeleted.rawValue) != 0 { continue }
            let off = Int(nameOffsets[i])
            let len = Int(nameLengths[i])
            let nameLower = String(decoding: foldedBytes[off..<(off + len)], as: UTF8.self)
            var isHit = false
            for pat in lowerPatterns {
                if nameLower == pat {
                    isHit = true
                    break
                }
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
