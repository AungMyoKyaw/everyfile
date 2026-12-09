import Foundation

public struct EntryFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let isDirectory      = EntryFlags(rawValue: 1 << 0)
    public static let isHidden         = EntryFlags(rawValue: 1 << 1)
    public static let isSymlink        = EntryFlags(rawValue: 1 << 2)
    public static let isDatalessCloud  = EntryFlags(rawValue: 1 << 3)
    public static let isOmitted        = EntryFlags(rawValue: 1 << 4)
    public static let isDeleted        = EntryFlags(rawValue: 1 << 5)
    public static let isOfflineVolume  = EntryFlags(rawValue: 1 << 6)
}
