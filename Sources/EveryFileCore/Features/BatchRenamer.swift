import Foundation
import Synchronization

public struct BatchRenameSpec: Sendable, Codable, Equatable {
    /// Regex or literal find pattern applied to filename (optional).
    public var findPattern: String
    /// Replacement string for `findPattern`, or full template when `findPattern` is empty.
    /// Supported tokens: `{name}` (stem), `{ext}` (extension with dot if non-empty),
    /// `{num}` / `{num:03}` (1-based counter), `{parent}`, `{date}` (YYYY-MM-DD),
    /// `{upper}`, `{lower}`.
    public var replaceTemplate: String
    public var useRegex: Bool
    public var caseSensitive: Bool
    public var startNumber: Int

    public init(
        findPattern: String = "",
        replaceTemplate: String = "{name}{ext}",
        useRegex: Bool = false,
        caseSensitive: Bool = false,
        startNumber: Int = 1
    ) {
        self.findPattern = findPattern
        self.replaceTemplate = replaceTemplate
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.startNumber = startNumber
    }
}

public enum RenameConflict: String, Sendable, Codable, Equatable {
    case none
    case unchanged
    case emptyName
    case invalidCharacters
    case duplicateTarget
    case destinationExists
}

public struct RenamePreviewItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { sourcePath }
    public let sourcePath: String
    public let destinationPath: String
    public let originalName: String
    public let newName: String
    public let conflict: RenameConflict

    public var isActionable: Bool {
        conflict == .none && sourcePath != destinationPath
    }
}

public struct BatchRenameTransaction: Sendable, Codable, Equatable {
    public let timestamp: Date
    public let operations: [(source: String, destination: String)]

    private enum CodingKeys: String, CodingKey {
        case timestamp, pairs
    }

    private struct Pair: Codable {
        let source: String
        let destination: String
    }

    public init(timestamp: Date = Date(), operations: [(source: String, destination: String)]) {
        self.timestamp = timestamp
        self.operations = operations
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try c.decode(Date.self, forKey: .timestamp)
        let pairs = try c.decode([Pair].self, forKey: .pairs)
        self.operations = pairs.map { ($0.source, $0.destination) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(operations.map { Pair(source: $0.source, destination: $0.destination) }, forKey: .pairs)
    }

    public static func == (lhs: BatchRenameTransaction, rhs: BatchRenameTransaction) -> Bool {
        lhs.timestamp == rhs.timestamp &&
        lhs.operations.count == rhs.operations.count &&
        zip(lhs.operations, rhs.operations).allSatisfy { $0.source == $1.source && $0.destination == $1.destination }
    }
}

public enum BatchRenameError: Error, LocalizedError, Sendable {
    case hasConflicts([RenamePreviewItem])
    case nothingToUndo
    case moveFailed(source: String, destination: String, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .hasConflicts(let items):
            return "Cannot rename: \(items.count) item(s) have conflicts."
        case .nothingToUndo:
            return "No batch rename operation to undo."
        case .moveFailed(let src, let dst, let err):
            return "Failed moving \(src) -> \(dst): \(err)"
        }
    }
}

/// Multi-file batch renamer with regex/token templating, dry-run collision checking,
/// two-phase atomic execution, and a full Undo stack (v1.2).
public final class BatchRenamer: Sendable {
    private let undoStack = Mutex<[BatchRenameTransaction]>([])

    public init() {}

    public var canUndo: Bool {
        undoStack.withLock { !$0.isEmpty }
    }

    public var undoCount: Int {
        undoStack.withLock { $0.count }
    }

    public func preview(paths: [String], spec: BatchRenameSpec) -> [RenamePreviewItem] {
        let fm = FileManager.default
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let todayStr = dateFormatter.string(from: Date())

        let compiledRegex: NSRegularExpression?
        if spec.useRegex && !spec.findPattern.isEmpty {
            let opts: NSRegularExpression.Options = spec.caseSensitive ? [] : [.caseInsensitive]
            compiledRegex = try? NSRegularExpression(pattern: spec.findPattern, options: opts)
        } else {
            compiledRegex = nil
        }

        let sourceSet = Set(paths)
        var rawDestinations: [(src: String, dst: String, origName: String, newName: String)] = []
        rawDestinations.reserveCapacity(paths.count)

        for (index, srcPath) in paths.enumerated() {
            let url = URL(fileURLWithPath: srcPath)
            let parentURL = url.deletingLastPathComponent()
            let origName = url.lastPathComponent
            let ext = url.pathExtension
            let stem = ext.isEmpty ? origName : String(origName.dropLast(ext.count + 1))
            let parentName = parentURL.lastPathComponent
            let number = spec.startNumber + index

            let expandedTemplate = expandTokens(
                spec.replaceTemplate,
                stem: stem,
                ext: ext,
                origName: origName,
                parentName: parentName,
                date: todayStr,
                number: number
            )

            let candidateName: String
            if spec.findPattern.isEmpty {
                candidateName = expandedTemplate
            } else if let regex = compiledRegex {
                let range = NSRange(origName.startIndex..<origName.endIndex, in: origName)
                candidateName = regex.stringByReplacingMatches(
                    in: origName,
                    options: [],
                    range: range,
                    withTemplate: expandedTemplate
                )
            } else {
                let compareOpts: String.CompareOptions = spec.caseSensitive ? [] : [.caseInsensitive]
                candidateName = origName.replacingOccurrences(
                    of: spec.findPattern,
                    with: expandedTemplate,
                    options: compareOpts
                )
            }

            let dstPath = parentURL.appendingPathComponent(candidateName).path
            rawDestinations.append((srcPath, dstPath, origName, candidateName))
        }

        var targetCounts: [String: Int] = [:]
        for item in rawDestinations {
            targetCounts[item.dst.lowercased(), default: 0] += 1
        }

        return rawDestinations.map { item in
            let conflict: RenameConflict
            if item.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                conflict = .emptyName
            } else if item.newName.contains("/") || item.newName.contains("\0") {
                conflict = .invalidCharacters
            } else if item.src == item.dst {
                conflict = .unchanged
            } else if (targetCounts[item.dst.lowercased()] ?? 0) > 1 {
                conflict = .duplicateTarget
            } else if !sourceSet.contains(item.dst) && fm.fileExists(atPath: item.dst) {
                conflict = .destinationExists
            } else {
                conflict = .none
            }
            return RenamePreviewItem(
                sourcePath: item.src,
                destinationPath: item.dst,
                originalName: item.origName,
                newName: item.newName,
                conflict: conflict
            )
        }
    }

    @discardableResult
    public func execute(_ previewItems: [RenamePreviewItem]) throws -> BatchRenameTransaction {
        let blocking = previewItems.filter {
            $0.conflict != .none && $0.conflict != .unchanged
        }
        guard blocking.isEmpty else {
            throw BatchRenameError.hasConflicts(blocking)
        }

        let actionable = previewItems.filter(\.isActionable)
        guard !actionable.isEmpty else {
            return BatchRenameTransaction(operations: [])
        }

        let fm = FileManager.default
        let nonce = UUID().uuidString.prefix(8)

        // Two-phase move prevents A -> B, B -> A cycle collisions and case-only APFS renames
        var staged: [(temp: String, final: String, original: String)] = []
        do {
            for (idx, item) in actionable.enumerated() {
                let parent = URL(fileURLWithPath: item.sourcePath).deletingLastPathComponent()
                let tempPath = parent.appendingPathComponent(".everyfile-rename-\(nonce)-\(idx)").path
                try fm.moveItem(atPath: item.sourcePath, toPath: tempPath)
                staged.append((temp: tempPath, final: item.destinationPath, original: item.sourcePath))
            }

            var completed: [(source: String, destination: String)] = []
            for step in staged {
                try fm.moveItem(atPath: step.temp, toPath: step.final)
                completed.append((source: step.original, destination: step.final))
            }

            let tx = BatchRenameTransaction(operations: completed)
            undoStack.withLock { $0.append(tx) }
            return tx
        } catch {
            // Rollback any staged temp files back to original paths
            for step in staged {
                if fm.fileExists(atPath: step.temp) {
                    try? fm.moveItem(atPath: step.temp, toPath: step.original)
                }
            }
            throw BatchRenameError.moveFailed(
                source: actionable.first?.sourcePath ?? "",
                destination: actionable.first?.destinationPath ?? "",
                underlying: error.localizedDescription
            )
        }
    }

    @discardableResult
    public func undoLast() throws -> BatchRenameTransaction {
        guard let last = undoStack.withLock({ $0.popLast() }) else {
            throw BatchRenameError.nothingToUndo
        }
        let fm = FileManager.default
        let nonce = UUID().uuidString.prefix(8)
        var staged: [(temp: String, original: String)] = []
        for (idx, op) in last.operations.enumerated() {
            let parent = URL(fileURLWithPath: op.destination).deletingLastPathComponent()
            let tempPath = parent.appendingPathComponent(".everyfile-undo-\(nonce)-\(idx)").path
            try fm.moveItem(atPath: op.destination, toPath: tempPath)
            staged.append((temp: tempPath, original: op.source))
        }
        for step in staged {
            try fm.moveItem(atPath: step.temp, toPath: step.original)
        }
        return last
    }

    private func expandTokens(
        _ template: String,
        stem: String,
        ext: String,
        origName: String,
        parentName: String,
        date: String,
        number: Int
    ) -> String {
        var out = template
        out = out.replacingOccurrences(of: "{name}", with: stem)
        out = out.replacingOccurrences(of: "{ext}", with: ext.isEmpty ? "" : ".\(ext)")
        out = out.replacingOccurrences(of: "{upper}", with: origName.uppercased())
        out = out.replacingOccurrences(of: "{lower}", with: origName.lowercased())
        out = out.replacingOccurrences(of: "{parent}", with: parentName)
        out = out.replacingOccurrences(of: "{date}", with: date)
        out = out.replacingOccurrences(of: "{num}", with: "\(number)")

        // Handle padded counters like {num:03}, {num:04}
        if let regex = try? NSRegularExpression(pattern: "\\{num:0*(\\d+)\\}") {
            while let match = regex.firstMatch(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out)),
                  let fullRange = Range(match.range, in: out),
                  let widthRange = Range(match.range(at: 1), in: out),
                  let width = Int(out[widthRange]) {
                let formatted = String(format: "%0\(width)d", number)
                out.replaceSubrange(fullRange, with: formatted)
            }
        }
        return out
    }
}
