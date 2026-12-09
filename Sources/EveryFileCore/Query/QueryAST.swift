import Foundation

public struct QueryModifiers: Sendable, Hashable {
    public var caseSensitive: Bool?
    public var regex: Bool?
    public var matchPath: Bool?
    public var foldersOnly: Bool = false
    public var filesOnly: Bool = false
    public var wholeWord: Bool?
    public var diacritics: Bool?
    public var fuzzy: Bool?

    public init(
        caseSensitive: Bool? = nil,
        regex: Bool? = nil,
        matchPath: Bool? = nil,
        foldersOnly: Bool = false,
        filesOnly: Bool = false,
        wholeWord: Bool? = nil,
        diacritics: Bool? = nil,
        fuzzy: Bool? = nil
    ) {
        self.caseSensitive = caseSensitive
        self.regex = regex
        self.matchPath = matchPath
        self.foldersOnly = foldersOnly
        self.filesOnly = filesOnly
        self.wholeWord = wholeWord
        self.diacritics = diacritics
        self.fuzzy = fuzzy
    }
}

public struct GlobalSearchOptions: Sendable, Hashable {
    public var caseSensitive: Bool
    public var regex: Bool
    public var matchPath: Bool
    public var wholeWord: Bool
    public var fuzzy: Bool
    public var includeOmitted: Bool

    public init(
        caseSensitive: Bool = false,
        regex: Bool = false,
        matchPath: Bool = false,
        wholeWord: Bool = false,
        fuzzy: Bool = false,
        includeOmitted: Bool = false
    ) {
        self.caseSensitive = caseSensitive
        self.regex = regex
        self.matchPath = matchPath
        self.wholeWord = wholeWord
        self.fuzzy = fuzzy
        self.includeOmitted = includeOmitted
    }
}

public enum NumericConstraint<T: Comparable & Sendable>: Sendable, Hashable where T: Hashable {
    case equal(T)
    case greater(T)
    case greaterOrEqual(T)
    case less(T)
    case lessOrEqual(T)
    case range(T, T)

    @inlinable
    public func matches(_ value: T) -> Bool {
        switch self {
        case .equal(let target): return value == target
        case .greater(let target): return value > target
        case .greaterOrEqual(let target): return value >= target
        case .less(let target): return value < target
        case .lessOrEqual(let target): return value <= target
        case .range(let lo, let hi): return value >= lo && value <= hi
        }
    }
}

public enum QueryFunction: Sendable, Hashable {
    case ext(Set<String>)
    case size(NumericConstraint<UInt64>)
    case dateModified(NumericConstraint<Int64>)
    case dateCreated(NumericConstraint<Int64>)
    case length(NumericConstraint<Int>)
    case depth(NumericConstraint<Int>)
    case parent(String)
    case content(String)
    case dupe(DuplicateMode)
    case width(NumericConstraint<Int>)
    case height(NumericConstraint<Int>)
    case duration(NumericConstraint<Int>)
}

public indirect enum QueryNode: Sendable, Hashable {
    case all
    case term(text: String, modifiers: QueryModifiers)
    case function(QueryFunction, modifiers: QueryModifiers)
    case not(QueryNode)
    case and([QueryNode])
    case or([QueryNode])
}
