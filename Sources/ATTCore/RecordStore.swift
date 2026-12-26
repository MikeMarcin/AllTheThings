import Darwin
import Foundation

/// Coalesces small writes while keeping the pending in-memory payload bounded.
///
/// Package construction emits many short, fixed-width records and strings. Writing
/// each one through `FileHandle` turns serialization into hundreds of thousands of
/// syscalls for a large index, so keep a modest buffer and flush large payloads
/// directly.
final class BufferedFileWriter {
    static let defaultBufferSize = 1_048_576

    private let handle: FileHandle
    private let bufferSize: Int
    private var buffer: Data
    private(set) var physicalWriteCount = 0

    init(handle: FileHandle, bufferSize: Int = BufferedFileWriter.defaultBufferSize) {
        precondition(bufferSize > 0, "The file-write buffer must not be empty")
        self.handle = handle
        self.bufferSize = bufferSize
        self.buffer = Data()
        self.buffer.reserveCapacity(bufferSize)
    }

    func write(contentsOf data: Data) throws {
        guard !data.isEmpty else { return }

        if data.count >= bufferSize {
            try flush()
            try writeDirectly(data)
            return
        }

        if buffer.count + data.count > bufferSize {
            try flush()
        }
        buffer.append(data)
    }

    func flush() throws {
        guard !buffer.isEmpty else { return }
        try writeDirectly(buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    private func writeDirectly(_ data: Data) throws {
        try handle.write(contentsOf: data)
        physicalWriteCount += 1
    }
}

enum RecordStoreKind: String, Sendable {
    case empty
    case heapPaged
    case mapped
    case overlay
}

enum RootAttributionError: LocalizedError {
    case tooManyRoots(Int)

    var errorDescription: String? {
        switch self {
        case .tooManyRoots(let count):
            return "The index supports at most \(RootAttributionTable.maximumRootCount.formatted()) roots, but \(count.formatted()) were configured."
        }
    }
}

struct RootAttributionInput: Sendable {
    let path: String
    let isResultRow: Bool
    let isDirectory: Bool
    let isHidden: Bool
    let sizeBytes: UInt64
}

struct RootAttributionBuildResult: Sendable {
    let table: RootAttributionTable
    let rootIDs: [UInt16]
}

struct RootAttributionSummary: Codable, Equatable, Sendable {
    let id: UInt16
    let path: String
    var trackedFileCount: Int
    var directoryCount: Int
    var hiddenCount: Int
    var indexedContentBytes: UInt64
    var pathByteWeight: UInt64

    init(
        id: UInt16,
        path: String,
        trackedFileCount: Int = 0,
        directoryCount: Int = 0,
        hiddenCount: Int = 0,
        indexedContentBytes: UInt64 = 0,
        pathByteWeight: UInt64 = 0
    ) {
        self.id = id
        self.path = path
        self.trackedFileCount = trackedFileCount
        self.directoryCount = directoryCount
        self.hiddenCount = hiddenCount
        self.indexedContentBytes = indexedContentBytes
        self.pathByteWeight = pathByteWeight
    }
}

struct RootAttributionTable: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumRootCount = Int(UInt16.max)
    static let unassignedRootID = UInt16.max

    let schemaVersion: Int
    var roots: [RootAttributionSummary]

    init(schemaVersion: Int = Self.currentSchemaVersion, roots: [RootAttributionSummary]) {
        self.schemaVersion = schemaVersion
        self.roots = roots
    }

    var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion
            && roots.count <= Self.maximumRootCount
            && roots.enumerated().allSatisfy { index, summary in
                summary.id == UInt16(index) && !summary.path.isEmpty
            }
    }

    func rootPath(for id: UInt16) -> String? {
        guard id != Self.unassignedRootID else { return nil }
        let index = Int(id)
        guard index >= 0, index < roots.count else { return nil }
        return roots[index].path
    }

    func rootID(for path: String) -> UInt16? {
        rootID(forNormalizedPath: Self.normalizedPath(path))
    }

    func rootID(forNormalizedPath path: String) -> UInt16? {
        var selected: RootAttributionSummary?
        for summary in roots where RootAttributionMatcher.matches(path: path, rootPath: summary.path) {
            guard let current = selected else {
                selected = summary
                continue
            }
            if summary.path.count > current.path.count || (summary.path.count == current.path.count && summary.id < current.id) {
                selected = summary
            }
        }
        return selected?.id
    }

    func makeMatcher() -> RootAttributionMatcher {
        RootAttributionMatcher(summaries: roots)
    }

    mutating func add(_ input: RootAttributionInput, to rootID: UInt16) {
        adjust(input, rootID: rootID, delta: 1)
    }

    mutating func subtract(_ input: RootAttributionInput, from rootID: UInt16) {
        adjust(input, rootID: rootID, delta: -1)
    }

    private mutating func adjust(_ input: RootAttributionInput, rootID: UInt16, delta: Int) {
        guard rootID != Self.unassignedRootID, input.isResultRow else { return }
        let index = Int(rootID)
        guard index >= 0, index < roots.count else { return }

        if input.isDirectory {
            roots[index].directoryCount = max(0, roots[index].directoryCount + delta)
        } else {
            roots[index].trackedFileCount = max(0, roots[index].trackedFileCount + delta)
            if delta >= 0 {
                roots[index].indexedContentBytes &+= input.sizeBytes
            } else {
                roots[index].indexedContentBytes = roots[index].indexedContentBytes > input.sizeBytes
                    ? roots[index].indexedContentBytes - input.sizeBytes
                    : 0
            }
        }

        if input.isHidden {
            roots[index].hiddenCount = max(0, roots[index].hiddenCount + delta)
        }

        let pathBytes = UInt64(input.path.utf8.count)
        if delta >= 0 {
            roots[index].pathByteWeight &+= pathBytes
        } else {
            roots[index].pathByteWeight = roots[index].pathByteWeight > pathBytes
                ? roots[index].pathByteWeight - pathBytes
                : 0
        }
    }

    static func build(
        roots rawRoots: [String],
        rowCount: Int,
        inputAt: (Int) -> RootAttributionInput
    ) throws -> RootAttributionBuildResult {
        let normalizedRoots = normalizedRootPaths(rawRoots)
        guard normalizedRoots.count <= maximumRootCount else {
            throw RootAttributionError.tooManyRoots(normalizedRoots.count)
        }

        var summaries = normalizedRoots.enumerated().map { index, path in
            RootAttributionSummary(id: UInt16(index), path: path)
        }
        let matcher = RootAttributionMatcher(summaries: summaries)

        var rowRootIDs: [UInt16] = []
        rowRootIDs.reserveCapacity(rowCount)

        for rowID in 0..<rowCount {
            let input = inputAt(rowID)
            let ownerID = matcher.rootID(forNormalizedPath: input.path) ?? unassignedRootID
            rowRootIDs.append(ownerID)
            guard ownerID != unassignedRootID, input.isResultRow else { continue }
            summaries[Int(ownerID)].apply(input)
        }

        return RootAttributionBuildResult(
            table: RootAttributionTable(roots: summaries),
            rootIDs: rowRootIDs
        )
    }

    static func normalizedRootPaths(_ roots: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(roots.count)

        for root in roots {
            let path = normalizedPath(root)
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            result.append(path)
        }

        return result
    }

    private static func normalizedPath(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        guard !standardized.isEmpty, standardized != "." else { return "" }
        guard standardized.hasPrefix("/") else { return "/" + standardized }
        return standardized
    }
}

struct RootAttributionMatcher: Sendable {
    private let matchers: [RootAttributionSummary]

    init(summaries: [RootAttributionSummary]) {
        self.matchers = summaries.sorted {
            if $0.path.count != $1.path.count { return $0.path.count > $1.path.count }
            return $0.id < $1.id
        }
    }

    func rootID(forNormalizedPath path: String) -> UInt16? {
        matchers.first { Self.matches(path: path, rootPath: $0.path) }?.id
    }

    static func matches(path: String, rootPath: String) -> Bool {
        if rootPath == "/" {
            return path == "/" || path.hasPrefix("/")
        }
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }
}

private extension RootAttributionSummary {
    mutating func apply(_ input: RootAttributionInput) {
        if input.isDirectory {
            directoryCount += 1
        } else {
            trackedFileCount += 1
            indexedContentBytes &+= input.sizeBytes
        }
        if input.isHidden {
            hiddenCount += 1
        }
        pathByteWeight &+= UInt64(input.path.utf8.count)
    }
}

protocol RecordStore: AnyObject, Sendable {
    var count: Int { get }
    var kind: RecordStoreKind { get }
    var mappedByteSize: Int { get }
    var heapPageCount: Int { get }
    var overlayCount: Int { get }
    var hasColumnarSidecars: Bool { get }
    var hasFastPathLookup: Bool { get }
    var hasContiguousSubtreeRanges: Bool { get }
    var storedVisibleCount: Int? { get }
    var storedResultCount: Int? { get }
    var storedRootAttribution: RootAttributionTable? { get }
    var schemaVersion: Int { get }

    func record(at index: Int) -> FileRecord
    func view(at index: Int) -> RecordSearchView
    func rowID(forPath path: String) -> Int?
    func allRecords() -> [FileRecord]
    func forEachResultRecord(_ body: (FileRecord) -> Void)
    func forEachResultRecordWithRowID(_ body: (Int, FileRecord) -> Void)
    func recordID(at index: Int) -> UInt64
    func path(at index: Int) -> String
    func name(at index: Int) -> String
    func directoryPath(at index: Int) -> String
    func fileExtension(at index: Int) -> String
    func sizeBytes(at index: Int) -> UInt64
    func modifiedTime(at index: Int) -> TimeInterval
    func createdTime(at index: Int) -> TimeInterval?
    func isDirectory(at index: Int) -> Bool
    func isHidden(at index: Int) -> Bool
    func volumeName(at index: Int) -> String
    func normalizedName(at index: Int) -> String
    func normalizedPath(at index: Int) -> String
    func normalizedDirectoryPath(at index: Int) -> String
    func parentRowID(at index: Int) -> Int?
    func subtreeEnd(at index: Int) -> Int
    func makeSubtreeRowCursor(atPath path: String) -> RecordStoreSubtreeCursor
    func rowIDs(inSubtreeAtPath path: String) -> [Int]?
    func depth(at index: Int) -> Int
    func pathSlashCount(at index: Int) -> Int
    func rootID(at index: Int) -> UInt16?
    func rootPath(at index: Int) -> String?
    func isResultRow(at index: Int) -> Bool
    func isVirtual(at index: Int) -> Bool
    func isVisible(at index: Int) -> Bool
    func normalizedPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool
    func normalizedDirectoryPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool
    func normalizedName(at index: Int, contains token: String) -> Bool
    func normalizedName(at index: Int, contains tokenBytes: [UInt8]) -> Bool
    func isHiddenInPath(at index: Int, cache: inout [Int: Bool]) -> Bool
}

/// One bounded cursor step. When `includesEveryRow` is true, callers may
/// consume `rowRange` directly with packed-word or SIMD operations.
struct RecordStoreSubtreeRowBatch: Sendable {
    let rowRange: Range<Int>
    let includesEveryRow: Bool
    let isComplete: Bool

    private let pathFilterStore: RecordStore
    private let subtreePath: String
    private let maskedRows: PackedRowBitSet?

    fileprivate init(
        rowRange: Range<Int>,
        includesEveryRow: Bool,
        isComplete: Bool,
        pathFilterStore: RecordStore,
        subtreePath: String,
        maskedRows: PackedRowBitSet? = nil
    ) {
        self.rowRange = rowRange
        self.includesEveryRow = includesEveryRow && maskedRows == nil
        self.isComplete = isComplete
        self.pathFilterStore = pathFilterStore
        self.subtreePath = subtreePath
        self.maskedRows = maskedRows
    }

    @discardableResult
    func forEachMatchingRow(_ body: (Int) -> Void) -> Int {
        if includesEveryRow {
            for rowID in rowRange {
                body(rowID)
            }
            return rowRange.count
        }

        var emittedRowCount = 0
        if let maskedRows {
            let filtersByPath = !subtreePath.isEmpty
            for rowID in rowRange where !maskedRows.contains(rowID) {
                if filtersByPath,
                   !RootAttributionMatcher.matches(
                       path: pathFilterStore.path(at: rowID),
                       rootPath: subtreePath
                   ) {
                    continue
                }
                emittedRowCount += 1
                body(rowID)
            }
            return emittedRowCount
        }

        for rowID in rowRange where RootAttributionMatcher.matches(
            path: pathFilterStore.path(at: rowID),
            rootPath: subtreePath
        ) {
            emittedRowCount += 1
            body(rowID)
        }
        return emittedRowCount
    }
}

/// Resumable row enumeration tied to one immutable record-store snapshot.
///
/// A cursor retains the store that created it. Contiguous stores enumerate row
/// ranges directly; stores without subtree sidecars use a bounded path-filtered
/// scan. The visit limit therefore bounds work even when few rows match.
struct RecordStoreSubtreeCursor: Sendable {
    fileprivate struct Segment: Sendable {
        var nextRowID: Int
        let endRowID: Int
        let filtersByPath: Bool

        init(_ range: Range<Int>, filtersByPath: Bool = false) {
            self.nextRowID = range.lowerBound
            self.endRowID = range.upperBound
            self.filtersByPath = filtersByPath
        }

        var isEmpty: Bool { nextRowID >= endRowID }
    }

    private let retainedStore: RecordStore
    private let pathFilterStore: RecordStore
    private let subtreePath: String
    private var currentSegment: Segment?
    private var followingSegment: Segment?
    private var finalSegment: Segment?
    private let maskedRows: PackedRowBitSet?

    fileprivate init(
        store: RecordStore,
        subtreePath: String,
        currentSegment: Segment?,
        followingSegment: Segment? = nil,
        finalSegment: Segment? = nil,
        pathFilterStore: RecordStore? = nil,
        maskedRows: PackedRowBitSet? = nil
    ) {
        self.retainedStore = store
        self.pathFilterStore = pathFilterStore ?? store
        self.subtreePath = subtreePath
        self.currentSegment = currentSegment
        self.followingSegment = followingSegment
        self.finalSegment = finalSegment
        self.maskedRows = maskedRows
        advancePastEmptySegment()
    }

    var isComplete: Bool { currentSegment == nil }

    mutating func nextBatch(maximumVisitedRows limit: Int) -> RecordStoreSubtreeRowBatch? {
        precondition(limit >= 0, "Subtree row visit limit must not be negative")
        guard limit > 0, var segment = currentSegment else { return nil }

        let lowerBound = segment.nextRowID
        let upperBound = lowerBound + min(limit, segment.endRowID - lowerBound)
        segment.nextRowID = upperBound
        currentSegment = segment
        advancePastEmptySegment()
        return RecordStoreSubtreeRowBatch(
            rowRange: lowerBound..<upperBound,
            includesEveryRow: !segment.filtersByPath,
            isComplete: isComplete,
            pathFilterStore: pathFilterStore,
            subtreePath: segment.filtersByPath ? subtreePath : "",
            maskedRows: maskedRows
        )
    }

    fileprivate func rebound(to store: RecordStore, maskedRows: PackedRowBitSet? = nil) -> Self {
        Self(
            store: store,
            subtreePath: subtreePath,
            currentSegment: currentSegment,
            followingSegment: followingSegment,
            finalSegment: finalSegment,
            pathFilterStore: pathFilterStore,
            maskedRows: maskedRows ?? self.maskedRows
        )
    }

    private mutating func advancePastEmptySegment() {
        guard currentSegment?.isEmpty != false else { return }
        currentSegment = followingSegment
        followingSegment = finalSegment
        finalSegment = nil
        if currentSegment?.isEmpty != false {
            currentSegment = followingSegment
            followingSegment = nil
        }
    }
}

struct RecordSearchView: Sendable {
    fileprivate let store: RecordStore
    let rowID: Int

    var id: UInt64 { store.recordID(at: rowID) }
    var path: String { store.path(at: rowID) }
    var name: String { store.name(at: rowID) }
    var directoryPath: String { store.directoryPath(at: rowID) }
    var fileExtension: String { store.fileExtension(at: rowID) }
    var sizeBytes: UInt64 { store.sizeBytes(at: rowID) }
    var modifiedTime: TimeInterval { store.modifiedTime(at: rowID) }
    var createdTime: TimeInterval? { store.createdTime(at: rowID) }
    var isDirectory: Bool { store.isDirectory(at: rowID) }
    var isHidden: Bool { store.isHidden(at: rowID) }
    var volumeName: String { store.volumeName(at: rowID) }
    var normalizedName: String { store.normalizedName(at: rowID) }
    var normalizedPath: String { store.normalizedPath(at: rowID) }
    var normalizedDirectoryPath: String { store.normalizedDirectoryPath(at: rowID) }
    var pathSlashCount: Int { store.pathSlashCount(at: rowID) }
    var rootPath: String? { store.rootPath(at: rowID) }

    func materializedRecord() -> FileRecord {
        store.record(at: rowID)
    }
}

struct RecordPackageRecordSource {
    let estimatedRecordCount: Int
    private let enumerateRecords: (@escaping (FileRecord) -> Void) -> Void

    init(
        estimatedRecordCount: Int,
        enumerateRecords: @escaping (@escaping (FileRecord) -> Void) -> Void
    ) {
        self.estimatedRecordCount = max(estimatedRecordCount, 0)
        self.enumerateRecords = enumerateRecords
    }

    init(records: [FileRecord]) {
        self.init(estimatedRecordCount: records.count) { emit in
            for record in records {
                emit(record)
            }
        }
    }

    func forEachRecord(_ body: @escaping (FileRecord) -> Void) {
        enumerateRecords(body)
    }
}

extension RecordStore {
    var mappedByteSize: Int { 0 }
    var heapPageCount: Int { 0 }
    var overlayCount: Int { 0 }
    var hasColumnarSidecars: Bool { false }
    var hasFastPathLookup: Bool { false }
    var hasContiguousSubtreeRanges: Bool { false }
    var storedVisibleCount: Int? { nil }
    var storedResultCount: Int? { nil }
    var storedRootAttribution: RootAttributionTable? { nil }
    var schemaVersion: Int { 0 }

    func view(at index: Int) -> RecordSearchView {
        RecordSearchView(store: self, rowID: index)
    }

    func allRecords() -> [FileRecord] {
        (0..<count).map { record(at: $0) }
    }

    func forEachResultRecord(_ body: (FileRecord) -> Void) {
        forEachResultRecordWithRowID { _, record in
            body(record)
        }
    }

    func forEachResultRecordWithRowID(_ body: (Int, FileRecord) -> Void) {
        for index in 0..<count where isResultRow(at: index) {
            body(index, record(at: index))
        }
    }

    func recordID(at index: Int) -> UInt64 { record(at: index).id }
    func path(at index: Int) -> String { record(at: index).path }
    func name(at index: Int) -> String { record(at: index).name }
    func directoryPath(at index: Int) -> String { record(at: index).directoryPath }
    func fileExtension(at index: Int) -> String { record(at: index).fileExtension }
    func sizeBytes(at index: Int) -> UInt64 { record(at: index).sizeBytes }
    func modifiedTime(at index: Int) -> TimeInterval { record(at: index).modifiedTime }
    func createdTime(at index: Int) -> TimeInterval? { record(at: index).createdTime }
    func isDirectory(at index: Int) -> Bool { record(at: index).isDirectory }
    func isHidden(at index: Int) -> Bool { record(at: index).isHidden }
    func volumeName(at index: Int) -> String { record(at: index).volumeName }
    func normalizedName(at index: Int) -> String { record(at: index).normalizedName }
    func normalizedPath(at index: Int) -> String { record(at: index).normalizedPath }
    func normalizedDirectoryPath(at index: Int) -> String {
        if let parent = parentRowID(at: index), parent != index {
            return normalizedPath(at: parent)
        }
        return FuzzyMatcher.normalize(directoryPath(at: index))
    }
    func parentRowID(at index: Int) -> Int? {
        let record = record(at: index)
        guard record.directoryPath != record.path else { return nil }
        return rowID(forPath: record.directoryPath)
    }
    func subtreeEnd(at index: Int) -> Int { index + 1 }
    func makeSubtreeRowCursor(atPath path: String) -> RecordStoreSubtreeCursor {
        RecordStoreSubtreeCursor(
            store: self,
            subtreePath: path,
            currentSegment: .init(0..<count, filtersByPath: true)
        )
    }
    func rowIDs(inSubtreeAtPath path: String) -> [Int]? {
        guard hasContiguousSubtreeRanges, let rowID = rowID(forPath: path) else { return nil }
        return Array(rowID..<subtreeEnd(at: rowID))
    }
    func depth(at index: Int) -> Int {
        let path = path(at: index)
        return path.split(separator: "/").count
    }
    func pathSlashCount(at index: Int) -> Int {
        var count = 0
        for byte in path(at: index).utf8 where byte == UInt8(ascii: "/") {
            count += 1
            if count == 30 { break }
        }
        return count
    }
    func rootID(at index: Int) -> UInt16? { nil }
    func rootPath(at index: Int) -> String? {
        guard let rootID = rootID(at: index) else { return nil }
        return storedRootAttribution?.rootPath(for: rootID)
    }
    func isResultRow(at index: Int) -> Bool { true }
    func isVirtual(at index: Int) -> Bool { false }

    func isVisible(at index: Int) -> Bool {
        guard isResultRow(at: index) else { return false }
        var cache: [Int: Bool] = [:]
        return !isHiddenInPath(at: index, cache: &cache)
    }

    func normalizedPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool {
        if let cached = cache[index] {
            return cached
        }

        let containsToken = normalizedPath(at: index).containsNormalizedText(token)
        if isDirectory(at: index) {
            cache[index] = containsToken
        }
        return containsToken
    }

    func normalizedDirectoryPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool {
        if let parent = parentRowID(at: index), parent != index {
            return normalizedPath(at: parent, contains: token, cache: &cache)
        }
        return FuzzyMatcher.normalize(directoryPath(at: index)).containsNormalizedText(token)
    }

    func normalizedName(at index: Int, contains token: String) -> Bool {
        normalizedName(at: index).containsNormalizedText(token)
    }

    func normalizedName(at index: Int, contains tokenBytes: [UInt8]) -> Bool {
        normalizedName(at: index).contains(String(decoding: tokenBytes, as: UTF8.self))
    }

    func isHiddenInPath(at index: Int, cache: inout [Int: Bool]) -> Bool {
        if let cached = cache[index] {
            return cached
        }

        let record = record(at: index)
        let parent = parentRowID(at: index)
        let hidden = record.isHidden
            || (parent.map { $0 != index && isHiddenInPath(at: $0, cache: &cache) } ?? false)
        if record.isDirectory || parent == nil {
            cache[index] = hidden
        }
        return hidden
    }
}

final class EmptyRecordStore: RecordStore {
    static let shared = EmptyRecordStore()

    let count = 0
    let kind = RecordStoreKind.empty

    private init() {}

    func record(at index: Int) -> FileRecord {
        preconditionFailure("Record index \(index) is out of bounds")
    }

    func rowID(forPath path: String) -> Int? {
        nil
    }
}

final class HeapPagedRecordStore: RecordStore {
    static let pageSize = 4_096

    let kind = RecordStoreKind.heapPaged
    let pages: [[FileRecord]]
    private let pathIndex: [String: Int]?
    private let visiblePages: [[Bool]]
    private let rootIDPages: [[UInt16]]?
    let storedRootAttribution: RootAttributionTable?
    let count: Int

    var heapPageCount: Int { pages.count }
    var hasFastPathLookup: Bool { pathIndex != nil }
    var storedResultCount: Int? { count }

    /// Pass `isVisible` when a directory outside `records` can hide them.
    init(
        records: [FileRecord],
        buildsPathIndex: Bool = true,
        roots: [String] = [],
        isVisible: ((FileRecord) -> Bool)? = nil
    ) {
        var builtPages: [[FileRecord]] = []
        builtPages.reserveCapacity((records.count + Self.pageSize - 1) / Self.pageSize)

        var start = 0
        while start < records.count {
            let end = min(start + Self.pageSize, records.count)
            builtPages.append(Array(records[start..<end]))
            start = end
        }

        self.pages = builtPages
        self.count = records.count
        if buildsPathIndex {
            var pathIndex: [String: Int] = [:]
            pathIndex.reserveCapacity(records.count)
            for (index, record) in records.enumerated() {
                pathIndex[record.path] = index
            }
            self.pathIndex = pathIndex
        } else {
            self.pathIndex = nil
        }
        self.visiblePages = isVisible.map { isVisible in builtPages.map { $0.map(isVisible) } }
            ?? Self.makeVisiblePages(from: builtPages)
        let attribution = try? RootAttributionTable.build(roots: roots, rowCount: records.count) { index in
            let record = records[index]
            return RootAttributionInput(
                path: record.path,
                isResultRow: true,
                isDirectory: record.isDirectory,
                isHidden: record.isHidden,
                sizeBytes: record.sizeBytes
            )
        }
        self.rootIDPages = attribution.map { Self.makeRootIDPages(from: $0.rootIDs) }
        self.storedRootAttribution = attribution?.table
    }

    fileprivate init(
        pages: [[FileRecord]],
        count: Int,
        pathIndex: [String: Int]?,
        visiblePages: [[Bool]]? = nil,
        hiddenDirectoryPaths: Set<String>? = nil,
        rootIDPages: [[UInt16]]?,
        rootAttribution: RootAttributionTable?
    ) {
        self.pages = pages
        self.count = count
        self.pathIndex = pathIndex
        self.visiblePages = visiblePages ?? Self.makeVisiblePages(
            from: pages,
            knownHiddenDirectoryPaths: hiddenDirectoryPaths
        )
        self.rootIDPages = rootIDPages
        self.storedRootAttribution = rootAttribution
    }

    func record(at index: Int) -> FileRecord {
        precondition(index >= 0 && index < count, "Record index \(index) is out of bounds")
        return pages[index / Self.pageSize][index % Self.pageSize]
    }

    func isVisible(at index: Int) -> Bool {
        guard index >= 0, index < count else { return false }
        return visiblePages[index / Self.pageSize][index % Self.pageSize]
    }

    func isHiddenInPath(at index: Int, cache _: inout [Int: Bool]) -> Bool {
        !isVisible(at: index)
    }

    func rowID(forPath path: String) -> Int? {
        if let pathIndex {
            return pathIndex[path]
        }

        for row in 0..<count where record(at: row).path == path {
            return row
        }
        return nil
    }

    func recordID(at index: Int) -> UInt64 { record(at: index).id }

    func rootID(at index: Int) -> UInt16? {
        guard let rootIDPages, index >= 0, index < count else { return nil }
        let pageIndex = index / Self.pageSize
        let pageOffset = index % Self.pageSize
        guard pageIndex < rootIDPages.count, pageOffset < rootIDPages[pageIndex].count else { return nil }
        let rootID = rootIDPages[pageIndex][pageOffset]
        return rootID == RootAttributionTable.unassignedRootID ? nil : rootID
    }

    func rootPath(at index: Int) -> String? {
        guard let rootID = rootID(at: index) else { return nil }
        return storedRootAttribution?.rootPath(for: rootID)
    }

    private static func makeRootIDPages(from rootIDs: [UInt16]) -> [[UInt16]] {
        var pages: [[UInt16]] = []
        pages.reserveCapacity((rootIDs.count + pageSize - 1) / pageSize)

        var start = 0
        while start < rootIDs.count {
            let end = min(start + pageSize, rootIDs.count)
            pages.append(Array(rootIDs[start..<end]))
            start = end
        }
        return pages
    }

    private static func parentDirectoryPath(of path: String) -> String? {
        guard path.count > 1, let slash = path.lastIndex(of: "/") else { return nil }
        if slash == path.startIndex {
            return "/"
        }
        return String(path[..<slash])
    }

    private static func makeVisiblePages(
        from pages: [[FileRecord]],
        knownHiddenDirectoryPaths: Set<String>? = nil
    ) -> [[Bool]] {
        let hiddenDirectoryPaths: Set<String>
        if let knownHiddenDirectoryPaths {
            hiddenDirectoryPaths = knownHiddenDirectoryPaths
        } else {
            var collected = Set<String>()
            for page in pages {
                for record in page where record.isDirectory && record.isHidden {
                    collected.insert(record.path)
                }
            }
            hiddenDirectoryPaths = collected
        }

        if hiddenDirectoryPaths.isEmpty {
            return pages.map { page in
                page.map { !$0.isHidden }
            }
        }

        var directoryHiddenCache: [String: Bool] = [:]
        directoryHiddenCache.reserveCapacity(min(hiddenDirectoryPaths.count * 8, 16_384))

        func directoryHasHiddenAncestor(_ directoryPath: String) -> Bool {
            if let cached = directoryHiddenCache[directoryPath] {
                return cached
            }
            var chain: [String] = []
            var cursor = directoryPath
            var hidden = false
            while !cursor.isEmpty {
                if let cached = directoryHiddenCache[cursor] {
                    hidden = cached
                    break
                }
                if hiddenDirectoryPaths.contains(cursor) {
                    hidden = true
                    break
                }
                chain.append(cursor)
                guard let parent = parentDirectoryPath(of: cursor), parent != cursor else {
                    break
                }
                cursor = parent
            }
            for visited in chain {
                directoryHiddenCache[visited] = hidden
            }
            return hidden
        }

        return pages.map { page in
            page.map { record in
                guard !record.isHidden else { return false }
                let directoryPath = record.directoryPath
                guard directoryPath != record.path, !directoryPath.isEmpty else { return true }
                return !directoryHasHiddenAncestor(directoryPath)
            }
        }
    }
}

extension HeapPagedRecordStore {
    struct BuilderDiagnostics: Equatable, Sendable {
        let snapshotCount: Int
        let rootAttributionEvaluationCount: Int
        let rootIDPageCopyCount: Int
        let rootIDCopiedElementCount: Int
        let maximumRootIDCopyElementCount: Int
    }

    private struct RootIDPageBuilder {
        private(set) var sealedPages: [[UInt16]] = []
        private(set) var currentPage: [UInt16] = []
        private var currentPageIsShared = false
        private(set) var pageCopyCount = 0
        private(set) var copiedElementCount = 0
        private(set) var maximumCopyElementCount = 0

        init() {
            currentPage.reserveCapacity(HeapPagedRecordStore.pageSize)
        }

        var count: Int {
            sealedPages.count * HeapPagedRecordStore.pageSize + currentPage.count
        }

        mutating func append(_ rootID: UInt16) {
            if currentPage.count == HeapPagedRecordStore.pageSize {
                sealedPages.append(currentPage)
                currentPage = []
                currentPage.reserveCapacity(HeapPagedRecordStore.pageSize)
                currentPageIsShared = false
            } else {
                detachCurrentPageIfNeeded()
            }
            currentPage.append(rootID)
        }

        func value(at index: Int) -> UInt16? {
            guard index >= 0, index < count else { return nil }
            let pageIndex = index / HeapPagedRecordStore.pageSize
            let pageOffset = index % HeapPagedRecordStore.pageSize
            if pageIndex < sealedPages.count {
                return sealedPages[pageIndex][pageOffset]
            }
            return currentPage[pageOffset]
        }

        mutating func replace(at index: Int, with rootID: UInt16) {
            precondition(index >= 0 && index < count, "Root-attribution index \(index) is out of bounds")
            let pageIndex = index / HeapPagedRecordStore.pageSize
            let pageOffset = index % HeapPagedRecordStore.pageSize
            if pageIndex < sealedPages.count {
                var replacement: [UInt16] = []
                replacement.reserveCapacity(HeapPagedRecordStore.pageSize)
                replacement.append(contentsOf: sealedPages[pageIndex])
                recordCopy(of: replacement.count)
                replacement[pageOffset] = rootID
                sealedPages[pageIndex] = replacement
            } else {
                detachCurrentPageIfNeeded()
                currentPage[pageOffset] = rootID
            }
        }

        mutating func snapshotPages() -> [[UInt16]] {
            var pages = sealedPages
            if !currentPage.isEmpty {
                pages.append(currentPage)
                currentPageIsShared = true
            }
            return pages
        }

        private mutating func detachCurrentPageIfNeeded() {
            guard currentPageIsShared else { return }
            var replacement: [UInt16] = []
            replacement.reserveCapacity(HeapPagedRecordStore.pageSize)
            replacement.append(contentsOf: currentPage)
            recordCopy(of: replacement.count)
            currentPage = replacement
            currentPageIsShared = false
        }

        private mutating func recordCopy(of elementCount: Int) {
            pageCopyCount += 1
            copiedElementCount += elementCount
            maximumCopyElementCount = max(maximumCopyElementCount, elementCount)
        }
    }

    struct SnapshotCapture: Sendable {
        fileprivate let pages: [[FileRecord]]
        let count: Int
        fileprivate let pathIndex: [String: Int]?
        fileprivate let hiddenDirectoryPaths: Set<String>
        fileprivate let rootIDPages: [[UInt16]]?
        fileprivate let rootAttribution: RootAttributionTable?

        func materialize() -> HeapPagedRecordStore {
            HeapPagedRecordStore(
                pages: pages,
                count: count,
                pathIndex: pathIndex,
                hiddenDirectoryPaths: hiddenDirectoryPaths,
                rootIDPages: rootIDPages,
                rootAttribution: rootAttribution
            )
        }
    }

    final class Builder: @unchecked Sendable {
        private var sealedPages: [[FileRecord]] = []
        private var currentPage: [FileRecord] = []
        private var pathIndex: [String: Int] = [:]
        private var hiddenDirectoryPaths: Set<String> = []
        private var rootIDPageBuilder: RootIDPageBuilder?
        private var rootAttribution: RootAttributionTable?
        private let rootAttributionMatcher: RootAttributionMatcher?
        private var recordCount = 0
        private var snapshotCount = 0
        private var rootAttributionEvaluationCount = 0

        var count: Int { recordCount }
        var diagnostics: BuilderDiagnostics {
            BuilderDiagnostics(
                snapshotCount: snapshotCount,
                rootAttributionEvaluationCount: rootAttributionEvaluationCount,
                rootIDPageCopyCount: rootIDPageBuilder?.pageCopyCount ?? 0,
                rootIDCopiedElementCount: rootIDPageBuilder?.copiedElementCount ?? 0,
                maximumRootIDCopyElementCount: rootIDPageBuilder?.maximumCopyElementCount ?? 0
            )
        }

        init(reservedCapacity: Int, roots: [String] = []) {
            let attribution = try? RootAttributionTable.build(roots: roots, rowCount: 0) { _ in
                preconditionFailure("An empty root-attribution build cannot request a row")
            }
            rootIDPageBuilder = attribution.map { _ in RootIDPageBuilder() }
            rootAttribution = attribution?.table
            rootAttributionMatcher = attribution?.table.makeMatcher()
            currentPage.reserveCapacity(HeapPagedRecordStore.pageSize)
            pathIndex.reserveCapacity(reservedCapacity)
        }

        func append(_ record: FileRecord) {
            if let existing = pathIndex[record.path] {
                replace(at: existing, with: record)
                return
            }

            if currentPage.count == HeapPagedRecordStore.pageSize {
                sealedPages.append(currentPage)
                currentPage = []
                currentPage.reserveCapacity(HeapPagedRecordStore.pageSize)
            }

            currentPage.append(record)
            pathIndex[record.path] = recordCount
            if record.isDirectory && record.isHidden {
                hiddenDirectoryPaths.insert(record.path)
            }
            appendRootAttribution(for: record)
            recordCount += 1
        }

        func append(contentsOf records: [FileRecord]) {
            for record in records {
                append(record)
            }
        }

        func captureSnapshot(includesPathIndex: Bool = false) -> SnapshotCapture {
            snapshotCount += 1
            var pages = sealedPages
            if !currentPage.isEmpty {
                pages.append(currentPage)
            }
            let rootIDPages = rootIDPageBuilder?.snapshotPages()
            return SnapshotCapture(
                pages: pages,
                count: recordCount,
                pathIndex: includesPathIndex ? pathIndex : nil,
                hiddenDirectoryPaths: hiddenDirectoryPaths,
                rootIDPages: rootIDPages,
                rootAttribution: rootAttribution
            )
        }

        func snapshot(includesPathIndex: Bool = false) -> HeapPagedRecordStore {
            captureSnapshot(includesPathIndex: includesPathIndex).materialize()
        }

        func allRecords() -> [FileRecord] {
            snapshot(includesPathIndex: true).allRecords()
        }

        private func replace(at index: Int, with record: FileRecord) {
            let previousRecord: FileRecord
            if index < sealedPages.count * HeapPagedRecordStore.pageSize {
                previousRecord = sealedPages[index / HeapPagedRecordStore.pageSize][index % HeapPagedRecordStore.pageSize]
                sealedPages[index / HeapPagedRecordStore.pageSize][index % HeapPagedRecordStore.pageSize] = record
            } else {
                previousRecord = currentPage[index - sealedPages.count * HeapPagedRecordStore.pageSize]
                currentPage[index - sealedPages.count * HeapPagedRecordStore.pageSize] = record
            }
            if previousRecord.isDirectory && previousRecord.isHidden {
                hiddenDirectoryPaths.remove(previousRecord.path)
            }
            if record.isDirectory && record.isHidden {
                hiddenDirectoryPaths.insert(record.path)
            }
            replaceRootAttribution(at: index, previousRecord: previousRecord, with: record)
        }

        private func appendRootAttribution(for record: FileRecord) {
            guard rootIDPageBuilder != nil, rootAttribution != nil else { return }
            rootAttributionEvaluationCount += 1
            let input = Self.rootAttributionInput(for: record)
            let rootID = rootAttributionMatcher?.rootID(forNormalizedPath: input.path)
                ?? RootAttributionTable.unassignedRootID
            rootIDPageBuilder?.append(rootID)
            rootAttribution?.add(input, to: rootID)
        }

        private func replaceRootAttribution(at index: Int, previousRecord: FileRecord, with record: FileRecord) {
            guard let previousRootID = rootIDPageBuilder?.value(at: index), rootAttribution != nil else { return }
            rootAttributionEvaluationCount += 1
            rootAttribution?.subtract(Self.rootAttributionInput(for: previousRecord), from: previousRootID)

            let input = Self.rootAttributionInput(for: record)
            let rootID = rootAttributionMatcher?.rootID(forNormalizedPath: input.path)
                ?? RootAttributionTable.unassignedRootID
            rootIDPageBuilder?.replace(at: index, with: rootID)
            rootAttribution?.add(input, to: rootID)
        }

        private static func rootAttributionInput(for record: FileRecord) -> RootAttributionInput {
            RootAttributionInput(
                path: record.path,
                isResultRow: true,
                isDirectory: record.isDirectory,
                isHidden: record.isHidden,
                sizeBytes: record.sizeBytes
            )
        }
    }
}

final class OverlayRecordStore: RecordStore {
    let kind = RecordStoreKind.overlay

    private let base: RecordStore
    private let upserts: [FileRecord]
    private let deletedRows: Set<Int>
    private let deletedRowsSorted: [Int]
    private let visibleBaseCount: Int
    private let pathToOverlay: [String: Int]
    private let baseRowsByPath: [String: Int]?
    private let hiddenOverlayDirectories: Set<String>
    private let unhiddenOverlayDirectories: Set<String>
    private let resultCount: Int
    private let rootAttribution: RootAttributionTable?
    private let rootAttributionMatcher: RootAttributionMatcher?

    var count: Int { visibleBaseCount + upserts.count }
    var mappedByteSize: Int { base.mappedByteSize }
    var heapPageCount: Int { base.heapPageCount }
    var overlayCount: Int { upserts.count + deletedRows.count }
    var hasColumnarSidecars: Bool { base.hasColumnarSidecars }
    var hasFastPathLookup: Bool { base.hasFastPathLookup || baseRowsByPath != nil }
    var storedResultCount: Int? { resultCount }
    var storedRootAttribution: RootAttributionTable? { rootAttribution }
    var schemaVersion: Int { base.schemaVersion }
    var searchBaseStore: RecordStore { base }
    var searchUpserts: [FileRecord] { upserts }
    var deletedBaseRows: Set<Int> { deletedRows }

    func searchUpsert(forPath path: String) -> FileRecord? {
        guard let rowID = pathToOverlay[path] else { return nil }
        return upserts[rowID - visibleBaseCount]
    }

    init(base requestedBase: RecordStore, upserts incomingUpserts: [FileRecord], deletedRows incomingDeletedRows: Set<Int>) {
        let replacingStore = requestedBase as? ReplacingRecordStore
        let priorStore = replacingStore?.overlayBaseStore ?? requestedBase
        let priorOverlay = priorStore as? OverlayRecordStore
        let resolvedBase = priorOverlay?.base ?? priorStore
        var resolvedDeletedRows = priorOverlay?.deletedRows ?? []
        var resolvedUpserts = Dictionary(
            uniqueKeysWithValues: (priorOverlay?.upserts ?? []).map { ($0.path, $0) }
        )
        let baseRowsByPath: [String: Int]?
        if resolvedBase.hasFastPathLookup {
            baseRowsByPath = nil
        } else if let priorOverlay, priorOverlay.base === resolvedBase,
                  let priorBaseRowsByPath = priorOverlay.baseRowsByPath {
            baseRowsByPath = priorBaseRowsByPath
        } else if resolvedUpserts.count + incomingUpserts.count > 8 {
            var rows: [String: Int] = [:]
            rows.reserveCapacity(resolvedBase.count)
            for rowID in 0..<resolvedBase.count {
                rows[resolvedBase.path(at: rowID)] = rowID
            }
            baseRowsByPath = rows
        } else {
            baseRowsByPath = nil
        }

        func resolvedBaseRow(for path: String) -> Int? {
            if let baseRowsByPath {
                return baseRowsByPath[path]
            }
            return resolvedBase.rowID(forPath: path)
        }

        enum PriorRowOrigin {
            case base(Int)
            case upsert(String)
        }

        func origin(of rowID: Int) -> PriorRowOrigin? {
            guard rowID >= 0, rowID < priorStore.count else { return nil }
            guard let priorOverlay else { return .base(rowID) }
            if rowID < priorOverlay.visibleBaseCount {
                return .base(priorOverlay.baseRow(forVisibleIndex: rowID))
            }
            return .upsert(priorOverlay.upserts[rowID - priorOverlay.visibleBaseCount].path)
        }

        func remove(_ rowOrigin: PriorRowOrigin?) {
            switch rowOrigin {
            case .base(let rowID):
                resolvedDeletedRows.insert(rowID)
            case .upsert(let path):
                resolvedUpserts.removeValue(forKey: path)
            case nil:
                break
            }
        }

        func apply(_ record: FileRecord) {
            if let rowID = resolvedBaseRow(for: record.path) {
                resolvedDeletedRows.insert(rowID)
            }
            resolvedUpserts[record.path] = record
        }

        if let replacingStore {
            for (rowID, record) in replacingStore.overlayReplacements.sorted(by: { $0.key < $1.key }) {
                remove(origin(of: rowID))
                if !incomingDeletedRows.contains(rowID) {
                    apply(record)
                }
            }
        }
        for rowID in incomingDeletedRows {
            remove(origin(of: rowID))
        }
        for record in incomingUpserts {
            apply(record)
        }

        resolvedDeletedRows = Set(resolvedDeletedRows.filter { $0 >= 0 && $0 < resolvedBase.count })
        let upserts = resolvedUpserts.values.sorted { $0.path < $1.path }
        self.base = resolvedBase
        self.upserts = upserts
        self.deletedRows = resolvedDeletedRows
        self.deletedRowsSorted = resolvedDeletedRows.sorted()
        let visibleBaseCount = max(resolvedBase.count - resolvedDeletedRows.count, 0)
        self.visibleBaseCount = visibleBaseCount
        self.baseRowsByPath = baseRowsByPath
        self.pathToOverlay = Dictionary(
            uniqueKeysWithValues: upserts.enumerated().map { ($0.element.path, visibleBaseCount + $0.offset) }
        )
        var hiddenOverlayDirectories = Set<String>()
        var unhiddenOverlayDirectories = Set<String>()
        for record in upserts where record.isDirectory {
            if record.isHidden {
                hiddenOverlayDirectories.insert(record.path)
            } else if let baseRow = resolvedBaseRow(for: record.path),
                      resolvedBase.isHidden(at: baseRow) {
                unhiddenOverlayDirectories.insert(record.path)
            }
        }
        self.hiddenOverlayDirectories = hiddenOverlayDirectories
        self.unhiddenOverlayDirectories = unhiddenOverlayDirectories
        let baseResultCount = resolvedBase.storedResultCount
            ?? (0..<resolvedBase.count).filter { resolvedBase.isResultRow(at: $0) }.count
        let deletedResultCount = resolvedDeletedRows.filter { resolvedBase.isResultRow(at: $0) }.count
        self.resultCount = max(0, baseResultCount - deletedResultCount) + upserts.count
        let rootAttribution = Self.adjustedRootAttribution(
            base: resolvedBase,
            upserts: upserts,
            deletedRows: resolvedDeletedRows
        )
        self.rootAttribution = rootAttribution
        self.rootAttributionMatcher = rootAttribution?.makeMatcher()
    }

    func record(at index: Int) -> FileRecord {
        if index < visibleBaseCount {
            return base.record(at: baseRow(forVisibleIndex: index))
        }
        return upserts[index - visibleBaseCount]
    }

    func allRecords() -> [FileRecord] {
        let deletedPaths = Set(
            deletedRows.lazy
                .filter { self.base.isResultRow(at: $0) }
                .map { self.base.path(at: $0) }
        )
        var records = base.allRecords().filter { !deletedPaths.contains($0.path) }
        records.reserveCapacity(resultCount)
        records.append(contentsOf: upserts)
        return records
    }

    func forEachResultRecord(_ body: (FileRecord) -> Void) {
        base.forEachResultRecordWithRowID { baseRow, record in
            guard !deletedRows.contains(baseRow) else { return }
            body(record)
        }
        for record in upserts {
            body(record)
        }
    }

    func forEachResultRecordWithRowID(_ body: (Int, FileRecord) -> Void) {
        var deletedCursor = 0
        let deletedCount = deletedRowsSorted.count
        base.forEachResultRecordWithRowID { baseRow, record in
            while deletedCursor < deletedCount, deletedRowsSorted[deletedCursor] < baseRow {
                deletedCursor += 1
            }
            if deletedCursor < deletedCount, deletedRowsSorted[deletedCursor] == baseRow {
                return
            }
            body(baseRow - deletedCursor, record)
        }
        for (offset, record) in upserts.enumerated() {
            body(visibleBaseCount + offset, record)
        }
    }

    func recordID(at index: Int) -> UInt64 {
        withBaseRowOrUpsert(at: index, baseValue: { base.recordID(at: $0) }, upsertValue: \.id)
    }

    func path(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.path(at: $0) }, upsertValue: \.path)
    }

    func name(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.name(at: $0) }, upsertValue: \.name)
    }

    func directoryPath(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.directoryPath(at: $0) }, upsertValue: \.directoryPath)
    }

    func fileExtension(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.fileExtension(at: $0) }, upsertValue: \.fileExtension)
    }

    func sizeBytes(at index: Int) -> UInt64 {
        withBaseRowOrUpsert(at: index, baseValue: { base.sizeBytes(at: $0) }, upsertValue: \.sizeBytes)
    }

    func modifiedTime(at index: Int) -> TimeInterval {
        withBaseRowOrUpsert(at: index, baseValue: { base.modifiedTime(at: $0) }, upsertValue: \.modifiedTime)
    }

    func createdTime(at index: Int) -> TimeInterval? {
        withBaseRowOrUpsert(at: index, baseValue: { base.createdTime(at: $0) }, upsertValue: \.createdTime)
    }

    func isDirectory(at index: Int) -> Bool {
        withBaseRowOrUpsert(at: index, baseValue: { base.isDirectory(at: $0) }, upsertValue: \.isDirectory)
    }

    func isHidden(at index: Int) -> Bool {
        withBaseRowOrUpsert(at: index, baseValue: { base.isHidden(at: $0) }, upsertValue: \.isHidden)
    }

    func volumeName(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.volumeName(at: $0) }, upsertValue: \.volumeName)
    }

    func normalizedName(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.normalizedName(at: $0) }, upsertValue: \.normalizedName)
    }

    func normalizedPath(at index: Int) -> String {
        withBaseRowOrUpsert(at: index, baseValue: { base.normalizedPath(at: $0) }, upsertValue: \.normalizedPath)
    }

    func parentRowID(at index: Int) -> Int? {
        if index < visibleBaseCount {
            let baseRow = baseRow(forVisibleIndex: index)
            if let parent = base.parentRowID(at: baseRow), let visibleParent = visibleIndex(forBaseRow: parent) {
                return visibleParent
            }
            let parentPath = base.directoryPath(at: baseRow)
            guard parentPath != base.path(at: baseRow) else { return nil }
            return rowID(forPath: parentPath)
        }
        return rowID(forPath: upserts[index - visibleBaseCount].directoryPath)
    }

    func subtreeEnd(at index: Int) -> Int {
        guard index < visibleBaseCount else { return index + 1 }
        return visibleLowerBound(forBaseRowAtLeast: base.subtreeEnd(at: baseRow(forVisibleIndex: index)))
    }

    func makeSubtreeRowCursor(atPath path: String) -> RecordStoreSubtreeCursor {
        let baseSegment: RecordStoreSubtreeCursor.Segment?
        if path == "/" {
            baseSegment = visibleBaseCount > 0 ? .init(0..<visibleBaseCount) : nil
        } else if base.hasContiguousSubtreeRanges, let baseRow = lookupBaseRow(for: path) {
            let lowerBound = visibleLowerBound(forBaseRowAtLeast: baseRow)
            let upperBound = visibleLowerBound(forBaseRowAtLeast: base.subtreeEnd(at: baseRow))
            baseSegment = .init(lowerBound..<upperBound)
        } else if !base.hasColumnarSidecars {
            baseSegment = .init(0..<visibleBaseCount, filtersByPath: true)
        } else {
            baseSegment = nil
        }

        let upsertRanges = upsertSubtreeRanges(atPath: path)
        func segment(for range: Range<Int>?) -> RecordStoreSubtreeCursor.Segment? {
            range.map {
                RecordStoreSubtreeCursor.Segment(
                    (visibleBaseCount + $0.lowerBound)..<(visibleBaseCount + $0.upperBound)
                )
            }
        }
        let firstUpsertSegment = segment(for: upsertRanges.first)
        let secondUpsertSegment = segment(for: upsertRanges.second)
        return RecordStoreSubtreeCursor(
            store: self,
            subtreePath: path,
            currentSegment: baseSegment,
            followingSegment: firstUpsertSegment,
            finalSegment: secondUpsertSegment
        )
    }

    func rowIDs(inSubtreeAtPath path: String) -> [Int]? {
        var rows: [Int] = []
        if let baseRows = base.rowIDs(inSubtreeAtPath: path) {
            rows.reserveCapacity(baseRows.count)
            for baseRow in baseRows {
                if let visibleRow = visibleIndex(forBaseRow: baseRow) {
                    rows.append(visibleRow)
                }
            }
        } else if !base.hasColumnarSidecars {
            for baseRow in 0..<base.count {
                let candidatePath = base.path(at: baseRow)
                guard RootAttributionMatcher.matches(path: candidatePath, rootPath: path) else { continue }
                if let visibleRow = visibleIndex(forBaseRow: baseRow) {
                    rows.append(visibleRow)
                }
            }
        }

        let upsertRanges = upsertSubtreeRanges(atPath: path)
        if let firstRange = upsertRanges.first {
            rows.append(contentsOf: firstRange.map { visibleBaseCount + $0 })
        }
        if let secondRange = upsertRanges.second {
            rows.append(contentsOf: secondRange.map { visibleBaseCount + $0 })
        }
        return rows
    }

    func depth(at index: Int) -> Int {
        if index < visibleBaseCount {
            return base.depth(at: baseRow(forVisibleIndex: index))
        }
        return upserts[index - visibleBaseCount].path.split(separator: "/").count
    }

    func isResultRow(at index: Int) -> Bool {
        if index < visibleBaseCount {
            return base.isResultRow(at: baseRow(forVisibleIndex: index))
        }
        return true
    }

    func isVirtual(at index: Int) -> Bool {
        if index < visibleBaseCount {
            return base.isVirtual(at: baseRow(forVisibleIndex: index))
        }
        return false
    }

    func isVisible(at index: Int) -> Bool {
        if index < visibleBaseCount {
            let bRow = baseRow(forVisibleIndex: index)
            guard base.isResultRow(at: bRow) else { return false }
            if hiddenOverlayDirectories.isEmpty && unhiddenOverlayDirectories.isEmpty {
                return base.isVisible(at: bRow)
            }
            if unhiddenOverlayDirectories.isEmpty {
                guard base.isVisible(at: bRow) else { return false }
                return !hasHiddenOverlayAncestor(of: base.directoryPath(at: bRow))
            }
            guard !base.isHidden(at: bRow) else { return false }
            return !isDirectoryChainHidden(startingAt: base.directoryPath(at: bRow))
        }
        let record = upserts[index - visibleBaseCount]
        return !record.isHidden && !hidesContents(ofDirectory: record.directoryPath)
    }

    /// Whether `directoryPath` or any directory above it is hidden after the overlay's changes.
    private func hidesContents(ofDirectory directoryPath: String) -> Bool {
        if !unhiddenOverlayDirectories.isEmpty {
            return isDirectoryChainHidden(startingAt: directoryPath)
        }
        if hasHiddenOverlayAncestor(of: directoryPath) {
            return true
        }
        guard let baseAncestor = nearestBaseAncestorRow(for: directoryPath) else { return false }
        var cache: [Int: Bool] = [:]
        return base.isHiddenInPath(at: baseAncestor, cache: &cache)
    }

    /// Directories whose hidden state changes the visibility of rows stored elsewhere.
    ///
    /// A name that starts with a dot already hides every path below it, so only the
    /// Finder's hidden flag matters here.
    struct DirectoryVisibilityChanges: Equatable, Sendable {
        let hidden: Set<String>
        let unhidden: Set<String>
        var isEmpty: Bool { hidden.isEmpty && unhidden.isEmpty }
    }

    var directoryVisibilityChanges: DirectoryVisibilityChanges {
        DirectoryVisibilityChanges(
            hidden: hiddenOverlayDirectories.filter { !FileRecord.pathIsHidden($0) },
            unhidden: unhiddenOverlayDirectories
        )
    }

    /// Returns a visibility test for upserted records that looks up each directory once.
    func makeUpsertVisibilityTest() -> (FileRecord) -> Bool {
        var hiddenByDirectory: [String: Bool] = [:]
        return { [self] record in
            guard !record.isHidden else { return false }
            if let hidden = hiddenByDirectory[record.directoryPath] { return !hidden }
            let hidden = hidesContents(ofDirectory: record.directoryPath)
            hiddenByDirectory[record.directoryPath] = hidden
            return !hidden
        }
    }

    /// The base rows that are visible after the overlay's directory changes.
    func visibleBaseRows() -> PackedRowBitSet {
        var visibleRows = PackedRowBitSet(bitCount: base.count)
        for row in 0..<base.count where base.isVisible(at: row) {
            visibleRows.insert(row)
        }

        func updateRows(_ rows: some Sequence<Int>) {
            var hiddenByDirectory: [String: Bool] = [:]
            var lastDirectory: String?
            var lastHidden = false
            for row in rows where base.isResultRow(at: row) {
                let directory = base.directoryPath(at: row)
                if directory != lastDirectory {
                    lastDirectory = directory
                    if let hidden = hiddenByDirectory[directory] {
                        lastHidden = hidden
                    } else {
                        lastHidden = hidesContents(ofDirectory: directory)
                        hiddenByDirectory[directory] = lastHidden
                    }
                }
                if lastHidden || base.isHidden(at: row) {
                    visibleRows.remove(row)
                } else {
                    visibleRows.insert(row)
                }
            }
        }

        let changes = directoryVisibilityChanges
        for directory in changes.hidden.union(changes.unhidden) {
            if base.hasContiguousSubtreeRanges {
                guard let row = lookupBaseRow(for: directory) else { continue }
                updateRows(row..<max(base.subtreeEnd(at: row), row + 1))
            } else {
                updateRows((0..<base.count).lazy.filter { [base] in
                    RootAttributionMatcher.matches(path: base.path(at: $0), rootPath: directory)
                })
            }
        }
        return visibleRows
    }

    func isHiddenInPath(at index: Int, cache: inout [Int: Bool]) -> Bool {
        if index < visibleBaseCount {
            let bRow = baseRow(forVisibleIndex: index)
            if hiddenOverlayDirectories.isEmpty && unhiddenOverlayDirectories.isEmpty {
                return base.isHiddenInPath(at: bRow, cache: &cache)
            }
            if unhiddenOverlayDirectories.isEmpty {
                if base.isHiddenInPath(at: bRow, cache: &cache) {
                    return true
                }
                return hasHiddenOverlayAncestor(of: base.directoryPath(at: bRow))
            }
            if base.isHidden(at: bRow) {
                return true
            }
            return isDirectoryChainHidden(startingAt: base.directoryPath(at: bRow))
        }
        return !isVisible(at: index)
    }

    func rowID(forPath path: String) -> Int? {
        if let row = pathToOverlay[path] {
            return row
        }
        guard let row = lookupBaseRow(for: path), !deletedRows.contains(row) else {
            return nil
        }
        return visibleIndex(forBaseRow: row)
    }

    private func lookupBaseRow(for path: String) -> Int? {
        if let baseRowsByPath {
            return baseRowsByPath[path]
        }
        return base.rowID(forPath: path)
    }

    private static func parentDirectoryPath(of path: String) -> String? {
        guard path.count > 1, let slash = path.lastIndex(of: "/") else { return nil }
        if slash == path.startIndex {
            return "/"
        }
        return String(path[..<slash])
    }

    private func hasHiddenOverlayAncestor(of directoryPath: String) -> Bool {
        guard !hiddenOverlayDirectories.isEmpty else { return false }
        var path = directoryPath
        while !path.isEmpty {
            if hiddenOverlayDirectories.contains(path) {
                return true
            }
            guard let parent = Self.parentDirectoryPath(of: path), parent != path else { break }
            path = parent
        }
        return false
    }

    private func isDirectoryChainHidden(startingAt directoryPath: String) -> Bool {
        var path = directoryPath
        while !path.isEmpty {
            if let overlayRow = pathToOverlay[path], overlayRow >= visibleBaseCount {
                if upserts[overlayRow - visibleBaseCount].isHidden {
                    return true
                }
            } else if let bRow = lookupBaseRow(for: path), !deletedRows.contains(bRow) {
                if base.isHidden(at: bRow) {
                    return true
                }
            }
            guard let parent = Self.parentDirectoryPath(of: path), parent != path else { break }
            path = parent
        }
        return false
    }

    private func nearestBaseAncestorRow(for directoryPath: String) -> Int? {
        var path = directoryPath
        while !path.isEmpty {
            if let rowID = lookupBaseRow(for: path), !deletedRows.contains(rowID) {
                return rowID
            }
            guard let parent = Self.parentDirectoryPath(of: path), parent != path else { break }
            path = parent
        }
        return nil
    }

    func rootID(at index: Int) -> UInt16? {
        if index < visibleBaseCount {
            return base.rootID(at: baseRow(forVisibleIndex: index))
        }
        guard let rootAttributionMatcher else { return nil }
        return rootAttributionMatcher.rootID(forNormalizedPath: upserts[index - visibleBaseCount].path)
    }

    func rootPath(at index: Int) -> String? {
        guard let rootID = rootID(at: index) else { return nil }
        return rootAttribution?.rootPath(for: rootID) ?? base.storedRootAttribution?.rootPath(for: rootID)
    }

    private func withBaseRowOrUpsert<Value>(
        at index: Int,
        baseValue: (Int) -> Value,
        upsertValue: KeyPath<FileRecord, Value>
    ) -> Value {
        precondition(index >= 0 && index < count, "Record index \(index) is out of bounds")
        if index < visibleBaseCount {
            return baseValue(baseRow(forVisibleIndex: index))
        }
        return upserts[index - visibleBaseCount][keyPath: upsertValue]
    }

    private func visibleIndex(forBaseRow row: Int) -> Int? {
        guard !deletedRows.contains(row) else { return nil }
        return visibleLowerBound(forBaseRowAtLeast: row)
    }

    private func visibleLowerBound(forBaseRowAtLeast row: Int) -> Int {
        min(max(row - deletedRowCount(lessThan: row), 0), visibleBaseCount)
    }

    private func baseRow(forVisibleIndex index: Int) -> Int {
        precondition(index >= 0 && index < visibleBaseCount, "Visible base index \(index) is out of bounds")
        var lower = index
        var upper = min(index + deletedRowsSorted.count, base.count - 1)
        while lower < upper {
            let middle = (lower + upper) / 2
            let deletedThroughMiddle = deletedRowCount(lessThan: middle + 1)
            let visibleThroughMiddle = middle + 1 - deletedThroughMiddle
            if visibleThroughMiddle <= index {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func deletedRowCount(lessThan value: Int) -> Int {
        var lower = 0
        var upper = deletedRowsSorted.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if deletedRowsSorted[middle] < value {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func upsertSubtreeRanges(atPath path: String) -> (
        first: Range<Int>?,
        second: Range<Int>?
    ) {
        if path == "/" {
            let range = upsertLowerBound(for: path)..<upsertLowerBound(for: "0")
            return (range.isEmpty ? nil : range, nil)
        }

        let exactOffset = upsertLowerBound(for: path)
        let exactRange = exactOffset < upserts.count && upserts[exactOffset].path == path
            ? exactOffset..<(exactOffset + 1)
            : nil

        let descendantRange = upsertLowerBound(for: path + "/")..<upsertLowerBound(for: path + "0")
        return (exactRange, descendantRange.isEmpty ? nil : descendantRange)
    }

    private func upsertLowerBound(for value: String) -> Int {
        var lower = 0
        var upper = upserts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if upserts[middle].path < value {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private static func adjustedRootAttribution(
        base: RecordStore,
        upserts: [FileRecord],
        deletedRows: Set<Int>
    ) -> RootAttributionTable? {
        guard var table = base.storedRootAttribution else { return nil }

        for rowID in deletedRows {
            guard let rootID = base.rootID(at: rowID) else { continue }
            table.subtract(
                RootAttributionInput(
                    path: base.path(at: rowID),
                    isResultRow: base.isResultRow(at: rowID),
                    isDirectory: base.isDirectory(at: rowID),
                    isHidden: base.isHidden(at: rowID),
                    sizeBytes: base.sizeBytes(at: rowID)
                ),
                from: rootID
            )
        }

        let matcher = table.makeMatcher()
        for record in upserts {
            guard let rootID = matcher.rootID(forNormalizedPath: record.path) else { continue }
            table.add(
                RootAttributionInput(
                    path: record.path,
                    isResultRow: true,
                    isDirectory: record.isDirectory,
                    isHidden: record.isHidden,
                    sizeBytes: record.sizeBytes
                ),
                to: rootID
            )
        }

        return table
    }
}

/// A search-only view that preserves the source store's row identifiers while
/// excluding rows superseded by a structural delta. Persisted postings and sort
/// orders remain valid because the physical row layout never changes.
final class RowMaskingRecordStore: RecordStore {
    private let base: RecordStore
    private let maskedRows: PackedRowBitSet
    /// Replaces the base's visibility when a delta hid or revealed a directory.
    private let visibleRows: PackedRowBitSet?

    var count: Int { base.count }
    var kind: RecordStoreKind { base.kind }
    var mappedByteSize: Int { base.mappedByteSize }
    var heapPageCount: Int { base.heapPageCount }
    var overlayCount: Int { base.overlayCount }
    var hasColumnarSidecars: Bool { base.hasColumnarSidecars }
    var hasFastPathLookup: Bool { base.hasFastPathLookup }
    var hasContiguousSubtreeRanges: Bool { base.hasContiguousSubtreeRanges }
    // These remain physical counts so the source snapshot's row-ordered search
    // structures continue to validate. CompositeSearchState owns live counts.
    var storedVisibleCount: Int? { visibleRows?.setBitCount ?? base.storedVisibleCount }
    var storedResultCount: Int? { base.storedResultCount }
    var storedRootAttribution: RootAttributionTable? { base.storedRootAttribution }
    var schemaVersion: Int { base.schemaVersion }

    init(base: RecordStore, maskedRows: PackedRowBitSet, visibleRows: PackedRowBitSet? = nil) {
        precondition(base.count == maskedRows.bitCount, "A row mask must match its source store")
        precondition(visibleRows.map { $0.bitCount == base.count } ?? true, "Row visibility must match its source store")
        self.base = base
        self.maskedRows = maskedRows
        self.visibleRows = visibleRows
    }

    func record(at index: Int) -> FileRecord { base.record(at: index) }
    func view(at index: Int) -> RecordSearchView { RecordSearchView(store: self, rowID: index) }
    func recordID(at index: Int) -> UInt64 { base.recordID(at: index) }
    func path(at index: Int) -> String { base.path(at: index) }
    func name(at index: Int) -> String { base.name(at: index) }
    func directoryPath(at index: Int) -> String { base.directoryPath(at: index) }
    func fileExtension(at index: Int) -> String { base.fileExtension(at: index) }
    func sizeBytes(at index: Int) -> UInt64 { base.sizeBytes(at: index) }
    func modifiedTime(at index: Int) -> TimeInterval { base.modifiedTime(at: index) }
    func createdTime(at index: Int) -> TimeInterval? { base.createdTime(at: index) }
    func isDirectory(at index: Int) -> Bool { base.isDirectory(at: index) }
    func isHidden(at index: Int) -> Bool { base.isHidden(at: index) }
    func volumeName(at index: Int) -> String { base.volumeName(at: index) }
    func normalizedName(at index: Int) -> String { base.normalizedName(at: index) }
    func normalizedPath(at index: Int) -> String { base.normalizedPath(at: index) }
    func parentRowID(at index: Int) -> Int? { base.parentRowID(at: index) }
    func subtreeEnd(at index: Int) -> Int { base.subtreeEnd(at: index) }
    func depth(at index: Int) -> Int { base.depth(at: index) }
    func pathSlashCount(at index: Int) -> Int { base.pathSlashCount(at: index) }
    func rootID(at index: Int) -> UInt16? { base.rootID(at: index) }
    func rootPath(at index: Int) -> String? { base.rootPath(at: index) }
    func isVirtual(at index: Int) -> Bool { base.isVirtual(at: index) }

    func allRecords() -> [FileRecord] {
        var records: [FileRecord] = []
        records.reserveCapacity(max((base.storedResultCount ?? base.count) - maskedRows.setBitCount, 0))
        forEachResultRecord { records.append($0) }
        return records
    }

    func forEachResultRecord(_ body: (FileRecord) -> Void) {
        base.forEachResultRecordWithRowID { rowID, record in
            guard !maskedRows.contains(rowID) else { return }
            body(record)
        }
    }

    func forEachResultRecordWithRowID(_ body: (Int, FileRecord) -> Void) {
        base.forEachResultRecordWithRowID { rowID, record in
            guard !maskedRows.contains(rowID) else { return }
            body(rowID, record)
        }
    }

    func rowID(forPath path: String) -> Int? {
        guard let rowID = base.rowID(forPath: path), !maskedRows.contains(rowID) else {
            return nil
        }
        return rowID
    }

    func makeSubtreeRowCursor(atPath path: String) -> RecordStoreSubtreeCursor {
        base.makeSubtreeRowCursor(atPath: path).rebound(to: self, maskedRows: maskedRows)
    }

    func rowIDs(inSubtreeAtPath path: String) -> [Int]? {
        base.rowIDs(inSubtreeAtPath: path)?.filter { !maskedRows.contains($0) }
    }

    func isResultRow(at index: Int) -> Bool {
        !maskedRows.contains(index) && base.isResultRow(at: index)
    }

    func isVisible(at index: Int) -> Bool {
        !maskedRows.contains(index) && (visibleRows?.contains(index) ?? base.isVisible(at: index))
    }

    // Masked directory rows remain valid path ancestors for unmasked descendants
    // in the base segment; liveness of returned rows is enforced via isResultRow/isVisible.
    func normalizedPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool {
        base.normalizedPath(at: index, contains: token, cache: &cache)
    }

    func normalizedName(at index: Int, contains token: String) -> Bool {
        base.normalizedName(at: index, contains: token)
    }

    func normalizedName(at index: Int, contains tokenBytes: [UInt8]) -> Bool {
        base.normalizedName(at: index, contains: tokenBytes)
    }

    func isHiddenInPath(at index: Int, cache: inout [Int: Bool]) -> Bool {
        if let visibleRows, base.isResultRow(at: index) {
            return !visibleRows.contains(index)
        }
        return base.isHiddenInPath(at: index, cache: &cache)
    }
}

final class ReplacingRecordStore: RecordStore {
    let kind = RecordStoreKind.overlay

    private let base: RecordStore
    private let replacements: [Int: FileRecord]
    private let hasDirectoryHiddenChanges: Bool
    private let rootAttribution: RootAttributionTable?

    var count: Int { base.count }
    var mappedByteSize: Int { base.mappedByteSize }
    var heapPageCount: Int { base.heapPageCount }
    var overlayCount: Int { replacements.count }
    var hasColumnarSidecars: Bool { base.hasColumnarSidecars }
    var hasFastPathLookup: Bool { base.hasFastPathLookup }
    var hasContiguousSubtreeRanges: Bool { base.hasContiguousSubtreeRanges }
    var storedResultCount: Int? { base.storedResultCount }
    var storedRootAttribution: RootAttributionTable? { rootAttribution }
    var schemaVersion: Int { base.schemaVersion }
    var metadataReplacementCount: Int { replacements.count }
    var metadataReplacementRecords: [FileRecord] {
        replacements.keys.sorted().compactMap { replacements[$0] }
    }
    var metadataBaseStoreKind: RecordStoreKind { base.kind }
    fileprivate var overlayBaseStore: RecordStore { base }
    fileprivate var overlayReplacements: [Int: FileRecord] { replacements }

    init(base: RecordStore, replacements: [Int: FileRecord]) {
        let resolvedBase: RecordStore
        let resolvedReplacements: [Int: FileRecord]
        if let replacingBase = base as? ReplacingRecordStore {
            var mergedReplacements = replacingBase.replacements
            for (rowID, record) in replacements {
                mergedReplacements[rowID] = record
            }
            resolvedBase = replacingBase.base
            resolvedReplacements = mergedReplacements
        } else {
            resolvedBase = base
            resolvedReplacements = replacements
        }
        self.base = resolvedBase
        self.replacements = resolvedReplacements
        self.hasDirectoryHiddenChanges = resolvedReplacements.contains { rowID, replacement in
            replacement.isDirectory && replacement.isHidden != resolvedBase.isHidden(at: rowID)
        }
        self.rootAttribution = Self.adjustedRootAttribution(base: resolvedBase, replacements: resolvedReplacements)
    }

    func record(at index: Int) -> FileRecord {
        replacements[index] ?? base.record(at: index)
    }

    func allRecords() -> [FileRecord] {
        guard !replacements.isEmpty else { return base.allRecords() }

        var records = base.allRecords()
        if records.count == base.count {
            for (rowID, replacement) in replacements where records.indices.contains(rowID) {
                records[rowID] = replacement
            }
            return records
        }

        // Base contains virtual rows, so result indices lag behind physical row IDs.
        guard let maxReplacementRow = replacements.keys.max() else { return records }
        let limit = min(maxReplacementRow, base.count - 1)
        var resultIndex = 0
        if limit >= 0 {
            for rowID in 0...limit where base.isResultRow(at: rowID) {
                if let replacement = replacements[rowID], resultIndex < records.count {
                    records[resultIndex] = replacement
                }
                resultIndex += 1
            }
        }
        return records
    }

    func forEachResultRecord(_ body: (FileRecord) -> Void) {
        base.forEachResultRecordWithRowID { rowID, record in
            body(replacements[rowID] ?? record)
        }
    }

    func forEachResultRecordWithRowID(_ body: (Int, FileRecord) -> Void) {
        base.forEachResultRecordWithRowID { rowID, record in
            body(rowID, replacements[rowID] ?? record)
        }
    }

    func recordID(at index: Int) -> UInt64 {
        replacements[index]?.id ?? base.recordID(at: index)
    }

    func path(at index: Int) -> String {
        replacements[index]?.path ?? base.path(at: index)
    }

    func name(at index: Int) -> String {
        replacements[index]?.name ?? base.name(at: index)
    }

    func directoryPath(at index: Int) -> String {
        replacements[index]?.directoryPath ?? base.directoryPath(at: index)
    }

    func fileExtension(at index: Int) -> String {
        replacements[index]?.fileExtension ?? base.fileExtension(at: index)
    }

    func sizeBytes(at index: Int) -> UInt64 {
        replacements[index]?.sizeBytes ?? base.sizeBytes(at: index)
    }

    func modifiedTime(at index: Int) -> TimeInterval {
        replacements[index]?.modifiedTime ?? base.modifiedTime(at: index)
    }

    func createdTime(at index: Int) -> TimeInterval? {
        if let replacement = replacements[index] {
            return replacement.createdTime
        }
        return base.createdTime(at: index)
    }

    func isDirectory(at index: Int) -> Bool {
        replacements[index]?.isDirectory ?? base.isDirectory(at: index)
    }

    func isHidden(at index: Int) -> Bool {
        replacements[index]?.isHidden ?? base.isHidden(at: index)
    }

    func volumeName(at index: Int) -> String {
        replacements[index]?.volumeName ?? base.volumeName(at: index)
    }

    func normalizedName(at index: Int) -> String {
        replacements[index]?.normalizedName ?? base.normalizedName(at: index)
    }

    func normalizedPath(at index: Int) -> String {
        replacements[index]?.normalizedPath ?? base.normalizedPath(at: index)
    }

    func parentRowID(at index: Int) -> Int? {
        base.parentRowID(at: index)
    }

    func subtreeEnd(at index: Int) -> Int {
        base.subtreeEnd(at: index)
    }

    func makeSubtreeRowCursor(atPath path: String) -> RecordStoreSubtreeCursor {
        base.makeSubtreeRowCursor(atPath: path).rebound(to: self)
    }

    func rowIDs(inSubtreeAtPath path: String) -> [Int]? {
        base.rowIDs(inSubtreeAtPath: path)
    }

    func depth(at index: Int) -> Int {
        base.depth(at: index)
    }

    func pathSlashCount(at index: Int) -> Int {
        base.pathSlashCount(at: index)
    }

    func isResultRow(at index: Int) -> Bool {
        base.isResultRow(at: index)
    }

    func isVirtual(at index: Int) -> Bool {
        base.isVirtual(at: index)
    }

    func isVisible(at index: Int) -> Bool {
        guard isResultRow(at: index) else {
            return false
        }
        if !hasDirectoryHiddenChanges, replacements[index] == nil {
            return base.isVisible(at: index)
        }
        var cache: [Int: Bool] = [:]
        return !isHiddenInPath(at: index, cache: &cache)
    }

    func normalizedPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool {
        guard replacements[index] != nil else {
            return base.normalizedPath(at: index, contains: token, cache: &cache)
        }
        return normalizedPath(at: index).containsNormalizedText(token)
    }

    func normalizedName(at index: Int, contains token: String) -> Bool {
        guard let replacement = replacements[index] else {
            return base.normalizedName(at: index, contains: token)
        }
        return replacement.normalizedName.containsNormalizedText(token)
    }

    func normalizedName(at index: Int, contains tokenBytes: [UInt8]) -> Bool {
        guard let replacement = replacements[index] else {
            return base.normalizedName(at: index, contains: tokenBytes)
        }
        return replacement.normalizedName.contains(String(decoding: tokenBytes, as: UTF8.self))
    }

    func isHiddenInPath(at index: Int, cache: inout [Int: Bool]) -> Bool {
        if let cached = cache[index] {
            return cached
        }
        if !hasDirectoryHiddenChanges, replacements[index] == nil {
            return base.isHiddenInPath(at: index, cache: &cache)
        }
        let hidden: Bool
        if isHidden(at: index) {
            hidden = true
        } else if let parent = base.parentRowID(at: index), parent != index {
            hidden = hasDirectoryHiddenChanges
                ? isHiddenInPath(at: parent, cache: &cache)
                : base.isHiddenInPath(at: parent, cache: &cache)
        } else {
            hidden = false
        }
        if isDirectory(at: index) {
            cache[index] = hidden
        }
        return hidden
    }

    func rowID(forPath path: String) -> Int? {
        base.rowID(forPath: path)
    }

    func rootID(at index: Int) -> UInt16? {
        base.rootID(at: index)
    }

    func rootPath(at index: Int) -> String? {
        guard let rootID = rootID(at: index) else { return nil }
        return rootAttribution?.rootPath(for: rootID) ?? base.rootPath(at: index)
    }

    private static func adjustedRootAttribution(
        base: RecordStore,
        replacements: [Int: FileRecord]
    ) -> RootAttributionTable? {
        guard var table = base.storedRootAttribution else { return nil }

        for (rowID, replacement) in replacements {
            guard let rootID = base.rootID(at: rowID) else { continue }
            table.subtract(
                RootAttributionInput(
                    path: base.path(at: rowID),
                    isResultRow: base.isResultRow(at: rowID),
                    isDirectory: base.isDirectory(at: rowID),
                    isHidden: base.isHidden(at: rowID),
                    sizeBytes: base.sizeBytes(at: rowID)
                ),
                from: rootID
            )
            table.add(
                RootAttributionInput(
                    path: replacement.path,
                    isResultRow: base.isResultRow(at: rowID),
                    isDirectory: replacement.isDirectory,
                    isHidden: replacement.isHidden,
                    sizeBytes: replacement.sizeBytes
                ),
                to: rootID
            )
        }

        return table
    }
}

final class MappedRecordStore: RecordStore {
    let kind = RecordStoreKind.mapped

    private static let recordsMagic: UInt64 = 0x3452575441545441 // ATTRW4 little-endian bytes.
    private static let recordsVersion: UInt32 = 1
    private static let pathLookupMagic: UInt64 = 0x344b4c5441545441 // ATTLK4 little-endian bytes.
    private static let rowSize = 104
    private static let recordsHeaderSize = 32
    private static let pathLookupHeaderSize = 24
    private static let pathLookupEntrySize = 16
    private static let virtualFlag: UInt8 = 1 << 3
    private static let pathSeparator: UInt8 = 47
    private static let checksummedFileNames = [
        SnapshotLayout.FileName.records,
        SnapshotLayout.FileName.strings,
        SnapshotLayout.FileName.interns,
        SnapshotLayout.FileName.pathLookup,
        SnapshotLayout.FileName.parent,
        SnapshotLayout.FileName.flags,
        SnapshotLayout.FileName.visible,
        SnapshotLayout.FileName.subtreeEnd,
        SnapshotLayout.FileName.depth,
        SnapshotLayout.FileName.rootID,
        SnapshotLayout.FileName.roots
    ]

    private struct Row {
        let id: UInt64
        let parent: Int32
        let flags: UInt32
        let sizeBytes: UInt64
        let modifiedBits: UInt64
        let createdBits: UInt64
        let nameOffset: UInt64
        let nameLength: UInt32
        let normalizedNameOffset: UInt64
        let normalizedNameLength: UInt32
        let baseDirectoryOffset: UInt64
        let baseDirectoryLength: UInt32
        let normalizedBaseDirectoryOffset: UInt64
        let normalizedBaseDirectoryLength: UInt32
        let extensionID: UInt32
        let volumeID: UInt32
    }

    private struct PathLookupEntry {
        let hash: UInt64
        let rowID: Int32
    }

    let count: Int
    private let recordsData: Data
    private let stringsData: Data
    private let pathLookupData: Data
    private let pathLookupCount: Int
    private let parentData: Data
    private let flagsData: Data
    private let visibleData: Data
    private let subtreeEndData: Data?
    private let depthData: Data?
    private let rootIDData: Data
    private let rootsByteSize: Int
    private let extensions: [String]
    private let volumes: [String]
    let storedRootAttribution: RootAttributionTable?
    private let visibleCount: Int
    private let resultCount: Int
    private let cache = PathMaterializationCache(limit: 16_384)
    let schemaVersion: Int

    var mappedByteSize: Int {
        recordsData.count + stringsData.count + pathLookupData.count
            + parentData.count + flagsData.count + visibleData.count
            + (subtreeEndData?.count ?? 0) + (depthData?.count ?? 0)
            + rootIDData.count + rootsByteSize
    }
    var hasColumnarSidecars: Bool { true }
    var hasFastPathLookup: Bool { true }
    var hasContiguousSubtreeRanges: Bool { true }
    var storedVisibleCount: Int? { visibleCount }
    var storedResultCount: Int? { resultCount }
    var pathMaterializationCountForTesting: Int { cache.pathCount }

    init(packageURL: URL, schemaVersion: Int = SnapshotLayout.schemaVersion) throws {
        self.schemaVersion = schemaVersion
        let manifestURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.manifest, isDirectory: false)
        let recordsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.records, isDirectory: false)
        let stringsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.strings, isDirectory: false)
        let internsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.interns, isDirectory: false)
        let lookupURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.pathLookup, isDirectory: false)
        let parentURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.parent, isDirectory: false)
        let flagsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.flags, isDirectory: false)
        let visibleURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.visible, isDirectory: false)
        let subtreeEndURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.subtreeEnd, isDirectory: false)
        let depthURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.depth, isDirectory: false)
        let rootIDURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.rootID, isDirectory: false)
        let rootsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.roots, isDirectory: false)

        let manifest = try JSONDecoder().decode(
            CompactSnapshotManifest.self,
            from: Data(contentsOf: manifestURL)
        )
        guard manifest.schemaVersion == schemaVersion else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard let checksums = manifest.fileChecksums,
              Set(checksums.keys) == Set(Self.checksummedFileNames) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let recordsData = try Data(contentsOf: recordsURL, options: [.mappedIfSafe])
        let stringsData = try Data(contentsOf: stringsURL, options: [.mappedIfSafe])
        let internsData = try Data(contentsOf: internsURL, options: [.mappedIfSafe])
        let pathLookupData = try Data(contentsOf: lookupURL, options: [.mappedIfSafe])
        let parentData = try Data(contentsOf: parentURL, options: [.mappedIfSafe])
        let flagsData = try Data(contentsOf: flagsURL, options: [.mappedIfSafe])
        let visibleData = try Data(contentsOf: visibleURL, options: [.mappedIfSafe])
        let subtreeEndData = try Data(contentsOf: subtreeEndURL, options: [.mappedIfSafe])
        let depthData = try Data(contentsOf: depthURL, options: [.mappedIfSafe])
        let rootIDData = try Data(contentsOf: rootIDURL, options: [.mappedIfSafe])
        let rootsData = try Data(contentsOf: rootsURL)

        let mappedFilesByName: [String: Data] = [
            SnapshotLayout.FileName.records: recordsData,
            SnapshotLayout.FileName.strings: stringsData,
            SnapshotLayout.FileName.interns: internsData,
            SnapshotLayout.FileName.pathLookup: pathLookupData,
            SnapshotLayout.FileName.parent: parentData,
            SnapshotLayout.FileName.flags: flagsData,
            SnapshotLayout.FileName.visible: visibleData,
            SnapshotLayout.FileName.subtreeEnd: subtreeEndData,
            SnapshotLayout.FileName.depth: depthData,
            SnapshotLayout.FileName.rootID: rootIDData,
            SnapshotLayout.FileName.roots: rootsData
        ]
        for (fileName, expectedChecksum) in checksums {
            guard let fileData = mappedFilesByName[fileName],
                  Self.checksum(of: fileData) == expectedChecksum else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        self.recordsData = recordsData
        self.stringsData = stringsData
        self.pathLookupData = pathLookupData
        self.parentData = parentData
        self.flagsData = flagsData
        self.visibleData = visibleData
        self.subtreeEndData = subtreeEndData
        self.depthData = depthData
        self.rootIDData = rootIDData
        self.rootsByteSize = rootsData.count
        let rootAttribution = try JSONDecoder().decode(RootAttributionTable.self, from: rootsData)
        guard rootAttribution.isValid else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.storedRootAttribution = rootAttribution

        guard
            recordsData.count >= Self.recordsHeaderSize,
            recordsData.readUInt64LE(at: 0) == Self.recordsMagic,
            recordsData.readUInt32LE(at: 8) == Self.recordsVersion,
            recordsData.readUInt32LE(at: 12) == UInt32(Self.rowSize)
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard
            let rowCount = Int(exactly: recordsData.readUInt64LE(at: 16)),
            rowCount >= 0,
            let rowBytes = Self.checkedProduct(rowCount, Self.rowSize),
            let expectedRecordsSize = Self.checkedSum(Self.recordsHeaderSize, rowBytes),
            recordsData.count == expectedRecordsSize,
            manifest.recordCount == rowCount
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.count = rowCount
        guard
            parentData.count == rowCount * 4,
            flagsData.count == rowCount,
            visibleData.count == Self.bitsetByteCount(for: rowCount),
            rootIDData.count == rowCount * 2,
            subtreeEndData.count == rowCount * 4,
            depthData.count == rowCount * 2
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.visibleCount = Self.countVisibleRows(in: visibleData, rowCount: rowCount)
        self.resultCount = Self.countResultRows(flagsData: flagsData, rowCount: rowCount)
        guard Self.rootIDsAreValid(rootIDData, rowCount: rowCount, rootCount: rootAttribution.roots.count) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        guard
            pathLookupData.count >= Self.pathLookupHeaderSize,
            pathLookupData.readUInt64LE(at: 0) == Self.pathLookupMagic
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard
            let lookupCount = Int(exactly: pathLookupData.readUInt64LE(at: 16)),
            lookupCount >= 0,
            let lookupBytes = Self.checkedProduct(lookupCount, Self.pathLookupEntrySize),
            let expectedLookupSize = Self.checkedSum(Self.pathLookupHeaderSize, lookupBytes),
            pathLookupData.count == expectedLookupSize
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.pathLookupCount = lookupCount

        let interns = try Self.loadInterns(from: internsData)
        // Older scans stored lowercase extensions without folding accents.
        self.extensions = interns.extensions.map(FuzzyMatcher.normalize)
        self.volumes = interns.volumes
        guard Self.packageRowsAreValid(
            recordsData: recordsData,
            stringsData: stringsData,
            pathLookupData: pathLookupData,
            parentData: parentData,
            subtreeEndData: subtreeEndData,
            rowCount: rowCount,
            lookupCount: lookupCount,
            extensionCount: interns.extensions.count,
            volumeCount: interns.volumes.count
        ) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func record(at index: Int) -> FileRecord {
        let row = readRow(index)
        let path = path(at: index)
        let directoryPath = directoryPath(at: index)
        let normalizedName = string(offset: row.normalizedNameOffset, length: row.normalizedNameLength)
        let normalizedPath = normalizedPath(at: index)

        return FileRecord(
            id: row.id,
            path: path,
            name: string(offset: row.nameOffset, length: row.nameLength),
            directoryPath: directoryPath,
            fileExtension: intern(extensions, id: row.extensionID),
            sizeBytes: row.sizeBytes,
            modifiedTime: TimeInterval(bitPattern: row.modifiedBits),
            createdTime: row.flags & 4 == 0 ? nil : TimeInterval(bitPattern: row.createdBits),
            isDirectory: row.flags & 1 != 0,
            isHidden: row.flags & 2 != 0,
            volumeName: intern(volumes, id: row.volumeID),
            normalizedName: normalizedName,
            normalizedPath: normalizedPath
        )
    }

    func rowID(forPath path: String) -> Int? {
        let hash = FileRecord.stableID(for: path)
        let lookupCount = pathLookupCount
        var low = 0
        var high = lookupCount

        while low < high {
            let mid = (low + high) / 2
            let entry = readLookupEntry(mid)
            if entry.hash < hash {
                low = mid + 1
            } else {
                high = mid
            }
        }

        var index = low
        while index < lookupCount {
            let entry = readLookupEntry(index)
            guard entry.hash == hash else { break }
            let rowID = Int(entry.rowID)
            if rowID >= 0, rowID < count, storedPath(at: rowID, equals: path) {
                return rowID
            }
            index += 1
        }

        return nil
    }

    /// Confirms a path-lookup hash match without constructing the stored path.
    ///
    /// Package rows retain each name plus a parent row. Walking those components
    /// backwards lets the common update path compare directly with the caller's
    /// UTF-8 buffer, avoiding recursive string allocation and cache locking for
    /// every existing filesystem entry.
    private func storedPath(at rowID: Int, equals path: String) -> Bool {
        if let result = path.utf8.withContiguousStorageIfAvailable({ pathBytes in
            storedPath(at: rowID, equals: pathBytes)
        }) {
            return result
        }

        let pathBytes = Array(path.utf8)
        return pathBytes.withUnsafeBufferPointer { buffer in
            storedPath(at: rowID, equals: buffer)
        }
    }

    private func storedPath(at initialRowID: Int, equals pathBytes: UnsafeBufferPointer<UInt8>) -> Bool {
        stringsData.withUnsafeBytes { rawStrings in
            let storedBytes = rawStrings.bindMemory(to: UInt8.self)
            var rowID = initialRowID
            var pathEnd = pathBytes.count

            while true {
                let row = readRow(rowID)
                let nameLength = Int(row.nameLength)
                guard nameLength <= pathEnd, row.nameOffset <= UInt64(Int.max) else {
                    return false
                }

                let nameStart = pathEnd - nameLength
                guard Self.bytesEqual(
                    pathBytes,
                    at: nameStart,
                    storedBytes,
                    at: Int(row.nameOffset),
                    count: nameLength
                ) else {
                    return false
                }
                pathEnd = nameStart

                if row.parent >= 0 {
                    let parent = Int(row.parent)
                    guard pathEnd > 0,
                          pathBytes[pathEnd - 1] == Self.pathSeparator,
                          parent >= 0,
                          parent < rowID else {
                        return false
                    }
                    let parentRow = readRow(parent)
                    if parentRow.parent < 0,
                       parentRow.nameLength == 1,
                       parentRow.nameOffset <= UInt64(Int.max),
                       Int(parentRow.nameOffset) < storedBytes.count,
                       storedBytes[Int(parentRow.nameOffset)] == Self.pathSeparator {
                        return pathEnd == 1
                    }
                    pathEnd -= 1
                    rowID = parent
                    continue
                }

                guard row.baseDirectoryOffset <= UInt64(Int.max) else {
                    return false
                }
                let directoryOffset = Int(row.baseDirectoryOffset)
                let directoryLength = Int(row.baseDirectoryLength)
                if directoryLength == 0 {
                    return pathEnd == 0
                }

                if directoryLength == 1,
                   directoryOffset < storedBytes.count,
                   storedBytes[directoryOffset] == Self.pathSeparator {
                    if nameLength == 1,
                       Int(row.nameOffset) < storedBytes.count,
                       storedBytes[Int(row.nameOffset)] == Self.pathSeparator {
                        return pathEnd == 0
                    }
                    return pathEnd == 1 && pathBytes[0] == Self.pathSeparator
                }

                guard pathEnd > 0, pathBytes[pathEnd - 1] == Self.pathSeparator else {
                    return false
                }
                pathEnd -= 1
                return pathEnd == directoryLength && Self.bytesEqual(
                    pathBytes,
                    at: 0,
                    storedBytes,
                    at: directoryOffset,
                    count: directoryLength
                )
            }
        }
    }

    private static func bytesEqual(
        _ lhs: UnsafeBufferPointer<UInt8>,
        at lhsOffset: Int,
        _ rhs: UnsafeBufferPointer<UInt8>,
        at rhsOffset: Int,
        count: Int
    ) -> Bool {
        guard count >= 0,
              count <= lhs.count,
              count <= rhs.count,
              lhsOffset >= 0,
              lhsOffset <= lhs.count - count,
              rhsOffset >= 0,
              rhsOffset <= rhs.count - count else {
            return false
        }
        guard count > 0 else { return true }
        guard let lhsBase = lhs.baseAddress, let rhsBase = rhs.baseAddress else { return false }
        return memcmp(lhsBase.advanced(by: lhsOffset), rhsBase.advanced(by: rhsOffset), count) == 0
    }

    func allRecords() -> [FileRecord] {
        var records: [FileRecord] = []
        records.reserveCapacity(resultCount)
        forEachResultRecord { record in
            records.append(record)
        }
        return records
    }

    func forEachResultRecord(_ body: (FileRecord) -> Void) {
        forEachResultRecordWithRowID { _, record in
            body(record)
        }
    }

    func forEachResultRecordWithRowID(_ body: (Int, FileRecord) -> Void) {
        var materializedPaths = Array<String?>(repeating: nil, count: count)
        var materializedNormalizedPaths = Array<String?>(repeating: nil, count: count)

        for rowID in 0..<count {
            let row = readRow(rowID)
            let name = string(offset: row.nameOffset, length: row.nameLength)
            let normalizedName = string(offset: row.normalizedNameOffset, length: row.normalizedNameLength)
            let directoryPath: String
            let normalizedDirectoryPath: String

            if row.parent >= 0 {
                let parent = Int(row.parent)
                directoryPath = parent < materializedPaths.count
                    ? materializedPaths[parent] ?? path(at: parent)
                    : path(at: parent)
                normalizedDirectoryPath = parent < materializedNormalizedPaths.count
                    ? materializedNormalizedPaths[parent] ?? normalizedPath(at: parent)
                    : normalizedPath(at: parent)
            } else {
                directoryPath = string(offset: row.baseDirectoryOffset, length: row.baseDirectoryLength)
                normalizedDirectoryPath = string(
                    offset: row.normalizedBaseDirectoryOffset,
                    length: row.normalizedBaseDirectoryLength
                )
            }

            let path = Self.join(directory: directoryPath, name: name)
            let normalizedPath = Self.join(directory: normalizedDirectoryPath, name: normalizedName)
            materializedPaths[rowID] = path
            materializedNormalizedPaths[rowID] = normalizedPath

            guard row.flags & UInt32(Self.virtualFlag) == 0 else { continue }
            body(rowID, FileRecord(
                id: row.id,
                path: path,
                name: name,
                directoryPath: directoryPath,
                fileExtension: intern(extensions, id: row.extensionID),
                sizeBytes: row.sizeBytes,
                modifiedTime: TimeInterval(bitPattern: row.modifiedBits),
                createdTime: row.flags & 4 == 0 ? nil : TimeInterval(bitPattern: row.createdBits),
                isDirectory: row.flags & 1 != 0,
                isHidden: row.flags & 2 != 0,
                volumeName: intern(volumes, id: row.volumeID),
                normalizedName: normalizedName,
                normalizedPath: normalizedPath
            ))
        }
    }

    private static func join(directory: String, name: String) -> String {
        if directory.isEmpty {
            return name
        }
        if directory == "/" {
            return name == "/" ? "/" : "/\(name)"
        }
        return "\(directory)/\(name)"
    }

    func recordID(at index: Int) -> UInt64 {
        recordsData.readUInt64LE(at: rowOffset(for: index))
    }
    func parentRowID(at index: Int) -> Int? {
        let parent = parentData.readInt32LE(at: columnOffset(for: index, stride: 4))
        return parent >= 0 ? Int(parent) : nil
    }

    func subtreeEnd(at index: Int) -> Int {
        guard let subtreeEndData else { return index + 1 }
        let end = Int(subtreeEndData.readInt32LE(at: columnOffset(for: index, stride: 4)))
        guard end > index, end <= count else { return index + 1 }
        return end
    }

    func makeSubtreeRowCursor(atPath path: String) -> RecordStoreSubtreeCursor {
        if path == "/" {
            return RecordStoreSubtreeCursor(
                store: self,
                subtreePath: path,
                currentSegment: count > 0 ? .init(0..<count) : nil
            )
        }
        guard let rowID = rowID(forPath: path) else {
            return RecordStoreSubtreeCursor(
                store: self,
                subtreePath: path,
                currentSegment: nil
            )
        }
        return RecordStoreSubtreeCursor(
            store: self,
            subtreePath: path,
            currentSegment: .init(rowID..<subtreeEnd(at: rowID))
        )
    }

    func rowIDs(inSubtreeAtPath path: String) -> [Int]? {
        if path == "/" {
            return Array(0..<count)
        }
        guard let rowID = rowID(forPath: path) else { return nil }
        return Array(rowID..<subtreeEnd(at: rowID))
    }

    func depth(at index: Int) -> Int {
        guard let depthData else {
            return path(at: index).split(separator: "/").count
        }
        return Int(depthData.readUInt16LE(at: columnOffset(for: index, stride: 2)))
    }

    private func isRootSlashRow(_ index: Int) -> Bool {
        let offset = rowOffset(for: index)
        guard recordsData.readInt32LE(at: offset + 8) < 0 else { return false }
        let nameLength = Int(recordsData.readUInt32LE(at: offset + 48))
        guard nameLength == 1 else { return false }
        let nameOffset = Int(recordsData.readUInt64LE(at: offset + 40))
        return nameOffset < stringsData.count && stringsData[nameOffset] == Self.pathSeparator
    }

    func pathSlashCount(at index: Int) -> Int {
        var slashes = 0
        var rowID = index
        while true {
            let parent = parentData.readInt32LE(at: columnOffset(for: rowID, stride: 4))
            if parent >= 0 {
                let parentIndex = Int(parent)
                if !isRootSlashRow(parentIndex) {
                    slashes += 1
                    if slashes >= 30 { return 30 }
                }
                rowID = parentIndex
            } else {
                let offset = rowOffset(for: rowID)
                let baseDirOffset = Int(recordsData.readUInt64LE(at: offset + 64))
                let baseDirLength = Int(recordsData.readUInt32LE(at: offset + 72))
                if baseDirLength == 0 {
                    let nameOffset = Int(recordsData.readUInt64LE(at: offset + 40))
                    let nameLength = Int(recordsData.readUInt32LE(at: offset + 48))
                    if nameLength == 1, nameOffset < stringsData.count, stringsData[nameOffset] == Self.pathSeparator {
                        slashes += 1
                    }
                } else if baseDirLength == 1,
                          baseDirOffset < stringsData.count,
                          stringsData[baseDirOffset] == Self.pathSeparator {
                    slashes += 1
                } else {
                    let upper = min(baseDirOffset + baseDirLength, stringsData.count)
                    for byteOffset in baseDirOffset..<upper where stringsData[byteOffset] == Self.pathSeparator {
                        slashes += 1
                    }
                    slashes += 1
                }
                return min(slashes, 30)
            }
        }
    }

    func name(at index: Int) -> String {
        let row = readRow(index)
        return string(offset: row.nameOffset, length: row.nameLength)
    }

    func directoryPath(at index: Int) -> String {
        if let cached = cache.directoryPath(for: index) {
            return cached
        }

        let row = readRow(index)
        let value: String
        if row.parent >= 0 {
            value = path(at: Int(row.parent))
        } else {
            value = string(offset: row.baseDirectoryOffset, length: row.baseDirectoryLength)
        }
        cache.setDirectoryPath(value, for: index)
        return value
    }

    func path(at index: Int) -> String {
        if let cached = cache.path(for: index) {
            return cached
        }

        let row = readRow(index)
        let name = string(offset: row.nameOffset, length: row.nameLength)
        let directory = directoryPath(at: index)
        let value = Self.join(directory: directory, name: name)
        cache.setPath(value, for: index)
        return value
    }

    func fileExtension(at index: Int) -> String {
        intern(extensions, id: recordsData.readUInt32LE(at: rowOffset(for: index) + 88))
    }
    func sizeBytes(at index: Int) -> UInt64 {
        recordsData.readUInt64LE(at: rowOffset(for: index) + 16)
    }
    func modifiedTime(at index: Int) -> TimeInterval {
        TimeInterval(bitPattern: recordsData.readUInt64LE(at: rowOffset(for: index) + 24))
    }
    func createdTime(at index: Int) -> TimeInterval? {
        let offset = rowOffset(for: index)
        return recordsData.readUInt32LE(at: offset + 12) & 4 == 0
            ? nil
            : TimeInterval(bitPattern: recordsData.readUInt64LE(at: offset + 32))
    }
    func isDirectory(at index: Int) -> Bool { flagsByte(at: index) & 1 != 0 }
    func isHidden(at index: Int) -> Bool { flagsByte(at: index) & 2 != 0 }
    func isVirtual(at index: Int) -> Bool { flagsByte(at: index) & Self.virtualFlag != 0 }
    func isResultRow(at index: Int) -> Bool { !isVirtual(at: index) }
    func isVisible(at index: Int) -> Bool {
        precondition(index >= 0 && index < count, "Record index \(index) is out of bounds")
        return isResultRow(at: index) && Self.bitsetValue(in: visibleData, at: index)
    }
    func volumeName(at index: Int) -> String {
        intern(volumes, id: recordsData.readUInt32LE(at: rowOffset(for: index) + 92))
    }
    func rootID(at index: Int) -> UInt16? {
        let rootID = rootIDData.readUInt16LE(at: columnOffset(for: index, stride: 2))
        return rootID == RootAttributionTable.unassignedRootID ? nil : rootID
    }

    func rootPath(at index: Int) -> String? {
        guard let rootID = rootID(at: index) else { return nil }
        return storedRootAttribution?.rootPath(for: rootID)
    }

    func normalizedName(at index: Int) -> String {
        let offset = rowOffset(for: index)
        return string(
            offset: recordsData.readUInt64LE(at: offset + 52),
            length: recordsData.readUInt32LE(at: offset + 60)
        )
    }
    func normalizedName(at index: Int, contains token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let offset = rowOffset(for: index)
        let lower = Int(recordsData.readUInt64LE(at: offset + 52))
        let length = Int(recordsData.readUInt32LE(at: offset + 60))
        if let matched = token.utf8.withContiguousStorageIfAvailable({ tokenBytes in
            stringsData.containsBytes(tokenBytes, in: lower..<(lower + length))
        }) {
            return matched
        }
        return normalizedName(at: index, contains: Array(token.utf8))
    }

    func normalizedName(at index: Int, contains tokenBytes: [UInt8]) -> Bool {
        guard !tokenBytes.isEmpty else { return false }
        let offset = rowOffset(for: index)
        let lower = Int(recordsData.readUInt64LE(at: offset + 52))
        let length = Int(recordsData.readUInt32LE(at: offset + 60))
        return stringsData.containsBytes(tokenBytes, in: lower..<(lower + length))
    }
    func normalizedPath(at index: Int) -> String {
        if let cached = cache.normalizedPath(for: index) {
            return cached
        }

        let row = readRow(index)
        let name = string(offset: row.normalizedNameOffset, length: row.normalizedNameLength)
        let directory: String
        if row.parent >= 0 {
            directory = normalizedPath(at: Int(row.parent))
        } else {
            directory = string(offset: row.normalizedBaseDirectoryOffset, length: row.normalizedBaseDirectoryLength)
        }

        let value = Self.join(directory: directory, name: name)
        cache.setNormalizedPath(value, for: index)
        return value
    }

    func normalizedPath(at index: Int, contains token: String, cache: inout [Int: Bool]) -> Bool {
        if let cached = cache[index] {
            return cached
        }

        if token.contains("/") {
            let containsToken = normalizedPath(at: index).containsNormalizedText(token)
            if isDirectory(at: index) || parentRowID(at: index) == nil {
                cache[index] = containsToken
            }
            return containsToken
        }

        let row = readRow(index)
        let containsToken: Bool
        if normalizedName(at: index, contains: token) {
            containsToken = true
        } else if row.parent >= 0 {
            containsToken = normalizedPath(at: Int(row.parent), contains: token, cache: &cache)
        } else {
            containsToken = string(
                offset: row.normalizedBaseDirectoryOffset,
                length: row.normalizedBaseDirectoryLength
            ).containsNormalizedText(token)
        }

        if row.flags & 1 != 0 || row.parent < 0 {
            cache[index] = containsToken
        }
        return containsToken
    }

    func isHiddenInPath(at index: Int, cache: inout [Int: Bool]) -> Bool {
        if let cached = cache[index] {
            return cached
        }
        if isResultRow(at: index) {
            let hidden = !Self.bitsetValue(in: visibleData, at: index)
            if isDirectory(at: index) {
                cache[index] = hidden
            }
            return hidden
        }
        let parent = parentRowID(at: index)
        let hidden = isHidden(at: index)
            || (parent.map { $0 != index && isHiddenInPath(at: $0, cache: &cache) } ?? false)
        cache[index] = hidden
        return hidden
    }

    private func readRow(_ index: Int) -> Row {
        let offset = rowOffset(for: index)
        return Row(
            id: recordsData.readUInt64LE(at: offset),
            parent: recordsData.readInt32LE(at: offset + 8),
            flags: recordsData.readUInt32LE(at: offset + 12),
            sizeBytes: recordsData.readUInt64LE(at: offset + 16),
            modifiedBits: recordsData.readUInt64LE(at: offset + 24),
            createdBits: recordsData.readUInt64LE(at: offset + 32),
            nameOffset: recordsData.readUInt64LE(at: offset + 40),
            nameLength: recordsData.readUInt32LE(at: offset + 48),
            normalizedNameOffset: recordsData.readUInt64LE(at: offset + 52),
            normalizedNameLength: recordsData.readUInt32LE(at: offset + 60),
            baseDirectoryOffset: recordsData.readUInt64LE(at: offset + 64),
            baseDirectoryLength: recordsData.readUInt32LE(at: offset + 72),
            normalizedBaseDirectoryOffset: recordsData.readUInt64LE(at: offset + 76),
            normalizedBaseDirectoryLength: recordsData.readUInt32LE(at: offset + 84),
            extensionID: recordsData.readUInt32LE(at: offset + 88),
            volumeID: recordsData.readUInt32LE(at: offset + 92)
        )
    }

    private func rowOffset(for index: Int) -> Int {
        precondition(index >= 0 && index < count, "Record index \(index) is out of bounds")
        return Self.recordsHeaderSize + index * Self.rowSize
    }

    private func columnOffset(for index: Int, stride: Int) -> Int {
        precondition(index >= 0 && index < count, "Record index \(index) is out of bounds")
        return index * stride
    }

    private func flagsByte(at index: Int) -> UInt8 {
        flagsData[columnOffset(for: index, stride: 1)]
    }

    private func readLookupEntry(_ index: Int) -> PathLookupEntry {
        let offset = Self.pathLookupHeaderSize + index * Self.pathLookupEntrySize
        return PathLookupEntry(
            hash: pathLookupData.readUInt64LE(at: offset),
            rowID: pathLookupData.readInt32LE(at: offset + 8)
        )
    }

    private func string(offset: UInt64, length: UInt32) -> String {
        let lower = Int(offset)
        let upper = lower + Int(length)
        guard lower >= 0, upper <= stringsData.count else {
            return ""
        }
        return String(decoding: stringsData[lower..<upper], as: UTF8.self)
    }

    private func intern(_ values: [String], id: UInt32) -> String {
        let index = Int(id)
        guard index >= 0, index < values.count else {
            return ""
        }
        return values[index]
    }

    private static func loadInterns(from data: Data) throws -> (extensions: [String], volumes: [String]) {
        var offset = 0

        func readStringTable() throws -> [String] {
            guard offset + 4 <= data.count else { throw CocoaError(.fileReadCorruptFile) }
            let count = Int(data.readUInt32LE(at: offset))
            offset += 4
            guard count <= (data.count - offset) / 4 else { throw CocoaError(.fileReadCorruptFile) }

            var values: [String] = []
            values.reserveCapacity(count)
            for _ in 0..<count {
                guard offset + 4 <= data.count else { throw CocoaError(.fileReadCorruptFile) }
                let length = Int(data.readUInt32LE(at: offset))
                offset += 4
                guard length <= data.count - offset else { throw CocoaError(.fileReadCorruptFile) }
                values.append(String(decoding: data[offset..<offset + length], as: UTF8.self))
                offset += length
            }
            return values
        }

        let extensions = try readStringTable()
        let volumes = try readStringTable()
        guard offset == data.count else { throw CocoaError(.fileReadCorruptFile) }
        return (extensions, volumes)
    }

    private static func checkedProduct(_ lhs: Int, _ rhs: Int) -> Int? {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? nil : value
    }

    private static func checkedSum(_ lhs: Int, _ rhs: Int) -> Int? {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : value
    }

    private static func packageRowsAreValid(
        recordsData: Data,
        stringsData: Data,
        pathLookupData: Data,
        parentData: Data,
        subtreeEndData: Data?,
        rowCount: Int,
        lookupCount: Int,
        extensionCount: Int,
        volumeCount: Int
    ) -> Bool {
        func validStringRange(offset: UInt64, length: UInt32) -> Bool {
            guard offset <= UInt64(stringsData.count) else { return false }
            return UInt64(length) <= UInt64(stringsData.count) - offset
        }

        for rowID in 0..<rowCount {
            let offset = recordsHeaderSize + rowID * rowSize
            let parent = recordsData.readInt32LE(at: offset + 8)
            guard parent == parentData.readInt32LE(at: rowID * 4),
                  parent == -1 || (parent >= 0 && Int(parent) < rowID),
                  validStringRange(
                    offset: recordsData.readUInt64LE(at: offset + 40),
                    length: recordsData.readUInt32LE(at: offset + 48)
                  ),
                  validStringRange(
                    offset: recordsData.readUInt64LE(at: offset + 52),
                    length: recordsData.readUInt32LE(at: offset + 60)
                  ),
                  validStringRange(
                    offset: recordsData.readUInt64LE(at: offset + 64),
                    length: recordsData.readUInt32LE(at: offset + 72)
                  ),
                  validStringRange(
                    offset: recordsData.readUInt64LE(at: offset + 76),
                    length: recordsData.readUInt32LE(at: offset + 84)
                  ),
                  Int(recordsData.readUInt32LE(at: offset + 88)) < extensionCount,
                  Int(recordsData.readUInt32LE(at: offset + 92)) < volumeCount
            else {
                return false
            }
            if let subtreeEndData {
                let subtreeEnd = Int(subtreeEndData.readInt32LE(at: rowID * 4))
                guard subtreeEnd > rowID, subtreeEnd <= rowCount else { return false }
            }
        }

        var previousHash: UInt64?
        var previousRowID: Int32?
        for index in 0..<lookupCount {
            let offset = pathLookupHeaderSize + index * pathLookupEntrySize
            let hash = pathLookupData.readUInt64LE(at: offset)
            let rowID = pathLookupData.readInt32LE(at: offset + 8)
            guard rowID >= 0, Int(rowID) < rowCount else { return false }
            if let previousHash {
                guard hash > previousHash || (hash == previousHash && rowID >= (previousRowID ?? -1)) else {
                    return false
                }
            }
            previousHash = hash
            previousRowID = rowID
        }
        return true
    }

    private static func checksum(of url: URL) throws -> UInt64 {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return checksum(of: data)
    }

    private static func checksum(of data: Data) -> UInt64 {
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in bytes {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            return hash
        }
    }

    private struct PackageRow {
        let record: FileRecord
        let isVirtual: Bool
    }

    struct PackageRowPreparationDiagnostics: Equatable, Sendable {
        let sourceRecordCount: Int
        let resultRowCount: Int
        let virtualRowCount: Int
        let ancestorPathProbeCount: Int
    }

    private struct PreparedPackageRows {
        let rows: [PackageRow]
        let diagnostics: PackageRowPreparationDiagnostics
    }

    private static func preparePackageRows(
        recordSource: RecordPackageRecordSource,
        roots: [String]
    ) -> PreparedPackageRows {
        var rowsByPath: [String: PackageRow] = [:]
        rowsByPath.reserveCapacity(recordSource.estimatedRecordCount)
        var sourceRecordCount = 0
        var directoryPaths = Set<String>()
        directoryPaths.reserveCapacity(min(recordSource.estimatedRecordCount, 4_096))

        recordSource.forEachRecord { record in
            sourceRecordCount += 1
            rowsByPath[record.path] = PackageRow(record: record, isVirtual: false)
            if record.directoryPath != "/", !record.directoryPath.isEmpty {
                directoryPaths.insert(record.directoryPath)
            }
        }

        var ancestorPathProbeCount = 0
        var virtualRowCount = 0

        func addMissingVirtualDirectory(_ path: String) {
            rowsByPath[path] = PackageRow(
                record: virtualDirectoryRecord(path: path),
                isVirtual: true
            )
            virtualRowCount += 1
        }

        // Roots must retain their complete ancestor chain even when the root itself
        // is already represented by a real row.
        for root in roots {
            var path = packageAncestorPath(through: root)
            while let currentPath = path, currentPath != "/", !currentPath.isEmpty {
                ancestorPathProbeCount += 1
                if rowsByPath[currentPath] == nil {
                    addMissingVirtualDirectory(currentPath)
                }
                path = packageParentPath(of: currentPath)
            }
        }

        // Most records share a directory. Walk each distinct immediate parent only
        // until it joins a chain that is already complete instead of rebuilding all
        // ancestor strings for every record.
        for directoryPath in directoryPaths {
            var path = packageAncestorPath(through: directoryPath)
            while let currentPath = path, currentPath != "/", !currentPath.isEmpty {
                ancestorPathProbeCount += 1
                guard rowsByPath[currentPath] == nil else { break }
                addMissingVirtualDirectory(currentPath)
                path = packageParentPath(of: currentPath)
            }
        }

        var childrenByParent: [String: [String]] = [:]
        childrenByParent.reserveCapacity(rowsByPath.count)
        for (path, row) in rowsByPath {
            let parent = parentPath(for: row.record)
            let parentKey = parent.flatMap { rowsByPath[$0] == nil ? nil : $0 } ?? ""
            childrenByParent[parentKey, default: []].append(path)
        }

        for key in childrenByParent.keys {
            childrenByParent[key]?.sort()
        }

        var ordered: [PackageRow] = []
        ordered.reserveCapacity(rowsByPath.count)
        var seen = Set<String>()
        seen.reserveCapacity(rowsByPath.count)

        func appendDepthFirst(_ path: String) {
            guard seen.insert(path).inserted, let row = rowsByPath[path] else { return }
            ordered.append(row)
            for child in childrenByParent[path] ?? [] {
                appendDepthFirst(child)
            }
        }

        for rootPath in childrenByParent[""] ?? [] {
            appendDepthFirst(rootPath)
        }

        if ordered.count != rowsByPath.count {
            for path in rowsByPath.keys.sorted() {
                appendDepthFirst(path)
            }
        }

        return PreparedPackageRows(
            rows: ordered,
            diagnostics: PackageRowPreparationDiagnostics(
                sourceRecordCount: sourceRecordCount,
                resultRowCount: ordered.count - virtualRowCount,
                virtualRowCount: virtualRowCount,
                ancestorPathProbeCount: ancestorPathProbeCount
            )
        )
    }

    private static func packageAncestorPath(through path: String) -> String? {
        let components = path.split(separator: "/")
        guard !components.isEmpty else { return nil }
        return "/" + components.joined(separator: "/")
    }

    private static func packageParentPath(of path: String) -> String? {
        guard
            path != "/",
            !path.isEmpty,
            let separator = path.lastIndex(of: "/"),
            separator != path.startIndex
        else {
            return nil
        }
        return String(path[..<separator])
    }

    static func packageRowPreparationDiagnosticsForTesting(
        records: [FileRecord],
        roots: [String]
    ) -> PackageRowPreparationDiagnostics {
        preparePackageRows(
            recordSource: RecordPackageRecordSource(records: records),
            roots: roots
        ).diagnostics
    }

    private static func parentPath(for record: FileRecord) -> String? {
        guard record.directoryPath != record.path else { return nil }
        return record.directoryPath
    }

    private static func virtualDirectoryRecord(path: String) -> FileRecord {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let name = url.lastPathComponent.isEmpty ? path : url.lastPathComponent
        return FileRecord(
            id: FileRecord.stableID(for: "att-virtual:\(path)"),
            path: path,
            name: name,
            directoryPath: parent == path ? "/" : parent,
            fileExtension: FuzzyMatcher.normalize(url.pathExtension),
            sizeBytes: 0,
            modifiedTime: 0,
            createdTime: nil,
            isDirectory: true,
            isHidden: FileRecord.pathIsHidden(path),
            volumeName: "",
            normalizedName: FuzzyMatcher.normalize(name),
            normalizedPath: FuzzyMatcher.normalize(path)
        )
    }

    static func writePackage(
        records: [FileRecord],
        roots: [String],
        exclusionPatterns: [String],
        packageURL: URL,
        savedAt: Date = Date(),
        fileManager: FileManager = .default
    ) throws {
        try writePackage(
            recordSource: RecordPackageRecordSource(records: records),
            roots: roots,
            exclusionPatterns: exclusionPatterns,
            packageURL: packageURL,
            savedAt: savedAt,
            fileManager: fileManager
        )
    }

    static func writePackage(
        recordSource: RecordPackageRecordSource,
        roots: [String],
        exclusionPatterns: [String],
        packageURL: URL,
        savedAt: Date = Date(),
        fileManager: FileManager = .default
    ) throws {
        if fileManager.fileExists(atPath: packageURL.path) {
            try fileManager.removeItem(at: packageURL)
        }
        try fileManager.createDirectory(at: packageURL, withIntermediateDirectories: true)
        let preparedRows = preparePackageRows(recordSource: recordSource, roots: roots)
        let packageRows = preparedRows.rows
        let resultCount = preparedRows.diagnostics.resultRowCount
        let rootAttribution = try RootAttributionTable.build(roots: roots, rowCount: packageRows.count) { index in
            let row = packageRows[index]
            return RootAttributionInput(
                path: row.record.path,
                isResultRow: !row.isVirtual,
                isDirectory: row.record.isDirectory,
                isHidden: row.record.isHidden,
                sizeBytes: row.record.sizeBytes
            )
        }

        try JSONEncoder().encode(rootAttribution.table).write(
            to: packageURL.appendingPathComponent(SnapshotLayout.FileName.roots, isDirectory: false),
            options: .atomic
        )

        var extensionIDs: [String: UInt32] = ["": 0]
        var volumeIDs: [String: UInt32] = ["": 0]
        for row in packageRows {
            let record = row.record
            if extensionIDs[record.fileExtension] == nil {
                extensionIDs[record.fileExtension] = UInt32(extensionIDs.count)
            }
            if volumeIDs[record.volumeName] == nil {
                volumeIDs[record.volumeName] = UInt32(volumeIDs.count)
            }
        }

        try writeInterns(
            extensions: sortedInterns(extensionIDs),
            volumes: sortedInterns(volumeIDs),
            to: packageURL.appendingPathComponent(SnapshotLayout.FileName.interns, isDirectory: false)
        )

        let stringsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.strings, isDirectory: false)
        let recordsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.records, isDirectory: false)
        let lookupURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.pathLookup, isDirectory: false)
        let parentURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.parent, isDirectory: false)
        let flagsURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.flags, isDirectory: false)
        let visibleURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.visible, isDirectory: false)
        let subtreeEndURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.subtreeEnd, isDirectory: false)
        let depthURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.depth, isDirectory: false)
        let rootIDURL = packageURL.appendingPathComponent(SnapshotLayout.FileName.rootID, isDirectory: false)

        guard
            fileManager.createFile(atPath: stringsURL.path, contents: nil),
            fileManager.createFile(atPath: recordsURL.path, contents: nil),
            fileManager.createFile(atPath: lookupURL.path, contents: nil)
        else {
            throw CocoaError(.fileWriteUnknown)
        }

        let stringsHandle = try FileHandle(forWritingTo: stringsURL)
        let recordsHandle = try FileHandle(forWritingTo: recordsURL)
        let lookupHandle = try FileHandle(forWritingTo: lookupURL)
        let stringsWriter = BufferedFileWriter(handle: stringsHandle)
        let recordsWriter = BufferedFileWriter(handle: recordsHandle)
        let lookupWriter = BufferedFileWriter(handle: lookupHandle)
        defer {
            try? stringsHandle.close()
            try? recordsHandle.close()
            try? lookupHandle.close()
        }

        var stringOffset: UInt64 = 0
        func appendString(_ value: String) throws -> (offset: UInt64, length: UInt32) {
            let data = Data(value.utf8)
            let result = (stringOffset, UInt32(data.count))
            try stringsWriter.write(contentsOf: data)
            stringOffset += UInt64(data.count)
            return result
        }

        var pathToRow: [String: Int32] = [:]
        pathToRow.reserveCapacity(packageRows.count)
        for (index, row) in packageRows.enumerated() {
            pathToRow[row.record.path] = Int32(index)
        }

        var header = Data()
        header.appendUInt64LE(Self.recordsMagic)
        header.appendUInt32LE(Self.recordsVersion)
        header.appendUInt32LE(UInt32(Self.rowSize))
        header.appendUInt64LE(UInt64(packageRows.count))
        header.appendUInt64LE(0)
        try recordsWriter.write(contentsOf: header)

        var lookupEntries: [(hash: UInt64, rowID: Int32)] = []
        lookupEntries.reserveCapacity(packageRows.count)
        var parentColumn = Data()
        parentColumn.reserveCapacity(packageRows.count * 4)
        var flagColumn = Data()
        flagColumn.reserveCapacity(packageRows.count)
        var parents: [Int32] = []
        parents.reserveCapacity(packageRows.count)
        var flagBytes: [UInt8] = []
        flagBytes.reserveCapacity(packageRows.count)
        var depths = Array(repeating: UInt16(0), count: packageRows.count)
        var rootIDColumn = Data()
        rootIDColumn.reserveCapacity(packageRows.count * 2)

        var rowBuffer = Data()
        rowBuffer.reserveCapacity(Self.rowSize)
        var batchStart = 0
        while batchStart < packageRows.count {
            let batchEnd = min(batchStart + 4_096, packageRows.count)
            try autoreleasepool {
                for index in batchStart..<batchEnd {
                    let packageRow = packageRows[index]
                    let record = packageRow.record
                    let name = try appendString(record.name)
                    let normalizedName = try appendString(record.normalizedName)
                    let parent = record.directoryPath == record.path ? -1 : (pathToRow[record.directoryPath] ?? -1)
                    let baseDirectory: (offset: UInt64, length: UInt32) = parent >= 0 ? (0, 0) : try appendString(record.directoryPath)
                    let normalizedDirectory: (offset: UInt64, length: UInt32) = parent >= 0 ? (0, 0) : try appendString(FuzzyMatcher.normalize(record.directoryPath))

                    var rowFlags: UInt32 = 0
                    if record.isDirectory { rowFlags |= 1 }
                    if record.isHidden { rowFlags |= 2 }
                    if record.createdTime != nil { rowFlags |= 4 }
                    if packageRow.isVirtual { rowFlags |= UInt32(Self.virtualFlag) }
                    let packedFlags = UInt8(truncatingIfNeeded: rowFlags)

                    rowBuffer.removeAll(keepingCapacity: true)
                    rowBuffer.appendUInt64LE(record.id)
                    rowBuffer.appendInt32LE(parent)
                    rowBuffer.appendUInt32LE(rowFlags)
                    rowBuffer.appendUInt64LE(record.sizeBytes)
                    rowBuffer.appendUInt64LE(record.modifiedTime.bitPattern)
                    rowBuffer.appendUInt64LE((record.createdTime ?? 0).bitPattern)
                    rowBuffer.appendUInt64LE(name.offset)
                    rowBuffer.appendUInt32LE(name.length)
                    rowBuffer.appendUInt64LE(normalizedName.offset)
                    rowBuffer.appendUInt32LE(normalizedName.length)
                    rowBuffer.appendUInt64LE(baseDirectory.0)
                    rowBuffer.appendUInt32LE(baseDirectory.1)
                    rowBuffer.appendUInt64LE(normalizedDirectory.0)
                    rowBuffer.appendUInt32LE(normalizedDirectory.1)
                    rowBuffer.appendUInt32LE(extensionIDs[record.fileExtension] ?? 0)
                    rowBuffer.appendUInt32LE(volumeIDs[record.volumeName] ?? 0)
                    rowBuffer.appendUInt64LE(0)

                    precondition(rowBuffer.count == Self.rowSize)
                    try recordsWriter.write(contentsOf: rowBuffer)
                    lookupEntries.append((FileRecord.stableID(for: record.path), Int32(index)))
                    parentColumn.appendInt32LE(parent)
                    flagColumn.append(packedFlags)
                    rootIDColumn.appendUInt16LE(rootAttribution.rootIDs[index])
                    parents.append(parent)
                    flagBytes.append(packedFlags)
                    if parent >= 0 {
                        depths[index] = UInt16(min(Int(depths[Int(parent)]) + 1, Int(UInt16.max)))
                    } else {
                        depths[index] = UInt16(min(record.path.split(separator: "/").count, Int(UInt16.max)))
                    }
                }
            }
            batchStart = batchEnd
        }

        try parentColumn.write(to: parentURL, options: .atomic)
        try flagColumn.write(to: flagsURL, options: .atomic)
        try rootIDColumn.write(to: rootIDURL, options: .atomic)
        try makeVisibleBitset(parents: parents, flags: flagBytes).write(to: visibleURL, options: .atomic)
        try makeSubtreeEndColumn(parents: parents).write(to: subtreeEndURL, options: .atomic)
        var depthColumn = Data()
        depthColumn.reserveCapacity(depths.count * 2)
        for depth in depths {
            depthColumn.appendUInt16LE(depth)
        }
        try depthColumn.write(to: depthURL, options: .atomic)

        lookupEntries.sort {
            if $0.hash != $1.hash { return $0.hash < $1.hash }
            return $0.rowID < $1.rowID
        }

        var lookupHeader = Data()
        lookupHeader.appendUInt64LE(Self.pathLookupMagic)
        lookupHeader.appendUInt32LE(1)
        lookupHeader.appendUInt32LE(UInt32(Self.pathLookupEntrySize))
        lookupHeader.appendUInt64LE(UInt64(lookupEntries.count))
        try lookupWriter.write(contentsOf: lookupHeader)

        var lookupEntryBuffer = Data()
        lookupEntryBuffer.reserveCapacity(Self.pathLookupEntrySize)
        for entry in lookupEntries {
            lookupEntryBuffer.removeAll(keepingCapacity: true)
            lookupEntryBuffer.appendUInt64LE(entry.hash)
            lookupEntryBuffer.appendInt32LE(entry.rowID)
            lookupEntryBuffer.appendUInt32LE(0)
            try lookupWriter.write(contentsOf: lookupEntryBuffer)
        }

        try stringsWriter.flush()
        try recordsWriter.flush()
        try lookupWriter.flush()

        try Data().write(to: packageURL.appendingPathComponent(SnapshotLayout.FileName.modifiedOrder, isDirectory: false))
        try Data().write(to: packageURL.appendingPathComponent(SnapshotLayout.FileName.namePostings, isDirectory: false))
        try Data().write(to: packageURL.appendingPathComponent(SnapshotLayout.FileName.componentPostings, isDirectory: false))
        try Data().write(to: packageURL.appendingPathComponent(SnapshotLayout.FileName.pathPostings, isDirectory: false))
        try Data().write(to: packageURL.appendingPathComponent(SnapshotLayout.FileName.extensionPostings, isDirectory: false))

        var fileChecksums: [String: UInt64] = [:]
        fileChecksums.reserveCapacity(Self.checksummedFileNames.count)
        for fileName in Self.checksummedFileNames {
            fileChecksums[fileName] = try checksum(
                of: packageURL.appendingPathComponent(fileName, isDirectory: false)
            )
        }
        let manifest = CompactSnapshotManifest(
            schemaVersion: SnapshotLayout.schemaVersion,
            savedAt: savedAt,
            roots: roots,
            exclusionPatterns: exclusionPatterns,
            recordCount: packageRows.count,
            resultCount: resultCount,
            fileChecksums: fileChecksums
        )
        let manifestData = try JSONEncoder().encode(manifest)
        try manifestData.write(
            to: packageURL.appendingPathComponent(SnapshotLayout.FileName.manifest, isDirectory: false),
            options: .atomic
        )
    }

    private static func bitsetByteCount(for bitCount: Int) -> Int {
        (bitCount + 7) / 8
    }

    private static func bitsetValue(in data: Data, at index: Int) -> Bool {
        let byte = data[index / 8]
        return byte & (UInt8(1) << UInt8(index % 8)) != 0
    }

    private static func setBit(in data: inout Data, at index: Int) {
        let byteIndex = index / 8
        let mask = UInt8(1) << UInt8(index % 8)
        data[byteIndex] |= mask
    }

    private static func countVisibleRows(in data: Data, rowCount: Int) -> Int {
        guard rowCount > 0 else { return 0 }
        let fullByteCount = rowCount / 8
        let trailingBits = rowCount % 8
        return data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var count = 0
            var offset = 0
            while offset + 8 <= fullByteCount {
                let word = rawBuffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                count += word.nonzeroBitCount
                offset += 8
            }
            while offset < fullByteCount {
                count += bytes[offset].nonzeroBitCount
                offset += 1
            }
            if trailingBits > 0, fullByteCount < bytes.count {
                let mask = UInt8((1 << trailingBits) - 1)
                count += (bytes[fullByteCount] & mask).nonzeroBitCount
            }
            return count
        }
    }

    private static func countResultRows(flagsData: Data, rowCount: Int) -> Int {
        guard rowCount > 0 else { return 0 }

        var count = 0
        for rowID in 0..<rowCount where flagsData[rowID] & virtualFlag == 0 {
            count += 1
        }
        return count
    }

    private static func rootIDsAreValid(_ data: Data, rowCount: Int, rootCount: Int) -> Bool {
        guard data.count == rowCount * 2 else { return false }
        for rowID in 0..<rowCount {
            let rootID = data.readUInt16LE(at: rowID * 2)
            guard rootID == RootAttributionTable.unassignedRootID || Int(rootID) < rootCount else {
                return false
            }
        }
        return true
    }

    private static func makeVisibleBitset(parents: [Int32], flags: [UInt8]) -> Data {
        precondition(parents.count == flags.count)

        var memo = Array(repeating: Int8(-1), count: parents.count)
        func isHiddenInPath(_ rowID: Int) -> Bool {
            switch memo[rowID] {
            case 0:
                return false
            case 1:
                return true
            default:
                break
            }

            let parent = parents[rowID]
            let hidden = flags[rowID] & 2 != 0
                || (parent >= 0 && Int(parent) != rowID && isHiddenInPath(Int(parent)))
            memo[rowID] = hidden ? 1 : 0
            return hidden
        }

        var data = Data(repeating: 0, count: bitsetByteCount(for: parents.count))
        for rowID in 0..<parents.count where flags[rowID] & virtualFlag == 0 && !isHiddenInPath(rowID) {
            setBit(in: &data, at: rowID)
        }
        return data
    }

    private static func makeSubtreeEndColumn(parents: [Int32]) -> Data {
        var ends = (0..<parents.count).map { Int32($0 + 1) }
        guard !parents.isEmpty else { return Data() }

        for rowID in stride(from: parents.count - 1, through: 0, by: -1) {
            let parent = parents[rowID]
            guard parent >= 0 else { continue }
            let parentRow = Int(parent)
            guard parentRow >= 0, parentRow < rowID else { continue }
            ends[parentRow] = max(ends[parentRow], ends[rowID])
        }

        var data = Data()
        data.reserveCapacity(ends.count * 4)
        for end in ends {
            data.appendInt32LE(end)
        }
        return data
    }

    private static func sortedInterns(_ ids: [String: UInt32]) -> [String] {
        ids.sorted { $0.value < $1.value }.map(\.key)
    }

    private static func writeInterns(extensions: [String], volumes: [String], to url: URL) throws {
        var data = Data()
        func appendTable(_ values: [String]) {
            data.appendUInt32LE(UInt32(values.count))
            for value in values {
                let bytes = Data(value.utf8)
                data.appendUInt32LE(UInt32(bytes.count))
                data.append(bytes)
            }
        }
        appendTable(extensions)
        appendTable(volumes)
        try data.write(to: url, options: .atomic)
    }
}

final class MappedIntPostingIndex: @unchecked Sendable {
    private static let magic: UInt64 = 0x3150495441545441 // ATTIP1 little-endian bytes.
    private static let headerSize = 32
    private static let entrySize = 16

    private let data: Data
    private let temporaryURL: URL?
    let keyCount: Int
    let postingCount: Int

    private init(data: Data, temporaryURL: URL?) throws {
        guard
            data.count >= Self.headerSize,
            data.readUInt64LE(at: 0) == Self.magic
        else {
            throw CocoaError(.fileReadCorruptFile)
        }

        guard
            let keyCount = Int(exactly: data.readUInt64LE(at: 8)),
            let postingCount = Int(exactly: data.readUInt64LE(at: 16)),
            keyCount >= 0,
            postingCount >= 0
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let (entryBytes, entryOverflow) = keyCount.multipliedReportingOverflow(by: Self.entrySize)
        let (postingBytes, postingOverflow) = postingCount.multipliedReportingOverflow(by: 4)
        let (headerAndEntries, firstAddOverflow) = Self.headerSize.addingReportingOverflow(entryBytes)
        let (expectedCount, secondAddOverflow) = headerAndEntries.addingReportingOverflow(postingBytes)
        guard !entryOverflow,
              !postingOverflow,
              !firstAddOverflow,
              !secondAddOverflow,
              data.count == expectedCount else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var previousKey: Int32?
        for index in 0..<keyCount {
            let entryOffset = Self.headerSize + index * Self.entrySize
            let key = data.readInt32LE(at: entryOffset)
            let offset = Int(data.readUInt32LE(at: entryOffset + 4))
            let count = Int(data.readUInt32LE(at: entryOffset + 8))
            guard previousKey.map({ key > $0 }) ?? true,
                  offset <= postingCount,
                  count <= postingCount - offset else {
                throw CocoaError(.fileReadCorruptFile)
            }
            previousKey = key
        }

        self.data = data
        self.temporaryURL = temporaryURL
        self.keyCount = keyCount
        self.postingCount = postingCount
    }

    convenience init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        try self.init(data: data, temporaryURL: nil)
    }

    deinit {
        if let temporaryURL {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }

    static func build(from index: [Int: [Int32]], temporaryName: String) throws -> MappedIntPostingIndex? {
        guard !index.isEmpty else { return nil }

        let temporaryURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(temporaryName)-\(UUID().uuidString).bin", isDirectory: false)
        return try build(from: index, outputURL: temporaryURL, removesFileOnDeinit: true)
    }

    static func build(
        from index: [Int: [Int32]],
        outputURL: URL
    ) throws -> MappedIntPostingIndex? {
        guard !index.isEmpty else { return nil }
        return try build(from: index, outputURL: outputURL, removesFileOnDeinit: false)
    }

    private static func build(
        from index: [Int: [Int32]],
        outputURL: URL,
        removesFileOnDeinit: Bool
    ) throws -> MappedIntPostingIndex {
        let sortedEntries = index.sorted { $0.key < $1.key }
        let postingCount = sortedEntries.reduce(0) { $0 + $1.value.count }

        do {
            guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: outputURL)
            let writer = BufferedFileWriter(handle: handle)
            defer { try? handle.close() }

            var buffer = Data()
            buffer.reserveCapacity(4_096)
            buffer.appendUInt64LE(Self.magic)
            buffer.appendUInt64LE(UInt64(sortedEntries.count))
            buffer.appendUInt64LE(UInt64(postingCount))
            buffer.appendUInt64LE(0)
            try writer.write(contentsOf: buffer)

            var postingOffset = 0
            for (key, values) in sortedEntries {
                buffer.removeAll(keepingCapacity: true)
                buffer.appendInt32LE(Int32(key))
                buffer.appendUInt32LE(UInt32(postingOffset))
                buffer.appendUInt32LE(UInt32(values.count))
                buffer.appendUInt32LE(0)
                try writer.write(contentsOf: buffer)
                postingOffset += values.count
            }

            for (_, values) in sortedEntries {
                var offset = 0
                while offset < values.count {
                    let chunkEnd = min(offset + 1_024, values.count)
                    buffer.removeAll(keepingCapacity: true)
                    for value in values[offset..<chunkEnd] {
                        buffer.appendInt32LE(value)
                    }
                    try writer.write(contentsOf: buffer)
                    offset = chunkEnd
                }
            }
            try writer.flush()

            let mapped = try Data(contentsOf: outputURL, options: [.mappedIfSafe])
            return try MappedIntPostingIndex(
                data: mapped,
                temporaryURL: removesFileOnDeinit ? outputURL : nil
            )
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    static func load(from url: URL, fileManager: FileManager = .default) throws -> MappedIntPostingIndex? {
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0 else {
            return nil
        }

        return try MappedIntPostingIndex(contentsOf: url)
    }

    func write(to url: URL) throws {
        // This may replace the source of mapped `data` when an existing snapshot
        // is optimized in place, so retain atomic replacement at this boundary.
        try data.write(to: url, options: .atomic)
    }

    /// A mapped view: opening a frequent gram must not copy all of its rows.
    struct PostingValues: RandomAccessCollection {
        let data: Data
        let offset: Int
        let count: Int

        var startIndex: Int { 0 }
        var endIndex: Int { count }

        subscript(index: Int) -> Int32 {
            precondition(index >= 0 && index < count)
            return data.readInt32LE(at: offset + index * 4)
        }
    }

    func values(for key: Int) -> [Int32]? {
        posting(for: key).map(Array.init)
    }

    func posting(for key: Int) -> PostingValues? {
        var low = 0
        var high = keyCount

        while low < high {
            let mid = (low + high) / 2
            let midKey = entryKey(at: mid)
            if midKey < key {
                low = mid + 1
            } else {
                high = mid
            }
        }

        guard low < keyCount, entryKey(at: low) == key else {
            return nil
        }

        let offset = entryOffset(at: low)
        let count = entryCount(at: low)
        let postingsStart = Self.headerSize + keyCount * Self.entrySize + offset * 4

        return PostingValues(data: data, offset: postingsStart, count: count)
    }

    private func entryKey(at index: Int) -> Int {
        Int(data.readInt32LE(at: Self.headerSize + index * Self.entrySize))
    }

    private func entryOffset(at index: Int) -> Int {
        Int(data.readUInt32LE(at: Self.headerSize + index * Self.entrySize + 4))
    }

    private func entryCount(at index: Int) -> Int {
        Int(data.readUInt32LE(at: Self.headerSize + index * Self.entrySize + 8))
    }
}

enum CompactSearchStructureFiles {
    private static let modifiedOrderMagic: UInt64 = 0x31444f4d54415441 // ATTMOD1 little-endian bytes.
    private static let modifiedOrderVersion: UInt32 = 1
    private static let modifiedOrderHeaderSize = 24

    static func loadModifiedOrder(
        from url: URL,
        expectedCount: Int,
        rowIDUpperBound: Int? = nil,
        fileManager: FileManager = .default
    ) -> [Int]? {
        let rowIDUpperBound = rowIDUpperBound ?? expectedCount
        guard expectedCount >= 0, rowIDUpperBound >= expectedCount, fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let (payloadBytes, mulOverflow) = expectedCount.multipliedReportingOverflow(by: 4)
        let (expectedFileSize, addOverflow) = modifiedOrderHeaderSize.addingReportingOverflow(payloadBytes)
        guard
            !mulOverflow,
            !addOverflow,
            let attributes = try? fileManager.attributesOfItem(atPath: url.path),
            ((attributes[.size] as? NSNumber)?.intValue ?? 0) > 0,
            let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
            data.count == expectedFileSize,
            data.readUInt64LE(at: 0) == modifiedOrderMagic,
            data.readUInt32LE(at: 8) == modifiedOrderVersion,
            Int(exactly: data.readUInt64LE(at: 16)) == expectedCount
        else {
            return nil
        }

        var seen = PackedRowBitSet(bitCount: rowIDUpperBound)
        var order: [Int] = []
        order.reserveCapacity(expectedCount)

        let valid = data.withUnsafeBytes { rawBuffer -> Bool in
            for index in 0..<expectedCount {
                let rowID = Int(Int32(littleEndian: rawBuffer.loadUnaligned(
                    fromByteOffset: modifiedOrderHeaderSize + index * 4,
                    as: Int32.self
                )))
                guard rowID >= 0, rowID < rowIDUpperBound, !seen.contains(rowID) else {
                    return false
                }
                seen.insert(rowID)
                order.append(rowID)
            }
            return true
        }

        return valid ? order : nil
    }

    static func writeModifiedOrder(_ order: [Int], to url: URL) throws {
        var data = Data()
        data.reserveCapacity(modifiedOrderHeaderSize + order.count * 4)
        data.appendUInt64LE(modifiedOrderMagic)
        data.appendUInt32LE(modifiedOrderVersion)
        data.appendUInt32LE(4)
        data.appendUInt64LE(UInt64(order.count))

        for rowID in order {
            data.appendInt32LE(Int32(rowID))
        }

        try data.write(to: url, options: .atomic)
    }
}

struct CompactSnapshotManifest: Codable, Sendable {
    let schemaVersion: Int
    let savedAt: Date
    let roots: [String]
    let exclusionPatterns: [String]
    let recordCount: Int
    let resultCount: Int?
    let rootEventIDs: [String: UInt64]?
    let fileChecksums: [String: UInt64]?

    init(
        schemaVersion: Int,
        savedAt: Date,
        roots: [String],
        exclusionPatterns: [String],
        recordCount: Int,
        resultCount: Int? = nil,
        rootEventIDs: [String: UInt64]? = nil,
        fileChecksums: [String: UInt64]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.roots = roots
        self.exclusionPatterns = exclusionPatterns
        self.recordCount = recordCount
        self.resultCount = resultCount
        self.rootEventIDs = rootEventIDs
        self.fileChecksums = fileChecksums
    }
}

private final class PathMaterializationCache: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var paths: [Int: String] = [:]
    private var directories: [Int: String] = [:]
    private var normalizedPaths: [Int: String] = [:]

    init(limit: Int) {
        self.limit = limit
    }

    var pathCount: Int {
        lock.withLock { paths.count }
    }

    func path(for row: Int) -> String? {
        lock.withLock { paths[row] }
    }

    func setPath(_ value: String, for row: Int) {
        lock.withLock {
            evictIfNeeded(&paths)
            paths[row] = value
        }
    }

    func directoryPath(for row: Int) -> String? {
        lock.withLock { directories[row] }
    }

    func setDirectoryPath(_ value: String, for row: Int) {
        lock.withLock {
            evictIfNeeded(&directories)
            directories[row] = value
        }
    }

    func normalizedPath(for row: Int) -> String? {
        lock.withLock { normalizedPaths[row] }
    }

    func setNormalizedPath(_ value: String, for row: Int) {
        lock.withLock {
            evictIfNeeded(&normalizedPaths)
            normalizedPaths[row] = value
        }
    }

    private func evictIfNeeded(_ values: inout [Int: String]) {
        // Never evict one entry at a time with `keys.first`. Removing the lowest
        // occupied bucket on every insert packs a linear-probing dictionary into
        // one solid run, which makes each lookup walk thousands of entries.
        guard values.count >= limit else { return }
        values.removeAll(keepingCapacity: true)
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

private extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    mutating func appendInt32LE(_ value: Int32) {
        appendUInt32LE(UInt32(bitPattern: value))
    }

    mutating func appendUInt64LE(_ value: UInt64) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        precondition(offset >= 0 && offset + 4 <= count)
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func readInt32LE(at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32LE(at: offset))
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        precondition(offset >= 0 && offset + 2 <= count)
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        precondition(offset >= 0 && offset + 8 <= count)
        var result: UInt64 = 0
        for index in 0..<8 {
            result |= UInt64(self[offset + index]) << UInt64(index * 8)
        }
        return result
    }

    func containsBytes(_ needle: [UInt8], in range: Range<Int>) -> Bool {
        needle.withUnsafeBufferPointer { needleBuffer in
            containsBytes(needleBuffer, in: range)
        }
    }

    func containsBytes(_ needleBuffer: UnsafeBufferPointer<UInt8>, in range: Range<Int>) -> Bool {
        guard !needleBuffer.isEmpty else { return true }
        guard range.lowerBound >= 0, range.upperBound <= count, needleBuffer.count <= range.count else {
            return false
        }

        return withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress,
                  let needleAddress = needleBuffer.baseAddress else {
                return false
            }
            return Self.containsBytes(
                haystack: baseAddress.advanced(by: range.lowerBound),
                haystackCount: range.count,
                needle: needleAddress,
                needleCount: needleBuffer.count
            )
        }
    }

    private static func containsBytes(
        haystack: UnsafePointer<UInt8>,
        haystackCount: Int,
        needle: UnsafePointer<UInt8>,
        needleCount: Int
    ) -> Bool {
        guard needleCount <= haystackCount else { return false }

        let first = needle[0]
        let firstVector = SIMD16<UInt8>(repeating: first)
        let lastStart = haystackCount - needleCount
        var offset = 0

        while offset + 16 <= haystackCount {
            let chunk = UnsafeRawPointer(haystack.advanced(by: offset))
                .loadUnaligned(as: SIMD16<UInt8>.self)
            let matches = chunk .== firstVector
            if any(matches) {
                let limit = Swift.min(16, lastStart - offset + 1)
                for lane in 0..<limit where matches[lane] {
                    if needleCount == 1
                        || memcmp(haystack.advanced(by: offset + lane + 1), needle.advanced(by: 1), needleCount - 1) == 0 {
                        return true
                    }
                }
            }
            offset += 16
        }

        guard offset <= lastStart else { return false }
        for candidate in offset...lastStart where haystack[candidate] == first {
            if needleCount == 1
                || memcmp(haystack.advanced(by: candidate + 1), needle.advanced(by: 1), needleCount - 1) == 0 {
                return true
            }
        }
        return false
    }
}
