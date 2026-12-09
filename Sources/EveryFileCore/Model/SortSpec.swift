import Foundation

public enum SortColumn: String, Sendable, CaseIterable, Codable {
    case name
    case path
    case size
    case dateModified
    case dateCreated
    case fileExtension
}

public struct SortSpec: Sendable, Hashable, Codable {
    public var column: SortColumn
    public var ascending: Bool
    public var foldersFirst: Bool

    public init(
        column: SortColumn = .name,
        ascending: Bool = true,
        foldersFirst: Bool = true
    ) {
        self.column = column
        self.ascending = ascending
        self.foldersFirst = foldersFirst
    }
}
