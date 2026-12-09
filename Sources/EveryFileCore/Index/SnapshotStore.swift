import Compression
import Foundation

/// Compact, LZ4-compressed binary snapshot store (`everyfile.efdb` v2) for ultra-fast warm reload.
/// Streams compressed blocks directly via Apple's native `Compression` `OutputFilter` / `InputFilter`
/// with zero large intermediate allocations.
public enum SnapshotStore {
    private static let magic: UInt64 = 0x4556_4649_4C45_3032 // "EVFILE02"
    private static let formatVersion: UInt32 = 2
    private static let chunkBytes = 4 * 1024 * 1024

    public enum SnapshotError: Error, Sendable {
        case invalidMagic
        case unsupportedVersion(UInt32)
        case truncatedFile
        case writeFailed
    }

    public static var defaultSnapshotURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("EveryFile", isDirectory: true)
            .appendingPathComponent("everyfile.efdb")
    }

    /// Resolves the newest readable `.efdb` snapshot across the sandboxed App container and standard Application Support.
    public static func resolveReadableSnapshotURL() -> URL {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let sandboxContainer = home
            .appendingPathComponent("Library/Containers/com.aungmyokyaw.everyfile/Data/Library/Application Support/EveryFile/everyfile.efdb")
        let candidates = [sandboxContainer, defaultSnapshotURL]
        let existing = candidates.filter { fm.fileExists(atPath: $0.path) }
        if let newest = existing.max(by: { a, b in
            let da = (try? fm.attributesOfItem(atPath: a.path)[.modificationDate] as? Date) ?? .distantPast
            let db = (try? fm.attributesOfItem(atPath: b.path)[.modificationDate] as? Date) ?? .distantPast
            return da < db
        }) {
            return newest
        }
        return defaultSnapshotURL
    }

    public static func save(arena: FileIndexArena, to url: URL = defaultSnapshotURL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tmpURL = url.appendingPathExtension("tmp")
        if fm.fileExists(atPath: tmpURL.path) {
            try? fm.removeItem(at: tmpURL)
        }
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw SnapshotError.writeFailed
        }

        let handle = try FileHandle(forWritingTo: tmpURL)
        var didCommit = false
        defer {
            try? handle.close()
            if !didCommit {
                try? fm.removeItem(at: tmpURL)
            }
        }

        // Uncompressed 12-byte magic + version header
        var fileHeader = Data()
        fileHeader.reserveCapacity(12)
        appendLE(&fileHeader, magic)
        appendLE(&fileHeader, formatVersion)
        try handle.write(contentsOf: fileHeader)

        // Stream LZ4-compressed payload directly to FileHandle
        var writeErr: Error?
        let filter = try OutputFilter(.compress, using: .lz4, bufferCapacity: 256 * 1024) { chunk in
            guard let chunk, !chunk.isEmpty, writeErr == nil else { return }
            do {
                try handle.write(contentsOf: chunk)
            } catch {
                writeErr = error
            }
        }

        var meta = Data()
        meta.reserveCapacity(4096)
        appendLE(&meta, UInt64(arena.count))

        let volumesJSON = try JSONEncoder().encode(arena.volumes)
        appendLE(&meta, UInt32(volumesJSON.count))
        meta.append(volumesJSON)

        let extJSON = try JSONEncoder().encode(arena.extensionTable)
        appendLE(&meta, UInt32(extJSON.count))
        meta.append(extJSON)

        // Sparse large-file overflow table (files >= 4 GiB)
        appendLE(&meta, UInt32(arena.largeSizes.count))
        for (entryId, fullSize) in arena.largeSizes {
            appendLE(&meta, entryId)
            appendLE(&meta, fullSize)
        }

        appendLE(&meta, UInt64(arena.nameBytes.count))
        try filter.write(meta)
        if let err = writeErr { throw err }

        try writeArrayCompressed(filter, arena.nameBytes) { writeErr }
        try writeArrayCompressed(filter, arena.nameOffsets) { writeErr }
        try writeArrayCompressed(filter, arena.parentIds) { writeErr }
        try writeArrayCompressed(filter, arena.sizesCompact) { writeErr }
        try writeArrayCompressed(filter, arena.datesModified) { writeErr }
        try writeArrayCompressed(filter, arena.datesCreated) { writeErr }
        try writeArrayCompressed(filter, arena.extensionIds) { writeErr }
        try writeArrayCompressed(filter, arena.flags) { writeErr }
        try writeArrayCompressed(filter, arena.volumeIds) { writeErr }

        try filter.finalize()
        if let err = writeErr { throw err }

        try handle.synchronize()
        try handle.close()

        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: url)
        }
        didCommit = true
    }

    public static func load(from url: URL = defaultSnapshotURL) throws -> FileIndexArena {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        guard let headerData = try handle.read(upToCount: 12), headerData.count == 12 else {
            throw SnapshotError.truncatedFile
        }
        let (fileMagic, version): (UInt64, UInt32) = headerData.withUnsafeBytes { raw in
            let m = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
            let v = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            return (m, v)
        }
        guard fileMagic == magic else { throw SnapshotError.invalidMagic }
        guard version == formatVersion else { throw SnapshotError.unsupportedVersion(version) }

        let inputFilter = try InputFilter<Data>(.decompress, using: .lz4, bufferCapacity: 256 * 1024) { length in
            try handle.read(upToCount: length)
        }
        var stream = DecompressedReader(filter: inputFilter)

        let count = Int(try stream.readLE() as UInt64)

        let volLen = Int(try stream.readLE() as UInt32)
        let volData = try stream.readData(length: volLen)
        let volumes = try JSONDecoder().decode([VolumeInfo].self, from: volData)

        let extLen = Int(try stream.readLE() as UInt32)
        let extData = try stream.readData(length: extLen)
        let extTable = try JSONDecoder().decode([String].self, from: extData)

        let largeCount = Int(try stream.readLE() as UInt32)
        var largeSizes: [UInt32: UInt64] = [:]
        largeSizes.reserveCapacity(largeCount)
        for _ in 0..<largeCount {
            let entryId: UInt32 = try stream.readLE()
            let fullSize: UInt64 = try stream.readLE()
            largeSizes[entryId] = fullSize
        }

        let nameLen = Int(try stream.readLE() as UInt64)

        let arena = FileIndexArena(estimatedCapacity: 0)
        arena.volumes = volumes
        arena.extensionTable = extTable
        arena.rebuildExtensionLookup()
        arena.largeSizes = largeSizes

        let extraEntries = 4_096
        arena.nameBytes = try stream.readArray(count: nameLen, extraCapacity: 128 * 1024)
        arena.nameOffsets = try stream.readArray(count: count + 1, extraCapacity: extraEntries)
        arena.parentIds = try stream.readArray(count: count, extraCapacity: extraEntries)
        arena.sizesCompact = try stream.readArray(count: count, extraCapacity: extraEntries)
        arena.datesModified = try stream.readArray(count: count, extraCapacity: extraEntries)
        arena.datesCreated = try stream.readArray(count: count, extraCapacity: extraEntries)
        arena.extensionIds = try stream.readArray(count: count, extraCapacity: extraEntries)
        arena.flags = try stream.readArray(count: count, extraCapacity: extraEntries)
        arena.volumeIds = try stream.readArray(count: count, extraCapacity: extraEntries)

        return arena
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func writeArrayCompressed<T>(
        _ filter: OutputFilter,
        _ array: [T],
        checkError: () -> Error?
    ) throws {
        guard !array.isEmpty else { return }
        try array.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let len = min(chunkBytes, raw.count - offset)
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: offset), count: len)
                try filter.write(slice)
                if let err = checkError() { throw err }
                offset += len
            }
        }
    }

    private struct DecompressedReader {
        let filter: InputFilter<Data>
        private var buffer = Data()
        private var cursor = 0

        init(filter: InputFilter<Data>) {
            self.filter = filter
        }

        private mutating func refill(minBytes: Int) throws {
            while buffer.count - cursor < minBytes {
                if cursor > 0 {
                    if cursor == buffer.count {
                        buffer.removeAll(keepingCapacity: true)
                    } else {
                        buffer.removeSubrange(0..<cursor)
                    }
                    cursor = 0
                }
                guard let next = try filter.readData(ofLength: 256 * 1024), !next.isEmpty else {
                    throw SnapshotError.truncatedFile
                }
                buffer.append(next)
            }
        }

        mutating func readLE<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size
            try refill(minBytes: size)
            let val = buffer.withUnsafeBytes { raw in
                raw.loadUnaligned(fromByteOffset: cursor, as: T.self)
            }
            cursor += size
            return T(littleEndian: val)
        }

        mutating func readData(length: Int) throws -> Data {
            guard length >= 0 else { throw SnapshotError.truncatedFile }
            if length == 0 { return Data() }
            try refill(minBytes: length)
            let out = buffer.subdata(in: cursor..<(cursor + length))
            cursor += length
            return out
        }

        mutating func readArray<T>(count: Int, extraCapacity: Int = 0) throws -> [T] {
            guard count >= 0 else { throw SnapshotError.truncatedFile }
            if count == 0 { return [] }
            let totalBytes = count * MemoryLayout<T>.stride
            return try [T](unsafeUninitializedCapacity: count + extraCapacity) { dst, initializedCount in
                let dstRaw = UnsafeMutableRawPointer(dst.baseAddress!)
                var written = 0

                // Drain buffered bytes first
                let avail = buffer.count - cursor
                if avail > 0 {
                    let take = min(avail, totalBytes)
                    buffer.withUnsafeBytes { raw in
                        _ = memcpy(dstRaw, raw.baseAddress!.advanced(by: cursor), take)
                    }
                    cursor += take
                    written += take
                    if cursor == buffer.count {
                        buffer.removeAll(keepingCapacity: true)
                        cursor = 0
                    }
                }

                // Stream remaining chunks straight into destination array buffer
                while written < totalBytes {
                    let remaining = totalBytes - written
                    let req = min(chunkBytes, remaining)
                    guard let chunk = try filter.readData(ofLength: req), !chunk.isEmpty else {
                        throw SnapshotError.truncatedFile
                    }
                    let take = min(chunk.count, remaining)
                    chunk.withUnsafeBytes { raw in
                        _ = memcpy(dstRaw.advanced(by: written), raw.baseAddress!, take)
                    }
                    written += take
                    if chunk.count > take {
                        buffer = chunk.subdata(in: take..<chunk.count)
                        cursor = 0
                    }
                }
                initializedCount = count
            }
        }
    }
}
