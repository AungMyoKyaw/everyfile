import Foundation

/// High-speed natural byte comparison (e.g., "file2.txt" < "file10.txt") directly on UTF-8 buffers.
public enum NaturalSort {
    @inlinable
    public static func compareUTF8(
        _ lhs: UnsafeBufferPointer<UInt8>,
        _ rhs: UnsafeBufferPointer<UInt8>
    ) -> Int {
        var i = 0
        var j = 0
        let n = lhs.count
        let m = rhs.count

        while i < n && j < m {
            let a = lhs[i]
            let b = rhs[j]

            let aIsDigit = a >= 48 && a <= 57
            let bIsDigit = b >= 48 && b <= 57

            if aIsDigit && bIsDigit {
                // Skip leading zeros
                var ai = i
                while ai < n && lhs[ai] == 48 { ai += 1 }
                var bj = j
                while bj < m && rhs[bj] == 48 { bj += 1 }

                var aEnd = ai
                while aEnd < n && lhs[aEnd] >= 48 && lhs[aEnd] <= 57 { aEnd += 1 }
                var bEnd = bj
                while bEnd < m && rhs[bEnd] >= 48 && rhs[bEnd] <= 57 { bEnd += 1 }

                let aLen = aEnd - ai
                let bLen = bEnd - bj
                if aLen != bLen {
                    return aLen < bLen ? -1 : 1
                }
                for k in 0..<aLen {
                    let da = lhs[ai + k]
                    let db = rhs[bj + k]
                    if da != db {
                        return da < db ? -1 : 1
                    }
                }
                // Tie-break on leading zero count
                let aTotal = aEnd - i
                let bTotal = bEnd - j
                if aTotal != bTotal {
                    return aTotal < bTotal ? -1 : 1
                }
                i = aEnd
                j = bEnd
            } else {
                let la = (a >= 65 && a <= 90) ? (a &+ 32) : a
                let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
                if la != lb {
                    return la < lb ? -1 : 1
                }
                i += 1
                j += 1
            }
        }

        if i == n && j == m { return 0 }
        return i == n ? -1 : 1
    }

    public static func compareStrings(_ a: String, _ b: String) -> Bool {
        var aCopy = a
        var bCopy = b
        return aCopy.withUTF8 { ab in
            bCopy.withUTF8 { bb in
                compareUTF8(ab, bb) < 0
            }
        }
    }
}
