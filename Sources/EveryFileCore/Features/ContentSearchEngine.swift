import CoreServices
import Foundation

/// Hybrid `content:` search engine (v1.1):
/// 1. Queries Spotlight's native `MDQuery` index for instant text-content hits.
/// 2. Falls back to safe, non-hydrating (`!isDatalessCloud`) streaming UTF-8 file scan for
///    non-Spotlight paths (dotfiles, build directories, external volumes) or candidate subsets.
public struct ContentSearchEngine: Sendable {
    public var maxFileBytes: UInt64
    public var enableSpotlight: Bool

    public init(maxFileBytes: UInt64 = 16 * 1024 * 1024, enableSpotlight: Bool = true) {
        self.maxFileBytes = maxFileBytes
        self.enableSpotlight = enableSpotlight
    }

    /// Returns set of canonical file paths whose content matches `needle`.
    public func spotlightPaths(matching needle: String, caseSensitive: Bool = false) -> Set<String> {
        guard enableSpotlight, !needle.isEmpty else { return [] }
        let escaped = needle
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let flags = caseSensitive ? "" : "cd"
        let queryString = "kMDItemTextContent == '*\(escaped)*'\(flags)" as CFString

        guard let query = MDQueryCreate(kCFAllocatorDefault, queryString, nil, nil) else {
            return []
        }
        MDQuerySetMaxCount(query, 5_000)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else {
            return []
        }

        let count = MDQueryGetResultCount(query)
        var results = Set<String>()
        results.reserveCapacity(min(count, 5_000))
        for i in 0..<count {
            guard let rawPtr = MDQueryGetResultAtIndex(query, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(rawPtr).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String {
                results.insert(path)
            }
        }
        return results
    }

    /// Streams file bytes safely without ever hydrating `SF_DATALESS` cloud files.
    public func fileContains(
        path: String,
        needle: String,
        caseSensitive: Bool = false,
        flags: EntryFlags = [],
        fileSize: UInt64? = nil
    ) -> Bool {
        guard !needle.isEmpty else { return true }
        guard !flags.contains(.isDirectory), !flags.contains(.isDatalessCloud) else { return false }
        if let sz = fileSize, sz == 0 || sz > maxFileBytes { return false }

        let needleBytes = Array((caseSensitive ? needle : needle.lowercased()).utf8)
        guard !needleBytes.isEmpty else { return false }

        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return false }
        // Extra safety: skip SF_DATALESS (0x40000000) and non-regular files
        if (st.st_flags & 0x4000_0000) != 0 { return false }
        if (st.st_mode & S_IFMT) != S_IFREG { return false }
        if UInt64(max(0, st.st_size)) > maxFileBytes { return false }

        let chunkSize = 65_536
        let overlap = max(0, needleBytes.count - 1)
        var buffer = [UInt8](repeating: 0, count: chunkSize + overlap)
        var carry = 0
        var checkedBinary = false

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base.advanced(by: carry), chunkSize)
            }
            if bytesRead <= 0 { break }
            let total = carry + bytesRead

            // Fast binary-file heuristic on first chunk (NUL byte in first 4KB)
            if !checkedBinary {
                checkedBinary = true
                let probe = min(total, 4096)
                for idx in 0..<probe where buffer[idx] == 0 {
                    return false
                }
            }

            if !caseSensitive {
                for idx in carry..<total {
                    let b = buffer[idx]
                    if b >= 65 && b <= 90 { buffer[idx] = b &+ 32 }
                }
            }

            if containsBytes(haystack: buffer, length: total, needle: needleBytes) {
                return true
            }

            if overlap > 0 && total >= overlap {
                for i in 0..<overlap {
                    buffer[i] = buffer[total - overlap + i]
                }
                carry = overlap
            } else {
                carry = 0
            }
        }
        return false
    }

    private func containsBytes(haystack: [UInt8], length: Int, needle: [UInt8]) -> Bool {
        let nLen = needle.count
        guard nLen > 0, length >= nLen else { return false }
        let first = needle[0]
        let limit = length - nLen
        var i = 0
        while i <= limit {
            if haystack[i] == first {
                var j = 1
                while j < nLen && haystack[i + j] == needle[j] { j += 1 }
                if j == nLen { return true }
            }
            i += 1
        }
        return false
    }
}
