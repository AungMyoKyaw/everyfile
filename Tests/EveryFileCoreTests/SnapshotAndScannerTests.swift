import EveryFileCore
import Foundation
import Testing

@Suite("FastScanner, SnapshotStore & IPC")
struct SnapshotAndScannerTests {
    @Test("Scans temporary directory via getattrlistbulk and round-trips .efdb snapshot")
    func scanAndSnapshotRoundTrip() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("everyfile-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let sub = tmp.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("hello world".utf8).write(to: sub.appendingPathComponent("notes.txt"))
        try Data("secret".utf8).write(to: tmp.appendingPathComponent(".env.sample"))

        let arena = FileIndexArena(estimatedCapacity: 64)
        let volId = arena.registerVolume(VolumeInfo(id: 0, uuid: "test-vol", name: "Test", rootPath: tmp.path))
        let scanner = FastScanner()
        let stats = await scanner.scanVolume(rootPath: tmp.path, volumeId: volId, into: arena)

        #expect(stats.scannedCount == 4) // root + alpha + notes.txt + .env.sample

        let snapURL = tmp.appendingPathComponent("test.efdb")
        try SnapshotStore.save(arena: arena, to: snapURL)
        let loaded = try SnapshotStore.load(from: snapURL)

        #expect(loaded.count == arena.count)
        let eval = QueryEvaluator()
        let parser = QueryParser()
        let found = eval.search(node: parser.parse("ext:txt notes"), in: loaded)
        #expect(found.matches.count == 1)
        #expect(loaded.resolve(found.matches[0]).size == 11)
    }

    @Test("IPCServer and IPCClient round-trip query over Unix domain socket")
    func ipcRoundTrip() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("everyfile-ipc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try Data("swift".utf8).write(to: tmp.appendingPathComponent("HelloEveryFile.swift"))

        struct TempProvider: VolumeAccessProvider {
            let root: String
            var isSandboxedBuild: Bool { false }
            func hasRequiredAccess() -> Bool { true }
            func discoverRoots() -> [IndexableRoot] {
                [IndexableRoot(uuid: "tmp", name: "Tmp", path: root)]
            }
        }

        let manager = IndexManager(
            accessProvider: TempProvider(root: tmp.path),
            snapshotURL: tmp.appendingPathComponent("ipc.efdb")
        )
        await manager.startIndexing(forceRescan: true)

        let sockPath = tmp.appendingPathComponent("ipc.sock").path
        let server = IPCServer(socketPath: sockPath, indexManager: manager)
        try server.start()
        defer { server.stop() }

        let resp = IPCClient.send(
            request: IPCQueryRequest(query: "HelloEveryFile"),
            socketPath: sockPath
        )
        let unwrapped = try #require(resp)
        #expect(unwrapped.totalMatched == 1)
        #expect(unwrapped.entries.first?.name == "HelloEveryFile.swift")
    }
}
