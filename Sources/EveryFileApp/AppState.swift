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
    #if !APP_STORE
    private var ipcServer: IPCServer?
    #endif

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
    var updateStatusMessage: String?

    var onResultsChanged: (() -> Void)?

    private var searchTask: Task<Void, Never>?
    private var lastLiveRefreshTime: ContinuousClock.Instant = .now

    var isAppStoreBuild: Bool {
        #if APP_STORE
        return true
        #else
        return false
        #endif
    }

    init() {
        #if APP_STORE
        let provider: any VolumeAccessProvider = SandboxedVolumeAccessProvider()
        #else
        let provider: any VolumeAccessProvider = DirectVolumeAccessProvider()
        #endif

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

        #if !APP_STORE
        let server = IPCServer(indexManager: indexManager)
        try? server.start()
        self.ipcServer = server
        #endif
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
        #if !APP_STORE
        ipcServer?.stop()
        #endif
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
        panel.prompt = "Grant Index Access"
        panel.message = "Choose folders or external drives for EveryFile to index locally."
        if panel.runModal() == .OK {
            for url in panel.urls {
                try? sandboxProvider.addFolder(url: url)
            }
            showOnboarding = false
            rescanAll()
        }
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    #if !APP_STORE
    func checkForUpdatesManually() {
        updateStatusMessage = "Checking GitHub Releases…"
        Task {
            guard let url = URL(string: "https://api.github.com/repos/AungMyoKyaw/everyfile/releases/latest") else { return }
            var req = URLRequest(url: url)
            req.setValue("EveryFile-macOS/1.0.0", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let tag = json["tag_name"] as? String {
                    await MainActor.run {
                        self.updateStatusMessage = "Latest release: \(tag) (current: v1.0.0)"
                    }
                } else {
                    await MainActor.run {
                        self.updateStatusMessage = "You are on v1.0.0 (latest)."
                    }
                }
            } catch {
                await MainActor.run {
                    self.updateStatusMessage = "Could not reach GitHub Releases."
                }
            }
        }
    }
    #endif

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

        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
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
