import AppKit
import EveryFileCore
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppState {
    static let githubURL = URL(string: "https://github.com/AungMyoKyaw")!
    static let linkedInURL = URL(string: "https://www.linkedin.com/in/aungmyokyaw")!

    let indexManager: IndexManager
    let batchRenamer = BatchRenamer()

    var queryText: String = "" {
        didSet { scheduleSearch() }
    }
    var selectedFilter: QuickFilter = .all {
        didSet { scheduleSearch() }
    }
    var options = GlobalSearchOptions() {
        didSet { scheduleSearch() }
    }
    var sortSpec = SortSpec(column: .name, ascending: true, foldersFirst: true) {
        didSet { scheduleSearch() }
    }

    var matchedIDs: [UInt32] = []
    var totalIndexed: Int = 0
    var lastSearchMs: Double = 0
    var indexStatus: IndexStatus = .idle
    var estimatedMemoryMB: Double = 0

    var selectedIDs: [UInt32] = []
    var selectedTotalBytes: UInt64 = 0
    var previewVisible: Bool = false
    var showOnboarding: Bool = false
    var launchAtLogin: Bool = false
    var enabledOmissionPresets: Set<String> = []
    var customOmissions: [String] = []

    var onResultsChanged: (() -> Void)?

    private var searchTask: Task<Void, Never>?
    private var lastLiveRefreshTime: ContinuousClock.Instant = .now

    init() {
        let provider = SandboxedVolumeAccessProvider()
        self.indexManager = IndexManager(accessProvider: provider)
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        self.showOnboarding = !provider.hasRequiredAccess()

        indexManager.onStatusChange = { [weak self] newStatus in
            Task { @MainActor in
                self?.indexStatus = newStatus
                self?.totalIndexed = self?.indexManager.totalIndexedCount ?? 0
                self?.estimatedMemoryMB = Double(self?.indexManager.estimatedMemoryBytes ?? 0) / (1024.0 * 1024.0)
            }
        }

        indexManager.onIndexUpdated = { [weak self] count in
            Task { @MainActor in
                guard let self else { return }
                self.totalIndexed = count
                self.estimatedMemoryMB = Double(self.indexManager.estimatedMemoryBytes) / (1024.0 * 1024.0)
                let now = ContinuousClock.now
                if now - self.lastLiveRefreshTime >= .seconds(1) {
                    self.lastLiveRefreshTime = now
                    self.scheduleSearch()
                }
            }
        }
    }

    func startInitialIndexing(forceRescan: Bool = false) {
        Task {
            await indexManager.startIndexing(forceRescan: forceRescan)
            await MainActor.run {
                self.totalIndexed = self.indexManager.totalIndexedCount
                self.estimatedMemoryMB = Double(self.indexManager.estimatedMemoryBytes) / (1024.0 * 1024.0)
                self.scheduleSearch()
            }
        }
    }

    func rescanAll() {
        Task {
            await indexManager.rescanAllVolumes()
            await MainActor.run {
                self.totalIndexed = self.indexManager.totalIndexedCount
                self.estimatedMemoryMB = Double(self.indexManager.estimatedMemoryBytes) / (1024.0 * 1024.0)
                self.scheduleSearch()
            }
        }
    }

    func flushOnQuit() {
        indexManager.saveSnapshot()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    func syncOmissions() {
        let combined = Array(enabledOmissionPresets) + customOmissions
        indexManager.setOmissionPatterns(combined)
    }

    func addSandboxedFolder() {
        guard let sandboxProvider = indexManager.accessProvider as? SandboxedVolumeAccessProvider else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.prompt = "Grant Index Access"
        panel.message = "Choose folders or drives for EveryFile to index locally."
        if panel.runModal() == .OK {
            for url in panel.urls {
                try? sandboxProvider.addFolder(url: url)
            }
            showOnboarding = false
            rescanAll()
        }
    }

    func updateSelection(_ ids: [UInt32]) {
        selectedIDs = ids
        var total: UInt64 = 0
        for id in ids.prefix(5_000) {
            let entry = indexManager.resolve(id)
            if !entry.isDirectory {
                total &+= entry.size
            }
        }
        selectedTotalBytes = total
    }

    var primarySelectedURL: URL? {
        guard let first = selectedIDs.first else { return nil }
        let entry = indexManager.resolve(first)
        return URL(fileURLWithPath: entry.fullPath)
    }

    private func effectiveQuery() -> String {
        let prefix = selectedFilter.queryPrefix
        let q = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix.isEmpty { return q }
        if q.isEmpty { return prefix }
        return "\(prefix) \(q)"
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = effectiveQuery()
        let opts = options
        let sort = sortSpec
        let manager = indexManager

        let debounceMs: UInt64 = (query.count == 1 || query.count == 2) ? 25 : 0
        searchTask = Task.detached(priority: .high) { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
                if Task.isCancelled { return }
            }
            let effectiveLimit: Int? = query.isEmpty ? 200_000 : nil
            let response = manager.search(query: query, options: opts, sort: sort, limit: effectiveLimit)
            guard !response.wasCancelled, !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.matchedIDs = response.matches
                self.totalIndexed = response.totalIndexed
                self.lastSearchMs = response.elapsedMilliseconds
                self.onResultsChanged?()
            }
        }
    }
}
