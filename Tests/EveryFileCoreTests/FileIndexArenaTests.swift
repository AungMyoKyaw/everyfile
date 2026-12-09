import EveryFileCore
import Foundation
import Testing

@Suite("FileIndexArena & NaturalSort")
struct FileIndexArenaTests {
    @Test("Appends entries, interns extensions, and reconstructs canonical paths")
    func pathReconstructionAndExtensions() {
        let arena = FileIndexArena(estimatedCapacity: 16)
        let root = arena.appendEntry(name: "/", parentId: -1, flags: [.isDirectory])
        let users = arena.appendEntry(name: "Users", parentId: Int32(root), flags: [.isDirectory])
        let dev = arena.appendEntry(name: "alice", parentId: Int32(users), flags: [.isDirectory])
        let file = arena.appendEntry(name: "Report_2026.PDF", parentId: Int32(dev), size: 4096)
        let dotfile = arena.appendEntry(name: ".zshrc", parentId: Int32(dev), size: 128, flags: [.isHidden])

        #expect(arena.fullPath(of: root) == "/")
        #expect(arena.fullPath(of: file) == "/Users/alice/Report_2026.PDF")
        #expect(arena.parentPath(of: file) == "/Users/alice")
        #expect(arena.pathDepth(of: file) == 3)

        let resolved = arena.resolve(file)
        #expect(resolved.fileExtension == "pdf")
        #expect(resolved.size == 4096)
        #expect(!resolved.isDirectory)

        let resolvedDot = arena.resolve(dotfile)
        #expect(resolvedDot.fileExtension == "")
        #expect(resolvedDot.isHidden)
    }

    @Test("Natural sort orders numeric segments intuitively")
    func naturalSortOrdering() {
        let input = ["file10.txt", "file2.txt", "file1.txt", "file20.txt", "file3.txt"]
        let sorted = input.sorted(by: NaturalSort.compareStrings)
        #expect(sorted == ["file1.txt", "file2.txt", "file3.txt", "file10.txt", "file20.txt"])
    }

    @Test("Result omissions propagate through subdirectories")
    func omissionPropagation() {
        let arena = FileIndexArena(estimatedCapacity: 16)
        let root = arena.appendEntry(name: "/proj", parentId: -1, flags: [.isDirectory])
        let nm = arena.appendEntry(name: "node_modules", parentId: Int32(root), flags: [.isDirectory])
        let child = arena.appendEntry(name: "index.js", parentId: Int32(nm), size: 100)
        let src = arena.appendEntry(name: "src", parentId: Int32(root), flags: [.isDirectory])
        let app = arena.appendEntry(name: "app.swift", parentId: Int32(src), size: 200)

        arena.applyOmissionPatterns(["node_modules"])
        #expect(EntryFlags(rawValue: arena.flags[Int(nm)]).contains(.isOmitted))
        #expect(EntryFlags(rawValue: arena.flags[Int(child)]).contains(.isOmitted))
        #expect(!EntryFlags(rawValue: arena.flags[Int(app)]).contains(.isOmitted))
    }

    @Test("Firmlink resolver canonicalizes /System/Volumes/Data paths")
    func firmlinkCanonicalization() {
        let resolver = FirmlinkResolver()
        let canonical = resolver.canonicalize("/System/Volumes/Data/Users/alice/test.txt")
        #expect(canonical == "/Users/alice/test.txt")
        #expect(resolver.shouldSkipPath("/dev/null"))
        #expect(resolver.shouldSkipPath("/System/Volumes/Preboot/foo"))
        #expect(!resolver.shouldSkipPath("/Users/alice/Documents"))
    }
}
