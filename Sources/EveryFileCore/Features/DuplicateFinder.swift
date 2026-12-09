import CryptoKit
import Foundation

public enum DuplicateMode: String, Sendable, Codable, Hashable {
    case name
    case size
    case sha256
}

public struct DuplicateGroup: Sendable, Codable, Equatable {
    public let key: String
    public let fileSize: UInt64
    public let entries: [ResolvedEntry]

    public var wastedBytes: UInt64 {
        guard entries.count > 1 else { return 0 }
        return fileSize * UInt64(entries.count - 1)
    }

    public init(key: String, fileSize: UInt64, entries: [ResolvedEntry]) {
        self.key = key
        self.fileSize = fileSize
        self.entries = entries
    }
}

/// Fast multi-phase duplicate detector (v1.1):
/// - `.name`: groups by lowercased filename (zero disk I/O)
/// - `.size`: groups non-empty regular files by exact byte size (zero disk I/O)
/// - `.sha256`: size bucketing -> 4KB head+tail quick hash -> full streaming `CryptoKit.SHA256`
///   (strictly skips `SF_DATALESS` cloud files to avoid iCloud hydration).
public struct DuplicateFinder: Sendable {
    public init() {}

    /// Returns set of EntryIDs that belong to at least one duplicate group.
    public func duplicateEntryIDs(
        in arena: FileIndexArena,
        candidates: [UInt32]? = nil,
        mode: DuplicateMode = .size
    ) -> Set<UInt32> {
        let groups = findGroups(in: arena, candidates: candidates, mode: mode)
        var out = Set<UInt32>()
        for g in groups {
            for e in g.entries {
                out.insert(e.entryId)
            }
        }
        return out
    }

    /// Finds duplicate groups sorted by wasted bytes descending.
    public func findGroups(
        in arena: FileIndexArena,
        candidates: [UInt32]? = nil,
        mode: DuplicateMode = .sha256,
        minFileSize: UInt64 = 1
    ) -> [DuplicateGroup] {
        let ids: [UInt32]
        if let candidates {
            ids = candidates
        } else {
            ids = (0..<arena.count).map { UInt32($0) }
        }

        let deletedBit = EntryFlags.isDeleted.rawValue
        let dirBit = EntryFlags.isDirectory.rawValue
        let datalessBit = EntryFlags.isDatalessCloud.rawValue

        switch mode {
        case .name:
            var byName: [String: [UInt32]] = [:]
            for id in ids {
                let idx = Int(id)
                let f = arena.flags[idx]
                if (f & deletedBit) != 0 { continue }
                let key = arena.name(of: id).lowercased()
                byName[key, default: []].append(id)
            }
            return byName.compactMap { key, list -> DuplicateGroup? in
                guard list.count > 1 else { return nil }
                let resolved = list.map { arena.resolve($0) }
                return DuplicateGroup(key: key, fileSize: resolved.first?.size ?? 0, entries: resolved)
            }.sorted { $0.entries.count > $1.entries.count }

        case .size:
            var bySize: [UInt64: [UInt32]] = [:]
            for id in ids {
                let idx = Int(id)
                let f = arena.flags[idx]
                if (f & (deletedBit | dirBit)) != 0 { continue }
                let sz = arena.size(of: idx)
                guard sz >= minFileSize else { continue }
                bySize[sz, default: []].append(id)
            }
            return bySize.compactMap { sz, list -> DuplicateGroup? in
                guard list.count > 1 else { return nil }
                let resolved = list.map { arena.resolve($0) }
                return DuplicateGroup(key: "\(sz)", fileSize: sz, entries: resolved)
            }.sorted { $0.wastedBytes > $1.wastedBytes }

        case .sha256:
            // Phase 1: bucket by exact byte size
            var bySize: [UInt64: [UInt32]] = [:]
            for id in ids {
                let idx = Int(id)
                let f = arena.flags[idx]
                if (f & (deletedBit | dirBit | datalessBit)) != 0 { continue }
                let sz = arena.size(of: idx)
                guard sz >= minFileSize else { continue }
                bySize[sz, default: []].append(id)
            }

            var groups: [DuplicateGroup] = []
            for (sz, sameSizeIDs) in bySize where sameSizeIDs.count > 1 {
                // Phase 2: 4KB head+tail quick fingerprint
                var byQuick: [String: [(UInt32, String)]] = [:]
                for id in sameSizeIDs {
                    let path = arena.fullPath(of: id)
                    if let qHash = quickHash(path: path, size: sz) {
                        byQuick[qHash, default: []].append((id, path))
                    }
                }
                // Phase 3: full streaming SHA256 only for quick-hash collisions
                for (_, quickMatches) in byQuick where quickMatches.count > 1 {
                    var byFull: [String: [UInt32]] = [:]
                    for (id, path) in quickMatches {
                        if let full = fullSHA256(path: path) {
                            byFull[full, default: []].append(id)
                        }
                    }
                    for (digest, matchedIDs) in byFull where matchedIDs.count > 1 {
                        let resolved = matchedIDs.map { arena.resolve($0) }
                        groups.append(DuplicateGroup(key: digest, fileSize: sz, entries: resolved))
                    }
                }
            }
            return groups.sorted { $0.wastedBytes > $1.wastedBytes }
        }
    }

    private func quickHash(path: String, size: UInt64) -> String? {
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_flags & 0x4000_0000) == 0 else { return nil }

        let sampleSize = 4096
        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: sampleSize)

        let headRead = buf.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return read(fd, base, sampleSize)
        }
        guard headRead > 0 else { return nil }
        hasher.update(data: buf[0..<headRead])

        if size > UInt64(sampleSize * 2) {
            let tailOffset = off_t(size) - off_t(sampleSize)
            if lseek(fd, tailOffset, SEEK_SET) == tailOffset {
                let tailRead = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return read(fd, base, sampleSize)
                }
                if tailRead > 0 {
                    hasher.update(data: buf[0..<tailRead])
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func fullSHA256(path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_flags & 0x4000_0000) == 0 else { return nil }

        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if n < 0 { return nil }
            if n == 0 { break }
            hasher.update(data: buf[0..<n])
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
