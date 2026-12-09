import Darwin
import Foundation
import Synchronization

public enum IndexStatus: Sendable, Equatable {
    case idle
    case loadingSnapshot
    case scanning(scannedCount: Int)
    case ready(totalFiles: Int, elapsedSeconds: Double)
}

/// High-level coordinator owning the `FileIndexArena`, `FastScanner`, `FSEventsMonitor`,
/// `SnapshotStore`, `QueryParser`, and `QueryEvaluator`.
/// Uses a POSIX reader-writer lock around `arena` so concurrent searches never trigger Swift
/// Copy-on-Write array clones during live FSEvents updates.
public final class IndexManager: @unchecked Sendable {
    public let accessProvider: any VolumeAccessProvider
    public let snapshotURL: URL

    private var arena: FileIndexArena = FileIndexArena(estimatedCapacity: 65_536)
    private var rwlock = pthread_rwlock_t()
    private let parser = QueryParser()
    private let evaluator = QueryEvaluator()
    private let scanner = FastScanner()
    private let firmlinkResolver = FirmlinkResolver()
    private var monitors: [FSEventsMonitor] = []
    private let statusLock = Mutex<IndexStatus>(.idle)
    private let omissionLock = Mutex<[String]>([])
    private let excludeLock = Mutex<Set<String>>([])

    public var onStatusChange: (@Sendable (IndexStatus) -> Void)?
    public var onIndexUpdated: (@Sendable (Int) -> Void)?

    public static let defaultDevOmissionPresets: [String] = [
        "node_modules",
        ".git",
        "DerivedData",
        ".build",
        "Caches"
    ]

    public init(
        accessProvider: any VolumeAccessProvider,
        snapshotURL: URL = SnapshotStore.defaultSnapshotURL
    ) {
        self.accessProvider = accessProvider
        self.snapshotURL = snapshotURL
        pthread_rwlock_init(&rwlock, nil)
    }

    deinit {
        stopMonitors()
        pthread_rwlock_destroy(&rwlock)
    }

    @inline(__always)
    private func withReadLock<T>(_ body: (FileIndexArena) -> T) -> T {
        pthread_rwlock_rdlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }
        return body(arena)
    }

    @inline(__always)
    private func withWriteLock<T>(_ body: (inout FileIndexArena) -> T) -> T {
        pthread_rwlock_wrlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }
        return body(&arena)
    }

    public var status: IndexStatus {
        statusLock.withLock { $0 }
    }

    public var totalIndexedCount: Int {
        withReadLock { $0.count }
    }

    public var estimatedMemoryBytes: Int {
        withReadLock { $0.estimatedMemoryBytes }
    }

    public var volumes: [VolumeInfo] {
        withReadLock { $0.volumes }
    }

    public func setOmissionPatterns(_ patterns: [String]) {
        omissionLock.withLock { $0 = patterns }
        withWriteLock { $0.applyOmissionPatterns(patterns) }
        onIndexUpdated?(totalIndexedCount)
    }

    public func omissionPatterns() -> [String] {
        omissionLock.withLock { $0 }
    }

    public func setExcludePaths(_ paths: Set<String>) {
        excludeLock.withLock { $0 = paths }
    }

    public func excludePaths() -> Set<String> {
        excludeLock.withLock { $0 }
    }

    /// Loads persisted `.efdb` snapshot if available, otherwise performs a full parallel scan.
    public func startIndexing(forceRescan: Bool = false) async {
        stopMonitors()
        let start = ContinuousClock.now

        if !forceRescan, FileManager.default.fileExists(atPath: snapshotURL.path) {
            updateStatus(.loadingSnapshot)
            if let loaded = try? SnapshotStore.load(from: snapshotURL), loaded.count > 0 {
                let omissions = omissionLock.withLock { $0 }
                if !omissions.isEmpty {
                    loaded.applyOmissionPatterns(omissions)
                }
                withWriteLock { $0 = loaded }
                let elapsed = ContinuousClock.now - start
                let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                updateStatus(.ready(totalFiles: loaded.count, elapsedSeconds: secs))
                startLiveMonitors()
                onIndexUpdated?(loaded.count)
                return
            }
        }

        await rescanAllVolumes()
    }

    public func rescanAllVolumes() async {
        stopMonitors()
        let roots = accessProvider.discoverRoots()
        guard !roots.isEmpty else {
            updateStatus(.ready(totalFiles: 0, elapsedSeconds: 0))
            return
        }

        let start = ContinuousClock.now
        let freshArena = FileIndexArena(estimatedCapacity: 250_000)
        let excludes = excludeLock.withLock { $0 }
        let config = FastScanner.ScanConfig(excludePaths: excludes)
        let currentEventId = FSEventsMonitor.currentEventId()

        for root in roots {
            let volInfo = VolumeInfo(
                id: 0,
                uuid: root.uuid,
                name: root.name,
                rootPath: root.path,
                lastEventId: currentEventId,
                isOnline: true,
                isNetwork: root.isNetwork
            )
            let volId = freshArena.registerVolume(volInfo)
            let beforeCount = freshArena.count

            _ = await scanner.scanVolume(
                rootPath: root.path,
                volumeId: volId,
                into: freshArena,
                config: config
            ) { [weak self] count in
                self?.updateStatus(.scanning(scannedCount: count))
            }

            let added = freshArena.count - beforeCount
            if let idx = freshArena.volumes.firstIndex(where: { $0.id == volId }) {
                freshArena.volumes[idx].entryCount = added
            }
        }

        let omissions = omissionLock.withLock { $0 }
        if !omissions.isEmpty {
            freshArena.applyOmissionPatterns(omissions)
        }
        freshArena.trimToFit()

        withWriteLock { $0 = freshArena }
        let elapsed = ContinuousClock.now - start
        let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        updateStatus(.ready(totalFiles: freshArena.count, elapsedSeconds: secs))
        onIndexUpdated?(freshArena.count)

        try? SnapshotStore.save(arena: freshArena, to: snapshotURL)
        startLiveMonitors()
    }

    public func saveSnapshot() {
        withReadLock { current in
            guard current.count > 0 else { return }
            try? SnapshotStore.save(arena: current, to: snapshotURL)
        }
    }

    public func search(
        query: String,
        options: GlobalSearchOptions = GlobalSearchOptions(),
        sort: SortSpec = SortSpec(),
        limit: Int? = nil
    ) -> SearchResponse {
        let token = evaluator.nextGeneration()
        let ast = parser.parse(query)
        return withReadLock { currentArena in
            evaluator.search(
                node: ast,
                in: currentArena,
                options: options,
                sort: sort,
                limit: limit,
                generationToken: token
            )
        }
    }

    public func resolve(_ entryId: UInt32) -> ResolvedEntry {
        withReadLock { $0.resolve(entryId) }
    }

    public func resolveBatch(_ entryIds: ArraySlice<UInt32>) -> [ResolvedEntry] {
        withReadLock { currentArena in
            entryIds.map { currentArena.resolve($0) }
        }
    }

    private func startLiveMonitors() {
        let vols = withReadLock { $0.volumes }
        let localPaths = vols.filter { $0.isOnline && !$0.isNetwork }.map { $0.rootPath }
        guard !localPaths.isEmpty else { return }
        let sinceId = vols.map { $0.lastEventId }.min() ?? 0

        let monitor = FSEventsMonitor(paths: localPaths, sinceEventId: sinceId) { [weak self] batch in
            self?.handleFSEventBatch(batch)
        }
        if monitor.start() {
            monitors.append(monitor)
        }
    }

    private func stopMonitors() {
        for m in monitors { m.stop() }
        monitors.removeAll()
    }

    private func handleFSEventBatch(_ batch: FSEventBatch) {
        let snapDir = snapshotURL.deletingLastPathComponent().path
        let fm = FileManager.default

        // Filter and stat outside the write lock to minimize lock hold time
        struct PendingEvent {
            let name: String
            let size: UInt64
            let mod: Int64
            let cr: Int64
            let flags: EntryFlags
        }
        var pending: [PendingEvent] = []
        for ev in batch.events {
            if ev.isHistoryDone { continue }
            if ev.path.hasPrefix(snapDir) || firmlinkResolver.shouldSkipPath(ev.path) { continue }
            if fm.fileExists(atPath: ev.path),
               let attrs = try? fm.attributesOfItem(atPath: ev.path) {
                let name = (ev.path as NSString).lastPathComponent
                guard !name.isEmpty else { continue }
                let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let mod = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970)
                let cr = Int64(((attrs[.creationDate] as? Date) ?? Date()).timeIntervalSince1970)
                var flags: EntryFlags = []
                if isDir { flags.insert(.isDirectory) }
                if name.hasPrefix(".") { flags.insert(.isHidden) }
                pending.append(PendingEvent(name: name, size: size, mod: mod, cr: cr, flags: flags))
            }
        }

        let newCount: Int = withWriteLock { currentArena in
            for i in 0..<currentArena.volumes.count {
                if batch.latestEventId > currentArena.volumes[i].lastEventId {
                    currentArena.volumes[i].lastEventId = batch.latestEventId
                }
            }
            for item in pending {
                _ = currentArena.appendEntry(
                    name: item.name,
                    parentId: 0,
                    size: item.size,
                    dateModified: item.mod,
                    dateCreated: item.cr,
                    flags: item.flags,
                    volumeId: 0
                )
            }
            return currentArena.count
        }

        if !pending.isEmpty {
            onIndexUpdated?(newCount)
        }
    }

    private func updateStatus(_ newStatus: IndexStatus) {
        statusLock.withLock { $0 = newStatus }
        onStatusChange?(newStatus)
    }
}
