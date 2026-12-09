import Foundation

public struct IndexableRoot: Sendable, Hashable, Codable, Identifiable {
    public var id: String { uuid }
    public let uuid: String
    public let name: String
    public let path: String
    public let isNetwork: Bool

    public init(uuid: String, name: String, path: String, isNetwork: Bool = false) {
        self.uuid = uuid
        self.name = name
        self.path = path
        self.isNetwork = isNetwork
    }
}

public protocol VolumeAccessProvider: Sendable {
    var isSandboxedBuild: Bool { get }
    func hasRequiredAccess() -> Bool
    func discoverRoots() -> [IndexableRoot]
}

/// Direct / Homebrew distribution provider: uses Full Disk Access to enumerate boot + external volumes.
public final class DirectVolumeAccessProvider: VolumeAccessProvider, @unchecked Sendable {
    public let isSandboxedBuild: Bool = false

    public init() {}

    public func hasRequiredAccess() -> Bool {
        // Probe a TCC-protected path without mutating anything
        let probePath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Safari")
        if FileManager.default.fileExists(atPath: probePath) {
            return FileManager.default.isReadableFile(atPath: probePath)
        }
        let mailPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Mail")
        if FileManager.default.fileExists(atPath: mailPath) {
            return FileManager.default.isReadableFile(atPath: mailPath)
        }
        return FileManager.default.isReadableFile(atPath: "/")
    }

    public func discoverRoots() -> [IndexableRoot] {
        var roots: [IndexableRoot] = []
        let keys: [URLResourceKey] = [
            .volumeUUIDStringKey,
            .volumeNameKey,
            .volumeIsLocalKey,
            .volumeIsInternalKey,
            .volumeIsBrowsableKey
        ]
        guard let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return [IndexableRoot(uuid: "boot-root", name: "Macintosh HD", path: "/")]
        }

        for url in mounted {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let path = url.path
            if path.hasPrefix("/System/Volumes/") { continue }
            let uuid = values?.volumeUUIDString ?? path
            let name = values?.volumeName ?? url.lastPathComponent
            let isLocal = values?.volumeIsLocal ?? true
            roots.append(IndexableRoot(uuid: uuid, name: name, path: path, isNetwork: !isLocal))
        }

        if !roots.contains(where: { $0.path == "/" }) {
            roots.insert(IndexableRoot(uuid: "boot-root", name: "Macintosh HD", path: "/"), at: 0)
        }
        return roots
    }
}

/// Mac App Store sandboxed provider: persists user-selected folders/volumes via Security-Scoped Bookmarks.
public final class SandboxedVolumeAccessProvider: VolumeAccessProvider, @unchecked Sendable {
    public let isSandboxedBuild: Bool = true
    private let defaultsKey = "EveryFile.SecurityScopedBookmarks.v1"
    private var activeURLs: [URL] = []

    public init() {}

    public func hasRequiredAccess() -> Bool {
        !loadBookmarkEntries().isEmpty
    }

    public func addFolder(url: URL) throws {
        let bookmarkData = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        var stored = loadBookmarkEntries()
        stored[url.path] = bookmarkData
        UserDefaults.standard.set(stored, forKey: defaultsKey)
    }

    public func removeFolder(path: String) {
        var stored = loadBookmarkEntries()
        stored.removeValue(forKey: path)
        UserDefaults.standard.set(stored, forKey: defaultsKey)
    }

    public func discoverRoots() -> [IndexableRoot] {
        stopAccessingAll()
        var roots: [IndexableRoot] = []
        let stored = loadBookmarkEntries()
        for (path, data) in stored {
            var isStale = false
            guard let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else { continue }
            if url.startAccessingSecurityScopedResource() {
                activeURLs.append(url)
                let vals = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey])
                let uuid = (vals?.volumeUUIDString ?? "ssb") + ":" + url.path
                roots.append(IndexableRoot(
                    uuid: uuid,
                    name: url.lastPathComponent.isEmpty ? path : url.lastPathComponent,
                    path: url.path,
                    isNetwork: !(vals?.volumeIsLocal ?? true)
                ))
            }
        }
        return roots.sorted { $0.path < $1.path }
    }

    public func stopAccessingAll() {
        for url in activeURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeURLs.removeAll()
    }

    private func loadBookmarkEntries() -> [String: Data] {
        UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
    }
}
