import Foundation
import Synchronization

/// Parallel multi-core query evaluator over `FileIndexArena` with generation-token cancellation.
/// Zero-ARC hot loop: captures raw `UnsafeBufferPointer` views and pre-pinned needle buffers ONCE per search.
public final class QueryEvaluator: Sendable {
    private let generation = Atomic<UInt64>(0)

    public init() {}

    public func nextGeneration() -> UInt64 {
        generation.wrappingAdd(1, ordering: .relaxed).newValue
    }

    public func currentGeneration() -> UInt64 {
        generation.load(ordering: .relaxed)
    }

    private struct ArenaRawView: @unchecked Sendable {
        let arena: FileIndexArena
        let nameBytes: UnsafeBufferPointer<UInt8>
        let nameOffsets: UnsafeBufferPointer<UInt32>
        let sizesCompact: UnsafeBufferPointer<UInt32>
        let datesModified: UnsafeBufferPointer<UInt32>
        let datesCreated: UnsafeBufferPointer<UInt32>
        let extensionIds: UnsafeBufferPointer<UInt16>
        let flags: UnsafeBufferPointer<UInt8>

        @inline(__always)
        func nameLength(_ i: Int) -> Int {
            Int(nameOffsets[i + 1] &- nameOffsets[i])
        }

        @inline(__always)
        func fileSize(_ i: Int) -> UInt64 {
            let s = sizesCompact[i]
            return s == UInt32.max ? arena.size(of: i) : UInt64(s)
        }
    }

    /// Reference-counted once outside the hot loop; owns pinned byte buffers so workers do zero ARC work.
    private final class PinnedBytes: @unchecked Sendable {
        let ptr: UnsafeMutableBufferPointer<UInt8>
        init(_ bytes: [UInt8]) {
            let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(1, bytes.count))
            for i in 0..<bytes.count { buf[i] = bytes[i] }
            self.ptr = UnsafeMutableBufferPointer(start: buf.baseAddress, count: bytes.count)
        }
        deinit {
            ptr.deallocate()
        }
    }

    private enum CompiledOp: @unchecked Sendable {
        case all
        case never
        case not(Int) // index into ops array
        case and(start: Int, count: Int)
        case or(start: Int, count: Int)
        case extSingle(UInt16, foldersOnly: Bool, filesOnly: Bool)
        case extSet(Set<UInt16>, foldersOnly: Bool, filesOnly: Bool)
        case size(NumericConstraint<UInt64>, foldersOnly: Bool, filesOnly: Bool)
        case dateModified(NumericConstraint<Int64>, foldersOnly: Bool, filesOnly: Bool)
        case dateCreated(NumericConstraint<Int64>, foldersOnly: Bool, filesOnly: Bool)
        case length(NumericConstraint<Int>, foldersOnly: Bool, filesOnly: Bool)
        case depth(NumericConstraint<Int>, foldersOnly: Bool, filesOnly: Bool)
        case parent(String, foldersOnly: Bool, filesOnly: Bool)
        case content(needle: String, caseSensitive: Bool, spotlightHits: Set<String>, foldersOnly: Bool, filesOnly: Bool)
        case entryIdSet(Set<UInt32>, foldersOnly: Bool, filesOnly: Bool)
        case width(NumericConstraint<Int>, foldersOnly: Bool, filesOnly: Bool)
        case height(NumericConstraint<Int>, foldersOnly: Bool, filesOnly: Bool)
        case duration(NumericConstraint<Int>, foldersOnly: Bool, filesOnly: Bool)
        case substring(ptr: UnsafeBufferPointer<UInt8>, caseSensitive: Bool, matchPath: Bool, wholeWord: Bool, foldersOnly: Bool, filesOnly: Bool)
        case wildcard(ptr: UnsafeBufferPointer<UInt8>, caseSensitive: Bool, matchPath: Bool, foldersOnly: Bool, filesOnly: Bool)
        case regex(NSRegularExpression, matchPath: Bool, foldersOnly: Bool, filesOnly: Bool)
        case fuzzy(ptr: UnsafeBufferPointer<UInt8>, matchPath: Bool, foldersOnly: Bool, filesOnly: Bool)
        case folderOrFileOnly(foldersOnly: Bool, filesOnly: Bool)
    }

    private final class CompiledProgram: @unchecked Sendable {
        var ops: [CompiledOp] = []
        var childIndices: [Int] = []
        var pinned: [PinnedBytes] = []
        var fuzzyNeedles: [UnsafeBufferPointer<UInt8>] = []
        var rootIndex: Int = 0
    }

    private struct ProgramRawView: @unchecked Sendable {
        let ops: UnsafeBufferPointer<CompiledOp>
        let childIndices: UnsafeBufferPointer<Int>
        let rootIndex: Int
    }

    public func search(
        node: QueryNode,
        in arena: FileIndexArena,
        options: GlobalSearchOptions = GlobalSearchOptions(),
        sort: SortSpec = SortSpec(),
        limit: Int? = nil,
        generationToken: UInt64? = nil
    ) -> SearchResponse {
        let start = ContinuousClock.now
        let token = generationToken ?? nextGeneration()
        let count = arena.count
        guard count > 0 else {
            return SearchResponse(matches: [], totalIndexed: 0, elapsedMilliseconds: 0)
        }

        let program = CompiledProgram()
        program.rootIndex = compile(node, into: program, arena: arena, options: options)

        let includeOmitted = options.includeOmitted
        let deletedBit = EntryFlags.isDeleted.rawValue
        let omittedBit = EntryFlags.isOmitted.rawValue

        // Fast path: empty browse query with a display limit avoids allocating/sorting millions of IDs
        if case .all = node, let lim = limit, lim < count {
            var quick: [UInt32] = []
            quick.reserveCapacity(lim)
            arena.flags.withUnsafeBufferPointer { flagBuf in
                for i in 0..<count {
                    let f = flagBuf[i]
                    if (f & deletedBit) != 0 { continue }
                    if !includeOmitted && (f & omittedBit) != 0 { continue }
                    quick.append(UInt32(i))
                    if quick.count >= lim { break }
                }
            }
            sortMatches(&quick, arena: arena, sort: sort)
            let elapsed = ContinuousClock.now - start
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            return SearchResponse(matches: quick, totalIndexed: count, elapsedMilliseconds: ms)
        }

        let workerCount = count >= 32_768 ? max(1, min(ProcessInfo.processInfo.activeProcessorCount, 12)) : 1
        let chunkSize = (count + workerCount - 1) / workerCount

        let partialResults = Mutex<[[UInt32]]>(Array(repeating: [], count: workerCount))
        let cancelledFlag = Atomic<Bool>(false)

        withExtendedLifetime(program) {
            program.ops.withUnsafeBufferPointer { opsBuf in
                program.childIndices.withUnsafeBufferPointer { childBuf in
                    let progView = ProgramRawView(ops: opsBuf, childIndices: childBuf, rootIndex: program.rootIndex)

                    arena.nameBytes.withUnsafeBufferPointer { nameBuf in
                        arena.nameOffsets.withUnsafeBufferPointer { offsetBuf in
                            arena.sizesCompact.withUnsafeBufferPointer { sizeBuf in
                                arena.datesModified.withUnsafeBufferPointer { dmBuf in
                                    arena.datesCreated.withUnsafeBufferPointer { dcBuf in
                                        arena.extensionIds.withUnsafeBufferPointer { extBuf in
                                            arena.flags.withUnsafeBufferPointer { flagBuf in
                                                let view = ArenaRawView(
                                                    arena: arena,
                                                    nameBytes: nameBuf,
                                                    nameOffsets: offsetBuf,
                                                    sizesCompact: sizeBuf,
                                                    datesModified: dmBuf,
                                                    datesCreated: dcBuf,
                                                    extensionIds: extBuf,
                                                    flags: flagBuf
                                                )

                                                        if workerCount == 1 {
                                                            var local: [UInt32] = []
                                                            local.reserveCapacity(min(count, 4096))
                                                            for i in 0..<count {
                                                                if (i & 4095) == 0 && generation.load(ordering: .relaxed) != token {
                                                                    cancelledFlag.store(true, ordering: .relaxed)
                                                                    break
                                                                }
                                                                let f = view.flags[i]
                                                                if (f & deletedBit) != 0 { continue }
                                                                if !includeOmitted && (f & omittedBit) != 0 { continue }
                                                                if evalOp(progView.rootIndex, entryIndex: i, view: view, prog: progView) {
                                                                    local.append(UInt32(i))
                                                                }
                                                            }
                                                            partialResults.withLock { $0[0] = local }
                                                        } else {
                                                            // Specialized monomorphic fast path for single-term filename fuzzy search (zero enum dispatch across 10M entries)
                                                            let rootOp = progView.ops[progView.rootIndex]
                                                            if case .fuzzy(_, let matchPath, let foldersOnly, let filesOnly) = rootOp, !matchPath, !foldersOnly, !filesOnly {
                                                                let skipMask: UInt8 = includeOmitted ? deletedBit : (deletedBit | omittedBit)
                                                                DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                                                                    guard case .fuzzy(let needle, _, _, _) = progView.ops[progView.rootIndex] else { return }
                                                                    let nameBase = view.nameBytes.baseAddress
                                                                    let lo = worker * chunkSize
                                                                    let hi = min(count, lo + chunkSize)
                                                                    guard lo < hi else { return }

                                                                    var local: [UInt32] = []
                                                                    local.reserveCapacity(512)
                                                                    var i = lo
                                                                    while i < hi {
                                                                        if (i & 8191) == 0 && generation.load(ordering: .relaxed) != token {
                                                                            cancelledFlag.store(true, ordering: .relaxed)
                                                                            return
                                                                        }
                                                                        if (view.flags[i] & skipMask) == 0 {
                                                                            let off = Int(view.nameOffsets[i])
                                                                            let len = Int(view.nameOffsets[i + 1] &- view.nameOffsets[i])
                                                                            let slice = UnsafeBufferPointer(start: nameBase?.advanced(by: off), count: len)
                                                                            if Self.matchesFuzzy(haystack: slice, needle: needle) {
                                                                                local.append(UInt32(i))
                                                                            }
                                                                        }
                                                                        i &+= 1
                                                                    }
                                                                    partialResults.withLock { $0[worker] = local }
                                                                }
                                                            } else {
                                                                DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                                                                    let lo = worker * chunkSize
                                                                    let hi = min(count, lo + chunkSize)
                                                                    guard lo < hi else { return }

                                                                    var local: [UInt32] = []
                                                                    local.reserveCapacity(512)
                                                                    for i in lo..<hi {
                                                                        if (i & 4095) == 0 && generation.load(ordering: .relaxed) != token {
                                                                            cancelledFlag.store(true, ordering: .relaxed)
                                                                            return
                                                                        }
                                                                        let f = view.flags[i]
                                                                        if (f & deletedBit) != 0 { continue }
                                                                        if !includeOmitted && (f & omittedBit) != 0 { continue }
                                                                        if evalOp(progView.rootIndex, entryIndex: i, view: view, prog: progView) {
                                                                            local.append(UInt32(i))
                                                                        }
                                                                    }
                                                                    partialResults.withLock { $0[worker] = local }
                                                                }
                                                            }
                                                        }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if cancelledFlag.load(ordering: .relaxed) {
            return SearchResponse(matches: [], totalIndexed: count, elapsedMilliseconds: 0, wasCancelled: true)
        }

        let chunks = partialResults.withLock { $0 }
        let totalMatched = chunks.reduce(0) { $0 + $1.count }
        var combined: [UInt32] = []
        combined.reserveCapacity(totalMatched)
        for chunk in chunks {
            combined.append(contentsOf: chunk)
        }

        withExtendedLifetime(program) {
            if combined.count > 1 {
                if !program.fuzzyNeedles.isEmpty && sort.column == .name && sort.ascending {
                    if let lim = limit, lim > 0, lim <= 256, combined.count > lim * 2 {
                        // O(N) partial Top-K selection for HUD/CLI without sorting tens of thousands of entries
                        combined = topKFuzzyMatches(
                            combined,
                            k: lim,
                            needles: program.fuzzyNeedles,
                            arena: arena,
                            foldersFirst: sort.foldersFirst
                        )
                    } else if combined.count <= 50_000 {
                        sortFuzzyMatches(&combined, needles: program.fuzzyNeedles, arena: arena, foldersFirst: sort.foldersFirst)
                    }
                } else if combined.count <= 50_000 || sort.column != .name || !sort.ascending {
                    sortMatches(&combined, arena: arena, sort: sort)
                }
            }
        }

        if let limit, combined.count > limit {
            combined.removeSubrange(limit..<combined.count)
        }

        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        return SearchResponse(matches: combined, totalIndexed: count, elapsedMilliseconds: ms, wasCancelled: false)
    }

    private static func estimatedCost(_ node: QueryNode) -> Int {
        switch node {
        case .all: return 0
        case .function(let fn, _):
            switch fn {
            case .ext, .size, .dateModified, .dateCreated, .length, .dupe: return 1
            case .depth, .parent: return 3
            case .width, .height, .duration: return 6
            case .content: return 10
            }
        case .term(let text, let mods):
            if text.isEmpty { return 1 }
            if mods.regex == true { return 7 }
            if mods.matchPath == true { return 5 }
            return 4
        case .not(let inner): return estimatedCost(inner) + 1
        case .or: return 6
        case .and: return 5
        }
    }

    private func compile(
        _ node: QueryNode,
        into program: CompiledProgram,
        arena: FileIndexArena,
        options: GlobalSearchOptions,
        negated: Bool = false
    ) -> Int {
        switch node {
        case .all:
            program.ops.append(.all)
            return program.ops.count - 1
        case .not(let inner):
            let childIdx = compile(inner, into: program, arena: arena, options: options, negated: !negated)
            program.ops.append(.not(childIdx))
            return program.ops.count - 1
        case .and(let children):
            // Reorder AND predicates cheapest-first (O(1) ext/size/date checks before O(N) byte/regex/content scans)
            let ordered = children.sorted { Self.estimatedCost($0) < Self.estimatedCost($1) }
            let ids = ordered.map { compile($0, into: program, arena: arena, options: options, negated: negated) }
            let start = program.childIndices.count
            program.childIndices.append(contentsOf: ids)
            program.ops.append(.and(start: start, count: ids.count))
            return program.ops.count - 1
        case .or(let children):
            let ids = children.map { compile($0, into: program, arena: arena, options: options, negated: negated) }
            let start = program.childIndices.count
            program.childIndices.append(contentsOf: ids)
            program.ops.append(.or(start: start, count: ids.count))
            return program.ops.count - 1
        case .function(let fn, let mods):
            let op: CompiledOp
            switch fn {
            case .ext(let exts):
                var ids = Set<UInt16>()
                for e in exts {
                    if let id = arena.extensionId(for: e) { ids.insert(id) }
                }
                if ids.isEmpty {
                    op = .never
                } else if ids.count == 1, let single = ids.first {
                    op = .extSingle(single, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
                } else {
                    op = .extSet(ids, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
                }
            case .size(let c):
                op = .size(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .dateModified(let c):
                op = .dateModified(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .dateCreated(let c):
                op = .dateCreated(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .length(let c):
                op = .length(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .depth(let c):
                op = .depth(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .parent(let p):
                op = .parent(p, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .content(let needle):
                let cs = mods.caseSensitive ?? options.caseSensitive
                let hits = ContentSearchEngine().spotlightPaths(matching: needle, caseSensitive: cs)
                op = .content(needle: needle, caseSensitive: cs, spotlightHits: hits, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .dupe(let mode):
                let ids = DuplicateFinder().duplicateEntryIDs(in: arena, mode: mode)
                op = ids.isEmpty ? .never : .entryIdSet(ids, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .width(let c):
                op = .width(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .height(let c):
                op = .height(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            case .duration(let c):
                op = .duration(c, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly)
            }
            program.ops.append(op)
            return program.ops.count - 1
        case .term(let text, let mods):
            if text.isEmpty {
                if mods.foldersOnly || mods.filesOnly {
                    program.ops.append(.folderOrFileOnly(foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly))
                } else {
                    program.ops.append(.all)
                }
                return program.ops.count - 1
            }
            let caseSensitive = mods.caseSensitive ?? options.caseSensitive
            let isRegex = mods.regex ?? options.regex
            let matchPath = mods.matchPath ?? options.matchPath
            let wholeWord = mods.wholeWord ?? options.wholeWord
            let isFuzzy = mods.fuzzy ?? options.fuzzy

            if isRegex {
                let rxOpts: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
                if let rx = try? NSRegularExpression(pattern: text, options: rxOpts) {
                    program.ops.append(.regex(rx, matchPath: matchPath, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly))
                } else {
                    program.ops.append(.never)
                }
                return program.ops.count - 1
            }

            let pinned = PinnedBytes(Array((caseSensitive ? text : text.lowercased()).utf8))
            program.pinned.append(pinned)
            let roPtr = UnsafeBufferPointer(start: UnsafePointer(pinned.ptr.baseAddress), count: pinned.ptr.count)

            if (text.contains("*") || text.contains("?")) && mods.fuzzy != true {
                program.ops.append(.wildcard(ptr: roPtr, caseSensitive: caseSensitive, matchPath: matchPath, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly))
            } else if wholeWord && mods.fuzzy != true {
                program.ops.append(.substring(
                    ptr: roPtr,
                    caseSensitive: caseSensitive,
                    matchPath: matchPath,
                    wholeWord: true,
                    foldersOnly: mods.foldersOnly,
                    filesOnly: mods.filesOnly
                ))
            } else if isFuzzy {
                if !negated {
                    program.fuzzyNeedles.append(roPtr)
                }
                program.ops.append(.fuzzy(ptr: roPtr, matchPath: matchPath, foldersOnly: mods.foldersOnly, filesOnly: mods.filesOnly))
            } else {
                program.ops.append(.substring(
                    ptr: roPtr,
                    caseSensitive: caseSensitive,
                    matchPath: matchPath,
                    wholeWord: wholeWord,
                    foldersOnly: mods.foldersOnly,
                    filesOnly: mods.filesOnly
                ))
            }
            return program.ops.count - 1
        }
    }

    private func evalOp(_ opIndex: Int, entryIndex i: Int, view: ArenaRawView, prog: ProgramRawView) -> Bool {
        switch prog.ops[opIndex] {
        case .all:
            return true
        case .never:
            return false
        case .not(let inner):
            return !evalOp(inner, entryIndex: i, view: view, prog: prog)
        case .and(let start, let count):
            for k in 0..<count {
                if !evalOp(prog.childIndices[start + k], entryIndex: i, view: view, prog: prog) {
                    return false
                }
            }
            return true
        case .or(let start, let count):
            for k in 0..<count {
                if evalOp(prog.childIndices[start + k], entryIndex: i, view: view, prog: prog) {
                    return true
                }
            }
            return false
        case .folderOrFileOnly(let foldersOnly, let filesOnly):
            return matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly)
        case .extSingle(let id, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return view.extensionIds[i] == id
        case .extSet(let ids, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return ids.contains(view.extensionIds[i])
        case .size(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return c.matches(view.fileSize(i))
        case .dateModified(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return c.matches(Int64(view.datesModified[i]))
        case .dateCreated(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return c.matches(Int64(view.datesCreated[i]))
        case .length(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return c.matches(view.nameLength(i))
        case .depth(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return c.matches(view.arena.pathDepth(of: UInt32(i)))
        case .parent(let targetParent, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return view.arena.parentPath(of: UInt32(i)).caseInsensitiveCompare(targetParent) == .orderedSame
        case .content(let needle, let caseSensitive, let spotlightHits, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            let entryFlags = EntryFlags(rawValue: view.flags[i])
            if entryFlags.contains(.isDirectory) || entryFlags.contains(.isDatalessCloud) { return false }
            let path = view.arena.fullPath(of: UInt32(i))
            if spotlightHits.contains(path) { return true }
            return ContentSearchEngine().fileContains(
                path: path,
                needle: needle,
                caseSensitive: caseSensitive,
                flags: entryFlags,
                fileSize: view.fileSize(i)
            )
        case .entryIdSet(let ids, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            return ids.contains(UInt32(i))
        case .width(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            let path = view.arena.fullPath(of: UInt32(i))
            let ext = view.arena.extensionString(for: view.extensionIds[i])
            guard let w = ExtendedPropertyStore.shared.properties(for: path, extension: ext, flags: EntryFlags(rawValue: view.flags[i]))?.width else { return false }
            return c.matches(w)
        case .height(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            let path = view.arena.fullPath(of: UInt32(i))
            let ext = view.arena.extensionString(for: view.extensionIds[i])
            guard let h = ExtendedPropertyStore.shared.properties(for: path, extension: ext, flags: EntryFlags(rawValue: view.flags[i]))?.height else { return false }
            return c.matches(h)
        case .duration(let c, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            let path = view.arena.fullPath(of: UInt32(i))
            let ext = view.arena.extensionString(for: view.extensionIds[i])
            guard let secs = ExtendedPropertyStore.shared.properties(for: path, extension: ext, flags: EntryFlags(rawValue: view.flags[i]))?.durationSeconds else { return false }
            return c.matches(Int(secs.rounded()))
        case .substring(let needle, let caseSensitive, let matchPath, let wholeWord, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            if matchPath {
                var hay = view.arena.fullPath(of: UInt32(i))
                return hay.withUTF8 { buf in
                    Self.containsBytes(haystack: buf, needle: needle, caseSensitive: caseSensitive, wholeWord: wholeWord)
                }
            } else {
                let off = Int(view.nameOffsets[i])
                let len = view.nameLength(i)
                let slice = UnsafeBufferPointer(start: view.nameBytes.baseAddress?.advanced(by: off), count: len)
                return Self.containsBytes(haystack: slice, needle: needle, caseSensitive: caseSensitive, wholeWord: wholeWord)
            }
        case .wildcard(let pattern, let caseSensitive, let matchPath, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            if matchPath {
                var hay = view.arena.fullPath(of: UInt32(i))
                return hay.withUTF8 { Self.matchesWildcard(haystack: $0, pattern: pattern, caseSensitive: caseSensitive) }
            } else {
                let off = Int(view.nameOffsets[i])
                let len = view.nameLength(i)
                let slice = UnsafeBufferPointer(start: view.nameBytes.baseAddress?.advanced(by: off), count: len)
                return Self.matchesWildcard(haystack: slice, pattern: pattern, caseSensitive: caseSensitive)
            }
        case .regex(let rx, let matchPath, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            let target = matchPath ? view.arena.fullPath(of: UInt32(i)) : view.arena.name(of: UInt32(i))
            let nsRange = NSRange(target.startIndex..<target.endIndex, in: target)
            return rx.firstMatch(in: target, options: [], range: nsRange) != nil
        case .fuzzy(let needle, let matchPath, let foldersOnly, let filesOnly):
            guard matchesKind(flags: view.flags[i], foldersOnly: foldersOnly, filesOnly: filesOnly) else { return false }
            if matchPath {
                var hay = view.arena.fullPath(of: UInt32(i))
                return hay.withUTF8 { Self.matchesFuzzy(haystack: $0, needle: needle) }
            } else {
                let off = Int(view.nameOffsets[i])
                let len = view.nameLength(i)
                let slice = UnsafeBufferPointer(start: view.nameBytes.baseAddress?.advanced(by: off), count: len)
                return Self.matchesFuzzy(haystack: slice, needle: needle)
            }
        }
    }

    @inline(__always)
    private func matchesKind(flags: UInt8, foldersOnly: Bool, filesOnly: Bool) -> Bool {
        let isDir = (flags & EntryFlags.isDirectory.rawValue) != 0
        if foldersOnly && !isDir { return false }
        if filesOnly && isDir { return false }
        return true
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b | 32) : b
    }

    @inline(__always)
    private static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
    }

    @inline(__always)
    private static func containsBytes(
        haystack: UnsafeBufferPointer<UInt8>,
        needle: UnsafeBufferPointer<UInt8>,
        caseSensitive: Bool,
        wholeWord: Bool
    ) -> Bool {
        let nLen = needle.count
        let hLen = haystack.count
        if nLen == 0 { return true }
        if nLen > hLen { return false }
        let first = needle[0]
        let limit = hLen - nLen

        if caseSensitive {
            var i = 0
            while i <= limit {
                if haystack[i] == first {
                    var j = 1
                    while j < nLen && haystack[i + j] == needle[j] { j += 1 }
                    if j == nLen {
                        if !wholeWord { return true }
                        let leftOk = (i == 0) || !isWordByte(haystack[i - 1])
                        let rightOk = (i + nLen == hLen) || !isWordByte(haystack[i + nLen])
                        if leftOk && rightOk { return true }
                    }
                }
                i += 1
            }
        } else {
            // Dual-case first-byte fast reject avoids asciiLower() on 96%+ of non-matching bytes
            let firstUpper: UInt8 = (first >= 97 && first <= 122) ? (first &- 32) : first
            var i = 0
            while i <= limit {
                let hb = haystack[i]
                if hb == first || hb == firstUpper {
                    var j = 1
                    while j < nLen && asciiLower(haystack[i + j]) == needle[j] { j += 1 }
                    if j == nLen {
                        if !wholeWord { return true }
                        let leftOk = (i == 0) || !isWordByte(haystack[i - 1])
                        let rightOk = (i + nLen == hLen) || !isWordByte(haystack[i + nLen])
                        if leftOk && rightOk { return true }
                    }
                }
                i += 1
            }
        }
        return false
    }

    private static func matchesWildcard(
        haystack: UnsafeBufferPointer<UInt8>,
        pattern: UnsafeBufferPointer<UInt8>,
        caseSensitive: Bool
    ) -> Bool {
        var hi = 0
        var pi = 0
        var starIdx = -1
        var matchIdx = 0
        let hLen = haystack.count
        let pLen = pattern.count

        while hi < hLen {
            let hb = caseSensitive ? haystack[hi] : asciiLower(haystack[hi])
            if pi < pLen && (pattern[pi] == 63 || pattern[pi] == hb) {
                hi += 1
                pi += 1
            } else if pi < pLen && pattern[pi] == 42 {
                starIdx = pi
                matchIdx = hi
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                hi = matchIdx
            } else {
                return false
            }
        }
        while pi < pLen && pattern[pi] == 42 {
            pi += 1
        }
        return pi == pLen
    }

    @inline(__always)
    private static func matchesFuzzy(
        haystack: UnsafeBufferPointer<UInt8>,
        needle: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        let nLen = needle.count
        if nLen == 0 { return true }
        let hLen = haystack.count
        if nLen > hLen { return false }

        let first = needle[0]
        let firstUpper: UInt8 = (first >= 97 && first <= 122) ? (first &- 32) : first
        let maxStart = hLen - nLen
        var hi = 0
        while hi <= maxStart {
            let hb = haystack[hi]
            if hb == first || hb == firstUpper {
                if nLen == 1 { return true }
                var ni = 1
                var target = needle[1]
                var targetUpper: UInt8 = (target >= 97 && target <= 122) ? (target &- 32) : target
                var cur = hi + 1
                while cur < hLen {
                    let cb = haystack[cur]
                    if cb == target || cb == targetUpper {
                        ni &+= 1
                        if ni == nLen { return true }
                        target = needle[ni]
                        targetUpper = (target >= 97 && target <= 122) ? (target &- 32) : target
                    }
                    if (hLen &- cur &- 1) < (nLen &- ni) { return false }
                    cur &+= 1
                }
                return false
            }
            hi += 1
        }
        return false
    }

    @inline(__always)
    private static func isBoundaryByte(_ b: UInt8) -> Bool {
        b == 95 || b == 45 || b == 46 || b == 32 || b == 47 || b == 43 // _ - . space / +
    }

    /// Zero-allocation fzf/Raycast-style relevance scorer over raw UTF-8 bytes.
    /// Higher score = better match (exact > prefix > contiguous substring > CamelCase/word-boundary > tight subsequence).
    private static func fuzzyScore(
        haystack: UnsafeBufferPointer<UInt8>,
        needle: UnsafeBufferPointer<UInt8>
    ) -> Int32 {
        let nLen = needle.count
        let hLen = haystack.count
        guard nLen > 0, nLen <= hLen else { return 0 }

        // 1. Exact case-insensitive match
        if nLen == hLen {
            var exact = true
            for i in 0..<nLen where asciiLower(haystack[i]) != needle[i] {
                exact = false
                break
            }
            if exact { return 10_000 }
        }

        // 2. Prefix match
        var isPrefix = true
        for i in 0..<nLen where asciiLower(haystack[i]) != needle[i] {
            isPrefix = false
            break
        }
        if isPrefix {
            return 5_000
        }

        // 3. Contiguous substring match
        if containsBytes(haystack: haystack, needle: needle, caseSensitive: false, wholeWord: false) {
            return Int32(2_500 - min(hLen - nLen, 500))
        }

        // 4. Subsequence match with start-position, CamelCase, boundary, and consecutive-run bonuses
        var score: Int32 = 0
        var ni = 0
        var firstMatch = -1
        var lastMatch = -2
        var consecutive: Int32 = 0

        for hi in 0..<hLen {
            let hb = haystack[hi]
            if asciiLower(hb) == needle[ni] {
                if firstMatch < 0 {
                    firstMatch = hi
                    score &-= Int32(min(hi * 4, 120))
                }
                score &+= 10
                if hi == lastMatch + 1 {
                    consecutive &+= 1
                    score &+= 35 &+ (consecutive * 10)
                } else {
                    consecutive = 0
                    if lastMatch >= 0 {
                        score &-= Int32(min((hi - lastMatch - 1) * 3, 40))
                    }
                }
                if hi == 0 {
                    score &+= 80
                } else {
                    let prev = haystack[hi - 1]
                    if isBoundaryByte(prev) {
                        score &+= 35
                    } else if (hb >= 65 && hb <= 90) && (prev >= 97 && prev <= 122) {
                        // CamelCase boundary (e.g. QuickFindHUD)
                        score &+= 50
                    }
                }
                lastMatch = hi
                ni += 1
                if ni == nLen { break }
            }
        }
        guard ni == nLen else { return 0 }
        score &-= Int32(min(hLen, 200))
        return score
    }

    private func sortFuzzyMatches(
        _ ids: inout [UInt32],
        needles: [UnsafeBufferPointer<UInt8>],
        arena: FileIndexArena,
        foldersFirst: Bool
    ) {
        let count = ids.count
        var scored = [(id: UInt32, score: Int32)]()
        scored.reserveCapacity(count)

        arena.nameBytes.withUnsafeBufferPointer { fullNames in
            arena.nameOffsets.withUnsafeBufferPointer { offsets in
                for id in ids {
                    let idx = Int(id)
                    let off = Int(offsets[idx])
                    let len = Int(offsets[idx + 1] &- offsets[idx])
                    let hay = UnsafeBufferPointer(start: fullNames.baseAddress?.advanced(by: off), count: len)
                    var total: Int32 = 0
                    for needle in needles {
                        total &+= Self.fuzzyScore(haystack: hay, needle: needle)
                    }
                    scored.append((id: id, score: total))
                }

                arena.flags.withUnsafeBufferPointer { flags in
                    let dirBit = EntryFlags.isDirectory.rawValue
                    scored.sort { a, b in
                        if a.score != b.score { return a.score > b.score }
                        let ia = Int(a.id)
                        let ib = Int(b.id)
                        if foldersFirst {
                            let da = (flags[ia] & dirBit) != 0
                            let db = (flags[ib] & dirBit) != 0
                            if da != db { return da }
                        }
                        let offA = Int(offsets[ia])
                        let lenA = Int(offsets[ia + 1] &- offsets[ia])
                        let offB = Int(offsets[ib])
                        let lenB = Int(offsets[ib + 1] &- offsets[ib])
                        let ba = UnsafeBufferPointer(start: fullNames.baseAddress?.advanced(by: offA), count: lenA)
                        let bb = UnsafeBufferPointer(start: fullNames.baseAddress?.advanced(by: offB), count: lenB)
                        return NaturalSort.compareUTF8(ba, bb) < 0
                    }
                }
            }
        }

        for i in 0..<count {
            ids[i] = scored[i].id
        }
    }

    /// O(N) Top-K fuzzy selection for small display limits (Quick-Find HUD & CLI -n).
    private func topKFuzzyMatches(
        _ ids: [UInt32],
        k: Int,
        needles: [UnsafeBufferPointer<UInt8>],
        arena: FileIndexArena,
        foldersFirst: Bool
    ) -> [UInt32] {
        // Cap scoring work at 50,000 candidates to guarantee sub-15ms worst-case even on 1-char queries
        let scanCount = min(ids.count, 50_000)
        var top: [(id: UInt32, score: Int32)] = []
        top.reserveCapacity(k + 1)
        var minScore: Int32 = Int32.min

        arena.nameBytes.withUnsafeBufferPointer { fullNames in
            arena.nameOffsets.withUnsafeBufferPointer { offsets in
                let nameBase = fullNames.baseAddress
                for idxPos in 0..<scanCount {
                    let id = ids[idxPos]
                    let idx = Int(id)
                    let off = Int(offsets[idx])
                    let len = Int(offsets[idx + 1] &- offsets[idx])
                    let hay = UnsafeBufferPointer(start: nameBase?.advanced(by: off), count: len)
                    var total: Int32 = 0
                    for needle in needles {
                        total &+= Self.fuzzyScore(haystack: hay, needle: needle)
                    }
                    if top.count < k {
                        top.append((id: id, score: total))
                        if top.count == k {
                            top.sort { $0.score > $1.score }
                            minScore = top[k - 1].score
                        }
                    } else if total > minScore {
                        var insertAt = k - 1
                        while insertAt > 0 && top[insertAt - 1].score < total {
                            top[insertAt] = top[insertAt - 1]
                            insertAt -= 1
                        }
                        top[insertAt] = (id: id, score: total)
                        minScore = top[k - 1].score
                    }
                }

                arena.flags.withUnsafeBufferPointer { flags in
                    let dirBit = EntryFlags.isDirectory.rawValue
                    top.sort { a, b in
                        if a.score != b.score { return a.score > b.score }
                        let ia = Int(a.id)
                        let ib = Int(b.id)
                        if foldersFirst {
                            let da = (flags[ia] & dirBit) != 0
                            let db = (flags[ib] & dirBit) != 0
                            if da != db { return da }
                        }
                        let offA = Int(offsets[ia])
                        let lenA = Int(offsets[ia + 1] &- offsets[ia])
                        let offB = Int(offsets[ib])
                        let lenB = Int(offsets[ib + 1] &- offsets[ib])
                        let ba = UnsafeBufferPointer(start: nameBase?.advanced(by: offA), count: lenA)
                        let bb = UnsafeBufferPointer(start: nameBase?.advanced(by: offB), count: lenB)
                        return NaturalSort.compareUTF8(ba, bb) < 0
                    }
                }
            }
        }
        return top.map { $0.id }
    }

    private func sortMatches(_ ids: inout [UInt32], arena: FileIndexArena, sort: SortSpec) {
        let dirBit = EntryFlags.isDirectory.rawValue
        let asc = sort.ascending
        let foldersFirst = sort.foldersFirst

        arena.nameBytes.withUnsafeBufferPointer { fullNames in
            arena.nameOffsets.withUnsafeBufferPointer { offsets in
                arena.flags.withUnsafeBufferPointer { flags in
                    arena.sizesCompact.withUnsafeBufferPointer { sizes in
                        arena.datesModified.withUnsafeBufferPointer { dms in
                            arena.datesCreated.withUnsafeBufferPointer { dcs in
                                ids.sort { a, b in
                                    let ia = Int(a)
                                    let ib = Int(b)
                                    if foldersFirst {
                                        let da = (flags[ia] & dirBit) != 0
                                        let db = (flags[ib] & dirBit) != 0
                                        if da != db { return da }
                                    }

                                    let cmp: Int
                                    switch sort.column {
                                    case .name:
                                        let offA = Int(offsets[ia])
                                        let lenA = Int(offsets[ia + 1] &- offsets[ia])
                                        let offB = Int(offsets[ib])
                                        let lenB = Int(offsets[ib + 1] &- offsets[ib])
                                        let ba = UnsafeBufferPointer(
                                            start: fullNames.baseAddress?.advanced(by: offA),
                                            count: lenA
                                        )
                                        let bb = UnsafeBufferPointer(
                                            start: fullNames.baseAddress?.advanced(by: offB),
                                            count: lenB
                                        )
                                        cmp = NaturalSort.compareUTF8(ba, bb)
                                    case .size:
                                        let saRaw = sizes[ia]
                                        let sbRaw = sizes[ib]
                                        let sa = saRaw == UInt32.max ? arena.size(of: ia) : UInt64(saRaw)
                                        let sb = sbRaw == UInt32.max ? arena.size(of: ib) : UInt64(sbRaw)
                                        cmp = sa < sb ? -1 : (sa > sb ? 1 : 0)
                                    case .dateModified:
                                        let ma = dms[ia]
                                        let mb = dms[ib]
                                        cmp = ma < mb ? -1 : (ma > mb ? 1 : 0)
                                    case .dateCreated:
                                        let ca = dcs[ia]
                                        let cb = dcs[ib]
                                        cmp = ca < cb ? -1 : (ca > cb ? 1 : 0)
                                    case .fileExtension:
                                        let ea = arena.extensionString(for: arena.extensionIds[ia])
                                        let eb = arena.extensionString(for: arena.extensionIds[ib])
                                        cmp = ea < eb ? -1 : (ea > eb ? 1 : 0)
                                    case .path:
                                        let pa = arena.parentPath(of: a)
                                        let pb = arena.parentPath(of: b)
                                        cmp = pa < pb ? -1 : (pa > pb ? 1 : 0)
                                    }

                                    return asc ? (cmp < 0) : (cmp > 0)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
