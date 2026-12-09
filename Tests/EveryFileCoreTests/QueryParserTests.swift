import EveryFileCore
import Foundation
import Testing

@Suite("Everything 1.5 QueryParser")
struct QueryParserTests {
    private let parser = QueryParser()

    @Test("Parses empty query as .all")
    func emptyQuery() {
        #expect(parser.parse("   ") == .all)
    }

    @Test("Parses AND, OR, NOT, and grouping precedence")
    func booleanAndGrouping() {
        let node = parser.parse("ext:pdf <invoice | receipt> !draft")
        guard case .and(let items) = node else {
            Issue.record("Expected top-level .and, got \(node)")
            return
        }
        #expect(items.count == 3)
        if case .function(.ext(let exts), _) = items[0] {
            #expect(exts == ["pdf"])
        } else {
            Issue.record("Expected ext:pdf")
        }
        if case .or(let branches) = items[1] {
            #expect(branches.count == 2)
        } else {
            Issue.record("Expected <invoice | receipt> to parse as .or")
        }
        if case .not(.term(let text, _)) = items[2] {
            #expect(text == "draft")
        } else {
            Issue.record("Expected !draft")
        }
    }

    @Test("Parses chained modifiers and functions")
    func modifiersAndFunctions() {
        let node = parser.parse("case:ww:path:FooBar size:>10mb ext:swift;md;rs")
        guard case .and(let items) = node else {
            Issue.record("Expected .and")
            return
        }
        #expect(items.count == 3)
        if case .term(let text, let mods) = items[0] {
            #expect(text == "FooBar")
            #expect(mods.caseSensitive == true)
            #expect(mods.wholeWord == true)
            #expect(mods.matchPath == true)
        } else {
            Issue.record("Expected modified term")
        }
        if case .function(.size(let constraint), _) = items[1] {
            #expect(constraint == .greater(10 * 1024 * 1024))
        } else {
            Issue.record("Expected size:>10mb")
        }
        if case .function(.ext(let exts), _) = items[2] {
            #expect(exts == ["swift", "md", "rs"])
        } else {
            Issue.record("Expected ext:swift;md;rs")
        }
    }

    @Test("Parses quoted literal phrases with spaces")
    func quotedPhrase() {
        let node = parser.parse("\"annual report 2026\"")
        if case .term(let text, _) = node {
            #expect(text == "annual report 2026")
        } else {
            Issue.record("Expected literal phrase term")
        }
    }
}
