import Foundation

public struct VolumeInfo: Sendable, Hashable, Codable, Identifiable {
    public var id: UInt8
    public var uuid: String
    public var name: String
    public var rootPath: String
    public var lastEventId: UInt64
    public var isOnline: Bool
    public var isNetwork: Bool
    public var entryCount: Int

    public init(
        id: UInt8,
        uuid: String,
        name: String,
        rootPath: String,
        lastEventId: UInt64 = 0,
        isOnline: Bool = true,
        isNetwork: Bool = false,
        entryCount: Int = 0
    ) {
        self.id = id
        self.uuid = uuid
        self.name = name
        self.rootPath = rootPath
        self.lastEventId = lastEventId
        self.isOnline = isOnline
        self.isNetwork = isNetwork
        self.entryCount = entryCount
    }
}
