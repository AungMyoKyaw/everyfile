import CoreGraphics
import EveryFileCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("v1.1 / v1.2 / v2.0 Features (Content, Dupe, BatchRename, ExtendedProps, MCP)")
struct AdvancedFeaturesTests {

    @Test("ContentSearchEngine matches text files and skips binary files safely")
    func contentSearchWorks() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ef-content-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let txt = tmp.appendingPathComponent("notes.md")
        try "EveryFile delivers sub-15ms instant macOS search.".write(to: txt, atomically: true, encoding: .utf8)

        let bin = tmp.appendingPathComponent("blob.bin")
        try Data([0x00, 0x01, 0x02, 0x45, 0x76, 0x65, 0x72, 0x79]).write(to: bin)

        let engine = ContentSearchEngine(enableSpotlight: false)
        #expect(engine.fileContains(path: txt.path, needle: "sub-15ms", caseSensitive: false))
        #expect(!engine.fileContains(path: txt.path, needle: "SUB-15MS", caseSensitive: true))
        #expect(!engine.fileContains(path: bin.path, needle: "Every", caseSensitive: false))
    }

    @Test("DuplicateFinder detects name, size, and SHA-256 content duplicates")
    func duplicateFinderWorks() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ef-dupe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payloadA = Data(repeating: 0x41, count: 10_000)
        let payloadB = Data(repeating: 0x42, count: 10_000) // same size, different content!

        try payloadA.write(to: tmp.appendingPathComponent("a1.dat"))
        try payloadA.write(to: tmp.appendingPathComponent("a2.dat"))
        try payloadB.write(to: tmp.appendingPathComponent("b1.dat"))

        let arena = FileIndexArena()
        let volId = arena.registerVolume(VolumeInfo(id: 0, uuid: "TEST", name: "Test", rootPath: tmp.path, lastEventId: 0))
        _ = await FastScanner().scanVolume(rootPath: tmp.path, volumeId: volId, into: arena)

        let finder = DuplicateFinder()
        let sizeGroups = finder.findGroups(in: arena, mode: .size)
        #expect(sizeGroups.count == 1)
        #expect(sizeGroups[0].entries.count == 3)

        let shaGroups = finder.findGroups(in: arena, mode: .sha256)
        #expect(shaGroups.count == 1)
        #expect(shaGroups[0].entries.count == 2)
        #expect(shaGroups[0].wastedBytes == 10_000)

        // QueryParser + QueryEvaluator integration for sha256dupe:
        let parser = QueryParser()
        let evaluator = QueryEvaluator()
        let res = evaluator.search(node: parser.parse("sha256dupe:"), in: arena)
        #expect(res.matches.count == 2)
    }

    @Test("BatchRenamer handles tokens, regex, collision detection, execution, and full Undo")
    func batchRenamerWorks() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ef-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let f1 = tmp.appendingPathComponent("IMG_001.jpg")
        let f2 = tmp.appendingPathComponent("IMG_002.jpg")
        try Data("one".utf8).write(to: f1)
        try Data("two".utf8).write(to: f2)

        let renamer = BatchRenamer()

        // Duplicate target collision detection
        let badPreview = renamer.preview(paths: [f1.path, f2.path], spec: BatchRenameSpec(replaceTemplate: "same.jpg"))
        #expect(badPreview.allSatisfy { $0.conflict == .duplicateTarget })

        // Valid token template rename
        let spec = BatchRenameSpec(replaceTemplate: "trip_{num:03}{ext}", startNumber: 1)
        let preview = renamer.preview(paths: [f1.path, f2.path], spec: spec)
        #expect(preview.allSatisfy { $0.conflict == .none })
        #expect(preview[0].newName == "trip_001.jpg")
        #expect(preview[1].newName == "trip_002.jpg")

        let tx = try renamer.execute(preview)
        #expect(tx.operations.count == 2)
        #expect(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("trip_001.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: f1.path))
        #expect(renamer.canUndo)

        // Full undo restores original filenames
        _ = try renamer.undoLast()
        #expect(FileManager.default.fileExists(atPath: f1.path))
        #expect(FileManager.default.fileExists(atPath: f2.path))
        #expect(!renamer.canUndo)
    }

    @Test("ExtendedPropertyStore reads image dimensions via ImageIO and evaluates width:/height: queries")
    func extendedImagePropertiesWork() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ef-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let imgURL = tmp.appendingPathComponent("sample.png")
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: 320,
            height: 240,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cgImg = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(imgURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImg, nil)
        #expect(CGImageDestinationFinalize(dest))

        let arena = FileIndexArena()
        let volId = arena.registerVolume(VolumeInfo(id: 0, uuid: "TEST", name: "Test", rootPath: tmp.path, lastEventId: 0))
        _ = await FastScanner().scanVolume(rootPath: tmp.path, volumeId: volId, into: arena)

        let parser = QueryParser()
        let evaluator = QueryEvaluator()
        let hit = evaluator.search(node: parser.parse("ext:png width:320 height:>=200"), in: arena)
        #expect(hit.matches.count == 1)

        let miss = evaluator.search(node: parser.parse("ext:png width:>1000"), in: arena)
        #expect(miss.matches.isEmpty)
    }

    @Test("MCPServer handles initialize, tools/list, and tools/call over JSON-RPC 2.0")
    func mcpServerProtocolWorks() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ef-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try "hello".write(to: tmp.appendingPathComponent("alpha.swift"), atomically: true, encoding: .utf8)
        let arena = FileIndexArena()
        let volId = arena.registerVolume(VolumeInfo(id: 0, uuid: "MCP", name: "MCP", rootPath: tmp.path, lastEventId: 0))
        _ = await FastScanner().scanVolume(rootPath: tmp.path, volumeId: volId, into: arena)

        let snapURL = tmp.appendingPathComponent("test.efdb")
        try SnapshotStore.save(arena: arena, to: snapURL)

        let server = MCPServer(snapshotURL: snapURL)

        let initResp = try #require(server.handleRequestLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
        #expect(initResp.contains("everyfile-mcp"))

        let listResp = try #require(server.handleRequestLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#))
        #expect(listResp.contains("everyfile_search"))
        #expect(listResp.contains("everyfile_duplicates"))
        #expect(listResp.contains("everyfile_batch_rename_preview"))

        let statsResp = try #require(server.handleRequestLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"everyfile_stats","arguments":{}}}"#))
        #expect(statsResp.contains("totalIndexed"))

        let renameResp = try #require(server.handleRequestLine(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"everyfile_batch_rename_preview","arguments":{"paths":["/tmp/a.txt"],"replaceTemplate":"renamed_{num}{ext}"}}}"#))
        #expect(renameResp.contains("renamed_1.txt"))
    }
}
