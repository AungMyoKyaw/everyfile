import Darwin
import Foundation
import Synchronization

/// High-throughput parallel macOS filesystem scanner using Darwin `getattrlistbulk`.
/// Avoids per-file `lstat` syscalls and never hydrates `SF_DATALESS` iCloud/FileProvider files.
public final class FastScanner: Sendable {
    public struct ScanConfig: Sendable {
        public var maxConcurrency: Int
        public var excludePaths: Set<String>
        public var skipVirtualMounts: Bool

        public init(
            maxConcurrency: Int = max(4, min(ProcessInfo.processInfo.activeProcessorCount, 12)),
            excludePaths: Set<String> = [],
            skipVirtualMounts: Bool = true
        ) {
            self.maxConcurrency = maxConcurrency
            self.excludePaths = excludePaths
            self.skipVirtualMounts = skipVirtualMounts
        }
    }

    public struct ScanStats: Sendable {
        public let scannedCount: Int
        public let elapsedSeconds: Double
        public let skippedPermissionDenied: Int
    }

    private let firmlinkResolver: FirmlinkResolver
    private static let sfDatalessFlag: UInt32 = 0x4000_0000

    public init(firmlinkResolver: FirmlinkResolver = FirmlinkResolver()) {
        self.firmlinkResolver = firmlinkResolver
    }

    private struct WorkItem: Sendable {
        let path: String
        let parentId: Int32
    }

    private struct ScannedChild {
        let nameOffset: Int
        let nameLength: Int
        let size: UInt64
        let dateModified: Int64
        let dateCreated: Int64
        let flags: EntryFlags
        let isDir: Bool
    }

    public func scanVolume(
        rootPath: String,
        volumeId: UInt8,
        into arena: FileIndexArena,
        config: ScanConfig = ScanConfig(),
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async -> ScanStats {
        let start = ContinuousClock.now
        let normalizedRoot = rootPath == "/" ? "/" : (rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath)

        // Append root directory entry
        let rootEntryId = arena.appendEntry(
            name: normalizedRoot,
            parentId: -1,
            size: 0,
            dateModified: 0,
            dateCreated: 0,
            flags: [.isDirectory],
            volumeId: volumeId
        )

        struct DirKey: Hashable, Sendable {
            let dev: dev_t
            let ino: ino_t
        }

        struct SharedState: Sendable {
            var queue: [WorkItem]
            var visitedDirs: Set<DirKey> = []
            var activeWorkers: Int = 0
            var totalScanned: Int = 1
            var permissionDenied: Int = 0
            var lastReported: Int = 0
        }

        final class ScanCoordinator: Sendable {
            let state: Mutex<SharedState>
            let arenaLock = Mutex<Void>(())
            init(initial: SharedState) {
                self.state = Mutex(initial)
            }
        }
        let coordinator = ScanCoordinator(initial: SharedState(queue: [WorkItem(path: normalizedRoot, parentId: Int32(rootEntryId))]))
        let resolver = self.firmlinkResolver

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<config.maxConcurrency {
                group.addTask {
                    let bufferSize = 256 * 1024
                    let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
                    defer { rawBuffer.deallocate() }
                    var nameScratch: [UInt8] = []
                    nameScratch.reserveCapacity(16 * 1024)
                    var children: [ScannedChild] = []
                    children.reserveCapacity(256)

                    while true {
                        let nextItem: WorkItem? = coordinator.state.withLock { s in
                            if let item = s.queue.popLast() {
                                s.activeWorkers += 1
                                return item
                            }
                            return nil
                        }

                        guard let item = nextItem else {
                            let isDone = coordinator.state.withLock { $0.queue.isEmpty && $0.activeWorkers == 0 }
                            if isDone { break }
                            try? await Task.sleep(for: .milliseconds(1))
                            continue
                        }

                        let fd = open(item.path, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
                        if fd < 0 {
                            let denied = (errno == EACCES || errno == EPERM)
                            coordinator.state.withLock { s in
                                s.activeWorkers -= 1
                                if denied { s.permissionDenied += 1 }
                            }
                            continue
                        }

                        var dirStat = stat()
                        var alreadyVisited = false
                        if fstat(fd, &dirStat) == 0 {
                            let key = DirKey(dev: dirStat.st_dev, ino: dirStat.st_ino)
                            alreadyVisited = coordinator.state.withLock { !$0.visitedDirs.insert(key).inserted }
                        }
                        if alreadyVisited {
                            close(fd)
                            coordinator.state.withLock { $0.activeWorkers -= 1 }
                            continue
                        }

                        nameScratch.removeAll(keepingCapacity: true)
                        children.removeAll(keepingCapacity: true)
                        Self.readDirectoryBulk(
                            fd: fd,
                            buffer: rawBuffer,
                            bufferSize: bufferSize,
                            nameScratch: &nameScratch,
                            results: &children
                        )
                        close(fd)
                        let denied = false

                        var subdirs: [WorkItem] = []
                        if !children.isEmpty {
                            nameScratch.withUnsafeBufferPointer { scratchPtr in
                                coordinator.arenaLock.withLock { _ in
                                    for child in children {
                                        let slice = UnsafeBufferPointer(
                                            start: scratchPtr.baseAddress?.advanced(by: child.nameOffset),
                                            count: child.nameLength
                                        )
                                        let childId = arena.appendEntry(
                                            nameUTF8: slice,
                                            parentId: item.parentId,
                                            size: child.size,
                                            dateModified: child.dateModified,
                                            dateCreated: child.dateCreated,
                                            flags: child.flags,
                                            volumeId: volumeId
                                        )
                                        if child.isDir && !child.flags.contains(.isSymlink) {
                                            let childName = String(decoding: slice, as: UTF8.self)
                                            let childPath = item.path == "/" ? "/" + childName : item.path + "/" + childName
                                            if config.skipVirtualMounts && resolver.shouldSkipPath(childPath) {
                                                continue
                                            }
                                            if config.excludePaths.contains(childPath) {
                                                continue
                                            }
                                            // Avoid re-entering /Volumes from root scan (external volumes are scanned separately)
                                            if normalizedRoot == "/" && childPath == "/Volumes" {
                                                continue
                                            }
                                            subdirs.append(WorkItem(path: childPath, parentId: Int32(childId)))
                                        }
                                    }
                                }
                            }
                        }

                        var progressToEmit: Int? = nil
                        coordinator.state.withLock { s in
                            s.activeWorkers -= 1
                            s.totalScanned += children.count
                            if denied { s.permissionDenied += 1 }
                            if !subdirs.isEmpty {
                                s.queue.append(contentsOf: subdirs)
                            }
                            if s.totalScanned - s.lastReported >= 25_000 {
                                s.lastReported = s.totalScanned
                                progressToEmit = s.totalScanned
                            }
                        }
                        if let count = progressToEmit {
                            onProgress?(count)
                        }
                    }
                }
            }
        }

        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let finalStats = coordinator.state.withLock { ($0.totalScanned, $0.permissionDenied) }
        return ScanStats(
            scannedCount: finalStats.0,
            elapsedSeconds: seconds,
            skippedPermissionDenied: finalStats.1
        )
    }

    private static func readDirectoryBulk(
        fd: Int32,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        nameScratch: inout [UInt8],
        results: inout [ScannedChild]
    ) {
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr =
            UInt32(ATTR_CMN_RETURNED_ATTRS) |
            UInt32(ATTR_CMN_NAME) |
            UInt32(ATTR_CMN_OBJTYPE) |
            UInt32(ATTR_CMN_CRTIME) |
            UInt32(ATTR_CMN_MODTIME) |
            UInt32(ATTR_CMN_FLAGS)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        while true {
            let count = getattrlistbulk(fd, &attrList, buffer, bufferSize, UInt64(FSOPT_NOFOLLOW))
            if count <= 0 {
                break
            }

            var ptr = buffer
            for _ in 0..<Int(count) {
                let entryStart = ptr
                let entryLength = Int(ptr.loadUnaligned(as: UInt32.self))
                guard entryLength >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size else {
                    break
                }
                ptr = ptr.advanced(by: MemoryLayout<UInt32>.size)

                let returned = ptr.loadUnaligned(as: attribute_set_t.self)
                ptr = ptr.advanced(by: MemoryLayout<attribute_set_t>.size)

                var nameOffset = 0
                var nameLen = 0
                var firstByte: UInt8 = 0
                var secondByte: UInt8 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                    let refStart = ptr
                    let attrRef = ptr.loadUnaligned(as: attrreference_t.self)
                    ptr = ptr.advanced(by: MemoryLayout<attrreference_t>.size)
                    let strPtr = refStart.advanced(by: Int(attrRef.attr_dataoffset))
                    let rawLen = Int(attrRef.attr_length)
                    if rawLen > 0 {
                        let bufPtr = UnsafeBufferPointer(
                            start: strPtr.assumingMemoryBound(to: UInt8.self),
                            count: rawLen
                        )
                        var actualLen = rawLen
                        while actualLen > 0 && bufPtr[actualLen - 1] == 0 {
                            actualLen -= 1
                        }
                        if actualLen > 0 {
                            firstByte = bufPtr[0]
                            if actualLen > 1 { secondByte = bufPtr[1] }
                            if !((actualLen == 1 && firstByte == 46) || (actualLen == 2 && firstByte == 46 && secondByte == 46)) {
                                nameOffset = nameScratch.count
                                nameLen = actualLen
                                nameScratch.append(contentsOf: UnsafeBufferPointer(start: bufPtr.baseAddress, count: actualLen))
                            }
                        }
                    }
                }

                var objType: fsobj_type_t = VNON.rawValue
                if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = ptr.loadUnaligned(as: fsobj_type_t.self)
                    ptr = ptr.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var crTime: Int64 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_CRTIME)) != 0 {
                    let ts = ptr.loadUnaligned(as: timespec.self)
                    crTime = Int64(ts.tv_sec)
                    ptr = ptr.advanced(by: MemoryLayout<timespec>.size)
                }

                var modTime: Int64 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                    let ts = ptr.loadUnaligned(as: timespec.self)
                    modTime = Int64(ts.tv_sec)
                    ptr = ptr.advanced(by: MemoryLayout<timespec>.size)
                }

                var bsdFlags: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    bsdFlags = ptr.loadUnaligned(as: UInt32.self)
                    ptr = ptr.advanced(by: MemoryLayout<UInt32>.size)
                }

                var fileSize: UInt64 = 0
                if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                    let rawSize = ptr.loadUnaligned(as: off_t.self)
                    fileSize = rawSize > 0 ? UInt64(rawSize) : 0
                    ptr = ptr.advanced(by: MemoryLayout<off_t>.size)
                }

                ptr = entryStart.advanced(by: entryLength)

                guard nameLen > 0 else { continue }

                let isDir = (objType == VDIR.rawValue)
                var flags: EntryFlags = []
                if isDir { flags.insert(.isDirectory) }
                if objType == VLNK.rawValue { flags.insert(.isSymlink) }
                if firstByte == 46 || (bsdFlags & UInt32(UF_HIDDEN)) != 0 {
                    flags.insert(.isHidden)
                }
                if (bsdFlags & sfDatalessFlag) != 0 {
                    flags.insert(.isDatalessCloud)
                }

                results.append(ScannedChild(
                    nameOffset: nameOffset,
                    nameLength: nameLen,
                    size: fileSize,
                    dateModified: modTime,
                    dateCreated: crTime,
                    flags: flags,
                    isDir: isDir
                ))
            }
        }
    }
}
