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
public final class IndexManager: @unchecked Sendable {
    public let accessProvider: any VolumeAccessProvider
    public let snapshotURL: URL

    private let arenaLock = Mutex<FileIndexArena>(FileIndexArena(estimatedCapacity: 65_536))
    private let parser = QueryParser()
    private let evaluator = QueryEvaluator()
    private let scanner = FastScanner()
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
    }

    public var status: IndexStatus {
        statusLock.withLock { $0 }
    }

    public var totalIndexedCount: Int {
        arenaLock.withLock { $0.count }
    }

    public var estimatedMemoryBytes: Int {
        arenaLock.withLock { $0.estimatedMemoryBytes }
    }

    public var volumes: [VolumeInfo] {
        arenaLock.withLock { $0.volumes }
    }

    public func setOmissionPatterns(_ patterns: [String]) {
        omissionLock.withLock { $0 = patterns }
        arenaLock.withLock { $0.applyOmissionPatterns(patterns) }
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
                arenaLock.withLock { $0 = loaded }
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

        arenaLock.withLock { $0 = freshArena }
        let elapsed = ContinuousClock.now - start
        let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        updateStatus(.ready(totalFiles: freshArena.count, elapsedSeconds: secs))
        onIndexUpdated?(freshArena.count)

        try? SnapshotStore.save(arena: freshArena, to: snapshotURL)
        startLiveMonitors()
    }

    public func saveSnapshot() {
        let current = arenaLock.withLock { $0 }
        guard current.count > 0 else { return }
        try? SnapshotStore.save(arena: current, to: snapshotURL)
    }

    public func search(
        query: String,
        options: GlobalSearchOptions = GlobalSearchOptions(),
        sort: SortSpec = SortSpec(),
        limit: Int? = nil
    ) -> SearchResponse {
        let token = evaluator.nextGeneration()
        let ast = parser.parse(query)
        let arena = arenaLock.withLock { $0 }
        return evaluator.search(
            node: ast,
            in: arena,
            options: options,
            sort: sort,
            limit: limit,
            generationToken: token
        )
    }

    public func resolve(_ entryId: UInt32) -> ResolvedEntry {
        let arena = arenaLock.withLock { $0 }
        return arena.resolve(entryId)
    }

    public func resolveBatch(_ entryIds: ArraySlice<UInt32>) -> [ResolvedEntry] {
        let arena = arenaLock.withLock { $0 }
        return entryIds.map { arena.resolve($0) }
    }

    private func startLiveMonitors() {
        let vols = arenaLock.withLock { $0.volumes }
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
        var needsNotify = false
        arenaLock.withLock { arena in
            for i in 0..<arena.volumes.count {
                if batch.latestEventId > arena.volumes[i].lastEventId {
                    arena.volumes[i].lastEventId = batch.latestEventId
                }
            }
            for ev in batch.events {
                if ev.isHistoryDone { continue }
                let fm = FileManager.default
                if fm.fileExists(atPath: ev.path) {
                    if let attrs = try? fm.attributesOfItem(atPath: ev.path) {
                        let name = (ev.path as NSString).lastPathComponent
                        guard !name.isEmpty else { continue }
                        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
                        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                        let mod = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970)
                        let cr = Int64(((attrs[.creationDate] as? Date) ?? Date()).timeIntervalSince1970)
                        var flags: EntryFlags = []
                        if isDir { flags.insert(.isDirectory) }
                        if name.hasPrefix(".") { flags.insert(.isHidden) }
                        _ = arena.appendEntry(
                            name: name,
                            parentId: 0,
                            size: size,
                            dateModified: mod,
                            dateCreated: cr,
                            flags: flags,
                            volumeId: 0
                        )
                        needsNotify = true
                    }
                }
            }
        }
        if needsNotify {
            onIndexUpdated?(totalIndexedCount)
        }
    }

    private func updateStatus(_ newStatus: IndexStatus) {
        statusLock.withLock { $0 = newStatus }
        onStatusChange?(newStatus)
    }
}
