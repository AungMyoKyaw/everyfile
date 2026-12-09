import Foundation

public struct SearchMatch: Sendable, Hashable {
    public let entryId: UInt32
    public let score: Int32

    public init(entryId: UInt32, score: Int32 = 0) {
        self.entryId = entryId
        self.score = score
    }
}

public struct ResolvedEntry: Sendable, Hashable, Codable {
    public let entryId: UInt32
    public let name: String
    public let parentPath: String
    public let fullPath: String
    public let size: UInt64
    public let dateModified: Int64
    public let dateCreated: Int64
    public let fileExtension: String
    public let flagsRaw: UInt16
    public let volumeId: UInt8

    public var flags: EntryFlags { EntryFlags(rawValue: flagsRaw) }
    public var isDirectory: Bool { flags.contains(.isDirectory) }
    public var isHidden: Bool { flags.contains(.isHidden) }
    public var isDatalessCloud: Bool { flags.contains(.isDatalessCloud) }
    public var isOfflineVolume: Bool { flags.contains(.isOfflineVolume) }

    public init(
        entryId: UInt32,
        name: String,
        parentPath: String,
        fullPath: String,
        size: UInt64,
        dateModified: Int64,
        dateCreated: Int64,
        fileExtension: String,
        flags: EntryFlags,
        volumeId: UInt8
    ) {
        self.entryId = entryId
        self.name = name
        self.parentPath = parentPath
        self.fullPath = fullPath
        self.size = size
        self.dateModified = dateModified
        self.dateCreated = dateCreated
        self.fileExtension = fileExtension
        self.flagsRaw = flags.rawValue
        self.volumeId = volumeId
    }
}

public struct SearchResponse: Sendable {
    public let matches: [UInt32]
    public let totalIndexed: Int
    public let elapsedMilliseconds: Double
    public let wasCancelled: Bool

    public init(
        matches: [UInt32],
        totalIndexed: Int,
        elapsedMilliseconds: Double,
        wasCancelled: Bool = false
    ) {
        self.matches = matches
        self.totalIndexed = totalIndexed
        self.elapsedMilliseconds = elapsedMilliseconds
        self.wasCancelled = wasCancelled
    }
}
