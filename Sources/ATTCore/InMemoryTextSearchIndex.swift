import Foundation

/// A compact candidate index for small, mutable collections of user-facing text.
/// It shares gram encoding and posting-list intersection with the file index, then
/// verifies candidates with the same normalization and fuzzy subsequence scoring.
public struct InMemoryTextSearchIndex: Equatable, Sendable {
    private let normalizedTexts: [String]
    private let bytePostings: [Int: [Int32]]

    public init(texts: [String]) {
        normalizedTexts = texts.map(FuzzyMatcher.normalize)

        var postings: [Int: [Int32]] = [:]
        for (index, text) in normalizedTexts.enumerated() {
            guard let storedIndex = Int32(exactly: index) else { break }
            for byte in Set(text.utf8) {
                let key = SearchTextGrams.key(byte: byte)
                postings[key, default: []].append(storedIndex)
            }
        }
        bytePostings = postings
    }

    public func matchingIndices(for query: String) -> [Int] {
        let normalizedQuery = FuzzyMatcher.normalize(
            query.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !normalizedQuery.isEmpty else { return Array(normalizedTexts.indices) }

        let keys = Set(normalizedQuery.utf8).map(SearchTextGrams.key(byte:))
        var postings = keys.compactMap { bytePostings[$0] }
        guard postings.count == keys.count,
              !postings.isEmpty else {
            return []
        }
        postings.sort { $0.count < $1.count }
        guard let candidates = SortedPostingLists.intersection(postings) else { return [] }

        return candidates.compactMap { candidate in
            let index = Int(candidate)
            guard normalizedTexts.indices.contains(index),
                  FuzzyMatcher.scoreNormalizedText(
                      normalizedTexts[index],
                      matching: normalizedQuery
                  ) != nil else {
                return nil
            }
            return index
        }
    }
}

enum SearchTextGrams {
    static func collectKeys(from text: String, into keys: inout Set<Int>) {
        guard !text.isEmpty else { return }
        let collected = text.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            collectKeys(from: bytes, into: &keys)
            return true
        }
        if collected != true {
            let bytes = Array(text.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                collectKeys(from: buffer, into: &keys)
            }
        }
    }

    private static func collectKeys(from bytes: UnsafeBufferPointer<UInt8>, into keys: inout Set<Int>) {
        let count = bytes.count
        guard count > 0 else { return }

        for start in 0..<count {
            let b0 = Int(bytes[start])
            keys.insert((1 << 24) | (b0 << 16))
            if start + 1 < count {
                let b1 = Int(bytes[start + 1])
                keys.insert((2 << 24) | (b0 << 16) | (b1 << 8))
                if start + 2 < count {
                    let b2 = Int(bytes[start + 2])
                    keys.insert((3 << 24) | (b0 << 16) | (b1 << 8) | b2)
                }
            }
        }
    }

    static func key(byte: UInt8) -> Int {
        (1 << 24) | (Int(byte) << 16)
    }

    static func queryKeys(for tokenBytes: [UInt8]) -> [Int] {
        guard !tokenBytes.isEmpty else { return [] }
        if tokenBytes.count <= 3 {
            return [key(bytes: tokenBytes, start: 0, length: tokenBytes.count)]
        }

        var keys = Set<Int>()
        for start in 0...(tokenBytes.count - 3) {
            keys.insert(key(bytes: tokenBytes, start: start, length: 3))
        }
        return Array(keys)
    }

    static func key(bytes: [UInt8], start: Int, length: Int) -> Int {
        var key = length << 24
        for offset in 0..<length {
            key |= Int(bytes[start + offset]) << ((2 - offset) * 8)
        }
        return key
    }
}

enum SortedPostingLists {
    /// Posting lists contain unique, sorted row IDs. Counting each list once is
    /// equivalent to unioning every intersection of `requiredCount` lists, without
    /// the combinatorial rereads and intermediate allocations.
    static func matchingAtLeast<Posting: RandomAccessCollection>(
        _ requiredCount: Int,
        in postings: [Posting],
        rowCount: Int,
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [Int32]? where Posting.Element == Int32, Posting.Index == Int {
        guard !shouldCancel() else { return nil }
        guard requiredCount > 0, requiredCount <= postings.count else { return [] }
        if requiredCount == postings.count {
            for posting in postings {
                if let firstRow = posting.first, firstRow < 0 { return nil }
                if let lastRow = posting.last, Int(lastRow) >= rowCount { return nil }
            }
            var sortedPostings = postings
            sortedPostings.sort { $0.count < $1.count }
            guard let intersected = intersection(sortedPostings, shouldCancel: shouldCancel) else {
                return nil
            }
            for rowID in intersected {
                guard rowID >= 0, Int(rowID) < rowCount else { return nil }
            }
            return intersected
        }
        return matchingAtLeastCounting(
            requiredCount,
            in: postings,
            rowCount: rowCount,
            shouldCancel: shouldCancel
        )
    }

    static func matchingAtLeast<Posting: Collection>(
        _ requiredCount: Int,
        in postings: [Posting],
        rowCount: Int,
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [Int32]? where Posting.Element == Int32 {
        matchingAtLeastCounting(
            requiredCount,
            in: postings,
            rowCount: rowCount,
            shouldCancel: shouldCancel
        )
    }

    private static func matchingAtLeastCounting<Posting: Collection>(
        _ requiredCount: Int,
        in postings: [Posting],
        rowCount: Int,
        shouldCancel: @Sendable () -> Bool
    ) -> [Int32]? where Posting.Element == Int32 {
        guard !shouldCancel() else { return nil }
        guard requiredCount > 0, requiredCount <= postings.count else { return [] }
        precondition(requiredCount <= Int(UInt8.max))
        let threshold = UInt8(requiredCount)
        var counts = [UInt8](repeating: 0, count: rowCount)
        for posting in postings {
            guard !shouldCancel() else { return nil }
            for (offset, rowID) in posting.enumerated() {
                if offset & 511 == 0, shouldCancel() { return nil }
                let row = Int(rowID)
                guard counts.indices.contains(row) else { return nil }
                if counts[row] < threshold {
                    counts[row] += 1
                }
            }
        }
        var matches: [Int32] = []
        for row in counts.indices {
            if row & 511 == 0, shouldCancel() { return nil }
            if counts[row] == threshold {
                matches.append(Int32(row))
            }
        }
        return matches
    }

    static func intersection<Posting: RandomAccessCollection>(
        _ postings: [Posting],
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [Int32]? where Posting.Element == Int32, Posting.Index == Int {
        guard !shouldCancel() else { return nil }
        guard let first = postings.first else { return [] }
        // Only materialize the shortest list. The other postings can remain
        // mapped, even when a common gram occurs in millions of rows.
        var result = [Int32]()
        result.reserveCapacity(first.count)
        for (offset, row) in first.enumerated() {
            if offset & 511 == 0, shouldCancel() { return nil }
            result.append(row)
        }

        for posting in postings.dropFirst() {
            guard !shouldCancel() else { return nil }
            guard let next = intersection(result, posting, shouldCancel: shouldCancel) else {
                return nil
            }
            result = next
            if result.isEmpty { break }
        }
        return result
    }

    static func intersection<Posting: RandomAccessCollection>(
        _ lhs: [Int32],
        _ rhs: Posting,
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [Int32]? where Posting.Element == Int32, Posting.Index == Int {
        guard !lhs.isEmpty, !rhs.isEmpty else { return [] }
        let rhsCount = rhs.count
        if rhsCount > lhs.count * 16 {
            return gallopingIntersection(smaller: lhs, larger: rhs, shouldCancel: shouldCancel)
        }
        if lhs.count > rhsCount * 16 {
            return gallopingIntersection(smaller: rhs, larger: lhs, shouldCancel: shouldCancel)
        }

        var result: [Int32] = []
        result.reserveCapacity(min(lhs.count, rhsCount))

        var leftIndex = 0
        var rightIndex = rhs.startIndex
        var comparisonCount = 0
        while leftIndex < lhs.count, rightIndex < rhs.endIndex {
            if comparisonCount & 255 == 0, shouldCancel() { return nil }
            comparisonCount += 1

            let left = lhs[leftIndex]
            let right = rhs[rightIndex]
            if left == right {
                result.append(left)
                leftIndex += 1
                rightIndex += 1
            } else if left < right {
                leftIndex += 1
            } else {
                rightIndex += 1
            }
        }
        return result
    }

    private static func gallopingIntersection<
        Small: RandomAccessCollection,
        Large: RandomAccessCollection
    >(
        smaller: Small,
        larger: Large,
        shouldCancel: @Sendable () -> Bool
    ) -> [Int32]?
    where Small.Element == Int32, Small.Index == Int,
          Large.Element == Int32, Large.Index == Int {
        var result: [Int32] = []
        result.reserveCapacity(smaller.count)

        var largeIndex = larger.startIndex
        let largeEnd = larger.endIndex
        var probeCount = 0

        for target in smaller {
            if probeCount & 63 == 0, shouldCancel() { return nil }
            probeCount += 1
            guard largeIndex < largeEnd else { break }

            if larger[largeIndex] >= target {
                if larger[largeIndex] == target {
                    result.append(target)
                    largeIndex += 1
                }
                continue
            }

            // Exponential search from largeIndex to bound the binary search window.
            var step = 1
            var low = largeIndex + 1
            var high = low
            while high < largeEnd, larger[high] < target {
                low = high + 1
                step &*= 2
                let next = largeIndex + step
                high = next < largeEnd ? next : largeEnd
            }
            if high > largeEnd {
                high = largeEnd
            }

            while low < high {
                let mid = low + (high - low) / 2
                if larger[mid] < target {
                    low = mid + 1
                } else {
                    high = mid
                }
            }

            largeIndex = low
            if largeIndex < largeEnd, larger[largeIndex] == target {
                result.append(target)
                largeIndex += 1
            }
        }

        return result
    }
}
