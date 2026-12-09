import Foundation

/// Full Voidtools Everything 1.5 query lexer & recursive-descent parser.
/// Supports: whitespace (AND), `|` (OR), `!` (NOT), `<...>` grouping, `"..."` literals,
/// wildcards (`*`, `?`), modifiers (`case:`, `regex:`, `path:`, `folder:`, `file:`, `ww:`, `fuzzy:`, `no-*`),
/// and functions (`ext:`, `size:`, `dm:`, `dc:`, `len:`, `depth:`, `parent:`).
public struct QueryParser: Sendable {
    private let nowProvider: @Sendable () -> Date

    public init(nowProvider: @escaping @Sendable () -> Date = { Date() }) {
        self.nowProvider = nowProvider
    }

    private enum RawToken: Equatable {
        case pipe
        case openGroup
        case closeGroup
        case atom(String)
    }

    public func parse(_ input: String) -> QueryNode {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .all }
        let tokens = tokenize(trimmed)
        guard !tokens.isEmpty else { return .all }
        var index = 0
        let node = parseOr(tokens, &index)
        return node ?? .all
    }

    private func tokenize(_ input: String) -> [RawToken] {
        var tokens: [RawToken] = []
        let chars = Array(input)
        var i = 0
        let n = chars.count

        while i < n {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }
            if c == "|" {
                tokens.append(.pipe)
                i += 1
                continue
            }
            if c == "<" {
                tokens.append(.openGroup)
                i += 1
                continue
            }
            if c == ">" {
                tokens.append(.closeGroup)
                i += 1
                continue
            }

            var buf = ""
            var inQuotes = false
            while i < n {
                let ch = chars[i]
                if ch == "\"" {
                    inQuotes.toggle()
                    buf.append(ch)
                    i += 1
                    continue
                }
                if !inQuotes {
                    if ch.isWhitespace || ch == "|" {
                        break
                    }
                    // Allow < and > as comparison operators right after ':' (e.g. size:>10mb, dm:<2026-01-01)
                    if (ch == "<" || ch == ">") && !buf.hasSuffix(":") {
                        break
                    }
                }
                buf.append(ch)
                i += 1
            }
            if !buf.isEmpty {
                tokens.append(.atom(buf))
            }
        }
        return tokens
    }

    // Precedence: OR (|) binds looser than AND (whitespace), matching Everything 1.5 default OR > AND or standard grouping
    private func parseOr(_ tokens: [RawToken], _ index: inout Int) -> QueryNode? {
        guard var left = parseAnd(tokens, &index) else { return nil }
        var branches: [QueryNode] = [left]

        while index < tokens.count, tokens[index] == .pipe {
            index += 1
            if let right = parseAnd(tokens, &index) {
                branches.append(right)
            }
        }

        if branches.count == 1 {
            return left
        }
        left = .or(branches)
        return left
    }

    private func parseAnd(_ tokens: [RawToken], _ index: inout Int) -> QueryNode? {
        var factors: [QueryNode] = []
        while index < tokens.count {
            let tok = tokens[index]
            if tok == .pipe || tok == .closeGroup {
                break
            }
            if let item = parsePrimary(tokens, &index) {
                factors.append(item)
            } else {
                index += 1
            }
        }
        if factors.isEmpty { return nil }
        if factors.count == 1 { return factors[0] }
        return .and(factors)
    }

    private func parsePrimary(_ tokens: [RawToken], _ index: inout Int) -> QueryNode? {
        guard index < tokens.count else { return nil }
        switch tokens[index] {
        case .openGroup:
            index += 1
            let inner = parseOr(tokens, &index)
            if index < tokens.count, tokens[index] == .closeGroup {
                index += 1
            }
            return inner
        case .atom(let raw):
            index += 1
            return parseAtom(raw)
        case .pipe, .closeGroup:
            return nil
        }
    }

    private func parseAtom(_ raw: String) -> QueryNode {
        var str = raw
        var isNegated = false
        if str.hasPrefix("!") && str.count > 1 {
            isNegated = true
            str.removeFirst()
        }

        var modifiers = QueryModifiers()
        var remainder = str

        // Peel off known modifiers (case:, nocase:, no-case:, regex:, path:, folder:, file:, ww:, wholeword:, diacritics:, fuzzy:)
        while let colonIdx = remainder.firstIndex(of: ":") {
            let prefix = String(remainder[..<colonIdx]).lowercased()
            let afterColon = String(remainder[remainder.index(after: colonIdx)...])

            if applyModifier(prefix, to: &modifiers) {
                remainder = afterColon
                continue
            }

            if let fn = parseFunction(name: prefix, value: stripQuotes(afterColon)) {
                let node: QueryNode = .function(fn, modifiers: modifiers)
                return isNegated ? .not(node) : node
            }

            // Unknown prefix before colon -> treat entire remainder as literal text
            break
        }

        let wasQuoted = remainder.count >= 2 && remainder.hasPrefix("\"") && remainder.hasSuffix("\"")
        if wasQuoted && modifiers.fuzzy == nil {
            modifiers.fuzzy = false
        }
        let cleanText = stripQuotes(remainder)
        let node: QueryNode = .term(text: cleanText, modifiers: modifiers)
        return isNegated ? .not(node) : node
    }

    private func applyModifier(_ name: String, to modifiers: inout QueryModifiers) -> Bool {
        switch name {
        case "case": modifiers.caseSensitive = true; return true
        case "nocase", "no-case": modifiers.caseSensitive = false; return true
        case "regex": modifiers.regex = true; return true
        case "noregex", "no-regex": modifiers.regex = false; return true
        case "path": modifiers.matchPath = true; return true
        case "nopath", "no-path": modifiers.matchPath = false; return true
        case "folder", "folders": modifiers.foldersOnly = true; return true
        case "file", "files": modifiers.filesOnly = true; return true
        case "ww", "wholeword", "wholewords": modifiers.wholeWord = true; return true
        case "noww", "no-ww", "no-wholeword", "no-wholewords": modifiers.wholeWord = false; return true
        case "diacritics": modifiers.diacritics = true; return true
        case "nodiacritics", "no-diacritics": modifiers.diacritics = false; return true
        case "fuzzy": modifiers.fuzzy = true; return true
        case "nofuzzy", "no-fuzzy": modifiers.fuzzy = false; return true
        default: return false
        }
    }

    private func parseFunction(name: String, value: String) -> QueryFunction? {
        switch name {
        case "ext", "extension":
            let parts = value
                .split(separator: ";")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }
                .filter { !$0.isEmpty }
            return .ext(Set(parts))
        case "size":
            if let c = parseSizeConstraint(value) {
                return .size(c)
            }
            return nil
        case "dm", "datemodified", "date-modified":
            if let c = parseDateConstraint(value) {
                return .dateModified(c)
            }
            return nil
        case "dc", "datecreated", "date-created":
            if let c = parseDateConstraint(value) {
                return .dateCreated(c)
            }
            return nil
        case "len":
            if let c = parseIntConstraint(value) {
                return .length(c)
            }
            return nil
        case "depth", "parents":
            if let c = parseIntConstraint(value) {
                return .depth(c)
            }
            return nil
        case "parent":
            let normalized = value.hasSuffix("/") && value.count > 1 ? String(value.dropLast()) : value
            return .parent(normalized)
        case "content":
            return value.isEmpty ? nil : .content(value)
        case "dupe", "namedupe", "name-dupe":
            return .dupe(.name)
        case "sizedupe", "size-dupe":
            return .dupe(.size)
        case "sha256dupe", "sha256-dupe", "hashdupe", "contentdupe":
            return .dupe(.sha256)
        case "width", "w":
            if let c = parseIntConstraint(value) { return .width(c) }
            return nil
        case "height", "h":
            if let c = parseIntConstraint(value) { return .height(c) }
            return nil
        case "duration", "length-sec":
            if let c = parseDurationConstraint(value) { return .duration(c) }
            return nil
        default:
            return nil
        }
    }

    private func stripQuotes(_ s: String) -> String {
        if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private func parseSizeConstraint(_ raw: String) -> NumericConstraint<UInt64>? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if s == "empty" { return .equal(0) }
        if s == "tiny" { return .range(1, 10 * 1024) }
        if s == "small" { return .range(10 * 1024, 100 * 1024) }
        if s == "medium" { return .range(100 * 1024, 1024 * 1024) }
        if s == "large" { return .range(1024 * 1024, 16 * 1024 * 1024) }
        if s == "huge" { return .range(16 * 1024 * 1024, 128 * 1024 * 1024) }
        if s == "gigantic" { return .greater(128 * 1024 * 1024) }

        if let rangeSep = s.range(of: "..") {
            let lhs = String(s[..<rangeSep.lowerBound])
            let rhs = String(s[rangeSep.upperBound...])
            if let lo = parseByteSize(lhs), let hi = parseByteSize(rhs) {
                return .range(min(lo, hi), max(lo, hi))
            }
            return nil
        }
        if s.hasPrefix(">="), let v = parseByteSize(String(s.dropFirst(2))) { return .greaterOrEqual(v) }
        if s.hasPrefix("<="), let v = parseByteSize(String(s.dropFirst(2))) { return .lessOrEqual(v) }
        if s.hasPrefix(">"), let v = parseByteSize(String(s.dropFirst())) { return .greater(v) }
        if s.hasPrefix("<"), let v = parseByteSize(String(s.dropFirst())) { return .less(v) }
        if let v = parseByteSize(s) { return .equal(v) }
        return nil
    }

    private func parseByteSize(_ raw: String) -> UInt64? {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !s.isEmpty else { return nil }
        let suffixes: [(String, Double)] = [
            ("tb", 1024.0 * 1024.0 * 1024.0 * 1024.0),
            ("gb", 1024.0 * 1024.0 * 1024.0),
            ("mb", 1024.0 * 1024.0),
            ("kb", 1024.0),
            ("t", 1024.0 * 1024.0 * 1024.0 * 1024.0),
            ("g", 1024.0 * 1024.0 * 1024.0),
            ("m", 1024.0 * 1024.0),
            ("k", 1024.0),
            ("b", 1.0)
        ]
        for (suffix, mult) in suffixes {
            if s.hasSuffix(suffix) {
                let numStr = String(s.dropLast(suffix.count))
                if let val = Double(numStr), val >= 0 {
                    return UInt64(val * mult)
                }
                return nil
            }
        }
        if let val = UInt64(s) { return val }
        return nil
    }

    private func parseDurationConstraint(_ raw: String) -> NumericConstraint<Int>? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        func toSeconds(_ part: String) -> Int? {
            if part.hasSuffix("h"), let v = Int(part.dropLast()) { return v * 3600 }
            if part.hasSuffix("m"), let v = Int(part.dropLast()) { return v * 60 }
            if part.hasSuffix("s"), let v = Int(part.dropLast()) { return v }
            return Int(part)
        }
        if let sep = s.range(of: "..") {
            if let lo = toSeconds(String(s[..<sep.lowerBound])), let hi = toSeconds(String(s[sep.upperBound...])) {
                return .range(min(lo, hi), max(lo, hi))
            }
            return nil
        }
        if s.hasPrefix(">="), let v = toSeconds(String(s.dropFirst(2))) { return .greaterOrEqual(v) }
        if s.hasPrefix("<="), let v = toSeconds(String(s.dropFirst(2))) { return .lessOrEqual(v) }
        if s.hasPrefix(">"), let v = toSeconds(String(s.dropFirst())) { return .greater(v) }
        if s.hasPrefix("<"), let v = toSeconds(String(s.dropFirst())) { return .less(v) }
        if let v = toSeconds(s) { return .equal(v) }
        return nil
    }

    private func parseIntConstraint(_ raw: String) -> NumericConstraint<Int>? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if let sep = s.range(of: "..") {
            if let lo = Int(s[..<sep.lowerBound]), let hi = Int(s[sep.upperBound...]) {
                return .range(min(lo, hi), max(lo, hi))
            }
            return nil
        }
        if s.hasPrefix(">="), let v = Int(s.dropFirst(2)) { return .greaterOrEqual(v) }
        if s.hasPrefix("<="), let v = Int(s.dropFirst(2)) { return .lessOrEqual(v) }
        if s.hasPrefix(">"), let v = Int(s.dropFirst()) { return .greater(v) }
        if s.hasPrefix("<"), let v = Int(s.dropFirst()) { return .less(v) }
        if let v = Int(s) { return .equal(v) }
        return nil
    }

    private func parseDateConstraint(_ raw: String) -> NumericConstraint<Int64>? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        let now = nowProvider()
        let cal = Calendar.current

        if s == "today" {
            let start = Int64(cal.startOfDay(for: now).timeIntervalSince1970)
            return .greaterOrEqual(start)
        }
        if s == "yesterday" {
            let todayStart = cal.startOfDay(for: now)
            guard let yStart = cal.date(byAdding: .day, value: -1, to: todayStart) else { return nil }
            return .range(Int64(yStart.timeIntervalSince1970), Int64(todayStart.timeIntervalSince1970) - 1)
        }
        if s == "thisweek" || s == "pastweek" {
            return .greaterOrEqual(Int64(now.timeIntervalSince1970) - 7 * 86_400)
        }
        if s == "thismonth" || s == "pastmonth" {
            return .greaterOrEqual(Int64(now.timeIntervalSince1970) - 30 * 86_400)
        }
        if s == "thisyear" || s == "pastyear" {
            return .greaterOrEqual(Int64(now.timeIntervalSince1970) - 365 * 86_400)
        }

        // Relative durations: 7d, 24h, 30m, 2w, 1y
        if let last = s.last, let qty = Int64(s.dropLast()), qty > 0 {
            let unitSeconds: Int64? = switch last {
            case "m": 60
            case "h": 3600
            case "d": 86_400
            case "w": 7 * 86_400
            case "y": 365 * 86_400
            default: nil
            }
            if let unit = unitSeconds {
                return .greaterOrEqual(Int64(now.timeIntervalSince1970) - qty * unit)
            }
        }

        if let sep = s.range(of: "..") {
            let lhs = String(s[..<sep.lowerBound])
            let rhs = String(s[sep.upperBound...])
            if let lo = parseDateBounds(lhs)?.0, let hi = parseDateBounds(rhs)?.1 {
                return .range(min(lo, hi), max(lo, hi))
            }
            return nil
        }

        if s.hasPrefix(">="), let b = parseDateBounds(String(s.dropFirst(2))) { return .greaterOrEqual(b.0) }
        if s.hasPrefix("<="), let b = parseDateBounds(String(s.dropFirst(2))) { return .lessOrEqual(b.1) }
        if s.hasPrefix(">"), let b = parseDateBounds(String(s.dropFirst())) { return .greater(b.1) }
        if s.hasPrefix("<"), let b = parseDateBounds(String(s.dropFirst())) { return .less(b.0) }
        if let b = parseDateBounds(s) { return .range(b.0, b.1) }
        return nil
    }

    private func parseDateBounds(_ s: String) -> (Int64, Int64)? {
        let parts = s.split(separator: "-").compactMap { Int($0) }
        let cal = Calendar.current
        if parts.count == 3 {
            var comps = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard let start = cal.date(from: comps) else { return nil }
            comps.day = parts[2] + 1
            let end = (cal.date(from: comps) ?? start.addingTimeInterval(86_400)).timeIntervalSince1970 - 1
            return (Int64(start.timeIntervalSince1970), Int64(end))
        }
        if parts.count == 2 {
            let startComps = DateComponents(year: parts[0], month: parts[1], day: 1)
            guard let start = cal.date(from: startComps),
                  let nextMonth = cal.date(byAdding: .month, value: 1, to: start) else { return nil }
            return (Int64(start.timeIntervalSince1970), Int64(nextMonth.timeIntervalSince1970) - 1)
        }
        if parts.count == 1 && parts[0] >= 1970 && parts[0] <= 2200 {
            let startComps = DateComponents(year: parts[0], month: 1, day: 1)
            guard let start = cal.date(from: startComps),
                  let nextYear = cal.date(byAdding: .year, value: 1, to: start) else { return nil }
            return (Int64(start.timeIntervalSince1970), Int64(nextYear.timeIntervalSince1970) - 1)
        }
        return nil
    }
}
