import Foundation

/// Resolves macOS APFS Sealed System Volume (SSV) firmlinks between `/` and `/System/Volumes/Data`.
public struct FirmlinkResolver: Sendable {
    public struct Firmlink: Sendable, Hashable {
        public let systemPath: String
        public let dataPath: String
    }

    public let firmlinks: [Firmlink]
    public static let dataVolumePrefix = "/System/Volumes/Data"

    /// Virtual/system mount prefixes that should never be recursively traversed.
    public static let skippedPrefixes: [String] = [
        "/dev",
        "/net",
        "/home",
        "/System/Volumes",
        "/System/Cryptexes",
        "/private/var/run/com.apple.security.cryptexd",
        "/var/run/com.apple.security.cryptexd",
        "/Library/Developer/CoreSimulator/Volumes",
        "/Library/Developer/CoreSimulator/Cryptex",
        "/Volumes/com.apple.TimeMachine"
    ]

    public init(firmlinksFilePath: String = "/usr/share/firmlinks") {
        var parsed: [Firmlink] = []
        if let content = try? String(contentsOfFile: firmlinksFilePath, encoding: .utf8) {
            for line in content.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                let parts = trimmed.split(separator: "\t", omittingEmptySubsequences: true)
                if parts.count == 2 {
                    let sys = String(parts[0])
                    let dataRel = String(parts[1])
                    let fullData = dataRel.hasPrefix("/")
                        ? FirmlinkResolver.dataVolumePrefix + dataRel
                        : FirmlinkResolver.dataVolumePrefix + "/" + dataRel
                    parsed.append(Firmlink(systemPath: sys, dataPath: fullData))
                }
            }
        }
        // Sort longest dataPath first for accurate prefix replacement
        self.firmlinks = parsed.sorted { $0.dataPath.count > $1.dataPath.count }
    }

    /// Maps `/System/Volumes/Data/Users/...` -> `/Users/...` so canonical user-facing paths never duplicate.
    public func canonicalize(_ path: String) -> String {
        if path == Self.dataVolumePrefix {
            return "/"
        }
        if path.hasPrefix(Self.dataVolumePrefix + "/") {
            for link in firmlinks {
                if path == link.dataPath {
                    return link.systemPath
                }
                if path.hasPrefix(link.dataPath + "/") {
                    let suffix = path.dropFirst(link.dataPath.count)
                    return link.systemPath + suffix
                }
            }
            let stripped = String(path.dropFirst(Self.dataVolumePrefix.count))
            return stripped.isEmpty ? "/" : stripped
        }
        return path
    }

    public func shouldSkipPath(_ path: String) -> Bool {
        if path == Self.dataVolumePrefix || path.hasPrefix(Self.dataVolumePrefix + "/") {
            return true
        }
        if path.contains("/.timemachine/") || path.hasSuffix("/.timemachine") {
            return true
        }
        for prefix in Self.skippedPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return true
            }
        }
        return false
    }
}
