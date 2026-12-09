import EveryFileCore
import Foundation
import Testing

@Suite("QueryEvaluator")
struct QueryEvaluatorTests {
    private func makeSampleArena() -> FileIndexArena {
        let arena = FileIndexArena(estimatedCapacity: 32)
        let now = Int64(Date().timeIntervalSince1970)
        let old = now - 60 * 86_400

        let root = arena.appendEntry(name: "/work", parentId: -1, flags: [.isDirectory])
        let docs = arena.appendEntry(name: "docs", parentId: Int32(root), flags: [.isDirectory])
        _ = arena.appendEntry(name: "invoice_2026.pdf", parentId: Int32(docs), size: 5_000_000, dateModified: now)
        _ = arena.appendEntry(name: "invoice_draft.pdf", parentId: Int32(docs), size: 500_000, dateModified: now)
        _ = arena.appendEntry(name: "receipt_01.pdf", parentId: Int32(docs), size: 120_000, dateModified: old)
        _ = arena.appendEntry(name: "MainViewController.swift", parentId: Int32(root), size: 18_432, dateModified: now)
        _ = arena.appendEntry(name: "README.md", parentId: Int32(root), size: 2_048, dateModified: old)
        return arena
    }

    @Test("Evaluates combined Everything 1.5 query")
    func combinedQuery() {
        let arena = makeSampleArena()
        let parser = QueryParser()
        let evaluator = QueryEvaluator()

        let ast = parser.parse("ext:pdf <invoice | receipt> !draft")
        let res = evaluator.search(node: ast, in: arena)
        let names = res.matches.map { arena.name(of: $0) }
        #expect(names == ["invoice_2026.pdf", "receipt_01.pdf"])
    }

    @Test("Evaluates size, dateModified, wildcard, regex, and fuzzy modifiers")
    func advancedModifiersAndFunctions() {
        let arena = makeSampleArena()
        let parser = QueryParser()
        let evaluator = QueryEvaluator()

        let big = evaluator.search(node: parser.parse("size:>1mb"), in: arena)
        #expect(big.matches.map { arena.name(of: $0) } == ["invoice_2026.pdf"])

        let recent = evaluator.search(node: parser.parse("file: dm:7d"), in: arena)
        #expect(recent.matches.count == 3)

        let wild = evaluator.search(node: parser.parse("invoice_*.pdf"), in: arena)
        #expect(wild.matches.count == 2)

        let rx = evaluator.search(node: parser.parse("regex:^receipt_\\d+\\.pdf$"), in: arena)
        #expect(rx.matches.map { arena.name(of: $0) } == ["receipt_01.pdf"])

        let fuzzy = evaluator.search(node: parser.parse("fuzzy:mvc.swift"), in: arena)
        #expect(fuzzy.matches.map { arena.name(of: $0) } == ["MainViewController.swift"])
    }

    @Test("Default fuzzy search matches subsequences and ranks best hits first")
    func defaultFuzzyAndRelevanceRanking() {
        let arena = FileIndexArena(estimatedCapacity: 16)
        let root = arena.appendEntry(name: "/src", parentId: -1, flags: [.isDirectory])
        _ = arena.appendEntry(name: "a_very_long_unrelated_q_f_h_u_d_helper.swift", parentId: Int32(root))
        _ = arena.appendEntry(name: "QuickFindHUDController.swift", parentId: Int32(root))
        _ = arena.appendEntry(name: "qfhud.swift", parentId: Int32(root))
        _ = arena.appendEntry(name: "qfhud", parentId: Int32(root))

        let parser = QueryParser()
        let evaluator = QueryEvaluator()

        // Fuzzy is ON by default — no prefix needed
        let res = evaluator.search(node: parser.parse("qfhud"), in: arena)
        let names = res.matches.map { arena.name(of: $0) }
        #expect(names.count == 4)
        #expect(names[0] == "qfhud") // Exact match first
        #expect(names[1] == "qfhud.swift") // Prefix match second
        #expect(names[2] == "QuickFindHUDController.swift") // CamelCase boundary match third
        #expect(names[3] == "a_very_long_unrelated_q_f_h_u_d_helper.swift") // Loose scattered match last

        // Quoted string disables fuzzy for exact substring matching
        let quoted = evaluator.search(node: parser.parse("\"qfhud\""), in: arena)
        #expect(quoted.matches.count == 2)
    }
}
