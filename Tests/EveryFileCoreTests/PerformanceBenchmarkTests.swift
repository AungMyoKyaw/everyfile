import EveryFileCore
import Foundation
import Testing

@Suite("Performance & Memory Release Gates")
struct PerformanceBenchmarkTests {
    @Test("1,000,000-entry SoA arena stays under 120 MB RAM")
    func oneMillionEntriesMemoryBudget() {
        let arena = FileIndexArena(estimatedCapacity: 1_000_000)
        let root = arena.appendEntry(name: "/", parentId: -1, flags: [.isDirectory])
        let dir = arena.appendEntry(name: "data", parentId: Int32(root), flags: [.isDirectory])

        var nameBuf = Array("file_0000000.swift".utf8)
        for i in 0..<999_998 {
            // Mutate digits in-place to avoid allocating 1M Swift Strings during benchmark setup
            var n = i
            for d in stride(from: 11, through: 5, by: -1) {
                nameBuf[d] = UInt8(48 + (n % 10))
                n /= 10
            }
            nameBuf.withUnsafeBufferPointer { ptr in
                _ = arena.appendEntry(
                    nameUTF8: ptr,
                    parentId: Int32(dir),
                    size: UInt64(i * 16),
                    dateModified: 1_765_000_000,
                    dateCreated: 1_765_000_000,
                    flags: [],
                    volumeId: 0
                )
            }
        }

        let megabytes = Double(arena.estimatedMemoryBytes) / (1024.0 * 1024.0)
        #expect(arena.count == 1_000_000)
        #expect(megabytes < 120.0, "Expected < 120 MB for 1M entries, got \(megabytes) MB")

        let parser = QueryParser()
        let evaluator = QueryEvaluator()
        let res = evaluator.search(node: parser.parse("ext:swift 9999"), in: arena)
        #expect(!res.matches.isEmpty)
        #if DEBUG
        #expect(res.elapsedMilliseconds < 1000.0, "Debug search took \(res.elapsedMilliseconds) ms")
        #else
        let maxMs = ProcessInfo.processInfo.environment["CI"] != nil ? 60.0 : 15.0
        #expect(res.elapsedMilliseconds < maxMs, "Release search took \(res.elapsedMilliseconds) ms (target < \(maxMs)ms)")
        #endif
    }
}
