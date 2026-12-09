import Foundation

/// Compact, versioned binary snapshot store (`everyfile.efdb`) for < 300ms warm reload of 1M+ entries.
/// Streams directly to disk via `FileHandle` on save and reads zero-copy slices from mmap'd `Data` on load.
public enum SnapshotStore {
    private static let magic: UInt64 = 0x4556_4649_4C45_3031 // "EVFILE01"
    private static let formatVersion: UInt32 = 1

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

        // Header + small metadata buffer
        var header = Data()
        header.reserveCapacity(4096)
        appendLE(&header, magic)
        appendLE(&header, formatVersion)
        appendLE(&header, UInt64(arena.count))

        let volumesJSON = try JSONEncoder().encode(arena.volumes)
        appendLE(&header, UInt32(volumesJSON.count))
        header.append(volumesJSON)

        let extJSON = try JSONEncoder().encode(arena.extensionTable)
        appendLE(&header, UInt32(extJSON.count))
        header.append(extJSON)

        appendLE(&header, UInt64(arena.nameBytes.count))
        try handle.write(contentsOf: header)

        // Stream raw arenas and SoA arrays in chunks with zero large-buffer duplication
        try writeArrayChunked(handle, arena.nameBytes)
        try writeLE(handle, UInt64(arena.foldedBytes.count))
        try writeArrayChunked(handle, arena.foldedBytes)

        try writeArrayChunked(handle, arena.nameOffsets)
        try writeArrayChunked(handle, arena.nameLengths)
        try writeArrayChunked(handle, arena.parentIds)
        try writeArrayChunked(handle, arena.sizes)
        try writeArrayChunked(handle, arena.datesModified)
        try writeArrayChunked(handle, arena.datesCreated)
        try writeArrayChunked(handle, arena.extensionIds)
        try writeArrayChunked(handle, arena.flags)
        try writeArrayChunked(handle, arena.volumeIds)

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
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try data.withUnsafeBytes { raw in
            var cursor = 0
            let totalBytes = raw.count

            let fileMagic: UInt64 = try readLE(raw, totalBytes: totalBytes, cursor: &cursor)
            guard fileMagic == magic else { throw SnapshotError.invalidMagic }
            let version: UInt32 = try readLE(raw, totalBytes: totalBytes, cursor: &cursor)
            guard version == formatVersion else { throw SnapshotError.unsupportedVersion(version) }
            let count = Int(try readLE(raw, totalBytes: totalBytes, cursor: &cursor) as UInt64)

            let volLen = Int(try readLE(raw, totalBytes: totalBytes, cursor: &cursor) as UInt32)
            let volData = try readData(raw, totalBytes: totalBytes, cursor: &cursor, length: volLen)
            let volumes = try JSONDecoder().decode([VolumeInfo].self, from: volData)

            let extLen = Int(try readLE(raw, totalBytes: totalBytes, cursor: &cursor) as UInt32)
            let extData = try readData(raw, totalBytes: totalBytes, cursor: &cursor, length: extLen)
            let extTable = try JSONDecoder().decode([String].self, from: extData)

            let nameLen = Int(try readLE(raw, totalBytes: totalBytes, cursor: &cursor) as UInt64)
            let nameBytes: [UInt8] = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: nameLen)
            let foldedLen = Int(try readLE(raw, totalBytes: totalBytes, cursor: &cursor) as UInt64)
            let foldedBytes: [UInt8] = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: foldedLen)

            let arena = FileIndexArena(estimatedCapacity: 0)
            arena.volumes = volumes
            arena.extensionTable = extTable
            arena.rebuildExtensionLookup()
            arena.nameBytes = nameBytes
            arena.foldedBytes = foldedBytes

            arena.nameOffsets = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.nameLengths = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.parentIds = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.sizes = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.datesModified = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.datesCreated = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.extensionIds = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.flags = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)
            arena.volumeIds = try readArray(raw, totalBytes: totalBytes, cursor: &cursor, count: count)

            return arena
        }
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func writeLE<T: FixedWidthInteger>(_ handle: FileHandle, _ value: T) throws {
        var v = value.littleEndian
        try withUnsafeBytes(of: &v) { raw in
            try handle.write(contentsOf: raw)
        }
    }

    private static func writeArrayChunked<T>(_ handle: FileHandle, _ array: [T]) throws {
        guard !array.isEmpty else { return }
        let chunkBytes = 4 * 1024 * 1024
        try array.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let len = min(chunkBytes, raw.count - offset)
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: offset), count: len)
                try handle.write(contentsOf: slice)
                offset += len
            }
        }
    }

    private static func readLE<T: FixedWidthInteger>(
        _ raw: UnsafeRawBufferPointer,
        totalBytes: Int,
        cursor: inout Int
    ) throws -> T {
        let size = MemoryLayout<T>.size
        guard cursor + size <= totalBytes, let base = raw.baseAddress else {
            throw SnapshotError.truncatedFile
        }
        let value = base.advanced(by: cursor).loadUnaligned(as: T.self)
        cursor += size
        return T(littleEndian: value)
    }

    private static func readData(
        _ raw: UnsafeRawBufferPointer,
        totalBytes: Int,
        cursor: inout Int,
        length: Int
    ) throws -> Data {
        guard length >= 0, cursor + length <= totalBytes, let base = raw.baseAddress else {
            throw SnapshotError.truncatedFile
        }
        let data = Data(bytes: base.advanced(by: cursor), count: length)
        cursor += length
        return data
    }

    private static func readArray<T>(
        _ raw: UnsafeRawBufferPointer,
        totalBytes: Int,
        cursor: inout Int,
        count: Int
    ) throws -> [T] {
        guard count >= 0 else { throw SnapshotError.truncatedFile }
        if count == 0 { return [] }
        let byteCount = count * MemoryLayout<T>.stride
        guard cursor + byteCount <= totalBytes, let base = raw.baseAddress else {
            throw SnapshotError.truncatedFile
        }
        let result = [T](unsafeUninitializedCapacity: count) { dst, initializedCount in
            memcpy(dst.baseAddress!, base.advanced(by: cursor), byteCount)
            initializedCount = count
        }
        cursor += byteCount
        return result
    }
}
