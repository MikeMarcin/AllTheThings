import AppKit
@_spi(ATTInternal) import ATTCore
import Carbon.HIToolbox
import CoreServices
import QuartzCore
import UniformTypeIdentifiers

struct IndexActivityMaintenanceRequest: Equatable, Sendable {
    static let foregroundActivation = Self(background: false, promotePendingWork: true)
    static let foregroundInitialization = Self(background: false, promotePendingWork: false)
    static let backgroundTransition = Self(background: true, promotePendingWork: false)

    let background: Bool
    let promotePendingWork: Bool

    static func applicationActivityChanged(isActive: Bool) -> Self {
        isActive ? foregroundActivation : backgroundTransition
    }
}

enum AppRuntimeStatusFormatter {
    static let transientReadyStatusDisplayDuration: TimeInterval = 5

    static func windowTitle(version: String?, build: String?) -> String {
        "AllTheThings"
    }

    static func footerVersion(version: String?, build: String?) -> String {
        switch (version, build) {
        case let (version?, _) where !version.isEmpty:
            return version
        case let (_, build?) where !build.isEmpty:
            return build
        default:
            return ""
        }
    }

    static func operationElapsed(_ elapsed: TimeInterval) -> String {
        let totalSeconds = max(Int(elapsed.rounded()), 0)
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return "\(hours)h \(String(format: "%02dm", minutes))"
        }
        if minutes > 0 {
            return "\(minutes)m \(String(format: "%02ds", seconds))"
        }
        return "\(seconds)s"
    }

    static func catchUpStatus(elapsed: TimeInterval) -> String {
        "Catching up changes • \(operationElapsed(elapsed))"
    }

    static func readyStatus(status: String, lastUpdated: Date, now: Date = Date()) -> String {
        guard isTransientReadyStatus(status) else {
            return "Ready • \(status)"
        }

        let statusAge = max(now.timeIntervalSince(lastUpdated), 0)
        return statusAge <= transientReadyStatusDisplayDuration ? "Ready • \(status)" : "Ready"
    }

    private static func isTransientReadyStatus(_ status: String) -> Bool {
        status == "No file changes"
            || (status.hasPrefix("Updated ")
                && (status.hasSuffix(" changed path") || status.hasSuffix(" changed paths")))
    }
}

enum SearchWindowPresentation {
    struct IndexStatusFooterText: Equatable {
        let operationText: String
        let detailText: String

        var combinedText: String {
            if operationText.isEmpty {
                return detailText
            }
            if detailText.isEmpty {
                return operationText
            }
            return "\(operationText) • \(detailText)"
        }
    }

    struct DetailedFooterText: Equatable {
        let centerText: String
        let operationText: String
        let rightText: String
    }

    nonisolated static func isImportantMascotOperation(_ stats: IndexStats) -> Bool {
        guard !stats.isUpdating else { return false }
        guard stats.activityPresentation != .backgroundCatchUp else { return false }
        return isImportantMascotOperation(stats.phase)
    }

    nonisolated static func persistentMascotAnimation(
        stats: IndexStats,
        hasActiveSearch: Bool,
        isRefiningSearchResults: Bool = false
    ) -> OperationMascotAnimation {
        if stats.activityPresentation == .backgroundCatchUp {
            return hasActiveSearch ? (isRefiningSearchResults ? .searchRefining : .searching) : .idle
        }

        if stats.isUpdating {
            return .updating
        }

        switch stats.phase {
        case .loading, .scanning:
            return .indexing
        case .optimizing, .saving:
            return .optimizing
        case .idle, .ready, .failed:
            break
        }

        return hasActiveSearch ? (isRefiningSearchResults ? .searchRefining : .searching) : .idle
    }

    nonisolated static func indexStatusText(
        indexedRootsIsEmpty: Bool,
        fseventCatchUpStartedAt: Date?,
        stats indexStats: IndexStats,
        now: Date = Date()
    ) -> String {
        indexStatusFooterText(
            indexedRootsIsEmpty: indexedRootsIsEmpty,
            fseventCatchUpStartedAt: fseventCatchUpStartedAt,
            stats: indexStats,
            now: now
        ).combinedText
    }

    nonisolated static func indexStatusFooterText(
        indexedRootsIsEmpty: Bool,
        fseventCatchUpStartedAt: Date?,
        stats indexStats: IndexStats,
        now: Date = Date()
    ) -> IndexStatusFooterText {
        if indexedRootsIsEmpty {
            return IndexStatusFooterText(operationText: "No folders", detailText: "")
        }

        if let fseventCatchUpStartedAt {
            let elapsed = max(now.timeIntervalSince(fseventCatchUpStartedAt), 0)
            return IndexStatusFooterText(
                operationText: detailText(["Catching up changes", AppRuntimeStatusFormatter.operationElapsed(elapsed)]),
                detailText: searchableDetail(stats: indexStats)
            )
        }

        switch indexStats.phase {
        case .idle:
            return IndexStatusFooterText(operationText: indexStats.status, detailText: "")
        case .loading:
            return IndexStatusFooterText(operationText: "Loading", detailText: indexStats.status)
        case .scanning:
            let searchableDetail = searchableDetail(stats: indexStats)
            if indexStats.activityPresentation == .backgroundCatchUp {
                return IndexStatusFooterText(
                    operationText: operationText(indexStats.status, stats: indexStats, now: now),
                    detailText: searchableDetail
                )
            }
            if indexStats.isUpdating {
                return IndexStatusFooterText(
                    operationText: operationText(indexStats.status, stats: indexStats, now: now),
                    detailText: searchableDetail
                )
            }
            if indexStats.status == "Reconciling changed folders" {
                return IndexStatusFooterText(
                    operationText: operationText(indexStats.status, stats: indexStats, now: now),
                    detailText: searchableDetail
                )
            }
            let verb = indexStats.isReconciling ? "Reconciling" : "Indexing"
            return IndexStatusFooterText(
                operationText: operationText(
                    "\(verb) \(indexStats.discoveredCount.formatted()) discovered",
                    stats: indexStats,
                    now: now
                ),
                detailText: searchableDetail
            )
        case .optimizing:
            let detail = searchableDetail(stats: indexStats)
            if indexStats.activityPresentation == .backgroundCatchUp {
                return IndexStatusFooterText(
                    operationText: operationText("Catching up changes", stats: indexStats, now: now),
                    detailText: detail
                )
            }
            return IndexStatusFooterText(
                operationText: operationText(indexStats.status, stats: indexStats, now: now),
                detailText: detail
            )
        case .saving:
            let detail = searchableDetail(stats: indexStats)
            if indexStats.activityPresentation == .backgroundCatchUp {
                return IndexStatusFooterText(
                    operationText: operationText("Catching up changes", stats: indexStats, now: now),
                    detailText: detail
                )
            }
            return IndexStatusFooterText(
                operationText: operationText("Saving index", stats: indexStats, now: now),
                detailText: detail
            )
        case .ready:
            let status = AppRuntimeStatusFormatter.readyStatus(status: indexStats.status, lastUpdated: indexStats.lastUpdated)
            let pieces = status.components(separatedBy: " • ")
            if pieces.count >= 2 {
                return IndexStatusFooterText(
                    operationText: pieces[0],
                    detailText: pieces.dropFirst().joined(separator: " • ")
                )
            }
            return IndexStatusFooterText(operationText: status, detailText: "")
        case .failed:
            return IndexStatusFooterText(operationText: indexStats.status, detailText: "")
        }
    }

    nonisolated private static func isImportantMascotOperation(_ phase: IndexPhase) -> Bool {
        switch phase {
        case .scanning, .optimizing, .saving:
            return true
        case .idle, .loading, .ready, .failed:
            return false
        }
    }

    nonisolated private static func operationText(_ text: String, stats indexStats: IndexStats, now: Date) -> String {
        detailText([
            text,
            operationElapsedText(startedAt: indexStats.activeOperationStartedAt, now: now)
        ])
    }

    nonisolated private static func searchableDetail(stats indexStats: IndexStats) -> String {
        "\(indexStats.searchableCount.formatted()) searchable"
    }

    nonisolated private static func operationElapsedText(startedAt: Date?, now: Date = Date()) -> String? {
        guard let startedAt else { return nil }
        let elapsed = max(now.timeIntervalSince(startedAt), 0)
        return AppRuntimeStatusFormatter.operationElapsed(elapsed)
    }

    nonisolated static func detailText(_ segments: [String?]) -> String {
        segments.compactMap { segment in
            guard let segment, !segment.isEmpty else { return nil }
            return segment
        }.joined(separator: " • ")
    }

    nonisolated static func shownResultsText(
        resultCount: Int,
        totalMatches: Int,
        completeness: SearchCompleteness
    ) -> String {
        switch completeness {
        case .partial:
            return "\(resultCount.formatted()) shown • refining"
        case .topResultsComplete:
            return "\(resultCount.formatted()) shown / \(totalMatches.formatted())+ matches"
        case .timeLimited:
            return "\(resultCount.formatted()) shown • refinement limit reached"
        case .complete:
            return "\(resultCount.formatted()) shown / \(totalMatches.formatted()) matches"
        }
    }

    nonisolated static func shouldShowSearchElapsedText(
        displayedSearchSignatureIsSet: Bool,
        queryElapsed: TimeInterval,
        initialQueryElapsed: TimeInterval?,
        isRefiningSearchResults: Bool,
        hasFinalSearchTiming: Bool
    ) -> Bool {
        displayedSearchSignatureIsSet
            && (queryElapsed > 0
                || initialQueryElapsed != nil
                || isRefiningSearchResults
                || hasFinalSearchTiming)
    }

    nonisolated static func searchElapsedText(
        queryElapsed: TimeInterval,
        initialQueryElapsed: TimeInterval?,
        isRefiningSearchResults: Bool,
        hasFinalSearchTiming: Bool
    ) -> String {
        let finalText = searchDurationText(queryElapsed)
        guard let initialQueryElapsed else {
            return finalText
        }

        let initialText = searchDurationText(initialQueryElapsed)
        if isRefiningSearchResults {
            return "\(initialText) (\(finalText) refining)"
        }

        guard hasFinalSearchTiming else {
            return initialText
        }

        return "\(initialText) (\(finalText))"
    }

    nonisolated private static func searchDurationText(_ elapsed: TimeInterval) -> String {
        let milliseconds = max(Int((elapsed * 1_000).rounded()), 0)
        guard milliseconds >= 1_000 else {
            return "\(milliseconds)ms"
        }

        let seconds = Double(milliseconds) / 1_000
        return String(format: "%.2fs", seconds)
    }

    nonisolated static func operationStatusText(operationText: String, searchElapsedText: String?) -> String {
        detailText([operationText, searchElapsedText])
    }

    nonisolated static func detailedFooterText(
        shownText: String,
        operationText: String,
        detailText: String,
        appSearchScopeText: String?,
        memoryStatusText: String,
        searchElapsedText: String?
    ) -> DetailedFooterText {
        DetailedFooterText(
            centerText: shownText,
            operationText: operationStatusText(
                operationText: operationText,
                searchElapsedText: searchElapsedText
            ),
            rightText: Self.detailText([
                detailText,
                appSearchScopeText,
                memoryStatusText
            ])
        )
    }
}

struct SearchHistoryQuery: Equatable, Sendable {
    let searchText: String

    static func parse(_ query: String) -> SearchHistoryQuery? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let prefix = trimmed[..<colon].lowercased()
        guard ["history", "hist"].contains(prefix) else { return nil }

        let searchText = trimmed[trimmed.index(after: colon)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SearchHistoryQuery(searchText: searchText)
    }
}

enum SearchHistoryColumn: String, Sendable {
    case query
    case timestamp

    var title: String {
        switch self {
        case .query: "Search"
        case .timestamp: "Searched"
        }
    }
}

enum SearchHistoryMenuFocusDirection: Equatable {
    case forward
    case backward

    static func resolve(modifiers: NSEvent.ModifierFlags) -> Self {
        modifiers.contains(.shift) ? .backward : .forward
    }
}

struct SearchHistorySort: Equatable, Sendable {
    var column: SearchHistoryColumn = .timestamp
    var ascending = false
}

struct SearchHistory: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let query: String
        let timestamp: Date?
    }

    static let maximumEntryCount = AppSearchHistoryRetention.defaultEntryCount

    private(set) var records: [Entry]
    private var textIndex: InMemoryTextSearchIndex
    private var queryAscendingIndices: [Int]
    private var queryDescendingIndices: [Int]
    private var timestampAscendingIndices: [Int]
    private var timestampDescendingIndices: [Int]

    var entries: [String] {
        records.map(\.query)
    }

    var persistedTimestamps: [TimeInterval] {
        records.map { $0.timestamp?.timeIntervalSince1970 ?? 0 }
    }

    init(
        entries: [String] = [],
        timestamps: [TimeInterval] = [],
        maximumEntryCount: Int? = SearchHistory.maximumEntryCount
    ) {
        self.records = []
        self.textIndex = InMemoryTextSearchIndex(texts: [])
        self.queryAscendingIndices = []
        self.queryDescendingIndices = []
        self.timestampAscendingIndices = []
        self.timestampDescendingIndices = []
        var seen = Set<String>()
        for (index, entry) in entries.enumerated() {
            if let maximumEntryCount, records.count >= max(maximumEntryCount, 0) {
                break
            }
            guard let query = Self.sanitized(entry), SearchHistoryQuery.parse(query) == nil,
                  seen.insert(Self.canonicalKey(query)).inserted else { continue }
            let timestampValue = timestamps.indices.contains(index) ? timestamps[index] : 0
            let timestamp = timestampValue.isFinite && timestampValue > 0
                ? Date(timeIntervalSince1970: timestampValue)
                : nil
            records.append(Entry(query: query, timestamp: timestamp))
        }
        rebuildIndexes()
    }

    @discardableResult
    mutating func record(
        _ query: String,
        timestamp: Date = Date(),
        maximumEntryCount: Int? = SearchHistory.maximumEntryCount
    ) -> Bool {
        let previousRecords = records
        if let maximumEntryCount, maximumEntryCount <= 0 {
            records.removeAll()
            rebuildIndexes()
            return records != previousRecords
        }
        guard let query = Self.sanitized(query) else { return false }
        guard SearchHistoryQuery.parse(query) == nil else { return false }

        let key = Self.canonicalKey(query)
        records.removeAll { Self.canonicalKey($0.query) == key }
        records.insert(Entry(query: query, timestamp: timestamp), at: 0)
        if let maximumEntryCount {
            records = Array(records.prefix(maximumEntryCount))
        }
        rebuildIndexes()
        return records != previousRecords
    }

    mutating func removeAll() {
        records.removeAll()
        rebuildIndexes()
    }

    @discardableResult
    mutating func trim(maximumEntryCount: Int?) -> Bool {
        guard let maximumEntryCount else { return false }
        let previousRecords = records
        records = Array(records.prefix(max(maximumEntryCount, 0)))
        if records != previousRecords {
            rebuildIndexes()
        }
        return records != previousRecords
    }

    @discardableResult
    mutating func remove(_ query: String) -> Bool {
        remove([query])
    }

    @discardableResult
    mutating func remove(_ queries: [String]) -> Bool {
        let keys = Set(queries.compactMap(Self.sanitized).map(Self.canonicalKey))
        guard !keys.isEmpty else { return false }
        let previousCount = records.count
        records.removeAll { keys.contains(Self.canonicalKey($0.query)) }
        if records.count != previousCount {
            rebuildIndexes()
        }
        return records.count != previousCount
    }

    func matching(_ searchText: String) -> [String] {
        matchingEntries(searchText).map(\.query)
    }

    func matchingEntries(_ searchText: String, sort: SearchHistorySort = SearchHistorySort()) -> [Entry] {
        guard let searchText = Self.sanitized(searchText) else {
            return sortedEntries(using: sort)
        }

        return textIndex.matchingIndices(for: searchText).map { index in
            (records[index], index)
        }
        .sorted { lhs, rhs in
            let comparison = Self.compare(lhs.0, rhs.0, column: sort.column)
            if comparison == .orderedSame {
                return lhs.1 < rhs.1
            }
            return sort.ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
        .map(\.0)
    }

    private func sortedEntries(using sort: SearchHistorySort) -> [Entry] {
        let indices: [Int]
        switch (sort.column, sort.ascending) {
        case (.query, true):
            indices = queryAscendingIndices
        case (.query, false):
            indices = queryDescendingIndices
        case (.timestamp, true):
            indices = timestampAscendingIndices
        case (.timestamp, false):
            indices = timestampDescendingIndices
        }
        return indices.map { records[$0] }
    }

    func index(matching query: String) -> Int? {
        guard let query = Self.sanitized(query) else { return nil }
        let key = Self.canonicalKey(query)
        return records.firstIndex { Self.canonicalKey($0.query) == key }
    }

    private static func compare(
        _ lhs: Entry,
        _ rhs: Entry,
        column: SearchHistoryColumn
    ) -> ComparisonResult {
        switch column {
        case .query:
            return lhs.query.localizedStandardCompare(rhs.query)
        case .timestamp:
            switch (lhs.timestamp, rhs.timestamp) {
            case let (lhs?, rhs?):
                return lhs.compare(rhs)
            case (_?, nil):
                return .orderedDescending
            case (nil, _?):
                return .orderedAscending
            case (nil, nil):
                return .orderedSame
            }
        }
    }

    private static func sanitized(_ query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func canonicalKey(_ query: String) -> String {
        FuzzyMatcher.normalize(query)
    }

    private mutating func rebuildIndexes() {
        textIndex = InMemoryTextSearchIndex(texts: entries)
        queryAscendingIndices = sortedIndices(for: .query, ascending: true)
        queryDescendingIndices = sortedIndices(for: .query, ascending: false)
        timestampAscendingIndices = sortedIndices(for: .timestamp, ascending: true)
        timestampDescendingIndices = sortedIndices(for: .timestamp, ascending: false)
    }

    private func sortedIndices(for column: SearchHistoryColumn, ascending: Bool) -> [Int] {
        records.indices.sorted { lhs, rhs in
            let comparison = Self.compare(records[lhs], records[rhs], column: column)
            if comparison == .orderedSame { return lhs < rhs }
            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }
}

enum SearchRunReconciliation {
    nonisolated static func canApplyResponse(generationMatches: Bool, tokenMatches: Bool) -> Bool {
        generationMatches && tokenMatches
    }

    nonisolated static func searchTimingIsActive(
        hasActiveSearch: Bool,
        isRefiningSearchResults: Bool
    ) -> Bool {
        hasActiveSearch || isRefiningSearchResults
    }

    nonisolated static func refiningSearchStartedAt(
        isAlreadyRefining: Bool,
        activeSearchStartedAt: Date?,
        now: Date
    ) -> Date {
        isAlreadyRefining ? (activeSearchStartedAt ?? now) : now
    }

    nonisolated static func previewNeedsRefresh(
        displayedSnapshotRevision: UInt64?,
        currentSnapshotRevision: UInt64
    ) -> Bool {
        guard let displayedSnapshotRevision else { return false }
        return displayedSnapshotRevision < currentSnapshotRevision
    }

    nonisolated static func fullCancellationKeepsSearchActive(
        hasPendingPreview: Bool,
        tokenCancelled: Bool
    ) -> Bool {
        hasPendingPreview && !tokenCancelled
    }

    nonisolated static func previewApplicationCompletesSearch(fullSearchAlreadyFinished: Bool) -> Bool {
        fullSearchAlreadyFinished
    }

    nonisolated static func shouldRejectStaleFinalResponse(
        responseSnapshotRevision: UInt64?,
        currentSnapshotRevision: UInt64
    ) -> Bool {
        guard let responseSnapshotRevision else { return false }
        return responseSnapshotRevision < currentSnapshotRevision
    }

    nonisolated static func shouldRetryStaleFinalResponse(
        responseSnapshotRevision: UInt64?,
        currentSnapshotRevision: UInt64,
        signatureStillScheduled: Bool
    ) -> Bool {
        guard
            let responseSnapshotRevision,
            responseSnapshotRevision < currentSnapshotRevision,
            signatureStillScheduled
        else {
            return false
        }

        return true
    }
}

enum SearchPreviewScheduling {
    nonisolated static func skipReason(
        appSearchActive: Bool,
        trimmedQuery: String,
        sortColumn: SortColumn,
        signatureAlreadyDisplayed: Bool,
        displayedSnapshotIsCurrent: Bool
    ) -> String? {
        if appSearchActive {
            return "applicationSearch"
        }
        if trimmedQuery.isEmpty {
            return "emptyQuery"
        }
        _ = sortColumn
        if signatureAlreadyDisplayed, displayedSnapshotIsCurrent {
            return "alreadyDisplayed"
        }
        return nil
    }
}

final class SearchPreviewScheduler: @unchecked Sendable {
    typealias Work = @Sendable () -> Void
    typealias Enqueue = @Sendable (@escaping Work) -> Void

    private let lock = NSLock()
    private let enqueue: Enqueue
    private var isRunning = false
    private var pendingWork: Work?

    init(queue: DispatchQueue) {
        enqueue = { work in
            queue.async(execute: work)
        }
    }

    init(enqueue: @escaping Enqueue) {
        self.enqueue = enqueue
    }

    func schedule(_ work: @escaping Work) {
        let workToStart = lock.withLock { () -> Work? in
            guard !isRunning else {
                pendingWork = work
                return nil
            }

            isRunning = true
            return work
        }

        if let workToStart {
            start(workToStart)
        }
    }

    private func start(_ work: @escaping Work) {
        enqueue { [weak self] in
            work()
            self?.workDidFinish()
        }
    }

    private func workDidFinish() {
        let nextWork = lock.withLock { () -> Work? in
            guard let pendingWork else {
                isRunning = false
                return nil
            }

            self.pendingWork = nil
            return pendingWork
        }

        if let nextWork {
            start(nextWork)
        }
    }
}

struct SearchRefreshGate {
    private(set) var hasDeferredRefresh = false

    mutating func request(isInteractive: Bool) -> Bool {
        guard isInteractive else {
            deferRefresh()
            return false
        }

        return true
    }

    mutating func deferRefresh() {
        hasDeferredRefresh = true
    }

    mutating func refreshDidStart() {
        hasDeferredRefresh = false
    }
}

struct FSEventCursorCommitQueue {
    private struct Batch {
        let advances: [String: UInt64]
        var isReady: Bool
    }

    private var nextBatchID: UInt64 = 0
    private var nextCommitID: UInt64 = 0
    private var batches: [UInt64: Batch] = [:]

    mutating func enqueue(_ advances: [String: UInt64]) -> UInt64? {
        guard !advances.isEmpty else { return nil }
        return enqueueBatch(advances)
    }

    mutating func enqueueBarrier() -> UInt64 {
        enqueueBatch([:])
    }

    private mutating func enqueueBatch(_ advances: [String: UInt64]) -> UInt64 {
        let batchID = nextBatchID
        nextBatchID &+= 1
        batches[batchID] = Batch(advances: advances, isReady: false)
        return batchID
    }

    mutating func markReady(_ batchIDs: [UInt64]) -> [String: UInt64] {
        for batchID in batchIDs where batches[batchID] != nil {
            batches[batchID]?.isReady = true
        }

        var committed: [String: UInt64] = [:]
        while let batch = batches[nextCommitID], batch.isReady {
            for (root, eventID) in batch.advances {
                committed[root] = max(committed[root] ?? 0, eventID)
            }
            batches.removeValue(forKey: nextCommitID)
            nextCommitID &+= 1
        }
        return committed
    }

    mutating func removeAll() {
        batches.removeAll(keepingCapacity: false)
        nextCommitID = nextBatchID
    }
}

struct FSEventCursorCommitGate {
    private(set) var isSuspended = false
    private var pendingAdvances: [String: UInt64] = [:]

    mutating func suspend() {
        isSuspended = true
    }

    mutating func accept(_ advances: [String: UInt64]) -> [String: UInt64] {
        guard isSuspended else { return advances }
        for (root, eventID) in advances {
            pendingAdvances[root] = max(pendingAdvances[root] ?? 0, eventID)
        }
        return [:]
    }

    mutating func resume() -> [String: UInt64] {
        isSuspended = false
        let advances = pendingAdvances
        pendingAdvances.removeAll(keepingCapacity: false)
        return advances
    }

    mutating func reset() {
        isSuspended = false
        pendingAdvances.removeAll(keepingCapacity: false)
    }
}

/// How long to wait before repeating a file system catch-up that failed.
struct FSEventCatchUpRetryBackoff {
    private static let delays: [TimeInterval] = [5, 30, 120, 600, 1_800, 7_200, 21_600]
    private var failureCount = 0

    mutating func nextDelay() -> TimeInterval {
        let delay = Self.delays[min(failureCount, Self.delays.count - 1)]
        failureCount += 1
        return delay
    }

    mutating func reset() {
        failureCount = 0
    }
}

enum SearchSortPersistence {
    static let sortColumnKey = "ATTSortColumn"
    static let sortAscendingKey = "ATTSortAscending"
    static let defaultSortSpec = SortSpec(column: .name, ascending: true)

    static func initialSortSpec(defaults: UserDefaults, visibleSortColumns: Set<SortColumn>) -> SortSpec {
        let loadedSort = AppSettings.rememberSortBetweenLaunches(defaults: defaults)
            ? loadSortSpec(defaults: defaults)
            : defaultSortSpec
        return normalizedSortSpec(loadedSort, visibleSortColumns: visibleSortColumns)
    }

    static func loadSortSpec(defaults: UserDefaults) -> SortSpec {
        guard
            let rawColumn = defaults.string(forKey: sortColumnKey),
            let column = SortColumn(rawValue: rawColumn)
        else {
            return defaultSortSpec
        }

        let ascending = defaults.object(forKey: sortAscendingKey) == nil
            ? defaultSortSpec.ascending
            : defaults.bool(forKey: sortAscendingKey)
        return SortSpec(column: column, ascending: ascending)
    }

    static func normalizedSortSpec(_ spec: SortSpec, visibleSortColumns: Set<SortColumn>) -> SortSpec {
        visibleSortColumns.contains(spec.column) ? spec : defaultSortSpec
    }
}

@MainActor
enum ExpandedMascotLayout {
    struct Target: Equatable {
        let anchorX: CGFloat
        let bottomConstraintConstant: CGFloat
        let displaySize: CGFloat
    }

    static let visibleLeadingInset: CGFloat = 0
    static let operationVisibleContentLeadingInset: CGFloat = 12
    static let expandedFooterLift: CGFloat = OperationMascotCoordinator.footerSlotHeight
    static let autoExpandDelay: TimeInterval = 0.75

    static func anchorX(for displaySize: CGFloat) -> CGFloat {
        visibleLeadingInset + (displaySize / 2) - contentLeadingInset(for: displaySize)
    }

    static func contentLeadingInset(for displaySize: CGFloat) -> CGFloat {
        operationVisibleContentLeadingInset * displaySize / OperationMascotCoordinator.expandedDisplaySize
    }

    static func collapsedTarget(footerFrame: NSRect) -> Target {
        Target(
            anchorX: footerFrame.midX,
            bottomConstraintConstant: 0,
            displaySize: OperationMascotCoordinator.statusDisplaySize
        )
    }

    static func expandedTarget(displaySize: CGFloat = OperationMascotCoordinator.expandedDisplaySize) -> Target {
        Target(
            anchorX: anchorX(for: displaySize),
            bottomConstraintConstant: -expandedFooterLift,
            displaySize: displaySize
        )
    }

    static func expandedFrame(
        footerFrame: NSRect,
        displaySize: CGFloat = OperationMascotCoordinator.expandedDisplaySize
    ) -> NSRect {
        let target = expandedTarget(displaySize: displaySize)
        return NSRect(
            x: target.anchorX - (displaySize / 2),
            y: footerFrame.minY - target.bottomConstraintConstant,
            width: displaySize,
            height: OperationMascotCoordinator.displayHeight(for: displaySize)
        )
    }

    static func visibleContentLeadingX(
        footerFrame: NSRect,
        displaySize: CGFloat = OperationMascotCoordinator.expandedDisplaySize
    ) -> CGFloat {
        expandedFrame(footerFrame: footerFrame, displaySize: displaySize).minX
            + contentLeadingInset(for: displaySize)
    }
}

final class SearchWindowController: NSWindowController {
    private enum WindowLayout {
        static let preferredContentSize = NSSize(width: 1_180, height: 720)
        static let minimumContentSize = NSSize(width: 920, height: 540)
        static let visibleFrameInset: CGFloat = 64
    }

    init(index: FileIndex, defaults: UserDefaults = .standard) {
        let viewController = SearchViewController(index: index, defaults: defaults)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.startupContentSize()),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = Self.windowTitle()
        window.titlebarAppearsTransparent = true
        window.canHide = true
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.isRestorable = false
        window.contentMinSize = WindowLayout.minimumContentSize
        window.contentViewController = viewController
        window.center()
        super.init(window: window)
        viewController.installTitlebarActions(in: window)
    }

    private static func windowTitle() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return AppRuntimeStatusFormatter.windowTitle(version: version, build: build)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @MainActor
    func focusSearchField(selectText: Bool) {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.focusSearchField(selectText: selectText)
    }

    @MainActor
    func focusSearchField(prefill text: String) {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.focusSearchField(prefill: text)
    }

    @MainActor
    func updateSearchQuery(_ text: String) {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.updateSearchQuery(text)
    }

    @MainActor
    func clearStatusSearchPreview() {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.clearStatusSearchPreview()
    }

    @MainActor
    func suppressNextSearchFieldFocusOnAppear() {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.suppressNextSearchFieldFocusOnAppear()
    }

    /// Loads and watches the index while the window stays closed.
    @MainActor
    func startIndexingWithoutWindow() {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.startIndexingWhileWindowIsClosed()
    }

    @MainActor
    func reindexConfiguredRootsFromSettings() {
        guard let viewController = window?.contentViewController as? SearchViewController else { return }
        viewController.reindexConfiguredRootsFromSettings()
    }

    nonisolated static func zeroRowRootRecoveryPaths(
        snapshotRoots: [IndexRootInsight],
        configuredRootPaths: [String],
        accessStatus: (String) -> InsightsRootAccessStatus = { InsightsRootAccessStatus.status(for: $0) }
    ) -> [String] {
        zeroRowRootRecoveryCandidatePaths(
            snapshotRoots: snapshotRoots,
            configuredRootPaths: configuredRootPaths
        )
        .filter { accessStatus($0) == .readable }
    }

    nonisolated static func zeroRowRootRecoveryCandidatePaths(
        snapshotRoots: [IndexRootInsight],
        configuredRootPaths: [String]
    ) -> [String] {
        guard !configuredRootPaths.isEmpty else { return [] }

        let roots = InsightsRootDisplay.roots(
            snapshotRoots: snapshotRoots,
            configuredRootPaths: configuredRootPaths
        )
        var rootsByPath: [String: IndexRootInsight] = [:]
        for root in roots {
            rootsByPath[root.path] = root
        }
        var seen = Set<String>()
        var paths: [String] = []

        for path in configuredRootPaths where seen.insert(path).inserted {
            guard
                let root = rootsByPath[path],
                InsightsRootDisplay.hasNoIndexedRows(root)
            else {
                continue
            }
            paths.append(path)
        }

        return paths
    }

    private static func startupContentSize() -> NSSize {
        guard let visibleFrame = NSScreen.main?.visibleFrame else {
            return WindowLayout.preferredContentSize
        }

        let availableWidth = max(WindowLayout.minimumContentSize.width, visibleFrame.width - WindowLayout.visibleFrameInset)
        let availableHeight = max(WindowLayout.minimumContentSize.height, visibleFrame.height - WindowLayout.visibleFrameInset)

        return NSSize(
            width: min(WindowLayout.preferredContentSize.width, availableWidth),
            height: min(WindowLayout.preferredContentSize.height, availableHeight)
        )
    }
}

private final class PassthroughTitlebarLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

final class SearchViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate, NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation {
    private enum Palette {
        static let searchBandBackground = NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(calibratedRed: 30.0 / 255.0, green: 30.0 / 255.0, blue: 30.0 / 255.0, alpha: 1)
            }

            return .windowBackgroundColor
        }
    }

    private enum Column: String, CaseIterable {
        case match
        case name
        case path
        case modified
        case size
        case created
        case ext
        case kind
        case volume
        case root

        var title: String {
            switch self {
            case .match: "Match"
            case .name: "Name"
            case .path: "Path"
            case .modified: "Modified"
            case .size: "Size"
            case .created: "Created"
            case .ext: "Ext"
            case .kind: "Kind"
            case .volume: "Volume"
            case .root: "Root"
            }
        }

        var width: CGFloat {
            switch self {
            case .match: 40
            case .name: 220
            case .path: 380
            case .modified: 112
            case .size: 72
            case .created: 112
            case .ext: 48
            case .kind: 52
            case .volume: 80
            case .root: 160
            }
        }

        var sortColumn: SortColumn {
            switch self {
            case .match: .relevance
            case .name: .name
            case .path: .path
            case .modified: .modified
            case .size: .size
            case .created: .created
            case .ext: .fileExtension
            case .kind: .kind
            case .volume: .volume
            case .root: .root
            }
        }

        var menuTitle: String {
            switch self {
            case .match: "Match Quality"
            case .name: "Name"
            case .path: "Path"
            case .modified: "Date Modified"
            case .size: "Size"
            case .created: "Date Created"
            case .ext: "Extension"
            case .kind: "Kind"
            case .volume: "Volume"
            case .root: "Indexed Root"
            }
        }

        static func column(for sortColumn: SortColumn) -> Column? {
            switch sortColumn {
            case .relevance:
                .match
            case .name:
                .name
            case .path:
                .path
            case .modified:
                .modified
            case .created:
                .created
            case .size:
                .size
            case .fileExtension:
                .ext
            case .kind:
                .kind
            case .volume:
                .volume
            case .root:
                .root
            }
        }
    }

    private enum TerminalService: CaseIterable {
        case ghosttyTab
        case ghosttyWindow
        case iTermTab
        case iTermWindow

        var title: String {
            switch self {
            case .ghosttyTab: "New Ghostty Tab Here"
            case .ghosttyWindow: "New Ghostty Window Here"
            case .iTermTab: "New iTerm2 Tab Here"
            case .iTermWindow: "New iTerm2 Window Here"
            }
        }

        var bundleIdentifiers: [String] {
            switch self {
            case .ghosttyTab, .ghosttyWindow:
                ["com.mitchellh.ghostty"]
            case .iTermTab, .iTermWindow:
                ["com.googlecode.iterm2"]
            }
        }

        var fallbackAppNames: [String] {
            switch self {
            case .ghosttyTab, .ghosttyWindow:
                ["Ghostty"]
            case .iTermTab, .iTermWindow:
                ["iTerm", "iTerm2"]
            }
        }
    }

    private struct SearchSignature: Equatable {
        let query: String
        let sort: SortSpec
        let includeHidden: Bool
    }

    private struct ExplanationCacheKey: Hashable {
        let query: String
        let recordID: UInt64
    }

    private enum SearchScheduling {
        static let unoptimizedIndexingSearchBudget: TimeInterval = 0.75
    }

    private enum SearchHistoryTiming {
        static let stableQueryCommitDelay: TimeInterval = 3
    }

    private final class SearchBudgetTimeout: @unchecked Sendable {
        private let lock = NSLock()
        private var timedOut = false

        var didTimeOut: Bool {
            lock.withLock {
                timedOut
            }
        }

        func markTimedOut() {
            lock.withLock {
                timedOut = true
            }
        }
    }

    private enum MascotFlightPlayback {
        case animation(OperationMascotAnimation)
        case standalone(OperationMascotStandaloneClip)

        var frameCount: Int {
            switch self {
            case let .animation(animation): animation.frameCount
            case let .standalone(clip): clip.frameCount
            }
        }

        var framesPerSecond: Double {
            switch self {
            case let .animation(animation): animation.framesPerSecond
            case let .standalone(clip): clip.framesPerSecond
            }
        }

        var loops: Bool {
            switch self {
            case let .animation(animation): animation.loops
            case let .standalone(clip): clip.loops
            }
        }

        var startsFromFirstFrame: Bool {
            switch self {
            case .animation: false
            case .standalone: true
            }
        }

        @MainActor
        func frame(from spriteSheet: MascotSpriteSheet, index: Int) -> NSImage? {
            switch self {
            case let .animation(animation):
                return spriteSheet.frame(for: animation, index: index)
            case let .standalone(clip):
                return spriteSheet.frame(for: clip, index: index)
            }
        }
    }

    private struct MascotPresentationContext {
        let setupMascotVisible: Bool
        let mascotFlightVisible: Bool
        let loadingOverlayVisible: Bool

        var transientMascotOwnsPlacement: Bool {
            setupMascotVisible || mascotFlightVisible
        }

        var loadingMascotVisible: Bool {
            loadingOverlayVisible && !transientMascotOwnsPlacement
        }
    }

    @MainActor
    private final class ExpandedMascotPresentationController {
        private let rootView: NSView
        private let footerSlotView: ClickableMascotView
        private let footerImageView: NSImageView
        private let expandedView: ClickableMascotView
        private let expandedImageView: NSImageView
        private let animationCoordinator: OperationMascotCoordinator
        private let centerXConstraint: NSLayoutConstraint
        private let imageBottomConstraint: NSLayoutConstraint
        private let updateHostPlacement: () -> Void

        private(set) var isExpanded = false
        private var isTransitionInProgress = false
        private var deferredPersistentAnimation: OperationMascotAnimation?
        private var deferredTransientAnimation: OperationMascotAnimation?
        private var transitionID: UInt64 = 0

        var ownsMascotPlacement: Bool {
            isExpanded || isTransitionInProgress
        }

        init(
            rootView: NSView,
            footerSlotView: ClickableMascotView,
            footerImageView: NSImageView,
            expandedView: ClickableMascotView,
            expandedImageView: NSImageView,
            animationCoordinator: OperationMascotCoordinator,
            centerXConstraint: NSLayoutConstraint,
            imageBottomConstraint: NSLayoutConstraint,
            updateHostPlacement: @escaping () -> Void
        ) {
            self.rootView = rootView
            self.footerSlotView = footerSlotView
            self.footerImageView = footerImageView
            self.expandedView = expandedView
            self.expandedImageView = expandedImageView
            self.animationCoordinator = animationCoordinator
            self.centerXConstraint = centerXConstraint
            self.imageBottomConstraint = imageBottomConstraint
            self.updateHostPlacement = updateHostPlacement
        }

        func setPersistentAnimation(_ animation: OperationMascotAnimation) {
            guard !isTransitionInProgress else {
                deferredPersistentAnimation = animation
                return
            }
            animationCoordinator.setPersistentAnimation(animation)
        }

        func playTransient(_ animation: OperationMascotAnimation) {
            guard !isTransitionInProgress else {
                deferredTransientAnimation = animation
                return
            }
            animationCoordinator.playTransient(animation)
        }

        func setPlaybackSuspended(_ suspended: Bool) {
            animationCoordinator.setPlaybackSuspended(suspended)
        }

        func placementTargetFrame() -> NSRect {
            rootView.layoutSubtreeIfNeeded()
            if ownsMascotPlacement {
                return expandedImageView.convert(expandedImageView.bounds, to: rootView)
            }

            return footerImageView.convert(footerImageView.bounds, to: rootView)
        }

        func expandedTargetFrame() -> NSRect {
            ExpandedMascotLayout.expandedFrame(footerFrame: currentFooterFrame())
        }

        func setExpanded(_ visible: Bool, animated: Bool, context: MascotPresentationContext) {
            guard isExpanded != visible else {
                updatePlacement(context: context)
                return
            }

            isExpanded = visible
            transitionID &+= 1
            let currentTransitionID = transitionID
            updateTooltips(expanded: visible)

            let footerFrame = currentFooterFrame()
            let collapsedTarget = ExpandedMascotLayout.collapsedTarget(footerFrame: footerFrame)
            let expandedTarget = ExpandedMascotLayout.expandedTarget()
            let target = visible ? expandedTarget : collapsedTarget
            let shouldTween = shouldTweenTransition(requested: animated)

            if visible && context.loadingOverlayVisible {
                if isTransitionInProgress { finishScaleTransition() }
                apply(target)
                animationCoordinator.setDisplaySize(target.displaySize)
                updatePlacement(context: context)
                return
            }

            if visible {
                apply(collapsedTarget)
                animationCoordinator.setDisplaySize(collapsedTarget.displaySize)
                expandedView.isHidden = false
                footerImageView.isHidden = true
                rootView.layoutSubtreeIfNeeded()
            }

            guard shouldTween else {
                if isTransitionInProgress { finishScaleTransition() }
                apply(target)
                animationCoordinator.setDisplaySize(target.displaySize)
                updatePlacement(context: context)
                return
            }

            if !visible {
                footerImageView.isHidden = true
                expandedView.isHidden = false
            }

            isTransitionInProgress = true
            animationCoordinator.setScaleTransitionActive(true)
            NSAnimationContext.runAnimationGroup { animationContext in
                animationContext.duration = 0.22
                animationContext.allowsImplicitAnimation = true
                self.apply(target)
                self.animationCoordinator.setDisplaySize(target.displaySize)
                self.rootView.animator().layoutSubtreeIfNeeded()
            } completionHandler: {
                Task { @MainActor [weak self] in
                    guard let self, self.transitionID == currentTransitionID else { return }
                    self.finishScaleTransition()
                    if !visible {
                        let resetTarget = ExpandedMascotLayout.collapsedTarget(footerFrame: self.currentFooterFrame())
                        self.updateHostPlacement()
                        self.apply(resetTarget)
                        self.animationCoordinator.setDisplaySize(resetTarget.displaySize)
                        return
                    }
                    self.updateHostPlacement()
                }
            }
        }

        func updatePlacement(context: MascotPresentationContext) {
            let expandedMascotVisible = ownsMascotPlacement
            expandedView.isHidden = context.transientMascotOwnsPlacement || context.loadingMascotVisible || !expandedMascotVisible
            footerImageView.isHidden = context.transientMascotOwnsPlacement || context.loadingMascotVisible || expandedMascotVisible
        }

        private func updateTooltips(expanded: Bool) {
            let tooltip = expanded ? "Shrink Nib" : "Grow Nib"
            expandedView.toolTip = tooltip
            footerSlotView.toolTip = tooltip
            footerImageView.toolTip = tooltip
            expandedView.accessibilityText = tooltip
            footerSlotView.accessibilityText = tooltip
        }

        private func currentFooterFrame() -> NSRect {
            rootView.layoutSubtreeIfNeeded()
            return footerImageView.convert(footerImageView.bounds, to: rootView)
        }

        private func apply(_ target: ExpandedMascotLayout.Target) {
            centerXConstraint.constant = target.anchorX
            imageBottomConstraint.constant = target.bottomConstraintConstant
        }

        private func shouldTweenTransition(requested animated: Bool) -> Bool {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                return false
            }

            return animated || rootView.window != nil
        }

        private func finishScaleTransition() {
            isTransitionInProgress = false
            animationCoordinator.setScaleTransitionActive(false)

            if let deferredPersistentAnimation {
                self.deferredPersistentAnimation = nil
                animationCoordinator.setPersistentAnimation(deferredPersistentAnimation)
            }

            if let deferredTransientAnimation {
                self.deferredTransientAnimation = nil
                animationCoordinator.playTransient(deferredTransientAnimation)
            }
        }
    }

    private let index: FileIndex
    private let fseventCursorStore: FSEventCursorStore
    private lazy var watcher = FileSystemWatcher()
    private lazy var applicationWatcher = FileSystemWatcher()
    private lazy var fseventReconciler = FSEventReconciliationCoordinator(cursorStore: fseventCursorStore)
    private let searchQueue = DispatchQueue(label: "att.search", qos: .userInitiated)
    private let searchPreviewScheduler = SearchPreviewScheduler(
        queue: DispatchQueue(label: "att.search.preview", qos: .userInteractive)
    )
    private let explanationQueue = DispatchQueue(label: "att.search.explain", qos: .utility)
    /// Tests replace this to see what would open.
    var openFile: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    private let fileActionQueue = DispatchQueue(label: "att.file-actions", qos: .userInitiated)
    private var pathsBeingTrashed = Set<String>()
    private let fseventFilterQueue = DispatchQueue(label: "att.fsevents.filter", qos: .utility)
    private let applicationSearchCatalog = ApplicationSearchCatalog()
    private let defaults: UserDefaults

    private let searchField = SearchQueryField()
    private let searchHistoryButton = SearchHistoryPopUpButton(frame: .zero, pullsDown: true)
    private let setupSuggestionPanel = SetupSuggestionPanelView()
    private let tableView = FileTableView()
    private let searchHistoryContainer = NSView()
    private let searchHistoryScrollView = NSScrollView()
    private let searchHistoryTableView = SearchHistoryTableView()
    private let searchHistoryEmptyLabel = NSTextField(labelWithString: "")
    private let headerMenu = NSMenu()
    private let scrollView = NSScrollView()
    private let mascotSlotView = ClickableMascotView()
    private let mascotImageView = NSImageView()
    private let expandedMascotView = ClickableMascotView()
    private let expandedMascotImageView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let operationStatusLabel = NSTextField(labelWithString: "")
    private let versionLabel = NSTextField(labelWithString: "")
    private var titlebarToolbar: NSToolbar?
    private weak var centeredTitleLabel: NSTextField?
    private let loadingOverlay = ThemedBackgroundView(backgroundColor: NSColor.windowBackgroundColor.withAlphaComponent(0.92))
    private let loadingMascotImageView = NSImageView()
    private let loadingLabel = NSTextField(labelWithString: "Loading file list...")
    private let indexingSetupOverlay = IndexingSetupOverlayView()
    private let mascotFlightImageView = NSImageView()

    private var results: [SearchResult] = []
    private var contextMenuTargetRecordID: UInt64?
    private var explanationCache: [ExplanationCacheKey: MatchExplanation] = [:]
    private var failedExplanationKeys = Set<ExplanationCacheKey>()
    private var pendingExplanationReloadRecordIDs = Set<UInt64>()
    private var explanationReloadScheduled = false
    private var indexStats: IndexStats
    private var totalMatches = 0
    private var displayedSearchCompleteness = SearchCompleteness.complete
    private var queryElapsed: TimeInterval = 0
    private var initialQueryElapsed: TimeInterval?
    private var isRefiningSearchResults = false
    private var hasFinalSearchTiming = false
    private var activeSearchStartedAt: Date?
    private nonisolated(unsafe) var searchStatusTimer: Timer?
    private var pendingSearchInputStartedAt: Date?
    private var queryGeneration: UInt64 = 0
    private var activeSearchToken: SearchCancellationToken?
    private var pendingPreviewSearchToken: SearchCancellationToken?
    private var activeSearchFullFinished = false
    private var activeSearchNeedsRetryAfterPreview = false
    private var pendingExactSearchRetrySignature: SearchSignature?
    private var searchRefreshGate = SearchRefreshGate()
    private var explanationGeneration: UInt64 = 0
    private var activeExplanationToken = SearchCancellationToken()
    private var pendingExplanationKeys = Set<ExplanationCacheKey>()
    private var scheduledSearchSignature: SearchSignature?
    private var displayedSearchSignature: SearchSignature?
    /// False while the rows are a preview whose order can still change.
    private var displayedResultsAreFinal = false
    /// The search whose first result opens as soon as its final response arrives.
    private var pendingOpenSignature: SearchSignature?
    private var isReplacingResults = false
    private var displayedSearchSnapshotRevision: UInt64?
    private var statusPreviewSearchText: String?
    private var searchHistory: SearchHistory
    private var searchHistoryRetention: AppSearchHistoryRetention
    private var searchHistoryNavigationIndex: Int?
    private var searchHistoryNavigationDraft: String?
    private var searchHistoryModeDraft: String?
    private var searchHistoryMatches: [SearchHistory.Entry] = []
    private var searchHistorySort = SearchHistorySort()
    private var isApplyingSearchHistory = false
    /// Text of the last change `handleSearchTextChange` processed. NSSearchField
    /// delivers its action on a later run-loop pass, so a recalled history entry
    /// would otherwise be treated as fresh typing and lose its navigation state.
    private var lastHandledSearchText: String?
    private nonisolated(unsafe) var pendingSearchHistoryCommit: DispatchWorkItem?
    private var highlightedSearchHistoryMenuQuery: String?
    private var sortSpec: SortSpec
    private var visibleColumns: Set<Column>
    private var indexedRoots: [URL]
    private var indexedExclusionPatterns: [String]
    private var activeIndexRootPaths: [String]
    private var activeIndexExclusionPatterns: [String]
    private var rootDisplayNames: [String: String] = [:]
    private var pendingRawFSEventsByPath: [String: FileSystemEvent] = [:]
    private var pendingRawFSEventCount = 0
    private nonisolated(unsafe) var rawFSEventFilterDebounce: DispatchWorkItem?
    private var pendingFSEventsByPath: [String: FileSystemEvent] = [:]
    private var pendingFSEventCursorBatchIDs: [UInt64] = []
    private var fseventCursorCommitQueue = FSEventCursorCommitQueue()
    private var fseventCursorEpoch: UInt64 = 0
    private var activeFSEventCatchUpCursorBarrierID: UInt64?
    private var activeFSEventCatchUpFinalUpdateID: UUID?
    private var fseventCursorCommitGate = FSEventCursorCommitGate()
    private nonisolated(unsafe) var eventDebounce: DispatchWorkItem?
    private var lastDroppedOnlyFSEventLogDate: Date?
    private var suppressedDroppedOnlyFSEventCount = 0
    private var suppressedDroppedOnlyFSEventBatchCount = 0
    private var activeFSEventReplay: FSEventHistoryReplayCancellable?
    private var activeFSEventReconciliationID: UUID?
    private var fseventCatchUpStartedAt: Date?
    private var pendingFSEventCatchUpRoots: [URL]?
    private struct ScopedFSEventCatchUpBaseline {
        let rootPaths: [String]
        let eventID: UInt64
        let deferredUpdatePaths: [String]
        let cursorEpoch: UInt64
    }

    /// Identifies the index reconciliation that the running catch-up waits for.
    private var activeFSEventCatchUpReconcileID: UUID?
    private var fseventCatchUpRetryBackoff = FSEventCatchUpRetryBackoff()
    private nonisolated(unsafe) var fseventCatchUpRetryWorkItem: DispatchWorkItem?
    private struct IndexBuild {
        let id: UUID
        let rootPaths: [String]
        /// The event ID from which the saved index must catch up, if it is known.
        var baselineEventID: UInt64?
    }

    private var activeIndexBuild: IndexBuild?
    private var memoryStatusTask: Task<Void, Never>?
    private var memoryStatusText = ProcessMemoryFormatter.label(for: ProcessMemorySampler.currentUsage())
    private var processResourceTask: Task<Void, Never>?
    private var processResourceBaseline: ProcessResourceUsage?
    private var energyMode: EnergyMode = .interactive
    private var mascotCoordinator: OperationMascotCoordinator?
    private var expandedMascotPresenter: ExpandedMascotPresentationController?
    private var loadingMascotCoordinator: OperationMascotCoordinator?
    private var setupMascotCoordinator: StandaloneMascotCoordinator?
    private var mascotFlightPlayback: MascotFlightPlayback?
    private var mascotFlightFallbackImage: NSImage?
    private var mascotFlightFrameIndex = 0
    private var suppressesNextSearchFieldFocusOnAppear = false
    private nonisolated(unsafe) var mascotFlightFrameTimer: Timer?
    private var isMascotFlightInProgress = false
    private var isSetupMascotTuckInProgress = false
    private nonisolated(unsafe) var pendingMascotExpansion: DispatchWorkItem?
    private var loadingOverlaySawActiveLoad = false
    private var userExpandedMascot = false
    private var userCollapsedExpandedMascotDuringOperation = false
    private var isMascotPlaybackPaused = false
    private var isWindowHiddenByLifecycle = false
    private weak var observedWindow: NSWindow?
    private var wasImportantMascotOperationActive = false
    private var didRequestInitialSnapshotLoad = false
    private var didRequestInitialRebuild = false
    private var attemptedZeroRowRootRecoveryPaths = Set<String>()
    /// Changes whenever the recovery starts over, so that older results are ignored.
    private var zeroRowRootRecoveryID = UUID()
    private var zeroRowRootRecoveryBackoff = FSEventCatchUpRetryBackoff()
    private var zeroRowRootRecoveryCandidatePaths: [String] = []
    private var zeroRowRootRecoveryCandidateSnapshotRevision: UInt64?
    private nonisolated(unsafe) var pendingZeroRowRootRecoveryWorkItem: DispatchWorkItem?
    private var highlightsSearchText: Bool
    private var showsHiddenFiles: Bool
    private var statusFooterMode: AppStatusFooterMode
    private var appFontFamilyName: String?
    private var appFontSize: CGFloat
    private var cachedRegularFont: NSFont
    private var cachedSemiboldFont: NSFont
    private var cachedBoldFont: NSFont
    private var cachedMatchIcons: [MatchClass: NSImage] = [:]
    private var cachedMatchColors: [MatchClass: NSColor] = [:]
    private var cachedHighlightAttributes: [MatchSpanStyle: [NSAttributedString.Key: Any]] = [:]
    private var cachedAppearanceIsDark: Bool?
    private let cachedHomeDirectoryPath: String
    private let cachedHomeDirectoryUTF16Count: Int
    private var matchDetailsPopover: NSPopover?

    private enum DefaultsKey {
        static let sortColumn = SearchSortPersistence.sortColumnKey
        static let sortAscending = SearchSortPersistence.sortAscendingKey
        static let visibleColumns = "ATTVisibleColumns"
        static let visibleColumnsSchema = "ATTVisibleColumnsSchema"
    }

    private enum SearchTitlebarToolbar {
        static let identifier = NSToolbar.Identifier("ATTSearchTitlebarToolbar")
        static let settings = NSToolbarItem.Identifier("ATTSearchTitlebarToolbar.settings")
        static let insights = NSToolbarItem.Identifier("ATTSearchTitlebarToolbar.insights")
        static let open = NSToolbarItem.Identifier("ATTSearchTitlebarToolbar.open")
        static let reveal = NSToolbarItem.Identifier("ATTSearchTitlebarToolbar.reveal")
        static let copy = NSToolbarItem.Identifier("ATTSearchTitlebarToolbar.copy")

        static let defaultItems: [NSToolbarItem.Identifier] = [
            .flexibleSpace,
            settings,
            insights,
            .space,
            open,
            reveal,
            copy
        ]

        static let allowedItems: [NSToolbarItem.Identifier] = [
            settings,
            insights,
            open,
            reveal,
            copy,
            .space,
            .flexibleSpace
        ]

        static let selectionItems: Set<NSToolbarItem.Identifier> = [
            open,
            reveal,
            copy
        ]
    }

    private enum EnergyMode {
        case interactive
        case background

        var watcherConfiguration: FileSystemWatcher.StreamConfiguration {
            switch self {
            case .interactive:
                return .interactive
            case .background:
                return .background
            }
        }

        var eventDebounceDelay: TimeInterval {
            switch self {
            case .interactive:
                return 0.05
            case .background:
                // Events already arrive in batches from FSEvents. Holding them for
                // minutes makes files created in another app stale when ATT opens.
                return 0.25
            }
        }

        var memoryStatusPollInterval: Duration {
            switch self {
            case .interactive:
                return .seconds(2)
            case .background:
                return .seconds(300)
            }
        }

        var processResourcePollInterval: Duration {
            switch self {
            case .interactive:
                return .seconds(30)
            case .background:
                return .seconds(60)
            }
        }

        var usageMode: EnergyUsageMode {
            switch self {
            case .interactive:
                return .foreground
            case .background:
                return .background
            }
        }

        var suspendsMascotPlayback: Bool {
            self == .background
        }
    }

    private static let defaultSortSpec = SearchSortPersistence.defaultSortSpec
    private static let defaultVisibleColumns = Set(Column.allCases.filter { $0 != .root })

    private lazy var dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d/yyyy HH:mm"
        return formatter
    }()

    private lazy var byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()

    init(index: FileIndex, defaults: UserDefaults) {
        AppSettings.registerDefaults(defaults)
        let visibleColumns = Self.loadVisibleColumns(defaults: defaults)
        let searchHistoryRetention = AppSettings.searchHistoryRetention(defaults: defaults)
        self.index = index
        self.defaults = defaults
        index.updateOptimizedSortColumns(AppSettings.optimizedSortColumns(defaults: defaults))
        self.indexStats = index.currentStats()
        self.visibleColumns = visibleColumns
        self.sortSpec = Self.initialSortSpec(defaults: defaults, visibleColumns: visibleColumns)
        self.indexedRoots = AppSettings.indexedRoots(defaults: defaults)
        self.indexedExclusionPatterns = AppSettings.exclusionPatterns(defaults: defaults)
        self.activeIndexRootPaths = index.allRoots().map(\.standardizedFileURL.path)
        self.activeIndexExclusionPatterns = index.allExclusionPatterns()
        self.rootDisplayNames = Self.rootDisplayNames(for: self.indexedRoots.map { $0.standardizedFileURL.path })
        self.searchHistoryRetention = searchHistoryRetention
        self.searchHistory = SearchHistory(
            entries: defaults.stringArray(forKey: AppSettings.searchHistoryKey) ?? [],
            timestamps: (defaults.array(forKey: AppSettings.searchHistoryTimestampsKey) ?? []).map {
                ($0 as? NSNumber)?.doubleValue ?? 0
            },
            maximumEntryCount: searchHistoryRetention.maximumEntryCount
        )
        self.highlightsSearchText = defaults.bool(forKey: AppSettings.highlightSearchTextKey)
        self.fseventCursorStore = FSEventCursorStore.store(inDataDirectory: index.dataDirectoryURL)
        self.showsHiddenFiles = defaults.bool(forKey: AppSettings.showHiddenFilesKey)
        self.statusFooterMode = AppSettings.statusFooterMode(defaults: defaults)
        self.appFontFamilyName = AppSettings.appFontFamilyName(defaults: defaults)
        self.appFontSize = AppSettings.appFontSize(defaults: defaults)
        self.cachedRegularFont = AppSettings.appFont(defaults: defaults)
        self.cachedSemiboldFont = AppSettings.appFont(defaults: defaults, weight: .semibold)
        self.cachedBoldFont = AppSettings.appFont(defaults: defaults, weight: .bold)
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        self.cachedHomeDirectoryPath = homePath
        self.cachedHomeDirectoryUTF16Count = homePath.utf16.count
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        activeFSEventReplay?.cancel()
        activeSearchToken?.cancel()
        searchStatusTimer?.invalidate()
        searchStatusTimer = nil
        mascotFlightFrameTimer?.invalidate()
        mascotFlightFrameTimer = nil
        rawFSEventFilterDebounce?.cancel()
        rawFSEventFilterDebounce = nil
        eventDebounce?.cancel()
        eventDebounce = nil
        fseventCatchUpRetryWorkItem?.cancel()
        memoryStatusTask?.cancel()
        processResourceTask?.cancel()
        activeExplanationToken.cancel()
        pendingSearchHistoryCommit?.cancel()
        pendingMascotExpansion?.cancel()
        pendingZeroRowRootRecoveryWorkItem?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let rootView = ThemedBackgroundView()
        rootView.appearanceDidChange = { [weak self] in
            self?.invalidateAppearanceCaches()
            self?.tableView.reloadData()
            self?.searchHistoryTableView.reloadData()
        }
        view = rootView
        buildInterface()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        index.onStateSnapshotChanged = { @MainActor @Sendable [weak self] stats, rootPaths, exclusionPatterns in
            self?.handleStatsChanged(
                stats,
                rootPaths: rootPaths,
                exclusionPatterns: exclusionPatterns
            )
        }
        index.onBackgroundReconciliationRequested = { @MainActor @Sendable [weak self] roots in
            self?.runFSEventsBackedReconciliation(roots: roots)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDefaultsDidChange(_:)),
            name: UserDefaults.didChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appFontDidChange(_:)),
            name: AppSettings.appFontDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(statusFooterModeDidChange(_:)),
            name: AppSettings.statusFooterModeDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(matchColorsDidChange(_:)),
            name: AppSettings.matchColorsDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(indexedRootsDidChange(_:)),
            name: AppSettings.indexedRootsDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appSearchRootsDidChange(_:)),
            name: AppSettings.appSearchRootsDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(exclusionPatternsDidChange(_:)),
            name: AppSettings.exclusionPatternsDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(optimizedSortColumnsDidChange(_:)),
            name: AppSettings.optimizedSortColumnsDidChangeNotification,
            object: defaults
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive(_:)),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )

        ensureFSEventCatchUpCursorBarrier()
        applyEnergyMode(Self.currentEnergyMode(), force: true)
        startWatchingIfNeeded()
        startApplicationWatchingIfNeeded()
        startMemoryStatusPolling()
        startProcessResourcePolling()
        updateScanSnapshotPublishingPreference()
        updateLoadingOverlay()

        if indexStats.indexedCount > 0 {
            scheduleSearch(force: true)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        installWindowVisibilityObserversIfNeeded()
        isWindowHiddenByLifecycle = false
        applyMascotPlaybackSuspension()
        if suppressesNextSearchFieldFocusOnAppear {
            suppressesNextSearchFieldFocusOnAppear = false
        } else {
            focusSearchField(selectText: false)
        }

        DispatchQueue.main.async { [weak self] in
            self?.startIndexing()
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        pendingOpenSignature = nil
        isWindowHiddenByLifecycle = true
        applyMascotPlaybackSuspension()
    }

    private func installWindowVisibilityObserversIfNeeded() {
        guard let window = view.window, observedWindow !== window else { return }
        if let previous = observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: previous)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didMiniaturizeNotification, object: previous)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: previous)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: previous)
        }
        observedWindow = window
        for name in [
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityDidChange(_:)),
                name: name,
                object: window
            )
        }
    }

    @objc private func windowVisibilityDidChange(_ notification: Notification) {
        guard let window = view.window else { return }
        if notification.name == NSWindow.willCloseNotification || window.isMiniaturized {
            isWindowHiddenByLifecycle = true
        } else {
            isWindowHiddenByLifecycle = !window.occlusionState.contains(.visible)
        }
        applyMascotPlaybackSuspension()
    }

    @MainActor
    func focusSearchField(selectText: Bool) {
        statusPreviewSearchText = nil
        view.window?.makeFirstResponder(searchField)
        if selectText {
            searchField.selectText(nil)
        }
    }

    func focusSearchField(prefill text: String) {
        cancelPendingSearchHistoryCommit()
        searchHistoryModeDraft = nil
        hideSearchHistoryResults()
        statusPreviewSearchText = nil
        view.window?.makeFirstResponder(searchField)
        searchField.stringValue = text
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        markSearchInputStarted()
        scheduleSearch(force: true)
        updateSetupSuggestions()
    }

    func updateSearchQuery(_ text: String) {
        guard statusPreviewSearchText != text else { return }
        statusPreviewSearchText = text
        handleSearchTextChange()
    }

    func clearStatusSearchPreview() {
        guard statusPreviewSearchText != nil else { return }
        statusPreviewSearchText = nil
        handleSearchTextChange(preservesHistoryNavigation: true)
    }

    func suppressNextSearchFieldFocusOnAppear() {
        suppressesNextSearchFieldFocusOnAppear = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === searchHistoryTableView {
            return searchHistoryMatches.count
        }
        return results.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === searchHistoryTableView {
            guard
                row >= 0,
                row < searchHistoryMatches.count,
                let tableColumn,
                let column = SearchHistoryColumn(rawValue: tableColumn.identifier.rawValue)
            else {
                return nil
            }

            let entry = searchHistoryMatches[row]
            let cell = makeCell(in: searchHistoryTableView, for: tableColumn.identifier)
            let textField = cell.textField
            switch column {
            case .query:
                textField?.stringValue = entry.query
                textField?.font = cachedSemiboldFont
                textField?.textColor = .labelColor
                textField?.toolTip = entry.query
            case .timestamp:
                textField?.stringValue = entry.timestamp.map(dateFormatter.string(from:)) ?? "—"
                textField?.font = cachedRegularFont
                textField?.textColor = entry.timestamp == nil ? .secondaryLabelColor : .labelColor
            }
            return cell
        }

        guard
            row >= 0,
            row < results.count,
            let tableColumn,
            let column = Column(rawValue: tableColumn.identifier.rawValue)
        else {
            return nil
        }

        let result = results[row]
        let record = result.record

        if column == .match {
            let cell = makeMatchCell(for: tableColumn.identifier)
            configureMatchCell(cell, explanation: displayExplanation(for: result, schedulesAsyncExplanation: true))
            return cell
        }

        let cell = makeCell(in: tableView, for: tableColumn.identifier)
        let textField = cell.textField
        textField?.font = cachedRegularFont

        switch column {
        case .match:
            break
        case .name:
            textField?.attributedStringValue = highlightedText(
                record.name,
                field: .name,
                explanation: displayExplanation(for: result, schedulesAsyncExplanation: highlightsSearchText),
                baseAttributes: [
                    .foregroundColor: NSColor.labelColor,
                    .font: cachedSemiboldFont
                ]
            )
            textField?.lineBreakMode = .byTruncatingMiddle
        case .path:
            textField?.attributedStringValue = highlightedPath(
                record.directoryPath,
                explanation: displayExplanation(for: result, schedulesAsyncExplanation: highlightsSearchText)
            )
            textField?.textColor = .secondaryLabelColor
            textField?.lineBreakMode = .byTruncatingMiddle
        case .modified:
            textField?.stringValue = dateFormatter.string(from: record.modifiedDate)
            textField?.textColor = .labelColor
        case .size:
            textField?.stringValue = record.isDirectory
                ? (Self.isApplicationBundle(record) ? "App" : "Folder")
                : byteFormatter.string(fromByteCount: Int64(record.sizeBytes))
            textField?.textColor = .labelColor
            textField?.alignment = .right
        case .created:
            textField?.stringValue = record.createdDate.map(dateFormatter.string(from:)) ?? ""
            textField?.textColor = .labelColor
        case .ext:
            textField?.stringValue = record.fileExtension
            textField?.textColor = .secondaryLabelColor
        case .kind:
            textField?.stringValue = Self.kindName(for: record)
            textField?.textColor = .labelColor
        case .volume:
            textField?.stringValue = record.volumeName
            textField?.textColor = .secondaryLabelColor
        case .root:
            let rootPath = result.rootPath ?? ""
            textField?.stringValue = rootDisplayNames[rootPath] ?? Self.defaultRootDisplayName(for: rootPath)
            textField?.toolTip = rootPath.isEmpty ? nil : rootPath
            textField?.textColor = .secondaryLabelColor
            textField?.lineBreakMode = .byTruncatingMiddle
        }

        if column != .size {
            textField?.alignment = .left
        }

        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // The user moved on from the result that Return was waiting for.
        if !isReplacingResults { pendingOpenSignature = nil }
        updateActionButtons()
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard tableView === self.tableView else { return nil }
        guard row >= 0, row < results.count else { return nil }
        return results[row].record.url as NSURL
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        if tableView === searchHistoryTableView {
            updateSearchHistorySortFromTable()
            return
        }

        guard tableView === self.tableView else { return }
        guard let descriptor = tableView.sortDescriptors.first else { return }
        sortSpec = sortSpec(for: descriptor)
        pendingOpenSignature = nil
        saveSortSpec()
        scheduleSearch(force: true)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !searchFieldHasMarkedText else { return }
        handleSearchTextChange()
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard control === searchField else { return false }

        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            if isSearchHistoryModeActive {
                moveSearchHistorySelection(delta: 1)
            } else {
                moveResultSelection(delta: 1)
            }
            return true
        case #selector(NSResponder.moveUp(_:)):
            if isSearchHistoryModeActive {
                moveSearchHistorySelection(delta: -1)
            } else {
                moveResultSelection(delta: -1)
            }
            return true
        case #selector(NSResponder.insertNewline(_:)), NSSelectorFromString("insertNewlineIgnoringFieldEditor:"):
            if isSearchHistoryModeActive {
                restoreSelectedSearchHistoryEntry(nil)
            } else {
                openSelectedOrFirstResult()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            guard isSearchHistoryModeActive else { return false }
            cancelSearchHistoryMode()
            return true
        case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)):
            let modifiers = NSApp.currentEvent?.modifierFlags
                .intersection([.command, .option, .control, .shift]) ?? []
            guard isSearchHistoryModeActive, modifiers == [.shift] else { return false }
            removeSelectedSearchHistoryEntries(nil)
            return true
        default:
            return false
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === headerMenu {
            populateHeaderMenu(menu)
            return
        }
        if menu === searchHistoryButton.menu {
            return
        }
        if menu === searchHistoryTableView.menu {
            populateSearchHistoryContextMenu(menu)
            return
        }

        menu.removeAllItems()
        let records = fileActionRecords()
        let hasSelection = !records.isEmpty
        let hasSingleSelection = records.count == 1

        menu.addItem(actionItem("Open", #selector(openSelected(_:)), enabled: hasSelection))
        menu.addItem(openWithMenuItem(enabled: hasSingleSelection))
        menu.addItem(.separator())
        menu.addItem(actionItem("Move to Trash", #selector(moveSelectedToTrash(_:)), enabled: hasSelection))
        menu.addItem(.separator())
        menu.addItem(actionItem("Get Info", #selector(getInfoSelected(_:)), enabled: hasSingleSelection))
        menu.addItem(actionItem("Rename", #selector(renameSelected(_:)), enabled: hasSingleSelection))
        menu.addItem(actionItem("Quick Look", #selector(quickLookSelected(_:)), enabled: hasSelection))
        menu.addItem(actionItem("Show Match Details", #selector(showMatchDetails(_:)), enabled: hasSingleSelection))
        menu.addItem(.separator())
        menu.addItem(actionItem("Copy", #selector(copy(_:)), enabled: hasSelection))
        menu.addItem(actionItem("Copy Path", #selector(copySelectedPath(_:)), enabled: hasSelection))
        menu.addItem(actionItem("Reveal in Finder", #selector(revealSelected(_:)), enabled: hasSelection))

        let terminalItems = terminalMenuItems(enabled: hasSingleSelection)
        if !terminalItems.isEmpty {
            menu.addItem(.separator())
            terminalItems.forEach { menu.addItem($0) }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === searchHistoryButton.menu else { return }
        highlightedSearchHistoryMenuQuery = nil
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        guard menu === searchHistoryButton.menu else { return }
        highlightedSearchHistoryMenuQuery = item?.representedObject as? String
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === searchHistoryButton.menu {
            highlightedSearchHistoryMenuQuery = nil
        } else if menu === tableView.menu {
            DispatchQueue.main.async { [weak self] in
                self?.setContextMenuTargetRow(nil)
            }
        } else if menu === searchHistoryTableView.menu {
            DispatchQueue.main.async { [weak self] in
                self?.searchHistoryTableView.clearContextMenuTargetRow()
            }
        }
    }

    func installTitlebarActions(in window: NSWindow) {
        guard titlebarToolbar == nil else { return }

        let toolbar = NSToolbar(identifier: SearchTitlebarToolbar.identifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.sizeMode = .regular
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false

        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.toolbar = toolbar
        titlebarToolbar = toolbar
        installCenteredTitle(in: window)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SearchTitlebarToolbar.defaultItems
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SearchTitlebarToolbar.allowedItems
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        titlebarToolbarItem(for: itemIdentifier)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        titlebarToolbarItemIsEnabled(item.itemIdentifier)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }

        let records = fileActionRecords()
        switch action {
        case #selector(openSelected(_:)),
             #selector(revealSelected(_:)),
             #selector(copySelectedPath(_:)):
            return !records.isEmpty
        case #selector(copy(_:)):
            return isSearchHistoryModeActive
                ? !searchHistoryActionRowIndexes().isEmpty
                : !records.isEmpty
        case #selector(removeSelectedSearchHistoryEntries(_:)):
            return !searchHistoryActionRowIndexes().isEmpty
        case #selector(quickLookSelected(_:)):
            return !records.isEmpty && !isSearchFieldEditing
        case #selector(moveSelectedToTrash(_:)):
            return !records.isEmpty && !isSearchFieldEditing
        case #selector(getInfoSelected(_:)),
             #selector(renameSelected(_:)):
            return records.count == 1
        case #selector(showMatchDetails(_:)):
            return fileActionRow() != nil
        case #selector(toggleExpandedMascot(_:)):
            menuItem.title = mascotIsExpanded ? "Hide Large Nib" : "Show Large Nib"
            menuItem.state = mascotIsExpanded ? .on : .off
            return true
        case #selector(toggleMascotPlaybackPaused(_:)):
            menuItem.title = isMascotPlaybackPaused ? "Resume Nib Animation" : "Pause Nib Animation"
            menuItem.state = isMascotPlaybackPaused ? .on : .off
            return true
        case #selector(resetMascotPosition(_:)):
            return mascotIsExpanded || userExpandedMascot || userCollapsedExpandedMascotDuringOperation
        case #selector(recallPreviousSearch(_:)),
             #selector(recallNextSearch(_:)):
            return !searchHistory.entries.isEmpty
        default:
            return true
        }
    }

    private func titlebarToolbarItem(for itemIdentifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        let configuration: (label: String, symbol: String, tooltip: String, action: Selector)

        switch itemIdentifier {
        case SearchTitlebarToolbar.settings:
            configuration = ("Settings", "gearshape", "Open Settings", #selector(openSettings(_:)))
        case SearchTitlebarToolbar.insights:
            configuration = ("Insights", "chart.pie", "Open Insights", #selector(openInsights(_:)))
        case SearchTitlebarToolbar.open:
            configuration = ("Open", "arrow.up.forward.app", "Open selected file", #selector(openSelected(_:)))
        case SearchTitlebarToolbar.reveal:
            configuration = ("Reveal", "folder", "Reveal selected file in Finder", #selector(revealSelected(_:)))
        case SearchTitlebarToolbar.copy:
            configuration = ("Copy Path", "doc.on.doc", "Copy selected path", #selector(copySelectedPath(_:)))
        default:
            return nil
        }

        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = configuration.label
        item.paletteLabel = configuration.label
        item.toolTip = configuration.tooltip
        item.image = NSImage(
            systemSymbolName: configuration.symbol,
            accessibilityDescription: configuration.tooltip
        )
        item.target = self
        item.action = configuration.action
        item.visibilityPriority = .high
        item.isEnabled = titlebarToolbarItemIsEnabled(itemIdentifier)
        return item
    }

    private func titlebarToolbarItemIsEnabled(_ itemIdentifier: NSToolbarItem.Identifier) -> Bool {
        if SearchTitlebarToolbar.selectionItems.contains(itemIdentifier) {
            return !selectedRecords().isEmpty
        }

        return true
    }

    private func installCenteredTitle(in window: NSWindow) {
        guard centeredTitleLabel == nil else {
            centeredTitleLabel?.stringValue = window.title
            return
        }

        let titlebarGuide = NSLayoutGuide()
        view.addLayoutGuide(titlebarGuide)

        let label = PassthroughTitlebarLabel(labelWithString: window.title)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.alignment = .center
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.addSubview(label)

        NSLayoutConstraint.activate([
            titlebarGuide.topAnchor.constraint(equalTo: view.topAnchor),
            titlebarGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            titlebarGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titlebarGuide.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            label.centerXAnchor.constraint(equalTo: titlebarGuide.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: titlebarGuide.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: titlebarGuide.leadingAnchor, constant: 220),
            label.trailingAnchor.constraint(lessThanOrEqualTo: titlebarGuide.trailingAnchor, constant: -220)
        ])
        centeredTitleLabel = label
    }

    private func buildInterface() {
        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .width
        rootStack.spacing = 0
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        let topBar = NSStackView()
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        let searchBand = ThemedBackgroundView(backgroundColor: Palette.searchBandBackground)
        searchBand.addSubview(topBar)

        searchField.placeholderString = "Search filenames and paths"
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchFieldDidChange(_:))
        searchField.controlSize = .large
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.recallPreviousSearch = { [weak self] in
            self?.recallPreviousSearch(nil)
        }
        searchField.recallNextSearch = { [weak self] in
            self?.recallNextSearch(nil)
        }
        searchField.showSearchHistory = { [weak self] in
            self?.showSearchHistory(nil)
        }
        topBar.addArrangedSubview(searchField)

        configureSearchHistoryButton()
        topBar.addArrangedSubview(searchHistoryButton)
        searchField.nextKeyView = searchHistoryButton
        searchHistoryButton.nextKeyView = tableView
        tableView.nextKeyView = searchField

        configureSetupSuggestionPanel()

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.borderType = .noBorder
        scrollView.documentView = tableView

        tableView.delegate = self
        tableView.dataSource = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.rowSizeStyle = .small
        tableView.intercellSpacing = NSSize(width: 3, height: 1)
        tableView.style = .fullWidth
        tableView.allowsMultipleSelection = true
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.doubleAction = #selector(openDoubleClickedRow(_:))
        tableView.target = self
        tableView.openAction = { [weak self] in
            self?.openSelected(nil)
        }
        tableView.copyAction = { [weak self] in
            self?.copySelectedFiles()
        }
        tableView.copyPathAction = { [weak self] in
            self?.copySelectedPath(nil)
        }
        tableView.quickLookAction = { [weak self] in
            self?.quickLookSelected(nil)
        }
        tableView.getInfoAction = { [weak self] in
            self?.getInfoSelected(nil)
        }
        tableView.moveToTrashAction = { [weak self] in
            self?.moveSelectedToTrash(nil)
        }
        tableView.contextMenuTargetRowDidChange = { [weak self] row in
            self?.setContextMenuTargetRow(row)
        }

        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu
        headerMenu.delegate = self
        tableView.headerView?.menu = headerMenu

        for column in Column.allCases where visibleColumns.contains(column) {
            tableView.addTableColumn(makeTableColumn(for: column))
        }
        tableView.sortDescriptors = [sortDescriptor(for: sortSpec)]

        configureSearchHistoryResults()

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        operationStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        versionLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .center
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.alignment = .left
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        operationStatusLabel.textColor = .tertiaryLabelColor
        operationStatusLabel.alignment = .right
        operationStatusLabel.lineBreakMode = .byTruncatingTail
        operationStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        operationStatusLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        versionLabel.textColor = .tertiaryLabelColor
        versionLabel.alignment = .right
        versionLabel.lineBreakMode = .byTruncatingHead
        versionLabel.setContentHuggingPriority(.required, for: .horizontal)
        versionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureMascotSlotView()
        mascotCoordinator = OperationMascotCoordinator(imageView: mascotImageView)
        footer.addSubview(mascotSlotView)
        footer.addSubview(statusLabel)
        footer.addSubview(countLabel)
        footer.addSubview(operationStatusLabel)
        footer.addSubview(versionLabel)
        updateMascotPersistentAnimation()

        let titlebarSeparator = NSBox()
        titlebarSeparator.boxType = .separator
        titlebarSeparator.translatesAutoresizingMaskIntoConstraints = false

        rootStack.addArrangedSubview(titlebarSeparator)
        rootStack.addArrangedSubview(searchBand)
        rootStack.addArrangedSubview(setupSuggestionPanel)
        rootStack.addArrangedSubview(searchHistoryContainer)
        rootStack.addArrangedSubview(scrollView)
        rootStack.addArrangedSubview(footer)
        view.addSubview(rootStack)
        configureIndexingSetupOverlay()
        configureLoadingOverlay()
        configureExpandedMascotOverlay()
        applyFontSettings()

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            searchBand.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor),
            searchBand.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: searchBand.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: searchBand.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: searchBand.trailingAnchor),
            topBar.bottomAnchor.constraint(equalTo: searchBand.bottomAnchor),
            titlebarSeparator.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor),
            titlebarSeparator.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor),
            titlebarSeparator.heightAnchor.constraint(equalToConstant: 1),
            setupSuggestionPanel.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor),
            setupSuggestionPanel.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor),
            searchHistoryContainer.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor),
            searchHistoryContainer.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor),
            scrollView.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor),
            footer.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor),
            footer.heightAnchor.constraint(greaterThanOrEqualToConstant: OperationMascotCoordinator.footerSlotHeight + 4),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
            searchHistoryButton.widthAnchor.constraint(equalToConstant: 38),
            searchHistoryButton.heightAnchor.constraint(equalTo: searchField.heightAnchor),

            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 400),
            searchHistoryContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 400),

            mascotSlotView.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            mascotSlotView.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: mascotSlotView.trailingAnchor, constant: 12),
            statusLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -16),
            countLabel.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            countLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            countLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            operationStatusLabel.leadingAnchor.constraint(equalTo: countLabel.trailingAnchor, constant: 16),
            operationStatusLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            operationStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: versionLabel.leadingAnchor, constant: -16),
            versionLabel.leadingAnchor.constraint(greaterThanOrEqualTo: operationStatusLabel.trailingAnchor, constant: 16),
            versionLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            versionLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            loadingOverlay.topAnchor.constraint(equalTo: scrollView.topAnchor),
            loadingOverlay.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            loadingOverlay.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            loadingOverlay.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])

        updateActionButtons()
        updateStatus()
        updateSetupSuggestions()
        updateLoadingOverlay()
        updateExpandedMascotForOperation(animated: false)
    }

    private func applyFontSettings() {
        let baseSize = AppSettings.appFontSize(defaults: defaults)
        cachedRegularFont = AppSettings.appFont(defaults: defaults)
        cachedSemiboldFont = AppSettings.appFont(defaults: defaults, weight: .semibold)
        cachedBoldFont = AppSettings.appFont(defaults: defaults, weight: .bold)
        cachedHighlightAttributes.removeAll(keepingCapacity: true)
        searchField.font = AppSettings.appFont(defaults: defaults, sizeDelta: 4)
        tableView.rowHeight = max(20, baseSize + 8)
        searchHistoryTableView.rowHeight = tableView.rowHeight
        searchHistoryTableView.reloadData()
        countLabel.font = cachedRegularFont
        statusLabel.font = cachedRegularFont
        operationStatusLabel.font = cachedRegularFont
        versionLabel.font = cachedRegularFont
        loadingLabel.font = AppSettings.appFont(defaults: defaults, sizeDelta: 2, weight: .medium)
    }

    private func invalidateAppearanceCaches() {
        cachedAppearanceIsDark = nil
        cachedMatchColors.removeAll(keepingCapacity: true)
        cachedHighlightAttributes.removeAll(keepingCapacity: true)
    }

    private func configureMascotSlotView() {
        mascotSlotView.translatesAutoresizingMaskIntoConstraints = false
        mascotSlotView.wantsLayer = true
        mascotSlotView.layer?.masksToBounds = false
        mascotSlotView.toolTip = "Toggle large Nib"
        mascotSlotView.accessibilityText = "Grow Nib"
        mascotSlotView.onClick = { [weak self] in
            self?.toggleExpandedMascot(nil)
        }
        mascotSlotView.setContentHuggingPriority(.required, for: .horizontal)
        mascotSlotView.setContentCompressionResistancePriority(.required, for: .horizontal)

        mascotSlotView.addSubview(mascotImageView)
        mascotImageView.translatesAutoresizingMaskIntoConstraints = false
        mascotImageView.imageAlignment = .alignCenter
        mascotImageView.toolTip = "Toggle large Nib"
        mascotImageView.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            mascotSlotView.widthAnchor.constraint(equalToConstant: OperationMascotCoordinator.statusDisplaySize),
            mascotSlotView.heightAnchor.constraint(equalToConstant: OperationMascotCoordinator.footerSlotHeight),
            mascotImageView.centerXAnchor.constraint(equalTo: mascotSlotView.centerXAnchor),
            mascotImageView.bottomAnchor.constraint(equalTo: mascotSlotView.bottomAnchor)
        ])
    }

    private func configureSearchHistoryButton() {
        searchHistoryButton.translatesAutoresizingMaskIntoConstraints = false
        searchHistoryButton.controlSize = .large
        searchHistoryButton.bezelStyle = .texturedRounded
        searchHistoryButton.imagePosition = .imageOnly
        searchHistoryButton.toolTip = "Search History (Command-Y); recall with Control-R"
        searchHistoryButton.setAccessibilityLabel("Search History")
        searchHistoryButton.isEnabled = searchHistoryRetention != .disabled
        rebuildSearchHistoryMenu()
    }

    private func configureSearchHistoryResults() {
        searchHistoryContainer.translatesAutoresizingMaskIntoConstraints = false
        searchHistoryContainer.isHidden = true

        searchHistoryScrollView.translatesAutoresizingMaskIntoConstraints = false
        searchHistoryScrollView.hasVerticalScroller = true
        searchHistoryScrollView.hasHorizontalScroller = true
        searchHistoryScrollView.borderType = .noBorder
        searchHistoryScrollView.documentView = searchHistoryTableView

        searchHistoryTableView.delegate = self
        searchHistoryTableView.dataSource = self
        searchHistoryTableView.usesAlternatingRowBackgroundColors = true
        searchHistoryTableView.style = .fullWidth
        searchHistoryTableView.rowSizeStyle = .small
        searchHistoryTableView.intercellSpacing = NSSize(width: 3, height: 1)
        searchHistoryTableView.allowsMultipleSelection = true
        searchHistoryTableView.allowsColumnReordering = true
        searchHistoryTableView.allowsColumnResizing = true
        searchHistoryTableView.nextKeyView = searchField
        searchHistoryTableView.target = self
        searchHistoryTableView.doubleAction = #selector(restoreDoubleClickedSearchHistoryEntry(_:))
        searchHistoryTableView.restoreAction = { [weak self] in
            self?.restoreSelectedSearchHistoryEntry(nil)
        }
        searchHistoryTableView.deleteAction = { [weak self] in
            self?.removeSelectedSearchHistoryEntries(nil)
        }
        searchHistoryTableView.copyAction = { [weak self] in
            self?.copySelectedSearchHistoryEntries()
        }
        searchHistoryTableView.contextMenuTargetRowDidChange = { [weak self] _ in
            self?.updateActionButtons()
        }

        let menu = NSMenu()
        menu.delegate = self
        searchHistoryTableView.menu = menu

        let queryColumn = makeSearchHistoryColumn(.query, width: 700)
        queryColumn.resizingMask = .autoresizingMask
        searchHistoryTableView.addTableColumn(queryColumn)
        searchHistoryTableView.addTableColumn(makeSearchHistoryColumn(.timestamp, width: 170))
        searchHistoryTableView.sortDescriptors = [searchHistorySortDescriptor()]

        searchHistoryEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        searchHistoryEmptyLabel.font = AppSettings.appFont(defaults: defaults, sizeDelta: 1)
        searchHistoryEmptyLabel.textColor = .secondaryLabelColor
        searchHistoryEmptyLabel.alignment = .center

        searchHistoryContainer.addSubview(searchHistoryScrollView)
        searchHistoryContainer.addSubview(searchHistoryEmptyLabel)
        NSLayoutConstraint.activate([
            searchHistoryScrollView.topAnchor.constraint(equalTo: searchHistoryContainer.topAnchor),
            searchHistoryScrollView.leadingAnchor.constraint(equalTo: searchHistoryContainer.leadingAnchor),
            searchHistoryScrollView.trailingAnchor.constraint(equalTo: searchHistoryContainer.trailingAnchor),
            searchHistoryScrollView.bottomAnchor.constraint(equalTo: searchHistoryContainer.bottomAnchor),
            searchHistoryEmptyLabel.centerXAnchor.constraint(equalTo: searchHistoryContainer.centerXAnchor),
            searchHistoryEmptyLabel.centerYAnchor.constraint(equalTo: searchHistoryContainer.centerYAnchor),
            searchHistoryEmptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: searchHistoryContainer.leadingAnchor, constant: 24),
            searchHistoryEmptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: searchHistoryContainer.trailingAnchor, constant: -24)
        ])
    }

    private func makeSearchHistoryColumn(_ column: SearchHistoryColumn, width: CGFloat) -> NSTableColumn {
        let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
        tableColumn.title = column.title
        tableColumn.width = width
        tableColumn.minWidth = column == .query ? 120 : 130
        tableColumn.sortDescriptorPrototype = NSSortDescriptor(
            key: column.rawValue,
            ascending: column == .query
        )
        return tableColumn
    }

    private func searchHistorySortDescriptor() -> NSSortDescriptor {
        NSSortDescriptor(key: searchHistorySort.column.rawValue, ascending: searchHistorySort.ascending)
    }

    private func rebuildSearchHistoryMenu() {
        searchHistoryButton.removeAllItems()
        guard let menu = searchHistoryButton.menu else { return }
        menu.delegate = self

        let titleItem = NSMenuItem(
            title: "Search History…",
            action: #selector(showSearchHistory(_:)),
            keyEquivalent: "y"
        )
        titleItem.target = self
        titleItem.keyEquivalentModifierMask = [.command]
        titleItem.image = NSImage(
            systemSymbolName: "clock.arrow.circlepath",
            accessibilityDescription: "Search History"
        )
        menu.addItem(titleItem)

        addHiddenSearchHistoryMenuCommand(
            to: menu,
            title: "Traverse Search Controls",
            keyEquivalent: "\t",
            modifiers: [],
            action: #selector(traverseFocusFromHistoryMenu(_:))
        )
        for keyEquivalent in ["\u{8}", "\u{7f}"] {
            addHiddenSearchHistoryMenuCommand(
                to: menu,
                title: "Delete Highlighted Search",
                keyEquivalent: keyEquivalent,
                modifiers: [],
                action: #selector(deleteHighlightedSearchHistoryMenuEntry(_:))
            )
        }
        menu.addItem(.separator())

        if searchHistory.entries.isEmpty {
            let emptyItem = NSMenuItem(title: "No Recent Searches", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            let maxMenuEntries = 50
            for query in searchHistory.entries.prefix(maxMenuEntries) {
                let item = NSMenuItem(
                    title: searchHistoryMenuTitle(query),
                    action: #selector(selectSearchHistoryEntry(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = query
                item.toolTip = query
                menu.addItem(item)
            }
            if searchHistory.entries.count > maxMenuEntries {
                let overflowItem = NSMenuItem(
                    title: "Show All \(searchHistory.entries.count.formatted()) Searches…",
                    action: #selector(showSearchHistory(_:)),
                    keyEquivalent: ""
                )
                overflowItem.target = self
                menu.addItem(overflowItem)
            }

            menu.addItem(.separator())
            let clearItem = NSMenuItem(
                title: "Clear Search History",
                action: #selector(clearSearchHistory(_:)),
                keyEquivalent: ""
            )
            clearItem.target = self
            menu.addItem(clearItem)
        }

        menu.autoenablesItems = false
        searchHistoryButton.setAccessibilityValue("\(searchHistory.entries.count) recent searches")
    }

    private func addHiddenSearchHistoryMenuCommand(
        to menu: NSMenu,
        title: String,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags,
        action: Selector
    ) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        item.keyEquivalentModifierMask = modifiers
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
        menu.addItem(item)
    }

    @objc private func traverseFocusFromHistoryMenu(_ sender: Any?) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        let direction = SearchHistoryMenuFocusDirection.resolve(modifiers: modifiers)
        searchHistoryButton.menu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch direction {
            case .forward:
                self.view.window?.selectKeyView(following: self.searchHistoryButton)
            case .backward:
                self.view.window?.selectKeyView(preceding: self.searchHistoryButton)
            }
        }
    }

    @objc private func deleteHighlightedSearchHistoryMenuEntry(_ sender: Any?) {
        guard let query = searchHistoryButton.menu?.highlightedItem?.representedObject as? String
            ?? highlightedSearchHistoryMenuQuery else {
            return
        }
        searchHistoryButton.menu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            self?.removeSearchHistoryMenuEntry(query)
        }
    }

    private func removeSearchHistoryMenuEntry(_ query: String) {
        guard searchHistory.remove(query) else { return }
        highlightedSearchHistoryMenuQuery = nil
        persistSearchHistory()
        resetSearchHistoryNavigation()
        rebuildSearchHistoryMenu()
        refreshSearchHistoryResultsIfNeeded()
    }

    private func searchHistoryMenuTitle(_ query: String) -> String {
        let singleLine = query.components(separatedBy: .newlines).joined(separator: " ")
        guard singleLine.count > 80 else { return singleLine }
        return "\(singleLine.prefix(79))…"
    }

    private func configureExpandedMascotOverlay() {
        expandedMascotView.translatesAutoresizingMaskIntoConstraints = false
        expandedMascotView.wantsLayer = true
        expandedMascotView.layer?.masksToBounds = false
        expandedMascotView.alphaValue = 1
        expandedMascotView.isHidden = true
        expandedMascotView.toolTip = "Shrink Nib"
        expandedMascotView.accessibilityText = "Shrink Nib"
        expandedMascotView.onClick = { [weak self] in
            self?.toggleExpandedMascot(nil)
        }

        expandedMascotView.addSubview(expandedMascotImageView)
        expandedMascotImageView.translatesAutoresizingMaskIntoConstraints = false
        expandedMascotImageView.imageAlignment = .alignCenter
        expandedMascotImageView.setAccessibilityElement(false)
        let coordinator = OperationMascotCoordinator(
            imageView: expandedMascotImageView,
            displaySize: OperationMascotCoordinator.statusDisplaySize
        )

        view.addSubview(expandedMascotView)
        let centerXConstraint = expandedMascotView.centerXAnchor.constraint(
            equalTo: view.leadingAnchor,
            constant: ExpandedMascotLayout.anchorX(for: OperationMascotCoordinator.expandedDisplaySize)
        )
        let imageBottomConstraint = expandedMascotImageView.bottomAnchor.constraint(equalTo: expandedMascotView.bottomAnchor)
        NSLayoutConstraint.activate([
            centerXConstraint,
            expandedMascotView.bottomAnchor.constraint(equalTo: mascotImageView.bottomAnchor),
            expandedMascotView.widthAnchor.constraint(equalToConstant: OperationMascotCoordinator.expandedDisplaySize),
            expandedMascotView.heightAnchor.constraint(equalToConstant: OperationMascotCoordinator.expandedDisplaySize),
            expandedMascotImageView.centerXAnchor.constraint(equalTo: expandedMascotView.centerXAnchor),
            imageBottomConstraint
        ])

        expandedMascotPresenter = ExpandedMascotPresentationController(
            rootView: view,
            footerSlotView: mascotSlotView,
            footerImageView: mascotImageView,
            expandedView: expandedMascotView,
            expandedImageView: expandedMascotImageView,
            animationCoordinator: coordinator,
            centerXConstraint: centerXConstraint,
            imageBottomConstraint: imageBottomConstraint,
            updateHostPlacement: { [weak self] in
                self?.updateMascotPlacementVisibility()
            }
        )
        expandedMascotPresenter?.setPersistentAnimation(persistentMascotAnimation())
    }

    private func configureSetupSuggestionPanel() {
        setupSuggestionPanel.translatesAutoresizingMaskIntoConstraints = false
        setupSuggestionPanel.openFullDiskAccessButton.target = self
        setupSuggestionPanel.openFullDiskAccessButton.action = #selector(openSuggestedFullDiskAccessSettings(_:))
        setupSuggestionPanel.enableGlobalHotKeyButton.target = self
        setupSuggestionPanel.enableGlobalHotKeyButton.action = #selector(enableSuggestedGlobalHotKey(_:))
        setupSuggestionPanel.chooseGlobalHotKeyButton.target = self
        setupSuggestionPanel.chooseGlobalHotKeyButton.action = #selector(chooseSuggestedGlobalHotKey(_:))
        setupSuggestionPanel.dismissGlobalHotKeyButton.target = self
        setupSuggestionPanel.dismissGlobalHotKeyButton.action = #selector(dismissSuggestedGlobalHotKey(_:))
        setupSuggestionPanel.enableGlobalAppSearchHotKeyButton.target = self
        setupSuggestionPanel.enableGlobalAppSearchHotKeyButton.action = #selector(enableSuggestedGlobalAppSearchHotKey(_:))
        setupSuggestionPanel.chooseGlobalAppSearchHotKeyButton.target = self
        setupSuggestionPanel.chooseGlobalAppSearchHotKeyButton.action = #selector(chooseSuggestedGlobalAppSearchHotKey(_:))
        setupSuggestionPanel.dismissGlobalAppSearchHotKeyButton.target = self
        setupSuggestionPanel.dismissGlobalAppSearchHotKeyButton.action = #selector(dismissSuggestedGlobalAppSearchHotKey(_:))
        setupSuggestionPanel.dismissFullDiskAccessButton.target = self
        setupSuggestionPanel.dismissFullDiskAccessButton.action = #selector(dismissSuggestedFullDiskAccess(_:))
    }

    private func configureIndexingSetupOverlay() {
        indexingSetupOverlay.translatesAutoresizingMaskIntoConstraints = false
        indexingSetupOverlay.startIndexingButton.target = self
        indexingSetupOverlay.startIndexingButton.action = #selector(startSuggestedIndexing(_:))
        indexingSetupOverlay.chooseIndexedFoldersButton.target = self
        indexingSetupOverlay.chooseIndexedFoldersButton.action = #selector(chooseSuggestedIndexedFolders(_:))
        setupMascotCoordinator = StandaloneMascotCoordinator(
            imageView: indexingSetupOverlay.mascotImageView,
            clip: .introWelcome,
            displaySize: OperationMascotCoordinator.heroDisplaySize
        )

        mascotFlightImageView.imageScaling = .scaleProportionallyUpOrDown
        mascotFlightImageView.imageAlignment = .alignCenter
        mascotFlightImageView.wantsLayer = true
        mascotFlightImageView.layer?.masksToBounds = false
        mascotFlightImageView.isHidden = true
        mascotFlightImageView.setAccessibilityRole(.image)
        mascotFlightImageView.setAccessibilityLabel("Nib moving into place")

        view.addSubview(indexingSetupOverlay)
        view.addSubview(mascotFlightImageView)
        NSLayoutConstraint.activate([
            indexingSetupOverlay.topAnchor.constraint(equalTo: scrollView.topAnchor),
            indexingSetupOverlay.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            indexingSetupOverlay.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            indexingSetupOverlay.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])
    }

    private func updateSetupSuggestions() {
        let needsIndexingSetup = !AppSettings.indexingSetupCompleted(defaults: defaults)
        let appSearchActive = ApplicationSearchQuery.parse(currentSearchText()) != nil
        let historySearchActive = isSearchHistoryModeActive
        let needsGlobalHotKey = AppSettings.globalSearchHotKeyNeedsConfirmation(defaults: defaults)
        let needsGlobalAppSearchHotKey = AppSettings.globalAppSearchHotKeyNeedsConfirmation(defaults: defaults)
        let needsFullDiskAccess = !defaults.bool(forKey: AppSettings.fullDiskAccessOnboardingShownKey)
            && (needsIndexingSetup || !FullDiskAccessController.protectedDefaultFoldersCovered(by: indexedRoots).isEmpty)

        let setupOverlayVisible = (needsIndexingSetup && !appSearchActive && !historySearchActive)
            || isSetupMascotTuckInProgress
        indexingSetupOverlay.isHidden = !setupOverlayVisible
        indexingSetupOverlay.setMascotVisible(setupOverlayVisible && !isSetupMascotTuckInProgress)
        setupMascotCoordinator?.setActive(setupOverlayVisible && !isSetupMascotTuckInProgress)
        setupSuggestionPanel.update(
            hotKey: AppSettings.globalSearchHotKey(defaults: defaults),
            appHotKey: AppSettings.globalAppSearchHotKey(defaults: defaults),
            needsGlobalHotKey: needsGlobalHotKey,
            needsGlobalAppSearchHotKey: needsGlobalAppSearchHotKey,
            needsFullDiskAccess: needsFullDiskAccess
        )
        updateMascotPlacementVisibility()
    }

    @objc private func enableSuggestedGlobalHotKey(_ sender: NSButton) {
        let hotKey = AppSettings.globalSearchHotKey(defaults: defaults)

        do {
            if let appDelegate = NSApp.delegate as? AppDelegate {
                try appDelegate.saveGlobalSearchHotKey(enabled: true, hotKey: hotKey)
            } else {
                AppSettings.saveGlobalSearchHotKey(enabled: true, hotKey: hotKey, defaults: defaults)
            }
        } catch {
            presentError("Could not register global search hotkey.", informativeText: error.localizedDescription)
        }

        updateSetupSuggestions()
    }

    @objc private func chooseSuggestedGlobalHotKey(_ sender: NSButton) {
        AppSettings.saveGlobalSearchHotKey(
            enabled: false,
            hotKey: AppSettings.globalSearchHotKey(defaults: defaults),
            defaults: defaults
        )
        (NSApp.delegate as? AppDelegate)?.showSettings(section: .hotkeys)
        updateSetupSuggestions()
    }

    @objc private func enableSuggestedGlobalAppSearchHotKey(_ sender: NSButton) {
        let hotKey = AppSettings.globalAppSearchHotKey(defaults: defaults)

        do {
            if let appDelegate = NSApp.delegate as? AppDelegate {
                try appDelegate.saveGlobalAppSearchHotKey(enabled: true, hotKey: hotKey)
            } else {
                AppSettings.saveGlobalAppSearchHotKey(enabled: true, hotKey: hotKey, defaults: defaults)
            }
        } catch {
            presentError("Could not register global app search hotkey.", informativeText: error.localizedDescription)
        }

        updateSetupSuggestions()
    }

    @objc private func chooseSuggestedGlobalAppSearchHotKey(_ sender: NSButton) {
        AppSettings.saveGlobalAppSearchHotKey(
            enabled: false,
            hotKey: AppSettings.globalAppSearchHotKey(defaults: defaults),
            defaults: defaults
        )
        (NSApp.delegate as? AppDelegate)?.showSettings(section: .hotkeys)
        updateSetupSuggestions()
    }

    @objc private func openSuggestedFullDiskAccessSettings(_ sender: NSButton) {
        DiagnosticLogger.shared.log(category: "privacy", event: "fullDiskAccess.openSettingsFromSuggestion")
        markFullDiskAccessOnboardingShown()
        FullDiskAccessController.openSystemSettings()
        updateSetupSuggestions()
    }

    @objc private func dismissSuggestedGlobalHotKey(_ sender: NSButton) {
        AppSettings.saveGlobalSearchHotKey(
            enabled: false,
            hotKey: AppSettings.globalSearchHotKey(defaults: defaults),
            defaults: defaults
        )
        updateSetupSuggestions()
    }

    @objc private func dismissSuggestedGlobalAppSearchHotKey(_ sender: NSButton) {
        AppSettings.saveGlobalAppSearchHotKey(
            enabled: false,
            hotKey: AppSettings.globalAppSearchHotKey(defaults: defaults),
            defaults: defaults
        )
        updateSetupSuggestions()
    }

    @objc private func dismissSuggestedFullDiskAccess(_ sender: NSButton) {
        DiagnosticLogger.shared.log(category: "privacy", event: "fullDiskAccess.dismissSuggestion")
        markFullDiskAccessOnboardingShown()
        updateSetupSuggestions()
    }

    @objc private func startSuggestedIndexing(_ sender: NSButton) {
        let roots = AppSettings.indexedRootsConfigured(defaults: defaults)
            ? AppSettings.indexedRoots(defaults: defaults)
            : AppSettings.suggestedDefaultIndexedRoots()
        beginSetupMascotTuckAwayIfPossible()
        indexedRoots = roots
        refreshRootDisplayNames()
        saveRoots()
        AppSettings.markIndexingSetupCompleted(defaults: defaults)
        rebuildIndexForCurrentSettings()
        updateSetupSuggestions()
    }

    @objc private func chooseSuggestedIndexedFolders(_ sender: NSButton) {
        AppSettings.initializeIndexedRootsWithDefaultsIfNeeded(defaults: defaults)
        (NSApp.delegate as? AppDelegate)?.showSettings(section: .indexedFolders)
        updateSetupSuggestions()
    }

    private func markFullDiskAccessOnboardingShown() {
        defaults.set(true, forKey: AppSettings.fullDiskAccessOnboardingShownKey)
        defaults.synchronize()
    }

    @discardableResult
    private func beginSetupMascotTuckAwayIfPossible() -> Bool {
        guard
            !indexingSetupOverlay.isHidden,
            !isMascotFlightInProgress,
            !isSetupMascotTuckInProgress,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            return false
        }

        view.layoutSubtreeIfNeeded()
        guard let currentImage = indexingSetupOverlay.mascotImageView.image else {
            return false
        }

        let startFrame = indexingSetupOverlay.mascotImageView.convert(indexingSetupOverlay.mascotImageView.bounds, to: view)
        let targetFrame = setupMascotTuckTargetFrame()
        guard !startFrame.isEmpty, !targetFrame.isEmpty else {
            return false
        }

        isSetupMascotTuckInProgress = true
        setupMascotCoordinator?.setActive(false)
        indexingSetupOverlay.setMascotVisible(false)

        return beginMascotFlight(
            image: currentImage,
            startFrame: startFrame,
            targetFrame: targetFrame,
            duration: 0.64,
            playback: .standalone(.flydown)
        ) {
            self.isSetupMascotTuckInProgress = false
            self.indexingSetupOverlay.setMascotVisible(true)
            self.updateSetupSuggestions()
            self.updateExpandedMascotForOperation(animated: true)
            self.updateMascotPlacementVisibility()
        }
    }

    @discardableResult
    private func beginMascotFlight(
        image: NSImage,
        startFrame: NSRect,
        targetFrame: NSRect,
        duration: TimeInterval,
        playback: MascotFlightPlayback? = nil,
        completion: @escaping () -> Void
    ) -> Bool {
        guard !isMascotFlightInProgress, !startFrame.isEmpty, !targetFrame.isEmpty else {
            return false
        }

        isMascotFlightInProgress = true
        mascotFlightImageView.removeFromSuperview()
        view.addSubview(mascotFlightImageView)
        mascotFlightImageView.image = image
        mascotFlightImageView.frame = startFrame
        mascotFlightImageView.alphaValue = 1
        mascotFlightImageView.isHidden = false
        startMascotFlightFramePlayback(playback, fallbackImage: image)
        updateMascotPlacementVisibility()
        view.layoutSubtreeIfNeeded()

        guard let layer = mascotFlightImageView.layer else {
            finishMascotFlight(completion: completion)
            return true
        }

        let startPosition = layer.position
        let startBounds = layer.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mascotFlightImageView.frame = targetFrame
        view.layoutSubtreeIfNeeded()
        let targetPosition = layer.position
        let targetBounds = layer.bounds
        CATransaction.commit()

        let positionAnimation = CABasicAnimation(keyPath: "position")
        positionAnimation.fromValue = startPosition
        positionAnimation.toValue = targetPosition

        let boundsAnimation = CABasicAnimation(keyPath: "bounds")
        boundsAnimation.fromValue = startBounds
        boundsAnimation.toValue = targetBounds

        let flightAnimation = CAAnimationGroup()
        flightAnimation.animations = [positionAnimation, boundsAnimation]
        flightAnimation.duration = duration
        flightAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        flightAnimation.fillMode = .removed
        flightAnimation.isRemovedOnCompletion = true
        layer.add(flightAnimation, forKey: "mascotFlight")

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.finishMascotFlight(completion: completion)
        }

        return true
    }

    private func finishMascotFlight(completion: () -> Void) {
        mascotFlightFrameTimer?.invalidate()
        mascotFlightFrameTimer = nil
        mascotFlightPlayback = nil
        mascotFlightFallbackImage = nil
        mascotFlightImageView.layer?.removeAnimation(forKey: "mascotFlight")
        mascotFlightImageView.isHidden = true
        mascotFlightImageView.image = nil
        isMascotFlightInProgress = false
        completion()
    }

    private func startMascotFlightFramePlayback(
        _ playback: MascotFlightPlayback?,
        fallbackImage: NSImage
    ) {
        mascotFlightFrameTimer?.invalidate()
        mascotFlightFrameTimer = nil
        mascotFlightPlayback = playback
        mascotFlightFallbackImage = fallbackImage

        guard
            let playback,
            playback.frameCount > 1,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            !isMascotPlaybackSuspended
        else {
            mascotFlightImageView.image = fallbackImage
            return
        }

        mascotFlightFrameIndex = playback.startsFromFirstFrame
            ? 0
            : Int(Date().timeIntervalSinceReferenceDate * playback.framesPerSecond) % playback.frameCount
        renderMascotFlightFrame()

        let frameInterval = 1 / playback.framesPerSecond
        let timer = Timer(timeInterval: frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceMascotFlightFrame()
            }
        }
        timer.tolerance = min(0.03, frameInterval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        mascotFlightFrameTimer = timer
    }

    private func advanceMascotFlightFrame() {
        guard let playback = mascotFlightPlayback else { return }

        if playback.loops {
            mascotFlightFrameIndex = (mascotFlightFrameIndex + 1) % playback.frameCount
        } else {
            mascotFlightFrameIndex = min(mascotFlightFrameIndex + 1, playback.frameCount - 1)
        }
        renderMascotFlightFrame()
    }

    private func renderMascotFlightFrame() {
        guard let playback = mascotFlightPlayback else {
            mascotFlightImageView.image = mascotFlightFallbackImage
            return
        }

        mascotFlightImageView.image = playback.frame(
            from: MascotSpriteSheet.shared,
            index: mascotFlightFrameIndex
        ) ?? mascotFlightFallbackImage
    }

    private func updateMascotFlightFramePlaybackForEnergyMode() {
        guard isMascotFlightInProgress else { return }

        if isMascotPlaybackSuspended {
            mascotFlightFrameTimer?.invalidate()
            mascotFlightFrameTimer = nil
            mascotFlightImageView.image = mascotFlightFallbackImage
            return
        }

        guard mascotFlightFrameTimer == nil, let fallbackImage = mascotFlightFallbackImage else { return }
        startMascotFlightFramePlayback(mascotFlightPlayback, fallbackImage: fallbackImage)
    }

    private func setupMascotTuckTargetFrame() -> NSRect {
        expandedMascotPresenter?.expandedTargetFrame() ?? mascotImageView.convert(mascotImageView.bounds, to: view)
    }

    private func configureLoadingOverlay() {
        loadingOverlay.translatesAutoresizingMaskIntoConstraints = false

        loadingMascotImageView.translatesAutoresizingMaskIntoConstraints = false
        loadingMascotCoordinator = OperationMascotCoordinator(
            imageView: loadingMascotImageView,
            displaySize: OperationMascotCoordinator.heroDisplaySize
        )

        loadingLabel.translatesAutoresizingMaskIntoConstraints = false
        loadingLabel.textColor = .secondaryLabelColor
        loadingLabel.alignment = .center
        loadingLabel.lineBreakMode = .byWordWrapping
        loadingLabel.maximumNumberOfLines = 2

        let stack = NSStackView(views: [loadingMascotImageView, loadingLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12

        loadingOverlay.addSubview(stack)
        view.addSubview(loadingOverlay)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: loadingOverlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: loadingOverlay.centerYAnchor)
        ])

        loadingMascotCoordinator?.setPersistentAnimation(persistentMascotAnimation())
    }

    private func makeTableColumn(for column: Column) -> NSTableColumn {
        let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
        tableColumn.title = column.title
        tableColumn.width = column.width
        tableColumn.minWidth = min(column.width, 48)
        tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: column != .modified && column != .size)
        return tableColumn
    }

    private func populateHeaderMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        for column in Column.allCases where column != .name {
            let item = NSMenuItem(title: column.menuTitle, action: #selector(toggleColumnVisibility(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = column.rawValue
            item.state = visibleColumns.contains(column) ? .on : .off
            menu.addItem(item)
        }
    }

    private func populateSearchHistoryContextMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let selectionCount = searchHistoryActionRowIndexes().count
        let hasSelection = selectionCount > 0
        menu.addItem(actionItem("Copy", #selector(copy(_:)), enabled: hasSelection))
        menu.addItem(.separator())
        let deleteTitle = selectionCount == 1 ? "Delete from History" : "Delete Searches from History"
        menu.addItem(actionItem(
            deleteTitle,
            #selector(removeSelectedSearchHistoryEntries(_:)),
            enabled: hasSelection
        ))
    }

    private func actionItem(_ title: String, _ selector: Selector, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        return item
    }

    private func openWithMenuItem(enabled: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        item.isEnabled = enabled

        let submenu = NSMenu(title: "Open With")
        guard enabled, let record = fileActionRecord() else {
            let unavailable = NSMenuItem(title: "No Applications", action: nil, keyEquivalent: "")
            unavailable.isEnabled = false
            submenu.addItem(unavailable)
            item.submenu = submenu
            return item
        }

        let applicationURLs = NSWorkspace.shared.urlsForApplications(toOpen: record.url)
        if applicationURLs.isEmpty {
            let unavailable = NSMenuItem(title: "No Applications", action: nil, keyEquivalent: "")
            unavailable.isEnabled = false
            submenu.addItem(unavailable)
        } else {
            for applicationURL in applicationURLs.prefix(12) {
                let applicationName = FileManager.default.displayName(atPath: applicationURL.path)
                let applicationItem = NSMenuItem(title: applicationName, action: #selector(openSelectedWithApplication(_:)), keyEquivalent: "")
                applicationItem.target = self
                applicationItem.representedObject = applicationURL
                applicationItem.image = NSWorkspace.shared.icon(forFile: applicationURL.path)
                applicationItem.image?.size = NSSize(width: 16, height: 16)
                submenu.addItem(applicationItem)
            }
        }

        submenu.addItem(.separator())
        submenu.addItem(actionItem("Other...", #selector(openSelectedWithOtherApplication(_:)), enabled: true))
        item.submenu = submenu
        return item
    }

    private func terminalMenuItems(enabled: Bool) -> [NSMenuItem] {
        TerminalService.allCases.compactMap { service in
            guard isApplicationInstalled(bundleIdentifiers: service.bundleIdentifiers, fallbackAppNames: service.fallbackAppNames) else {
                return nil
            }

            let item = NSMenuItem(title: service.title, action: #selector(openTerminalHere(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = service.title
            item.isEnabled = enabled
            return item
        }
    }

    private func makeCell(
        in tableView: NSTableView,
        for identifier: NSUserInterfaceItemIdentifier
    ) -> NSTableCellView {
        if let reusable = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return reusable
        }

        let cell = NSTableCellView()
        cell.identifier = identifier
        let textField = NSTextField(labelWithString: "")
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byTruncatingMiddle
        textField.font = AppSettings.appFont(defaults: defaults)
        cell.addSubview(textField)
        cell.textField = textField

        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        return cell
    }

    private func makeMatchCell(for identifier: NSUserInterfaceItemIdentifier) -> MatchIconCellView {
        if let reusable = tableView.makeView(withIdentifier: identifier, owner: self) as? MatchIconCellView {
            return reusable
        }

        let cell = MatchIconCellView()
        cell.identifier = identifier
        return cell
    }

    private func configureMatchCell(_ cell: MatchIconCellView, explanation: MatchExplanation?) {
        guard let explanation else {
            cell.configure(icon: nil, color: .clear, placard: nil)
            return
        }

        let presentation = matchPresentation(for: explanation)
        let color = matchColor(for: explanation)
        cell.configure(
            icon: matchIcon(for: presentation.iconClass, accessibilityDescription: presentation.label),
            color: color,
            placard: matchPlacard(for: explanation)
        )
    }

    private func matchPlacard(for explanation: MatchExplanation) -> MatchPlacard {
        let presentation = matchPresentation(for: explanation)
        return MatchPlacard(
            title: presentation.title,
            scoreText: presentation.scoreText,
            detail: presentation.detail,
            reason: explanation.reason,
            color: matchColor(for: explanation)
        )
    }

    private func displayExplanation(
        for result: SearchResult,
        schedulesAsyncExplanation: Bool
    ) -> MatchExplanation? {
        let query = currentSearchText().trimmingCharacters(in: .whitespacesAndNewlines)
        if ApplicationSearchQuery.parse(query) != nil {
            return result.match
        }

        guard !query.isEmpty else {
            return result.match
        }

        let key = ExplanationCacheKey(query: query, recordID: result.record.id)
        if let cached = explanationCache[key] {
            return cached
        }
        guard !failedExplanationKeys.contains(key) else { return result.match }

        if schedulesAsyncExplanation {
            scheduleExplanation(for: result.record, query: query, key: key)
        }

        return result.match
    }

    private func scheduleVisibleExplanations() {
        guard visibleColumns.contains(.match) || highlightsSearchText else { return }
        let query = currentSearchText().trimmingCharacters(in: .whitespacesAndNewlines)
        guard ApplicationSearchQuery.parse(query) == nil else { return }
        guard !query.isEmpty, displayedSearchSignature?.query == query else { return }

        let visibleRows = tableView.rows(in: tableView.visibleRect)
        guard visibleRows.location != NSNotFound, visibleRows.length > 0 else { return }

        let end = min(results.count, visibleRows.location + visibleRows.length)
        guard visibleRows.location < end else { return }

        var batch: [(record: FileRecord, key: ExplanationCacheKey)] = []
        batch.reserveCapacity(end - visibleRows.location)
        for row in visibleRows.location..<end {
            let record = results[row].record
            let key = ExplanationCacheKey(query: query, recordID: record.id)
            guard
                explanationCache[key] == nil,
                !failedExplanationKeys.contains(key),
                !pendingExplanationKeys.contains(key)
            else { continue }
            pendingExplanationKeys.insert(key)
            batch.append((record, key))
        }
        guard !batch.isEmpty else { return }

        let batchItems = batch
        let generation = explanationGeneration
        let token = activeExplanationToken
        explanationQueue.async { [weak self] in
            guard !token.isCancelled else { return }
            let parsedQuery = FuzzyMatcher.parse(query)
            var resolved: [(key: ExplanationCacheKey, explanation: MatchExplanation?)] = []
            resolved.reserveCapacity(batchItems.count)
            for item in batchItems {
                if token.isCancelled { return }
                let explanation = FuzzyMatcher.explain(record: item.record, parsedQuery: parsedQuery)
                resolved.append((item.key, explanation))
            }
            guard !token.isCancelled else { return }

            DispatchQueue.main.async { [weak self] in
                guard
                    let self,
                    self.explanationGeneration == generation,
                    self.activeExplanationToken === token,
                    self.displayedSearchSignature?.query == query
                else {
                    return
                }

                for entry in resolved {
                    self.pendingExplanationKeys.remove(entry.key)
                    if let explanation = entry.explanation {
                        self.explanationCache[entry.key] = explanation
                        self.scheduleExplanationReload(for: entry.key.recordID)
                    } else {
                        self.failedExplanationKeys.insert(entry.key)
                    }
                }
            }
        }
    }

    private func scheduleExplanation(for record: FileRecord, query: String, key: ExplanationCacheKey) {
        guard displayedSearchSignature?.query == query else { return }
        guard
            explanationCache[key] == nil,
            !failedExplanationKeys.contains(key),
            !pendingExplanationKeys.contains(key)
        else { return }

        pendingExplanationKeys.insert(key)
        let generation = explanationGeneration
        let token = activeExplanationToken
        explanationQueue.async { [weak self] in
            guard !token.isCancelled else { return }
            let explanation = FuzzyMatcher.explain(record: record, query: query)
            guard !token.isCancelled else { return }

            DispatchQueue.main.async { [weak self] in
                guard
                    let self,
                    self.explanationGeneration == generation,
                    self.activeExplanationToken === token,
                    self.displayedSearchSignature?.query == query
                else {
                    return
                }

                self.pendingExplanationKeys.remove(key)
                guard let explanation else {
                    self.failedExplanationKeys.insert(key)
                    return
                }
                self.explanationCache[key] = explanation
                self.scheduleExplanationReload(for: record.id)
            }
        }
    }

    private func scheduleExplanationReload(for recordID: UInt64) {
        pendingExplanationReloadRecordIDs.insert(recordID)
        guard !explanationReloadScheduled else { return }
        explanationReloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.reloadVisibleExplanationRows()
        }
    }

    private func reloadVisibleExplanationRows() {
        explanationReloadScheduled = false
        let recordIDs = pendingExplanationReloadRecordIDs
        pendingExplanationReloadRecordIDs.removeAll(keepingCapacity: true)
        guard !recordIDs.isEmpty else { return }

        let visibleRows = tableView.rows(in: tableView.visibleRect)
        guard visibleRows.location != NSNotFound, visibleRows.length > 0 else { return }

        let end = min(results.count, visibleRows.location + visibleRows.length)
        guard visibleRows.location < end else { return }

        var rowIndexes = IndexSet()
        for row in visibleRows.location..<end where recordIDs.contains(results[row].record.id) {
            rowIndexes.insert(row)
        }

        guard !rowIndexes.isEmpty else { return }
        var columnIndexes = IndexSet()
        for (columnIndex, tableColumn) in tableView.tableColumns.enumerated() {
            guard let column = Column(rawValue: tableColumn.identifier.rawValue) else { continue }
            if column == .match || column == .name || column == .path {
                columnIndexes.insert(columnIndex)
            }
        }
        guard !columnIndexes.isEmpty else { return }
        tableView.reloadData(
            forRowIndexes: rowIndexes,
            columnIndexes: columnIndexes
        )
    }

    private func resetExplanationPipeline(keepingCapacity: Bool = true) {
        activeExplanationToken.cancel()
        activeExplanationToken = SearchCancellationToken()
        explanationGeneration &+= 1
        explanationCache.removeAll(keepingCapacity: keepingCapacity)
        failedExplanationKeys.removeAll(keepingCapacity: keepingCapacity)
        pendingExplanationKeys.removeAll(keepingCapacity: keepingCapacity)
        pendingExplanationReloadRecordIDs.removeAll(keepingCapacity: keepingCapacity)
        explanationReloadScheduled = false
    }

    private func scheduleSearch(force: Bool = false) {
        let queryText = currentSearchText()
        guard SearchHistoryQuery.parse(queryText) == nil else { return }
        let appSearchQuery = ApplicationSearchQuery.parse(queryText)
        guard appSearchQuery != nil || !indexStats.isLoadingSnapshot else { return }

        let trimmedQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = SearchRequest(
            query: queryText, sort: sortSpec, includeHidden: showsHiddenFiles, mode: .rankedResults
        )
        let signature = SearchSignature(
            query: request.query,
            sort: request.sort,
            includeHidden: request.includeHidden
        )
        if pendingOpenSignature != signature { pendingOpenSignature = nil }
        if appSearchQuery == nil, shouldSuppressEmptySearchDuringIndexing(request: request) {
            suppressEmptySearchDuringIndexing(signature: signature)
            return
        }

        let signatureChanged = signature != scheduledSearchSignature
        guard force || signatureChanged else {
            pendingSearchInputStartedAt = nil
            return
        }

        if activeSearchToken != nil, force, !signatureChanged {
            return
        }

        guard searchRefreshGate.request(isInteractive: energyMode == .interactive || statusPreviewSearchText != nil) else {
            pendingSearchInputStartedAt = nil
            return
        }

        if appSearchQuery == nil {
            // Only name and date orders are always saved. Others are built when first used.
            if !trimmedQuery.isEmpty || ![.relevance, .name, .modified].contains(request.sort.column) {
                index.prioritizeSearchOptimization(for: request.sort.column)
            }
            updateScanSnapshotPublishingPreference(for: request)
        }

        scheduledSearchSignature = signature

        let redisplaysCurrentSignature = signature == displayedSearchSignature

        activeSearchToken?.cancel()
        pendingExactSearchRetrySignature = nil
        pendingPreviewSearchToken = nil
        activeSearchFullFinished = false
        activeSearchNeedsRetryAfterPreview = false
        let token = SearchCancellationToken()
        activeSearchToken = token
        searchRefreshGate.refreshDidStart()
        let searchStartedAt: Date
        if redisplaysCurrentSignature, initialQueryElapsed != nil {
            searchStartedAt = SearchRunReconciliation.refiningSearchStartedAt(
                isAlreadyRefining: isRefiningSearchResults,
                activeSearchStartedAt: activeSearchStartedAt,
                now: Date()
            )
            activeSearchStartedAt = searchStartedAt
            isRefiningSearchResults = true
            hasFinalSearchTiming = false
        } else {
            searchStartedAt = pendingSearchInputStartedAt ?? Date()
            activeSearchStartedAt = searchStartedAt
            initialQueryElapsed = nil
            isRefiningSearchResults = false
            hasFinalSearchTiming = false
        }
        pendingSearchInputStartedAt = nil
        queryElapsed = 0
        startSearchStatusTimerIfNeeded()
        updateMascotPersistentAnimation()

        if signature != displayedSearchSignature {
            displayedSearchCompleteness = .partial
            isRefiningSearchResults = true
            updateStatus()
            updateLoadingOverlay()
            updateActionButtons()
        }

        queryGeneration &+= 1
        let generation = queryGeneration
        let index = self.index
        let budgetTimeout = SearchBudgetTimeout()
        let previewSkipReason = SearchPreviewScheduling.skipReason(
            appSearchActive: appSearchQuery != nil,
            trimmedQuery: trimmedQuery,
            sortColumn: request.sort.column,
            signatureAlreadyDisplayed: signature == displayedSearchSignature,
            displayedSnapshotIsCurrent: !SearchRunReconciliation.previewNeedsRefresh(
                displayedSnapshotRevision: displayedSearchSnapshotRevision,
                currentSnapshotRevision: indexStats.snapshotRevision
            )
        )
        let shouldRunPreviewSearch = previewSkipReason == nil
        let previewRequest = SearchRequest(
            query: request.query,
            sort: request.sort,
            includeHidden: request.includeHidden,
            mode: .interactivePreview
        )
        let appSearchRoots = appSearchQuery == nil ? [] : AppSettings.appSearchRoots(defaults: defaults)
        let applicationSearchCatalog = self.applicationSearchCatalog
        let refinementTimeLimit = AppSettings.searchRefinementTimeLimit(defaults: defaults)

        let runRefinement: @Sendable () -> Void = {
            guard !token.isCancelled else {
                DispatchQueue.main.async { [weak self] in
                    self?.clearSearchTokenIfCurrent(token)
                }
                return
            }

            let fullSearchStartedAt = Date()
            let refinementBudget = SearchRefinementBudget(seconds: refinementTimeLimit)
            let shouldCancelSearch: @Sendable () -> Bool = {
                if token.isCancelled {
                    return true
                }
                if appSearchQuery == nil, refinementBudget.shouldStop() { return true }
                if appSearchQuery == nil,
                   Date().timeIntervalSince(fullSearchStartedAt) >= SearchScheduling.unoptimizedIndexingSearchBudget,
                   Self.shouldBudgetSearchDuringIndexing(request: request, stats: index.currentStats()) {
                    budgetTimeout.markTimedOut()
                    return true
                }
                return false
            }
            let response: SearchResponse?
            if let appQuery = appSearchQuery {
                let appSearchStartedAt = Date()
                let metricPhase = Self.metricPhase(for: request.mode)
                index.recordExternalSearchStarted(phase: metricPhase)
                response = applicationSearchCatalog.search(
                    queryText: appQuery.searchText,
                    roots: appSearchRoots,
                    sort: request.sort,
                    shouldCancel: shouldCancelSearch
                )
                if let response {
                    index.recordExternalSearchCompleted(response.executionProfile, phase: metricPhase)
                } else {
                    index.recordExternalSearchCancelled(
                        phase: metricPhase,
                        elapsed: Date().timeIntervalSince(appSearchStartedAt)
                    )
                }
            } else {
                response = index.search(request, onProgress: { [weak self] progress in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.queryGeneration == generation,
                              self.activeSearchToken === token, !token.isCancelled else { return }
                        self.applySearchResponse(
                            progress, signature: signature, token: token,
                            searchStartedAt: searchStartedAt, isFinal: false
                        )
                    }
                }, shouldCancel: shouldCancelSearch)
            }

            guard let response else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if refinementBudget.didTimeOut, !token.isCancelled,
                       self.queryGeneration == generation, self.activeSearchToken === token {
                        let hasCurrentResults = self.displayedSearchSignature == signature
                        let timedOut = SearchResponse(
                            results: hasCurrentResults ? self.results : [],
                            totalMatches: hasCurrentResults ? self.totalMatches : 0,
                            elapsed: Date().timeIntervalSince(fullSearchStartedAt),
                            snapshotRevision: hasCurrentResults
                                ? self.displayedSearchSnapshotRevision : self.indexStats.snapshotRevision,
                            usesIndexedCandidates: true, completeness: .timeLimited
                        )
                        self.applySearchResponse(
                            timedOut, signature: signature, token: token,
                            searchStartedAt: searchStartedAt, isFinal: true
                        )
                        if SearchRunReconciliation.shouldRetryStaleFinalResponse(
                            responseSnapshotRevision: timedOut.snapshotRevision,
                            currentSnapshotRevision: self.indexStats.snapshotRevision,
                            signatureStillScheduled: signature == self.scheduledSearchSignature
                        ) {
                            self.scheduleSearch(force: true)
                        }
                        return
                    }
                    let isCurrentRun = self.queryGeneration == generation && self.activeSearchToken === token
                    let shouldRetry = budgetTimeout.didTimeOut && !self.shouldBudgetSearchDuringIndexing(request: request)
                    let keptPendingPreview = self.handleFullSearchCancelled(
                        signature: signature,
                        token: token,
                        generation: generation,
                        budgetTimedOut: budgetTimeout.didTimeOut,
                        retryAfterPreview: shouldRetry
                    )
                    let shouldRefreshPreview = SearchRunReconciliation.previewNeedsRefresh(
                        displayedSnapshotRevision: self.displayedSearchSnapshotRevision,
                        currentSnapshotRevision: self.indexStats.snapshotRevision
                    )
                    if isCurrentRun, !keptPendingPreview, shouldRetry || shouldRefreshPreview {
                        self.scheduleSearch(force: true)
                    }
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let generationMatches = self.queryGeneration == generation
                let tokenMatches = self.activeSearchToken === token
                guard SearchRunReconciliation.canApplyResponse(
                    generationMatches: generationMatches,
                    tokenMatches: tokenMatches
                ) else {
                    self.logFullSearchRejected(
                        signature: signature,
                        reason: "staleResponse",
                        generation: generation,
                        token: token,
                        generationMatches: generationMatches,
                        tokenMatches: tokenMatches
                    )
                    return
                }
                self.applySearchResponse(
                    response,
                    signature: signature,
                    token: token,
                    searchStartedAt: searchStartedAt,
                    isFinal: true
                )
                if SearchRunReconciliation.shouldRetryStaleFinalResponse(
                    responseSnapshotRevision: response.snapshotRevision,
                    currentSnapshotRevision: self.indexStats.snapshotRevision,
                    signatureStillScheduled: signature == self.scheduledSearchSignature
                ) {
                    self.scheduleSearch(force: true)
                }
            }
        }
        if shouldRunPreviewSearch {
            pendingPreviewSearchToken = token
            logSearchPreviewScheduled(signature: signature, generation: generation)
            searchPreviewScheduler.schedule { [weak self] in
                guard !token.isCancelled else {
                    DispatchQueue.main.async { [weak self] in
                        self?.logSearchPreviewRejected(
                            signature: signature,
                            reason: "tokenCancelledBeforeStart",
                            generation: generation,
                            token: token
                        )
                    }
                    return
                }
                guard let previewResponse = index.search(previewRequest, shouldCancel: { token.isCancelled }) else {
                    DispatchQueue.main.async { [weak self] in
                        self?.handlePreviewSearchCancelled(
                            signature: signature,
                            token: token,
                            generation: generation,
                            reason: token.isCancelled ? "tokenCancelled" : "nilResponse"
                        )
                        self?.searchQueue.async(execute: runRefinement)
                    }
                    return
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let generationMatches = self.queryGeneration == generation
                    let tokenMatches = self.activeSearchToken === token
                    guard SearchRunReconciliation.canApplyResponse(
                        generationMatches: generationMatches,
                        tokenMatches: tokenMatches
                    ), self.pendingPreviewSearchToken === token else {
                        self.logSearchPreviewRejected(
                            signature: signature,
                            reason: "staleResponse",
                            generation: generation,
                            token: token,
                            generationMatches: generationMatches,
                            tokenMatches: tokenMatches
                        )
                        return
                    }
                    self.applySearchResponse(
                        previewResponse,
                        signature: signature,
                        token: token,
                        searchStartedAt: searchStartedAt,
                        isFinal: false
                    )
                    self.searchQueue.async(execute: runRefinement)
                }
            }
        } else {
            if let previewSkipReason {
                logSearchPreviewSkipped(signature: signature, reason: previewSkipReason, generation: generation)
            }
            searchQueue.async(execute: runRefinement)
        }
    }

    nonisolated private static func metricPhase(for mode: SearchMode) -> SearchMetricPhase {
        switch mode {
        case .interactivePreview:
            return .initialResults
        case .complete, .rankedResults:
            return .refinedResults
        }
    }

    private func handlePreviewSearchCancelled(
        signature: SearchSignature,
        token: SearchCancellationToken,
        generation: UInt64,
        reason: String
    ) {
        let generationMatches = queryGeneration == generation
        let tokenMatches = activeSearchToken === token
        logSearchPreviewRejected(
            signature: signature,
            reason: reason,
            generation: generation,
            token: token,
            generationMatches: generationMatches,
            tokenMatches: tokenMatches
        )

        guard generationMatches, tokenMatches else { return }
        if pendingPreviewSearchToken === token {
            pendingPreviewSearchToken = nil
        }
        if activeSearchFullFinished {
            if !finishSearchWhileAwaitingExactRetry(signature: signature) {
                clearSearchTokenIfCurrent(token)
            }
        }
    }

    private func handleFullSearchCancelled(
        signature: SearchSignature,
        token: SearchCancellationToken,
        generation: UInt64,
        budgetTimedOut: Bool,
        retryAfterPreview: Bool
    ) -> Bool {
        let generationMatches = queryGeneration == generation
        let tokenMatches = activeSearchToken === token
        let hasPendingPreview = pendingPreviewSearchToken === token
        let reason = budgetTimedOut ? "budgetTimeout" : (token.isCancelled ? "tokenCancelled" : "nilResponse")
        logSearchFullCancelled(
            signature: signature,
            reason: reason,
            generation: generation,
            token: token,
            generationMatches: generationMatches,
            tokenMatches: tokenMatches,
            hasPendingPreview: hasPendingPreview,
            budgetTimedOut: budgetTimedOut,
            retryAfterPreview: retryAfterPreview
        )

        guard generationMatches, tokenMatches else { return false }
        activeSearchFullFinished = true
        if budgetTimedOut, !retryAfterPreview {
            pendingExactSearchRetrySignature = signature
        }
        activeSearchNeedsRetryAfterPreview = retryAfterPreview
        if SearchRunReconciliation.fullCancellationKeepsSearchActive(
            hasPendingPreview: hasPendingPreview,
            tokenCancelled: token.isCancelled
        ) {
            isRefiningSearchResults = true
            updateStatus()
            updateLoadingOverlay()
            updateMascotPersistentAnimation()
            return true
        }

        activeSearchNeedsRetryAfterPreview = false
        if !finishSearchWhileAwaitingExactRetry(signature: signature) {
            clearSearchTokenIfCurrent(token)
        }
        return false
    }

    @discardableResult
    private func finishSearchWhileAwaitingExactRetry(signature: SearchSignature) -> Bool {
        guard pendingExactSearchRetrySignature == signature else { return false }
        activeSearchToken = nil
        isRefiningSearchResults = false
        activeSearchStartedAt = nil
        stopSearchStatusTimer()
        updateStatus()
        updateLoadingOverlay()
        updateMascotPersistentAnimation()
        return true
    }

    private func logSearchPreviewScheduled(signature: SearchSignature, generation: UInt64) {
        DiagnosticLogger.shared.log(
            category: "search",
            event: "search.previewScheduled",
            fields: searchLifecycleFields(signature: signature, reason: "scheduled", generation: generation),
            diagnosticFields: ["query": .query(signature.query)]
        )
    }

    private func logSearchPreviewSkipped(signature: SearchSignature, reason: String, generation: UInt64) {
        DiagnosticLogger.shared.log(
            category: "search",
            event: "search.previewSkipped",
            fields: searchLifecycleFields(signature: signature, reason: reason, generation: generation),
            diagnosticFields: ["query": .query(signature.query)]
        )
    }

    private func logSearchPreviewRejected(
        signature: SearchSignature,
        reason: String,
        generation: UInt64,
        token: SearchCancellationToken,
        generationMatches: Bool? = nil,
        tokenMatches: Bool? = nil
    ) {
        var fields = searchLifecycleFields(signature: signature, reason: reason, generation: generation)
        fields["tokenCancelled"] = .publicBool(token.isCancelled)
        fields["generationMatches"] = .publicBool(generationMatches ?? (queryGeneration == generation))
        fields["tokenMatches"] = .publicBool(tokenMatches ?? (activeSearchToken === token))
        fields["fullSearchFinished"] = .publicBool(activeSearchFullFinished)
        DiagnosticLogger.shared.log(
            category: "search",
            event: "search.previewRejected",
            fields: fields,
            diagnosticFields: ["query": .query(signature.query)]
        )
    }

    private func logSearchFullCancelled(
        signature: SearchSignature,
        reason: String,
        generation: UInt64,
        token: SearchCancellationToken,
        generationMatches: Bool,
        tokenMatches: Bool,
        hasPendingPreview: Bool,
        budgetTimedOut: Bool,
        retryAfterPreview: Bool
    ) {
        var fields = searchLifecycleFields(signature: signature, reason: reason, generation: generation)
        fields["tokenCancelled"] = .publicBool(token.isCancelled)
        fields["generationMatches"] = .publicBool(generationMatches)
        fields["tokenMatches"] = .publicBool(tokenMatches)
        fields["hasPendingPreview"] = .publicBool(hasPendingPreview)
        fields["budgetTimedOut"] = .publicBool(budgetTimedOut)
        fields["retryAfterPreview"] = .publicBool(retryAfterPreview)
        DiagnosticLogger.shared.log(
            category: "search",
            event: "search.fullCancelled",
            fields: fields,
            diagnosticFields: ["query": .query(signature.query)]
        )
    }

    private func logFullSearchRejected(
        signature: SearchSignature,
        reason: String,
        generation: UInt64,
        token: SearchCancellationToken,
        generationMatches: Bool,
        tokenMatches: Bool
    ) {
        var fields = searchLifecycleFields(signature: signature, reason: reason, generation: generation)
        fields["tokenCancelled"] = .publicBool(token.isCancelled)
        fields["generationMatches"] = .publicBool(generationMatches)
        fields["tokenMatches"] = .publicBool(tokenMatches)
        DiagnosticLogger.shared.log(
            category: "search",
            event: "search.fullRejected",
            fields: fields,
            diagnosticFields: ["query": .query(signature.query)]
        )
    }

    private func logFinalSearchRejected(
        _ response: SearchResponse,
        signature: SearchSignature,
        reason: String,
        elapsed: TimeInterval,
        generation: UInt64
    ) {
        var fields = searchResponseLogFields(
            response,
            signature: signature,
            elapsed: elapsed,
            profile: response.executionProfile
        )
        fields["reason"] = .publicString(reason)
        fields["generation"] = .publicUInt64(generation)
        fields["currentSnapshotRevision"] = .publicUInt64(indexStats.snapshotRevision)
        if let responseSnapshotRevision = response.snapshotRevision {
            fields["responseSnapshotRevision"] = .publicUInt64(responseSnapshotRevision)
        }
        DiagnosticLogger.shared.log(
            level: .warning,
            category: "search",
            event: "search.fullRejected",
            fields: fields,
            diagnosticFields: ["query": .query(signature.query)]
        )
    }

    private func searchLifecycleFields(
        signature: SearchSignature,
        reason: String,
        generation: UInt64
    ) -> [String: DiagnosticLogFieldValue] {
        [
            "sortColumn": .publicString(signature.sort.column.rawValue),
            "sortAscending": .publicBool(signature.sort.ascending),
            "includeHidden": .publicBool(signature.includeHidden),
            "reason": .publicString(reason),
            "generation": .publicUInt64(generation)
        ]
    }

    private func searchResponseLogFields(
        _ response: SearchResponse,
        signature: SearchSignature,
        elapsed: TimeInterval,
        profile: SearchExecutionProfile
    ) -> [String: DiagnosticLogFieldValue] {
        [
            "sortColumn": .publicString(signature.sort.column.rawValue),
            "sortAscending": .publicBool(signature.sort.ascending),
            "includeHidden": .publicBool(signature.includeHidden),
            "displayedResultCount": .publicInt(response.results.count),
            "totalMatches": .publicInt(response.totalMatches),
            "uiLatencySeconds": .publicDouble(elapsed),
            "indexLatencySeconds": .publicDouble(response.elapsed),
            "usesIndexedCandidates": .publicBool(response.usesIndexedCandidates),
            "executionPath": .publicString(profile.executionPath.rawValue),
            "indexesUsed": .publicStringArray(profile.indexesUsed.map(\.rawValue).sorted()),
            "candidateCount": .publicInt(profile.candidateCount),
            "scannedRowCount": .publicInt(profile.scannedRowCount),
            "fallbackToFullScan": .publicBool(profile.didFallbackToFullScan),
            "staleRetry": .publicBool(profile.wasStaleRetry),
            "completeness": .publicString(response.completeness.rawValue)
        ]
    }

    private func applySearchResponse(
        _ response: SearchResponse,
        signature: SearchSignature,
        token: SearchCancellationToken,
        searchStartedAt: Date,
        isFinal: Bool
    ) {
        guard activeSearchToken === token else { return }
        var response = response
        let addsToDisplayedResults = !isFinal && displayedSearchSignature == signature
            && displayedSearchSnapshotRevision == response.snapshotRevision
        if addsToDisplayedResults {
            response = FileIndex.mergingPartialResults(
                response, earlierResults: results, earlierTotalMatches: totalMatches,
                request: SearchRequest(query: signature.query, sort: signature.sort, includeHidden: signature.includeHidden)
            )
        }
        let elapsed = max(Date().timeIntervalSince(searchStartedAt), 0)
        if
            isFinal,
            SearchRunReconciliation.shouldRejectStaleFinalResponse(
                responseSnapshotRevision: response.snapshotRevision,
                currentSnapshotRevision: indexStats.snapshotRevision
            )
        {
            logFinalSearchRejected(
                response,
                signature: signature,
                reason: "staleSnapshotRevision",
                elapsed: elapsed,
                generation: queryGeneration
            )
            activeSearchFullFinished = true
            token.cancel()
            pendingPreviewSearchToken = nil
            activeSearchToken = nil
            activeSearchNeedsRetryAfterPreview = false
            isRefiningSearchResults = false
            hasFinalSearchTiming = false
            activeSearchStartedAt = nil
            stopSearchStatusTimer()
            updateStatus()
            updateLoadingOverlay()
            updateActionButtons()
            updateMascotPersistentAnimation()
            return
        }

        var completesSearch = isFinal
        if isFinal {
            activeSearchFullFinished = true
            token.cancel()
            pendingPreviewSearchToken = nil
            activeSearchToken = nil
            activeSearchNeedsRetryAfterPreview = false
            isRefiningSearchResults = false
            hasFinalSearchTiming = true
            activeSearchStartedAt = nil
            stopSearchStatusTimer()
        } else {
            if pendingPreviewSearchToken === token {
                pendingPreviewSearchToken = nil
            }
            if initialQueryElapsed == nil { initialQueryElapsed = elapsed }
            completesSearch = SearchRunReconciliation.previewApplicationCompletesSearch(
                fullSearchAlreadyFinished: activeSearchFullFinished
            )
            if completesSearch {
                let needsRetry = activeSearchNeedsRetryAfterPreview
                completesSearch = !needsRetry
                activeSearchNeedsRetryAfterPreview = false
                activeSearchToken = nil
                isRefiningSearchResults = false
                activeSearchStartedAt = nil
                stopSearchStatusTimer()
                if needsRetry, signature == scheduledSearchSignature {
                    DispatchQueue.main.async { [weak self] in
                        self?.scheduleSearch(force: true)
                    }
                }
            } else {
                isRefiningSearchResults = true
            }
            hasFinalSearchTiming = false
        }
        if displayedSearchSignature?.query != signature.query {
            resetExplanationPipeline()
        }
        replaceResultsPreservingIdentity(response.results)
        totalMatches = response.totalMatches
        displayedSearchCompleteness = response.completeness
        queryElapsed = elapsed
        // A preview can be added to rows that were already final. One of a newer
        // index replaces them instead.
        displayedResultsAreFinal = completesSearch || (displayedResultsAreFinal && addsToDisplayedResults)
        displayedSearchSignature = signature
        displayedSearchSnapshotRevision = response.snapshotRevision
        scheduleVisibleExplanations()
        updateStatus(refreshesMemory: isFinal)
        updateLoadingOverlay()
        updateActionButtons()
        updateMascotPersistentAnimation()

        let profile = response.executionProfile
        if isFinal {
            DiagnosticLogger.shared.log(
                category: "search",
                event: "search.displayed",
                fields: searchResponseLogFields(
                    response,
                    signature: signature,
                    elapsed: elapsed,
                    profile: profile
                ),
                diagnosticFields: [
                    "query": .query(signature.query)
                ]
            )
        } else {
            DiagnosticLogger.shared.log(
                category: "search",
                event: "search.previewDisplayed",
                fields: searchResponseLogFields(
                    response,
                    signature: signature,
                    elapsed: elapsed,
                    profile: profile
                ),
                diagnosticFields: [
                    "query": .query(signature.query)
                ]
            )
        }
        if completesSearch {
            openPendingResult(for: signature)
        }
    }

    private func clearSearchTokenIfCurrent(_ token: SearchCancellationToken) {
        guard activeSearchToken === token else { return }
        activeSearchToken = nil
        pendingPreviewSearchToken = nil
        activeSearchFullFinished = false
        activeSearchNeedsRetryAfterPreview = false
        isRefiningSearchResults = false
        activeSearchStartedAt = nil
        stopSearchStatusTimer()
        updateStatus()
        updateLoadingOverlay()
        updateMascotPersistentAnimation()
    }

    private func suppressEmptySearchDuringIndexing(signature: SearchSignature) {
        scheduledSearchSignature = signature
        pendingExactSearchRetrySignature = nil
        if activeSearchToken != nil {
            activeSearchToken?.cancel()
            activeSearchToken = nil
            pendingPreviewSearchToken = nil
            activeSearchFullFinished = false
            activeSearchNeedsRetryAfterPreview = false
            activeSearchStartedAt = nil
            stopSearchStatusTimer()
            queryGeneration &+= 1
        }

        if !results.isEmpty || totalMatches != 0 || queryElapsed != 0 || displayedSearchSignature != signature {
            results = []
            if displayedSearchSignature?.query != signature.query {
                resetExplanationPipeline()
            }
            totalMatches = 0
            displayedSearchCompleteness = .complete
            queryElapsed = 0
            initialQueryElapsed = nil
            isRefiningSearchResults = false
            hasFinalSearchTiming = false
            activeSearchStartedAt = nil
            displayedSearchSignature = signature
            displayedResultsAreFinal = true
            displayedSearchSnapshotRevision = indexStats.snapshotRevision
            tableView.reloadData()
            updateStatus()
            updateActionButtons()
        }

        updateLoadingOverlay()
        updateMascotPersistentAnimation()
    }

    private func handleStatsChanged(
        _ stats: IndexStats,
        rootPaths: [String],
        exclusionPatterns: [String]
    ) {
        let previousStats = indexStats
        indexStats = stats
        activeIndexRootPaths = rootPaths
        activeIndexExclusionPatterns = exclusionPatterns
        runPendingFSEventCatchUpIfNeeded(stats: stats)
        handleMascotTransition(from: previousStats, to: stats)
        updateStatus()
        updateLoadingOverlay()

        guard AppSettings.indexingSetupCompleted(defaults: defaults), !indexedRoots.isEmpty else {
            return
        }

        guard !stats.isLoadingSnapshot else { return }

        guard indexSettingsMatchConfiguredSettings() else {
            startInitialRebuildIfNeeded()
            return
        }

        if stats.indexedCount == 0, !stats.isIndexing, !didRequestInitialRebuild {
            startInitialRebuildIfNeeded()
            return
        }

        refreshZeroRowRootRecoveryCandidatesIfNeeded(stats: stats)
        scheduleZeroRowRootRecoveryIfNeeded()

        if let pendingExactSearchRetrySignature,
           pendingExactSearchRetrySignature == scheduledSearchSignature {
            let request = SearchRequest(
                query: pendingExactSearchRetrySignature.query,
                sort: pendingExactSearchRetrySignature.sort,
                includeHidden: pendingExactSearchRetrySignature.includeHidden
            )
            if !shouldBudgetSearchDuringIndexing(request: request, stats: stats) {
                self.pendingExactSearchRetrySignature = nil
                scheduleSearch(force: true)
                return
            }
        }

        if shouldForceSearchRefreshForSnapshotChange(previous: previousStats, current: stats) {
            scheduleSearch(force: true)
        } else {
            scheduleSearch()
        }
    }

    private func shouldForceSearchRefreshForSnapshotChange(previous: IndexStats, current: IndexStats) -> Bool {
        guard current.snapshotRevision != previous.snapshotRevision else {
            return false
        }

        return true
    }

    private func shouldSuppressEmptySearchDuringIndexing(request: SearchRequest, stats: IndexStats? = nil) -> Bool {
        let stats = stats ?? indexStats
        return stats.isIndexing
            && !stats.isReconciling
            && stats.searchableCount == 0
            && request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func updateScanSnapshotPublishingPreference(for request: SearchRequest? = nil) {
        let query = request?.query ?? currentSearchText()
        let hasSearchInput = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        index.setPublishesSearchableSnapshotsDuringScan(hasSearchInput)
    }

    private func shouldBudgetSearchDuringIndexing(request: SearchRequest, stats: IndexStats? = nil) -> Bool {
        Self.shouldBudgetSearchDuringIndexing(request: request, stats: stats ?? indexStats)
    }

    nonisolated private static func shouldBudgetSearchDuringIndexing(request: SearchRequest, stats: IndexStats) -> Bool {
        let trimmedQuery = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUnoptimizedSearchableSnapshot = stats.searchableCount > 0
            && stats.optimizedCount < stats.searchableCount
        let unoptimizedWorkActive = stats.isIndexing
            || stats.isReconciling
            || stats.isUpdating
            || stats.phase == .optimizing
            || stats.phase == .saving
        return !trimmedQuery.isEmpty
            && hasUnoptimizedSearchableSnapshot
            && unoptimizedWorkActive
    }

    func startIndexingWhileWindowIsClosed() {
        isWindowHiddenByLifecycle = true
        applyMascotPlaybackSuspension()
        startIndexing()
    }

    /// Loads the saved index and catches up with file changes. Does nothing the second time.
    func startIndexing() {
        guard !didRequestInitialSnapshotLoad else { return }
        didRequestInitialSnapshotLoad = true
        updateLoadingOverlay()

        guard AppSettings.indexingSetupCompleted(defaults: defaults), !indexedRoots.isEmpty else {
            updateStatus()
            updateSetupSuggestions()
            return
        }

        if indexStats.indexedCount > 0 {
            if indexSettingsMatchConfiguredSettings() {
                refreshZeroRowRootRecoveryCandidatesIfNeeded(stats: indexStats)
                scheduleZeroRowRootRecoveryIfNeeded()
            }
            scheduleSearch(force: true)
            return
        }

        if index.hasResumableCheckpoint(for: indexedRoots) {
            startInitialRebuildIfNeeded()
            return
        }

        if index.loadSnapshotInBackground() {
            return
        }

        startInitialRebuildIfNeeded()
    }

    private func startInitialRebuildIfNeeded() {
        guard
            didRequestInitialSnapshotLoad,
            !didRequestInitialRebuild,
            AppSettings.indexingSetupCompleted(defaults: defaults),
            !indexedRoots.isEmpty
        else {
            return
        }

        didRequestInitialRebuild = true
        resetZeroRowRootRecoveryState()
        updateScanSnapshotPublishingPreference()
        if index.hasResumableCheckpoint(for: indexedRoots) {
            ensureFSEventCatchUpCursorBarrier()
            startIndexBuild(
                mode: .resumeIfAvailable,
                baselineEventID: fseventCursorStore.interruptedIndexBuildEventID(for: rootPaths(indexedRoots))
            )
        } else {
            startIndexBuild(
                mode: .resumeIfAvailable,
                baselineEventID: prepareFSEventsForFreshIndexBuild()
            )
        }
    }

    private func updateLoadingOverlay() {
        guard !isSearchHistoryModeActive else {
            loadingOverlaySawActiveLoad = false
            loadingOverlay.isHidden = true
            updateMascotPlacementVisibility()
            return
        }

        guard AppSettings.indexingSetupCompleted(defaults: defaults), !indexedRoots.isEmpty else {
            loadingOverlaySawActiveLoad = false
            loadingOverlay.isHidden = true
            updateMascotPlacementVisibility()
            return
        }

        let wasShowingLoadingOverlay = !loadingOverlay.isHidden
        let waitingForInitialLoad = !didRequestInitialSnapshotLoad && indexStats.indexedCount == 0
        let shouldShow = indexStats.isLoadingSnapshot || waitingForInitialLoad
        let canFlyDownAfterHiding = loadingOverlaySawActiveLoad

        if shouldShow, indexStats.isLoadingSnapshot {
            loadingOverlaySawActiveLoad = true
        }

        if indexStats.isLoadingSnapshot || waitingForInitialLoad {
            loadingLabel.stringValue = "Loading file list..."
        } else {
            loadingLabel.stringValue = indexStats.status
        }

        if wasShowingLoadingOverlay, !shouldShow, canFlyDownAfterHiding, beginLoadingMascotFlydownIfPossible() {
            loadingOverlaySawActiveLoad = false
            loadingOverlay.isHidden = true
            updateMascotPlacementVisibility()
            return
        }

        if !shouldShow {
            loadingOverlaySawActiveLoad = false
        }
        loadingOverlay.isHidden = !shouldShow
        updateMascotPlacementVisibility()
    }

    @discardableResult
    private func beginLoadingMascotFlydownIfPossible() -> Bool {
        guard
            !isMascotFlightInProgress,
            !isSetupMascotTuckInProgress,
            indexingSetupOverlay.isHidden,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            return false
        }

        view.layoutSubtreeIfNeeded()
        guard let currentImage = loadingMascotImageView.image else {
            return false
        }

        let startFrame = loadingMascotImageView.convert(loadingMascotImageView.bounds, to: view)
        let targetFrame = mascotPlacementTargetFrame()
        guard !startFrame.isEmpty, !targetFrame.isEmpty else {
            return false
        }

        loadingMascotImageView.isHidden = true
        return beginMascotFlight(
            image: currentImage,
            startFrame: startFrame,
            targetFrame: targetFrame,
            duration: 0.64,
            playback: .standalone(.flydown)
        ) {
            self.updateMascotPlacementVisibility()
        }
    }

    private func handleMascotTransition(from previousStats: IndexStats, to nextStats: IndexStats) {
        updateMascotPersistentAnimation()
        updateExpandedMascotForOperation(from: previousStats.phase, animated: true)

        if nextStats.phase == .failed {
            playMascotTransient(.error)
            return
        }

        let completedPhases: Set<IndexPhase> = [.scanning, .optimizing, .saving]
        if completedPhases.contains(previousStats.phase),
           nextStats.phase == .ready,
           !previousStats.isUpdating,
           previousStats.activityPresentation != .backgroundCatchUp {
            playMascotTransient(.success)
        }
    }

    private func updateMascotPersistentAnimation() {
        let animation = persistentMascotAnimation()
        mascotCoordinator?.setPersistentAnimation(animation)
        expandedMascotPresenter?.setPersistentAnimation(animation)
        loadingMascotCoordinator?.setPersistentAnimation(animation)
    }

    private func playMascotTransient(_ animation: OperationMascotAnimation) {
        guard !isMascotFlightInProgress else { return }

        mascotCoordinator?.playTransient(animation)
        expandedMascotPresenter?.playTransient(animation)
        loadingMascotCoordinator?.playTransient(animation)
    }

    @objc private func toggleExpandedMascot(_ sender: Any?) {
        let importantOperationActive = isImportantMascotOperation(indexStats)

        if expandedMascotPresenter?.isExpanded == true {
            userExpandedMascot = false
            if importantOperationActive {
                userCollapsedExpandedMascotDuringOperation = true
            }
            setExpandedMascotVisible(false, animated: true)
            return
        }

        if importantOperationActive {
            userCollapsedExpandedMascotDuringOperation = false
        } else {
            userExpandedMascot = true
        }
        setExpandedMascotVisible(true, animated: true)
    }

    @objc private func toggleMascotPlaybackPaused(_ sender: Any?) {
        isMascotPlaybackPaused.toggle()
        applyMascotPlaybackSuspension()
    }

    @objc private func resetMascotPosition(_ sender: Any?) {
        cancelPendingMascotExpansion()
        userExpandedMascot = false
        userCollapsedExpandedMascotDuringOperation = false
        updateExpandedMascotForOperation(animated: true)
    }

    private func updateExpandedMascotForOperation(from previousPhase: IndexPhase? = nil, animated: Bool) {
        let importantOperationActive = isImportantMascotOperation(indexStats)
        let wasOperationActive = wasImportantMascotOperationActive

        if importantOperationActive && !wasOperationActive {
            userCollapsedExpandedMascotDuringOperation = false
        }
        wasImportantMascotOperationActive = importantOperationActive

        if importantOperationActive {
            if !userCollapsedExpandedMascotDuringOperation,
               shouldAutoExpandMascotForOperation(from: previousPhase, to: indexStats.phase, wasOperationActive: wasOperationActive) {
                scheduleAutoMascotExpansion(animated: animated)
            }
        } else {
            cancelPendingMascotExpansion()
            userCollapsedExpandedMascotDuringOperation = false
            if !userExpandedMascot {
                setExpandedMascotVisible(false, animated: animated)
            }
        }
    }

    private func scheduleAutoMascotExpansion(animated: Bool) {
        guard expandedMascotPresenter?.isExpanded != true, !userExpandedMascot else {
            setExpandedMascotVisible(true, animated: animated)
            return
        }
        guard pendingMascotExpansion == nil else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingMascotExpansion = nil

            guard
                self.isImportantMascotOperation(self.indexStats),
                !self.userCollapsedExpandedMascotDuringOperation
            else {
                return
            }

            if self.isMascotFlightInProgress || !self.loadingOverlay.isHidden || !self.indexingSetupOverlay.isHidden {
                self.scheduleAutoMascotExpansion(animated: animated)
                return
            }

            self.setExpandedMascotVisible(true, animated: animated)
        }

        pendingMascotExpansion = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + ExpandedMascotLayout.autoExpandDelay, execute: workItem)
    }

    private func cancelPendingMascotExpansion() {
        pendingMascotExpansion?.cancel()
        pendingMascotExpansion = nil
    }

    private func shouldAutoExpandMascotForOperation(
        from previousPhase: IndexPhase?,
        to nextPhase: IndexPhase,
        wasOperationActive: Bool
    ) -> Bool {
        if expandedMascotPresenter?.isExpanded == true || userExpandedMascot {
            return true
        }

        switch nextPhase {
        case .scanning, .saving:
            return true
        case .optimizing:
            if let previousPhase {
                return previousPhase == .scanning || previousPhase == .saving
            }
            return wasOperationActive
        case .idle, .loading, .ready, .failed:
            return false
        }
    }

    private func isImportantMascotOperation(_ stats: IndexStats) -> Bool {
        SearchWindowPresentation.isImportantMascotOperation(stats)
    }

    private func mascotPlacementTargetFrame() -> NSRect {
        view.layoutSubtreeIfNeeded()
        return expandedMascotPresenter?.placementTargetFrame() ?? mascotImageView.convert(mascotImageView.bounds, to: view)
    }

    private func setExpandedMascotVisible(_ visible: Bool, animated: Bool) {
        expandedMascotPresenter?.setExpanded(visible, animated: animated, context: currentMascotPresentationContext())
    }

    private var mascotIsExpanded: Bool {
        expandedMascotPresenter?.isExpanded == true
    }

    private func currentMascotPresentationContext() -> MascotPresentationContext {
        MascotPresentationContext(
            setupMascotVisible: !indexingSetupOverlay.isHidden,
            mascotFlightVisible: !mascotFlightImageView.isHidden,
            loadingOverlayVisible: !loadingOverlay.isHidden
        )
    }

    private func updateMascotPlacementVisibility() {
        let context = currentMascotPresentationContext()
        loadingMascotImageView.isHidden = !context.loadingMascotVisible
        expandedMascotPresenter?.updatePlacement(context: context)
        applyMascotPlaybackSuspension()
    }

    private func persistentMascotAnimation() -> OperationMascotAnimation {
        SearchWindowPresentation.persistentMascotAnimation(
            stats: indexStats,
            hasActiveSearch: activeSearchToken != nil,
            isRefiningSearchResults: isRefiningSearchResults
        )
    }

    private func currentSearchText() -> String {
        untrimmedSearchText()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func untrimmedSearchText() -> String {
        statusPreviewSearchText ?? searchField.currentEditor()?.string ?? searchField.stringValue
    }

    private func recordCurrentSearchInHistory() {
        recordSearchInHistory(currentSearchText())
    }

    private func recordSearchInHistory(_ query: String) {
        cancelPendingSearchHistoryCommit()
        guard searchHistory.record(
            query,
            maximumEntryCount: searchHistoryRetention.maximumEntryCount
        ) else { return }

        persistSearchHistory()
        resetSearchHistoryNavigation()
        rebuildSearchHistoryMenu()
        refreshSearchHistoryResultsIfNeeded()
    }

    private func persistSearchHistory() {
        if searchHistory.entries.isEmpty {
            defaults.removeObject(forKey: AppSettings.searchHistoryKey)
            defaults.removeObject(forKey: AppSettings.searchHistoryTimestampsKey)
        } else {
            defaults.set(searchHistory.entries, forKey: AppSettings.searchHistoryKey)
            defaults.set(searchHistory.persistedTimestamps, forKey: AppSettings.searchHistoryTimestampsKey)
        }
    }

    private func scheduleSearchHistoryCommit() {
        cancelPendingSearchHistoryCommit()
        let query = currentSearchText()
        guard !query.isEmpty else { return }
        guard searchHistoryRetention != .disabled else { return }
        guard SearchHistoryQuery.parse(query) == nil else { return }

        // A stable query or a result action signals intent; search completion does not.
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSearchHistoryCommit = nil
            guard self.currentSearchText() == query else { return }
            self.recordSearchInHistory(query)
        }
        pendingSearchHistoryCommit = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + SearchHistoryTiming.stableQueryCommitDelay,
            execute: workItem
        )
    }

    private func cancelPendingSearchHistoryCommit() {
        pendingSearchHistoryCommit?.cancel()
        pendingSearchHistoryCommit = nil
    }

    private func resetSearchHistoryNavigation() {
        searchHistoryNavigationIndex = nil
        searchHistoryNavigationDraft = nil
    }

    private func applySearchHistoryEntry(_ query: String) {
        replaceSearchFieldText(query, preservesHistoryNavigation: true)
    }

    private func replaceSearchFieldText(_ text: String, preservesHistoryNavigation: Bool) {
        cancelPendingSearchHistoryCommit()
        statusPreviewSearchText = nil
        isApplyingSearchHistory = true
        view.window?.makeFirstResponder(searchField)

        if let editor = searchField.currentEditor() as? NSTextView {
            let replacementRange = NSRange(location: 0, length: (editor.string as NSString).length)
            editor.insertText(text, replacementRange: replacementRange)
            editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        } else {
            searchField.stringValue = text
        }

        isApplyingSearchHistory = false
        handleSearchTextChange(preservesHistoryNavigation: preservesHistoryNavigation)
    }

    private var isSearchHistoryModeActive: Bool {
        SearchHistoryQuery.parse(untrimmedSearchText()) != nil
    }

    private var isSearchFieldEditing: Bool {
        guard let editor = searchField.currentEditor() else { return false }
        return view.window?.firstResponder === editor
    }

    private func markSearchInputStarted() {
        if let event = NSApp.currentEvent {
            let eventAge = ProcessInfo.processInfo.systemUptime - event.timestamp
            pendingSearchInputStartedAt = Date(timeIntervalSinceNow: -max(eventAge, 0))
        } else {
            pendingSearchInputStartedAt = Date()
        }
    }

    private func settingsDidChange() {
        let updatedHighlightsSearchText = defaults.bool(forKey: AppSettings.highlightSearchTextKey)
        let updatedShowsHiddenFiles = defaults.bool(forKey: AppSettings.showHiddenFilesKey)
        let updatedStatusFooterMode = AppSettings.statusFooterMode(defaults: defaults)
        let updatedAppFontFamilyName = AppSettings.appFontFamilyName(defaults: defaults)
        let updatedAppFontSize = AppSettings.appFontSize(defaults: defaults)
        let updatedSearchHistoryRetention = AppSettings.searchHistoryRetention(defaults: defaults)

        if updatedSearchHistoryRetention != searchHistoryRetention {
            searchHistoryRetention = updatedSearchHistoryRetention
            cancelPendingSearchHistoryCommit()
            searchHistory.trim(maximumEntryCount: updatedSearchHistoryRetention.maximumEntryCount)
            persistSearchHistory()
            resetSearchHistoryNavigation()
            searchHistoryButton.isEnabled = updatedSearchHistoryRetention != .disabled
            rebuildSearchHistoryMenu()
            refreshSearchHistoryResultsIfNeeded()
        }

        if updatedHighlightsSearchText != highlightsSearchText {
            highlightsSearchText = updatedHighlightsSearchText
            tableView.reloadData()
        }

        if updatedAppFontFamilyName != appFontFamilyName || updatedAppFontSize != appFontSize {
            appFontFamilyName = updatedAppFontFamilyName
            appFontSize = updatedAppFontSize
            applyFontSettings()
            tableView.reloadData()
        }

        if updatedShowsHiddenFiles != showsHiddenFiles {
            showsHiddenFiles = updatedShowsHiddenFiles
            scheduleSearch(force: true)
        }

        if updatedStatusFooterMode != statusFooterMode {
            statusFooterMode = updatedStatusFooterMode
            updateStatus()
        }
    }

    @objc private nonisolated func userDefaultsDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.settingsDidChange()
            self?.updateSetupSuggestions()
        }
    }

    @objc private func appFontDidChange(_ notification: Notification) {
        settingsDidChange()
    }

    @objc private func statusFooterModeDidChange(_ notification: Notification) {
        settingsDidChange()
    }

    @objc private func matchColorsDidChange(_ notification: Notification) {
        invalidateAppearanceCaches()
        tableView.reloadData()
    }

    @objc private func indexedRootsDidChange(_ notification: Notification) {
        let updatedRoots = AppSettings.indexedRoots(defaults: defaults)
        let updatedPathSet = Set(rootPaths(updatedRoots))
        let existingPathSet = Set(rootPaths(indexedRoots))
        guard updatedPathSet != existingPathSet else {
            if rootPaths(updatedRoots) != rootPaths(indexedRoots) {
                indexedRoots = updatedRoots
                refreshRootDisplayNames()
                tableView.reloadData()
            }
            updateSetupSuggestions()
            updateLoadingOverlay()
            updateStatus()
            updateActionButtons()
            return
        }

        indexedRoots = updatedRoots
        refreshRootDisplayNames()
        resetZeroRowRootRecoveryState()
        didRequestInitialRebuild = false
        guard AppSettings.indexingSetupCompleted(defaults: defaults) else {
            startWatchingIfNeeded()
            updateSetupSuggestions()
            updateStatus()
            updateActionButtons()
            return
        }

        rebuildIndexForCurrentSettings()
        updateSetupSuggestions()
        updateActionButtons()
    }

    @objc private func appSearchRootsDidChange(_ notification: Notification) {
        applicationSearchCatalog.invalidate()
        startApplicationWatchingIfNeeded()
        guard ApplicationSearchQuery.parse(currentSearchText()) != nil else { return }
        scheduledSearchSignature = nil
        scheduleSearch(force: true)
    }

    @objc private func exclusionPatternsDidChange(_ notification: Notification) {
        let patterns = AppSettings.exclusionPatterns(defaults: defaults)
        guard patterns != indexedExclusionPatterns else { return }

        index.updateExclusionPatterns(patterns)
        indexedExclusionPatterns = patterns
        activeIndexExclusionPatterns = patterns
        resetZeroRowRootRecoveryState()
        guard AppSettings.indexingSetupCompleted(defaults: defaults) else { return }
        rebuildIndexForCurrentSettings()
    }

    @objc private func optimizedSortColumnsDidChange(_ notification: Notification) {
        index.updateOptimizedSortColumns(AppSettings.optimizedSortColumns(defaults: defaults))
        scheduledSearchSignature = nil
        scheduleSearch(force: true)
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        if applyEnergyMode(
            .interactive,
            maintenanceRequest: .applicationActivityChanged(isActive: true)
        ) {
            runFSEventsBackedReconciliation(roots: indexedRoots)
        }
        if searchRefreshGate.hasDeferredRefresh {
            scheduleSearch(force: true)
        }
        guard !zeroRowRootRecoveryCandidatePaths.isEmpty else { return }
        scheduleZeroRowRootRecoveryIfNeeded()
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        deferActiveSearchUntilInteractive()
        applyEnergyMode(
            .background,
            maintenanceRequest: .applicationActivityChanged(isActive: false)
        )
    }

    private func deferActiveSearchUntilInteractive() {
        pendingOpenSignature = nil
        guard activeSearchToken != nil || pendingExactSearchRetrySignature != nil || isRefiningSearchResults else {
            return
        }

        searchRefreshGate.deferRefresh()
        activeSearchToken?.cancel()
        activeSearchToken = nil
        pendingExactSearchRetrySignature = nil
        pendingPreviewSearchToken = nil
        activeSearchFullFinished = false
        activeSearchNeedsRetryAfterPreview = false
        isRefiningSearchResults = false
        activeSearchStartedAt = nil
        queryGeneration &+= 1
        stopSearchStatusTimer()
        updateStatus()
        updateLoadingOverlay()
        updateMascotPersistentAnimation()
    }

    private static func currentEnergyMode() -> EnergyMode {
        NSApp.isActive ? .interactive : .background
    }

    @discardableResult
    private func applyEnergyMode(
        _ mode: EnergyMode,
        force: Bool = false,
        maintenanceRequest: IndexActivityMaintenanceRequest? = nil
    ) -> Bool {
        guard force || energyMode != mode else { return false }

        if !force {
            recordProcessResourceSample(mode: energyMode)
        }
        energyMode = mode
        let maintenanceRequest = maintenanceRequest
            ?? (mode == .background ? .backgroundTransition : .foregroundInitialization)
        index.requestMaintenanceMode(
            background: maintenanceRequest.background,
            promotePendingWork: maintenanceRequest.promotePendingWork
        )
        startWatchingIfNeeded()
        startApplicationWatchingIfNeeded()
        reschedulePendingFSEventFlushIfNeeded()
        restartMemoryStatusPolling()
        resetProcessResourceBaseline()
        restartProcessResourcePolling()
        applyMascotPlaybackSuspension()
        return true
    }

    private var currentEventDebounceDelay: TimeInterval {
        energyMode.eventDebounceDelay
    }

    private func applyMascotPlaybackSuspension() {
        let globallySuspended = isMascotPlaybackSuspended
        mascotCoordinator?.setPlaybackSuspended(globallySuspended || mascotImageView.isHidden)
        expandedMascotPresenter?.setPlaybackSuspended(globallySuspended || expandedMascotView.isHidden)
        loadingMascotCoordinator?.setPlaybackSuspended(globallySuspended || loadingOverlay.isHidden || loadingMascotImageView.isHidden)
        setupMascotCoordinator?.setPlaybackSuspended(globallySuspended || indexingSetupOverlay.isHidden)
        updateMascotFlightFramePlaybackForEnergyMode()
    }

    private var isMascotPlaybackSuspended: Bool {
        energyMode.suspendsMascotPlayback || isMascotPlaybackPaused || isWindowHiddenByLifecycle
    }

    private func rebuildIndexForCurrentSettings() {
        activeSearchToken?.cancel()
        activeSearchToken = nil
        pendingExactSearchRetrySignature = nil
        pendingPreviewSearchToken = nil
        activeSearchFullFinished = false
        activeSearchNeedsRetryAfterPreview = false
        stopSearchStatusTimer()
        scheduledSearchSignature = nil
        displayedSearchSignature = nil
        displayedResultsAreFinal = false
        displayedSearchSnapshotRevision = nil
        results.removeAll(keepingCapacity: true)
        totalMatches = 0
        displayedSearchCompleteness = .complete
        queryElapsed = 0
        initialQueryElapsed = nil
        isRefiningSearchResults = false
        hasFinalSearchTiming = false
        activeSearchStartedAt = nil
        tableView.reloadData()
        updateStatus()
        updateLoadingOverlay()
        updateActionButtons()
        updateMascotPersistentAnimation()

        guard AppSettings.indexingSetupCompleted(defaults: defaults) else {
            updateStatus()
            updateLoadingOverlay()
            updateActionButtons()
            return
        }

        didRequestInitialSnapshotLoad = true
        didRequestInitialRebuild = true
        resetZeroRowRootRecoveryState()
        updateScanSnapshotPublishingPreference()
        startIndexBuild(mode: .fresh, baselineEventID: prepareFSEventsForFreshIndexBuild())
    }

    func reindexConfiguredRootsFromSettings() {
        indexedRoots = AppSettings.indexedRoots(defaults: defaults)
        let exclusionPatterns = AppSettings.exclusionPatterns(defaults: defaults)
        index.updateExclusionPatterns(exclusionPatterns)
        indexedExclusionPatterns = exclusionPatterns
        activeIndexExclusionPatterns = exclusionPatterns
        refreshRootDisplayNames()
        guard AppSettings.indexingSetupCompleted(defaults: defaults), !indexedRoots.isEmpty else { return }
        didRequestInitialSnapshotLoad = true
        didRequestInitialRebuild = true
        resetZeroRowRootRecoveryState()
        updateScanSnapshotPublishingPreference()
        startIndexBuild(mode: .fresh, baselineEventID: prepareFSEventsForFreshIndexBuild())
    }

    private func indexSettingsMatchConfiguredSettings() -> Bool {
        guard activeIndexExclusionPatterns == AppSettings.exclusionPatterns(defaults: defaults) else {
            return false
        }

        guard !activeIndexRootPaths.isEmpty else {
            return indexStats.indexedCount == 0
        }

        return Set(activeIndexRootPaths) == Set(rootPaths(AppSettings.indexedRoots(defaults: defaults)))
    }

    private func rootPaths(_ roots: [URL]) -> [String] {
        roots.map(\.standardizedFileURL.path)
    }

    private func resetZeroRowRootRecoveryState() {
        zeroRowRootRecoveryID = UUID()
        zeroRowRootRecoveryBackoff.reset()
        pendingZeroRowRootRecoveryWorkItem?.cancel()
        pendingZeroRowRootRecoveryWorkItem = nil
        attemptedZeroRowRootRecoveryPaths.removeAll(keepingCapacity: false)
        zeroRowRootRecoveryCandidatePaths.removeAll(keepingCapacity: false)
        zeroRowRootRecoveryCandidateSnapshotRevision = nil
    }

    private func refreshZeroRowRootRecoveryCandidatesIfNeeded(stats: IndexStats) {
        guard didRequestInitialSnapshotLoad, !stats.isIndexing, !stats.isLoadingSnapshot, stats.phase != .failed else {
            return
        }
        guard zeroRowRootRecoveryCandidateSnapshotRevision != stats.snapshotRevision else {
            return
        }

        let paths = SearchWindowController.zeroRowRootRecoveryCandidatePaths(
            snapshotRoots: index.currentRootInsights(),
            configuredRootPaths: rootPaths(indexedRoots)
        )
        zeroRowRootRecoveryCandidatePaths = paths
        zeroRowRootRecoveryCandidateSnapshotRevision = stats.snapshotRevision
        attemptedZeroRowRootRecoveryPaths = attemptedZeroRowRootRecoveryPaths.intersection(Set(paths))
    }

    private func scheduleZeroRowRootRecoveryIfNeeded() {
        guard !zeroRowRootRecoveryCandidatePaths.isEmpty else { return }
        pendingZeroRowRootRecoveryWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingZeroRowRootRecoveryWorkItem = nil
            self.recoverReadableZeroRowRootsIfNeeded(stats: self.indexStats)
        }
        pendingZeroRowRootRecoveryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: workItem)
    }

    private func recoverReadableZeroRowRootsIfNeeded(stats: IndexStats) {
        guard didRequestInitialSnapshotLoad, !stats.isIndexing, !stats.isLoadingSnapshot, stats.phase != .failed else {
            return
        }
        guard !zeroRowRootRecoveryCandidatePaths.isEmpty else { return }
        guard activeFSEventReplay == nil, activeFSEventReconciliationID == nil, fseventCatchUpStartedAt == nil else {
            return
        }

        let unattemptedPaths = zeroRowRootRecoveryCandidatePaths.filter { path in
            !attemptedZeroRowRootRecoveryPaths.contains(path)
                && InsightsRootAccessStatus.status(for: path) == .readable
        }
        guard !unattemptedPaths.isEmpty else {
            return
        }

        for path in unattemptedPaths {
            attemptedZeroRowRootRecoveryPaths.insert(path)
        }
        let recoveredPathSet = Set(unattemptedPaths)
        zeroRowRootRecoveryCandidatePaths.removeAll { recoveredPathSet.contains($0) }

        DiagnosticLogger.shared.log(
            category: "index",
            event: "index.zeroRowRootRecoveryRequested",
            fields: [
                "rootCount": .publicInt(unattemptedPaths.count)
            ],
            diagnosticFields: [
                "roots": .pathArray(unattemptedPaths)
            ]
        )
        let recoveryID = zeroRowRootRecoveryID
        index.reconcileIndexedRootsInBackground(
            rootURLs: unattemptedPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        ) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self, self.zeroRowRootRecoveryID == recoveryID else { return }
                if succeeded {
                    self.zeroRowRootRecoveryBackoff.reset()
                } else {
                    self.retryZeroRowRootRecoveryLater(unattemptedPaths)
                }
            }
        }
    }

    /// Until then, the roots stay marked as attempted, so that other changes of the
    /// index do not repeat the scan sooner.
    private func retryZeroRowRootRecoveryLater(_ paths: [String]) {
        let recoveryID = zeroRowRootRecoveryID
        DispatchQueue.main.asyncAfter(deadline: .now() + zeroRowRootRecoveryBackoff.nextDelay()) { [weak self] in
            guard let self, self.zeroRowRootRecoveryID == recoveryID else { return }
            self.attemptedZeroRowRootRecoveryPaths.subtract(paths)
            self.zeroRowRootRecoveryCandidateSnapshotRevision = nil
            self.refreshZeroRowRootRecoveryCandidatesIfNeeded(stats: self.indexStats)
            self.scheduleZeroRowRootRecoveryIfNeeded()
        }
    }

    private func pathsIncludingReadableZeroRowRecoveryCandidates(_ paths: [String]) -> [String] {
        Self.pathsIncludingReadableZeroRowRecoveryCandidates(paths, candidates: zeroRowRootRecoveryCandidatePaths)
    }

    nonisolated private static func pathsIncludingReadableZeroRowRecoveryCandidates(
        _ paths: [String],
        candidates: [String]
    ) -> [String] {
        guard !candidates.isEmpty else { return paths }

        var seen = Set(paths)
        var merged = paths
        for path in candidates where !seen.contains(path) {
            guard InsightsRootAccessStatus.status(for: path) == .readable else { continue }
            seen.insert(path)
            merged.append(path)
        }
        return merged
    }

    private func refreshRootDisplayNames() {
        rootDisplayNames = Self.rootDisplayNames(for: rootPaths(indexedRoots))
    }

    private func startIndexBuild(mode: RebuildMode, baselineEventID: UInt64?) {
        let build = IndexBuild(id: UUID(), rootPaths: rootPaths(indexedRoots), baselineEventID: baselineEventID)
        activeIndexBuild = build
        index.replaceRootsAndRebuild(indexedRoots, mode: mode) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                self?.finishIndexBuild(id: build.id, succeeded: succeeded)
            }
        }
    }

    private func finishIndexBuild(id: UUID, succeeded: Bool) {
        guard let build = activeIndexBuild, build.id == id else { return }
        activeIndexBuild = nil
        guard succeeded else {
            // Without a cursor, the next catch-up reconciles everything.
            switch index.currentStats().phase {
            case .ready: retryFSEventCatchUpLater()
            // A change that is being indexed already says nothing about the build.
            default: retryIndexBuildLater(build)
            }
            return
        }
        if let baselineEventID = build.baselineEventID {
            fseventCursorStore.markBaseline(for: build.rootPaths, eventID: baselineEventID)
        }
        runFSEventsBackedReconciliation(roots: indexedRoots)
    }

    private func finishFSEventCatchUpReconcile(
        id: UUID,
        baseline: ScopedFSEventCatchUpBaseline,
        succeeded: Bool
    ) {
        guard activeFSEventCatchUpReconcileID == id, baseline.cursorEpoch == fseventCursorEpoch else { return }
        activeFSEventCatchUpReconcileID = nil
        if succeeded {
            finishScopedFSEventCatchUp(baseline)
        } else {
            retryFSEventCatchUpLater()
        }
    }

    /// Repeats a failed catch-up. Until it succeeds, the saved cursor stays where it
    /// is, so the missed changes are found again even after a restart.
    private func retryFSEventCatchUpLater() {
        ensureFSEventCatchUpCursorBarrier()
        pendingFSEventCatchUpRoots = indexedRoots
        scheduleIndexRetry { $0.runPendingFSEventCatchUpIfNeeded(stats: $0.indexStats) }
    }

    /// Repeats a build that left nothing to search, such as when no folder could be read.
    /// It stays due even if changes are indexed first, because they are only a part.
    private func retryIndexBuildLater(_ build: IndexBuild) {
        scheduleIndexRetry { controller in
            guard controller.activeIndexBuild == nil else { return }
            guard !controller.index.currentStats().isIndexing else {
                controller.retryIndexBuildLater(build)
                return
            }
            controller.startIndexBuild(mode: .fresh, baselineEventID: build.baselineEventID)
        }
    }

    private func scheduleIndexRetry(_ retry: @escaping @MainActor (SearchViewController) -> Void) {
        fseventCatchUpRetryWorkItem?.cancel()
        let delay = fseventCatchUpRetryBackoff.nextDelay()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.fseventCatchUpRetryWorkItem = nil
            retry(self)
        }
        fseventCatchUpRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        DiagnosticLogger.shared.log(
            level: .warning,
            category: "fsevents",
            event: "fsevents.reconciliationRetryScheduled",
            fields: ["delaySeconds": .publicDouble(delay)]
        )
    }

    private func finishScopedFSEventCatchUp(_ baseline: ScopedFSEventCatchUpBaseline) {
        guard !baseline.deferredUpdatePaths.isEmpty else {
            commitFSEventCatchUpBaseline(
                rootPaths: baseline.rootPaths,
                eventID: baseline.eventID,
                cursorEpoch: baseline.cursorEpoch
            )
            return
        }

        scheduleFSEventCatchUpFinalUpdate(paths: baseline.deferredUpdatePaths, baseline: baseline)
    }

    private func scheduleFSEventCatchUpFinalUpdate(
        paths: [String],
        baseline: ScopedFSEventCatchUpBaseline
    ) {
        let finalUpdateID = UUID()
        activeFSEventCatchUpFinalUpdateID = finalUpdateID
        index.update(paths: paths, priority: .background) {
            [rootPaths = baseline.rootPaths, eventID = baseline.eventID, cursorEpoch = baseline.cursorEpoch, weak self] in
            Task { @MainActor [weak self] in
                self?.commitFSEventCatchUpBaseline(
                    rootPaths: rootPaths,
                    eventID: eventID,
                    cursorEpoch: cursorEpoch,
                    finalUpdateID: finalUpdateID
                )
            }
        }
    }

    private func ensureFSEventCatchUpCursorBarrier() {
        fseventCursorCommitGate.suspend()
        guard activeFSEventCatchUpCursorBarrierID == nil else { return }
        activeFSEventCatchUpCursorBarrierID = fseventCursorCommitQueue.enqueueBarrier()
    }

    private func commitFSEventCatchUpBaseline(
        rootPaths: [String],
        eventID: UInt64,
        cursorEpoch: UInt64,
        finalUpdateID: UUID? = nil
    ) {
        guard cursorEpoch == fseventCursorEpoch else { return }
        if let finalUpdateID {
            guard activeFSEventCatchUpFinalUpdateID == finalUpdateID else { return }
            activeFSEventCatchUpFinalUpdateID = nil
        }
        fseventCatchUpRetryBackoff.reset()
        fseventCursorStore.markBaseline(for: rootPaths, eventID: eventID)
        if let barrierID = activeFSEventCatchUpCursorBarrierID {
            activeFSEventCatchUpCursorBarrierID = nil
            commitReadyFSEventCursorBatches([barrierID])
        }
        startWatchingIfNeeded()
        scheduleZeroRowRootRecoveryIfNeeded()
        runPendingFSEventCatchUpIfNeeded(stats: indexStats)
        resumeFSEventCursorCommitsIfCatchUpFinished()
    }

    private func resumeFSEventCursorCommitsIfCatchUpFinished() {
        guard
            fseventCursorCommitGate.isSuspended,
            activeIndexBuild == nil,
            !isFSEventCatchUpRunning,
            activeFSEventCatchUpCursorBarrierID == nil,
            pendingFSEventCatchUpRoots == nil
        else {
            return
        }

        fseventCursorStore.updateDeferred(fseventCursorCommitGate.resume())
    }

    private var isFSEventCatchUpRunning: Bool {
        activeFSEventReplay != nil
            || activeFSEventReconciliationID != nil
            || activeFSEventCatchUpReconcileID != nil
            || activeFSEventCatchUpFinalUpdateID != nil
    }

    private func runPendingFSEventCatchUpIfNeeded(stats: IndexStats) {
        guard
            !stats.isIndexing,
            !stats.isLoadingSnapshot,
            activeIndexBuild == nil,
            fseventCatchUpRetryWorkItem == nil,
            !isFSEventCatchUpRunning,
            let roots = pendingFSEventCatchUpRoots
        else {
            return
        }

        pendingFSEventCatchUpRoots = nil
        runFSEventsBackedReconciliation(roots: roots)
    }

    private func startWatchingIfNeeded(rootsMayHaveMoved: Bool = false) {
        guard AppSettings.indexingSetupCompleted(defaults: defaults), !indexedRoots.isEmpty else {
            rawFSEventFilterDebounce?.cancel()
            rawFSEventFilterDebounce = nil
            pendingRawFSEventsByPath.removeAll(keepingCapacity: false)
            pendingRawFSEventCount = 0
            pendingFSEventCursorBatchIDs.removeAll(keepingCapacity: false)
            fseventCursorCommitQueue.removeAll()
            fseventCursorEpoch &+= 1
            cancelFSEventCatchUp()
            activeIndexBuild = nil
            watcher.stop()
            return
        }

        // Historical replay is handled separately by the reconciliation coordinator.
        // The live stream must not replay the same persisted cursor on the main actor.
        watcher.start(
            roots: indexedRoots,
            configuration: energyMode.watcherConfiguration,
            rootsMayHaveMoved: rootsMayHaveMoved
        ) { @MainActor @Sendable [weak self] events in
            self?.coalesceFSEvents(events)
        }
    }

    private func startApplicationWatchingIfNeeded() {
        let roots = AppSettings.appSearchRoots(defaults: defaults)
        guard !roots.isEmpty else {
            applicationWatcher.stop()
            return
        }

        let configuration = FileSystemWatcher.StreamConfiguration(
            latency: energyMode == .interactive ? 1 : 5,
            usesNoDefer: false
        )
        applicationWatcher.start(roots: roots, configuration: configuration) { @MainActor @Sendable [weak self] events in
            self?.applicationSearchRootsDidChange(events, roots: roots)
        }
    }

    private func applicationSearchRootsDidChange(_ events: [FileSystemEvent], roots: [URL]) {
        guard ApplicationSearchEventFilter.shouldInvalidate(events: events, roots: roots) else { return }
        applicationSearchCatalog.invalidate()
        guard ApplicationSearchQuery.parse(currentSearchText()) != nil else { return }
        scheduledSearchSignature = nil
        scheduleSearch(force: true)
    }

    /// Returns the event ID from which the new index must catch up once it is saved.
    private func prepareFSEventsForFreshIndexBuild() -> UInt64 {
        // Invalidate queued callbacks from the old stream before establishing the new baseline.
        watcher.stop()
        rawFSEventFilterDebounce?.cancel()
        rawFSEventFilterDebounce = nil
        pendingRawFSEventsByPath.removeAll(keepingCapacity: false)
        pendingRawFSEventCount = 0
        eventDebounce?.cancel()
        eventDebounce = nil
        pendingFSEventsByPath.removeAll(keepingCapacity: false)
        pendingFSEventCursorBatchIDs.removeAll(keepingCapacity: false)
        fseventCursorCommitQueue.removeAll()
        fseventCursorEpoch &+= 1
        cancelFSEventCatchUp()
        fseventCatchUpRetryBackoff.reset()
        activeIndexBuild = nil
        let baselineEventID = UInt64(FSEventsGetCurrentEventId())
        fseventCursorStore.beginIndexBuild(for: rootPaths(indexedRoots), eventID: baselineEventID)
        ensureFSEventCatchUpCursorBarrier()
        startWatchingIfNeeded()
        return baselineEventID
    }

    private func runFSEventsBackedReconciliation(roots: [URL]) {
        let roots = roots.map(\.standardizedFileURL)
        guard
            !roots.isEmpty,
            AppSettings.indexingSetupCompleted(defaults: defaults),
            Set(rootPaths(roots)) == Set(rootPaths(indexedRoots)),
            indexedExclusionPatterns == AppSettings.exclusionPatterns(defaults: defaults)
        else {
            return
        }

        ensureFSEventCatchUpCursorBarrier()
        startWatchingIfNeeded()
        guard
            !indexStats.isIndexing,
            !indexStats.isLoadingSnapshot,
            activeIndexBuild == nil,
            !isFSEventCatchUpRunning
        else {
            pendingFSEventCatchUpRoots = roots
            DiagnosticLogger.shared.log(
                category: "fsevents",
                event: "fsevents.reconciliationDeferred",
                fields: [
                    "rootCount": .publicInt(roots.count),
                    "indexing": .publicBool(indexStats.isIndexing),
                    "replayActive": .publicBool(isFSEventCatchUpRunning)
                ],
                diagnosticFields: [
                    "roots": .pathArray(rootPaths(roots))
                ]
            )
            return
        }

        pendingFSEventCatchUpRoots = nil
        fseventCatchUpRetryWorkItem?.cancel()
        fseventCatchUpRetryWorkItem = nil
        let reconciliationID = UUID()
        let cursorEpoch = fseventCursorEpoch
        activeFSEventReconciliationID = reconciliationID
        fseventCatchUpStartedAt = Date()
        DiagnosticLogger.shared.log(
            category: "fsevents",
            event: "fsevents.reconciliationStarted",
            fields: [
                "rootCount": .publicInt(roots.count)
            ],
            diagnosticFields: [
                "roots": .pathArray(rootPaths(roots))
            ]
        )
        updateStatus()

        let exclusionRules = FileExclusionRules(patterns: indexedExclusionPatterns)
        activeFSEventReplay = fseventReconciler.reconcile(roots: roots, exclusions: exclusionRules) { @MainActor @Sendable [weak self] action in
            guard
                let self,
                self.activeFSEventReconciliationID == reconciliationID,
                self.fseventCursorEpoch == cursorEpoch
            else {
                return
            }
            self.activeFSEventReplay = nil
            self.activeFSEventReconciliationID = nil
            self.fseventCatchUpStartedAt = nil

            switch action {
            case let .reconcile(paths, baselineEventID):
                let rootPaths = self.rootPaths(roots)
                let candidatePaths = self.zeroRowRootRecoveryCandidatePaths
                // The catch-up keeps running while its paths are routed.
                self.activeFSEventReconciliationID = reconciliationID
                self.fseventFilterQueue.async { [weak self] in
                    let mergedPaths = Self.pathsIncludingReadableZeroRowRecoveryCandidates(
                        paths,
                        candidates: candidatePaths
                    )
                    let routedScopes = FSEventReconciliationScopeRouter.route(paths: mergedPaths)
                    DispatchQueue.main.async { [weak self] in
                        guard
                            let self,
                            self.activeFSEventReconciliationID == reconciliationID,
                            self.fseventCursorEpoch == cursorEpoch
                        else {
                            return
                        }
                        self.activeFSEventReconciliationID = nil
                        DiagnosticLogger.shared.log(
                            category: "fsevents",
                            event: "fsevents.reconciliationReconcile",
                            fields: [
                                "pathCount": .publicInt(mergedPaths.count),
                                "directoryScopeCount": .publicInt(routedScopes.directoryPaths.count),
                                "updatePathCount": .publicInt(routedScopes.updatePaths.count)
                            ],
                            diagnosticFields: [
                                "paths": .pathArray(mergedPaths),
                                "directoryScopes": .pathArray(routedScopes.directoryPaths),
                                "updatePaths": .pathArray(routedScopes.updatePaths)
                            ]
                        )
                        if routedScopes.directoryPaths.isEmpty {
                            if routedScopes.updatePaths.isEmpty {
                                self.commitFSEventCatchUpBaseline(
                                    rootPaths: rootPaths,
                                    eventID: baselineEventID,
                                    cursorEpoch: cursorEpoch
                                )
                            } else {
                                self.scheduleFSEventCatchUpFinalUpdate(
                                    paths: routedScopes.updatePaths,
                                    baseline: ScopedFSEventCatchUpBaseline(
                                        rootPaths: rootPaths,
                                        eventID: baselineEventID,
                                        deferredUpdatePaths: routedScopes.updatePaths,
                                        cursorEpoch: cursorEpoch
                                    )
                                )
                            }
                            self.updateStatus()
                        } else {
                            self.startFSEventCatchUpReconcile(
                                rootURLs: routedScopes.directoryPaths.map { URL(fileURLWithPath: $0, isDirectory: true) },
                                baseline: ScopedFSEventCatchUpBaseline(
                                    rootPaths: rootPaths,
                                    eventID: baselineEventID,
                                    deferredUpdatePaths: routedScopes.updatePaths,
                                    cursorEpoch: cursorEpoch
                                )
                            )
                        }
                    }
                }
            case let .upToDate(baselineEventID):
                DiagnosticLogger.shared.log(
                    category: "fsevents",
                    event: "fsevents.reconciliationUpToDate",
                    fields: [
                        "baselineEventID": .publicUInt64(baselineEventID)
                    ]
                )
                self.commitFSEventCatchUpBaseline(
                    rootPaths: self.rootPaths(roots),
                    eventID: baselineEventID,
                    cursorEpoch: cursorEpoch
                )
                self.updateStatus()
            case let .fullReconcile(paths, baselineEventID):
                DiagnosticLogger.shared.log(
                    level: .warning,
                    category: "fsevents",
                    event: "fsevents.reconciliationFullReconcile",
                    fields: [
                        "pathCount": .publicInt(paths?.count ?? 0),
                        "baselineEventID": .publicUInt64(baselineEventID),
                        "paths": .pathArray(paths ?? [])
                    ]
                )
                self.index.recordRecursiveRescan()
                let rootURLs = paths.map(self.pathsIncludingReadableZeroRowRecoveryCandidates)?
                    .map { URL(fileURLWithPath: $0, isDirectory: true) }
                self.startFSEventCatchUpReconcile(
                    rootURLs: rootURLs,
                    baseline: ScopedFSEventCatchUpBaseline(
                        rootPaths: self.rootPaths(roots),
                        eventID: baselineEventID,
                        deferredUpdatePaths: [],
                        cursorEpoch: cursorEpoch
                    )
                )
            }
        }
    }

    private func startFSEventCatchUpReconcile(rootURLs: [URL]?, baseline: ScopedFSEventCatchUpBaseline) {
        let reconcileID = UUID()
        activeFSEventCatchUpReconcileID = reconcileID
        let result = index.reconcileIndexedRootsInBackground(
            rootURLs: rootURLs,
            activityPresentation: .backgroundCatchUp
        ) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                self?.finishFSEventCatchUpReconcile(id: reconcileID, baseline: baseline, succeeded: succeeded)
            }
        }
        switch result {
        case .started, .queued:
            break
        case .coveredByActive:
            // The active scan may have passed the changed folders already.
            activeFSEventCatchUpReconcileID = nil
            pendingFSEventCatchUpRoots = indexedRoots
            DiagnosticLogger.shared.log(
                category: "fsevents",
                event: "fsevents.reconciliationSuppressedDuplicate",
                fields: [
                    "rootCount": .publicInt(baseline.rootPaths.count),
                    "baselineEventID": .publicUInt64(baseline.eventID)
                ],
                diagnosticFields: [
                    "roots": .pathArray(baseline.rootPaths)
                ]
            )
        case .ignored:
            activeFSEventCatchUpReconcileID = nil
            DiagnosticLogger.shared.log(
                level: .warning,
                category: "fsevents",
                event: "fsevents.reconciliationScopeIgnored",
                fields: [
                    "rootCount": .publicInt(baseline.rootPaths.count),
                    "baselineEventID": .publicUInt64(baseline.eventID)
                ]
            )
            retryFSEventCatchUpLater()
        }
    }

    private func cancelFSEventCatchUp() {
        activeFSEventReplay?.cancel()
        activeFSEventReplay = nil
        activeFSEventReconciliationID = nil
        fseventCatchUpStartedAt = nil
        pendingFSEventCatchUpRoots = nil
        fseventCatchUpRetryWorkItem?.cancel()
        fseventCatchUpRetryWorkItem = nil
        activeFSEventCatchUpReconcileID = nil
        activeFSEventCatchUpFinalUpdateID = nil
        fseventCursorCommitGate.reset()
        if activeFSEventCatchUpCursorBarrierID != nil {
            activeFSEventCatchUpCursorBarrierID = nil
            fseventCursorCommitQueue.removeAll()
            pendingFSEventCursorBatchIDs.removeAll(keepingCapacity: false)
        }
    }

    private func coalesceFSEvents(_ events: [FileSystemEvent]) {
        if events.contains(where: \.eventIDsWrapped) {
            let roots = rootPaths(indexedRoots)
            // Changes that a catch-up had yet to apply can no longer be replayed.
            let needsFullCatchUp = fseventCursorCommitGate.isSuspended
            activeIndexBuild?.baselineEventID = nil
            fseventCursorStore.invalidate(roots: roots)
            fseventCursorCommitQueue.removeAll()
            pendingFSEventCursorBatchIDs.removeAll(keepingCapacity: false)
            fseventCursorEpoch &+= 1
            cancelFSEventCatchUp()
            DiagnosticLogger.shared.log(
                level: .warning,
                category: "fsevents",
                event: "fsevents.cursorEpochReset",
                fields: ["rootCount": .publicInt(roots.count)]
            )
            if needsFullCatchUp {
                ensureFSEventCatchUpCursorBarrier()
                pendingFSEventCatchUpRoots = indexedRoots
                runPendingFSEventCatchUpIfNeeded(stats: indexStats)
            }
        }

        if events.contains(where: \.mayIntroduceRoot) {
            index.resolveRootsAgain()
            startWatchingIfNeeded(rootsMayHaveMoved: true)
        }

        pendingRawFSEventCount += events.count
        for event in events {
            if let existing = pendingRawFSEventsByPath[event.path] {
                pendingRawFSEventsByPath[event.path] = existing.merging(event)
            } else {
                pendingRawFSEventsByPath[event.path] = event
            }
        }
        scheduleRawFSEventFiltering()
    }

    private func scheduleRawFSEventFiltering() {
        guard rawFSEventFilterDebounce == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.filterPendingRawFSEvents()
        }
        rawFSEventFilterDebounce = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + currentEventDebounceDelay, execute: workItem)
    }

    private func filterPendingRawFSEvents() {
        rawFSEventFilterDebounce = nil
        let events = Array(pendingRawFSEventsByPath.values)
        let originalEventCount = pendingRawFSEventCount
        pendingRawFSEventsByPath.removeAll(keepingCapacity: true)
        pendingRawFSEventCount = 0
        guard !events.isEmpty else { return }

        let rootPaths = rootPaths(indexedRoots)
        let exclusionPatterns = indexedExclusionPatterns
        let cursorEpoch = fseventCursorEpoch
        let wrappedBaselineEventID = events.contains(where: \.eventIDsWrapped)
            ? UInt64(FSEventsGetCurrentEventId())
            : nil
        fseventFilterQueue.async {
            [events, rootPaths, exclusionPatterns, wrappedBaselineEventID, cursorEpoch] in
            let filteredEvents = FSEventIndexFilter.indexableEvents(
                events,
                context: FSEventIndexFilter.Context(
                    rootPaths: rootPaths,
                    exclusionPatterns: exclusionPatterns,
                    eventsArePreCoalesced: true
                )
            )
            let cursorAdvances = FSEventCursorAdvances.latestByRoot(
                events: events,
                rootPaths: rootPaths,
                wrappedBaselineEventID: wrappedBaselineEventID
            )
            DispatchQueue.main.async { [weak self] in
                self?.applyFilteredFSEvents(
                    originalEventCount: originalEventCount,
                    filteredEvents: filteredEvents,
                    cursorAdvances: cursorAdvances,
                    cursorEpoch: cursorEpoch
                )
            }
        }
    }

    private func applyFilteredFSEvents(
        originalEventCount: Int,
        filteredEvents: [FileSystemEvent],
        cursorAdvances: [String: UInt64],
        cursorEpoch: UInt64
    ) {
        guard cursorEpoch == fseventCursorEpoch else { return }
        let cursorBatchID = fseventCursorCommitQueue.enqueue(cursorAdvances)
        guard !filteredEvents.isEmpty else {
            if let cursorBatchID {
                commitReadyFSEventCursorBatches([cursorBatchID])
            }
            logDroppedOnlyFSEventBatch(eventCount: originalEventCount)
            return
        }

        if let cursorBatchID {
            pendingFSEventCursorBatchIDs.append(cursorBatchID)
        }

        flushSuppressedDroppedOnlyFSEventLogs()
        let recursiveEventCount = filteredEvents.filter {
            $0.requiresRecursiveRescan || $0.mayIntroduceDirectorySubtree
        }.count
        for event in filteredEvents {
            if let existing = pendingFSEventsByPath[event.path] {
                pendingFSEventsByPath[event.path] = existing.merging(event)
            } else {
                pendingFSEventsByPath[event.path] = event
            }
        }
        DiagnosticLogger.shared.log(
            category: "fsevents",
            event: "fsevents.eventsReceived",
            fields: [
                "eventCount": .publicInt(originalEventCount),
                "filteredEventCount": .publicInt(filteredEvents.count),
                "droppedExcludedEventCount": .publicInt(originalEventCount - filteredEvents.count),
                "recursiveEventCount": .publicInt(recursiveEventCount)
            ],
            diagnosticFields: [
                "paths": .pathArray(filteredEvents.map(\.path))
            ]
        )
        scheduleCoalescedFSEventFlush()
    }

    private func logDroppedOnlyFSEventBatch(eventCount: Int) {
        let now = Date()
        let logInterval: TimeInterval = 5
        if let lastDroppedOnlyFSEventLogDate,
           now.timeIntervalSince(lastDroppedOnlyFSEventLogDate) < logInterval {
            suppressedDroppedOnlyFSEventCount += eventCount
            suppressedDroppedOnlyFSEventBatchCount += 1
            return
        }

        let totalEventCount = eventCount + suppressedDroppedOnlyFSEventCount
        let batchCount = 1 + suppressedDroppedOnlyFSEventBatchCount
        suppressedDroppedOnlyFSEventCount = 0
        suppressedDroppedOnlyFSEventBatchCount = 0
        lastDroppedOnlyFSEventLogDate = now

        DiagnosticLogger.shared.log(
            category: "fsevents",
            event: "fsevents.eventsReceived",
            fields: [
                "eventCount": .publicInt(totalEventCount),
                "filteredEventCount": .publicInt(0),
                "droppedExcludedEventCount": .publicInt(totalEventCount),
                "recursiveEventCount": .publicInt(0),
                "batchCount": .publicInt(batchCount)
            ]
        )
    }

    private func flushSuppressedDroppedOnlyFSEventLogs() {
        guard suppressedDroppedOnlyFSEventCount > 0 else { return }
        let totalEventCount = suppressedDroppedOnlyFSEventCount
        let batchCount = suppressedDroppedOnlyFSEventBatchCount
        suppressedDroppedOnlyFSEventCount = 0
        suppressedDroppedOnlyFSEventBatchCount = 0
        lastDroppedOnlyFSEventLogDate = Date()

        DiagnosticLogger.shared.log(
            category: "fsevents",
            event: "fsevents.eventsReceived",
            fields: [
                "eventCount": .publicInt(totalEventCount),
                "filteredEventCount": .publicInt(0),
                "droppedExcludedEventCount": .publicInt(totalEventCount),
                "recursiveEventCount": .publicInt(0),
                "batchCount": .publicInt(batchCount)
            ]
        )
    }

    private func scheduleCoalescedFSEventFlush() {
        guard eventDebounce == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.flushCoalescedFSEvents()
        }
        eventDebounce = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + currentEventDebounceDelay, execute: workItem)
    }

    private func reschedulePendingFSEventFlushIfNeeded() {
        if rawFSEventFilterDebounce != nil, !pendingRawFSEventsByPath.isEmpty {
            rawFSEventFilterDebounce?.cancel()
            rawFSEventFilterDebounce = nil
            scheduleRawFSEventFiltering()
        }
        guard eventDebounce != nil, !pendingFSEventsByPath.isEmpty else { return }
        eventDebounce?.cancel()
        eventDebounce = nil
        scheduleCoalescedFSEventFlush()
    }

    private func flushCoalescedFSEvents() {
        eventDebounce = nil
        guard !indexStats.isLoadingSnapshot, !indexedRoots.isEmpty else {
            scheduleCoalescedFSEventFlush()
            return
        }
        let events = Array(pendingFSEventsByPath.values)
        pendingFSEventsByPath.removeAll(keepingCapacity: false)
        let cursorBatchIDs = pendingFSEventCursorBatchIDs
        pendingFSEventCursorBatchIDs.removeAll(keepingCapacity: false)
        guard !events.isEmpty else { return }

        let indexedRootPaths = rootPaths(indexedRoots)
        let priority: IndexWorkPriority = energyMode == .background ? .background : .interactive
        let index = self.index
        playMascotTransient(.fileChanged)
        fseventFilterQueue.async { [weak self] in
            let routedScopes = FSEventLiveRefreshScopeRouter.route(
                events: events,
                rootPaths: indexedRootPaths
            )
            if !routedScopes.recursivePaths.isEmpty {
                index.recordRecursiveRescan()
            }
            guard !routedScopes.isEmpty else {
                DispatchQueue.main.async { [weak self] in
                    self?.commitReadyFSEventCursorBatches(cursorBatchIDs)
                }
                return
            }

            index.update(
                exactPaths: routedScopes.exactPaths,
                recursivePaths: routedScopes.recursivePaths,
                priority: priority
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.commitReadyFSEventCursorBatches(cursorBatchIDs)
                }
            }
        }
    }

    private func commitReadyFSEventCursorBatches(_ batchIDs: [UInt64]) {
        let advances = fseventCursorCommitQueue.markReady(batchIDs)
        guard !advances.isEmpty else { return }
        fseventCursorStore.updateDeferred(fseventCursorCommitGate.accept(advances))
    }

    private func startMemoryStatusPolling() {
        guard memoryStatusTask == nil else { return }

        refreshMemoryStatus()
        memoryStatusTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.energyMode.memoryStatusPollInterval else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.refreshMemoryStatusAndUpdateFooter()
            }
        }
    }

    private func restartMemoryStatusPolling() {
        memoryStatusTask?.cancel()
        memoryStatusTask = nil
        startMemoryStatusPolling()
    }

    private func startProcessResourcePolling() {
        guard processResourceTask == nil else { return }

        if processResourceBaseline == nil {
            resetProcessResourceBaseline()
        }
        processResourceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.energyMode.processResourcePollInterval else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.recordProcessResourceSample(mode: self.energyMode)
            }
        }
    }

    private func restartProcessResourcePolling() {
        processResourceTask?.cancel()
        processResourceTask = nil
        startProcessResourcePolling()
    }

    private func resetProcessResourceBaseline() {
        processResourceBaseline = ProcessResourceSampler.currentUsage()
    }

    private func recordProcessResourceSample(mode: EnergyMode) {
        guard let current = ProcessResourceSampler.currentUsage() else {
            processResourceBaseline = nil
            return
        }
        defer {
            processResourceBaseline = current
        }

        guard
            let previous = processResourceBaseline,
            let delta = ProcessResourceSampler.delta(from: previous, to: current)
        else {
            return
        }

        index.recordEnergySample(
            completedAt: delta.completedAt,
            duration: delta.duration,
            cpuTime: delta.cpuTime,
            wakeups: delta.wakeups,
            mode: mode.usageMode
        )
    }

    private func refreshMemoryStatusAndUpdateFooter() {
        refreshMemoryStatus()
        updateStatus()
    }

    private func refreshMemoryStatus() {
        let usage = ProcessMemorySampler.currentUsage()
        memoryStatusText = ProcessMemoryFormatter.label(for: usage)
        if let usage {
            index.recordMemorySample(bytes: usage.displayBytes)
        }
    }

    private func startSearchStatusTimerIfNeeded() {
        guard searchStatusTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, SearchRunReconciliation.searchTimingIsActive(
                    hasActiveSearch: self.activeSearchToken != nil,
                    isRefiningSearchResults: self.isRefiningSearchResults
                ) else { return }
                self.updateActiveSearchElapsed()
                self.updateStatus()
            }
        }
        searchStatusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopSearchStatusTimer() {
        searchStatusTimer?.invalidate()
        searchStatusTimer = nil
    }

    private func updateActiveSearchElapsed(now: Date = Date()) {
        guard
            SearchRunReconciliation.searchTimingIsActive(
                hasActiveSearch: activeSearchToken != nil,
                isRefiningSearchResults: isRefiningSearchResults
            ),
            let activeSearchStartedAt
        else {
            return
        }
        queryElapsed = max(now.timeIntervalSince(activeSearchStartedAt), 0)
    }

    private func updateStatus(refreshesMemory: Bool = false) {
        if refreshesMemory {
            refreshMemoryStatus()
        }
        updateActiveSearchElapsed()

        if isSearchHistoryModeActive {
            let count = searchHistoryMatches.count
            let shownText = "\(count.formatted()) history \(count == 1 ? "match" : "matches")"
            applyFooterStatus(
                shownText: shownText,
                detailedCenterText: "Return restores • Delete removes • Command-C copies • Esc cancels",
                detailedRightText: memoryStatusText,
                detailedOperationText: "Search history"
            )
            return
        }

        let appSearchActive = ApplicationSearchQuery.parse(currentSearchText()) != nil
        let shownText = SearchWindowPresentation.shownResultsText(
            resultCount: results.count,
            totalMatches: totalMatches,
            completeness: displayedSearchCompleteness
        )
        guard AppSettings.indexingSetupCompleted(defaults: defaults) || appSearchActive else {
            let footerText = SearchWindowPresentation.detailedFooterText(
                shownText: shownText,
                operationText: "Setup needed",
                detailText: "Choose what AllTheThings can search",
                appSearchScopeText: nil,
                memoryStatusText: memoryStatusText,
                searchElapsedText: nil
            )
            applyFooterStatus(
                shownText: shownText,
                detailedCenterText: footerText.centerText,
                detailedRightText: footerText.rightText,
                detailedOperationText: footerText.operationText
            )
            return
        }

        let appSearchScopeText = appSearchActive
            ? "\(AppSettings.appSearchRoots(defaults: defaults).count.formatted()) app folders"
            : nil
        let searchElapsedStatusText: String?
        if shouldShowSearchElapsedText() {
            searchElapsedStatusText = searchElapsedText()
        } else {
            searchElapsedStatusText = nil
        }

        let footerStatus: SearchWindowPresentation.IndexStatusFooterText
        if activeSearchToken != nil {
            footerStatus = SearchWindowPresentation.IndexStatusFooterText(operationText: "Searching", detailText: "")
        } else if appSearchActive {
            footerStatus = SearchWindowPresentation.IndexStatusFooterText(operationText: "Application search", detailText: "")
        } else {
            footerStatus = indexStatusFooterText()
        }
        let footerText = SearchWindowPresentation.detailedFooterText(
            shownText: shownText,
            operationText: footerStatus.operationText,
            detailText: footerStatus.detailText,
            appSearchScopeText: appSearchScopeText,
            memoryStatusText: memoryStatusText,
            searchElapsedText: searchElapsedStatusText
        )

        applyFooterStatus(
            shownText: shownText,
            detailedCenterText: footerText.centerText,
            detailedRightText: footerText.rightText,
            detailedOperationText: footerText.operationText
        )
    }

    private func applyFooterStatus(
        shownText: String,
        detailedCenterText: String,
        detailedRightText: String,
        detailedOperationText: String
    ) {
        switch statusFooterMode {
        case .simple:
            statusLabel.stringValue = ""
            statusLabel.isHidden = true
            operationStatusLabel.stringValue = ""
            operationStatusLabel.isHidden = true
            countLabel.stringValue = shownText
            versionLabel.stringValue = ""
            versionLabel.isHidden = true
        case .detailed:
            statusLabel.isHidden = false
            statusLabel.stringValue = detailedOperationText
            countLabel.stringValue = detailedCenterText
            operationStatusLabel.isHidden = false
            operationStatusLabel.stringValue = detailedRightText
            versionLabel.isHidden = false
            versionLabel.stringValue = Self.footerVersionText()
        }
    }

    private static func footerVersionText() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return AppRuntimeStatusFormatter.footerVersion(version: version, build: build)
    }

    private func searchElapsedText() -> String {
        SearchWindowPresentation.searchElapsedText(
            queryElapsed: queryElapsed,
            initialQueryElapsed: initialQueryElapsed,
            isRefiningSearchResults: isRefiningSearchResults,
            hasFinalSearchTiming: hasFinalSearchTiming
        )
    }

    private func shouldShowSearchElapsedText() -> Bool {
        SearchWindowPresentation.shouldShowSearchElapsedText(
            displayedSearchSignatureIsSet: displayedSearchSignature != nil || activeSearchToken != nil,
            queryElapsed: queryElapsed,
            initialQueryElapsed: initialQueryElapsed,
            isRefiningSearchResults: isRefiningSearchResults,
            hasFinalSearchTiming: hasFinalSearchTiming
        )
    }

    private func indexStatusFooterText() -> SearchWindowPresentation.IndexStatusFooterText {
        SearchWindowPresentation.indexStatusFooterText(
            indexedRootsIsEmpty: indexedRoots.isEmpty,
            fseventCatchUpStartedAt: fseventCatchUpStartedAt,
            stats: indexStats
        )
    }

    private func updateActionButtons() {
        titlebarToolbar?.validateVisibleItems()
    }

    private func setContextMenuTargetRow(_ row: Int?) {
        if row != nil, !isReplacingResults { pendingOpenSignature = nil }
        contextMenuTargetRecordID = row.flatMap { row in
            guard row >= 0, row < results.count else { return nil }
            return results[row].record.id
        }
        if tableView.contextMenuTargetRow != row {
            tableView.contextMenuTargetRow = row
        }
    }

    private var searchFieldHasMarkedText: Bool {
        (searchField.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    private func replaceResultsPreservingIdentity(_ newResults: [SearchResult]) {
        let oldResultIDs = results.map(\.record.id)
        var selectedRecordIDs = Set<UInt64>()
        for row in tableView.selectedRowIndexes where row >= 0 && row < oldResultIDs.count {
            selectedRecordIDs.insert(oldResultIDs[row])
        }
        let selectedRow = tableView.selectedRow
        let primaryRecordID: UInt64? = selectedRow >= 0 && selectedRow < oldResultIDs.count
            ? oldResultIDs[selectedRow]
            : nil
        let visibleRows = tableView.rows(in: tableView.visibleRect)
        let primaryRowWasVisible = primaryRecordID != nil
            && visibleRows.location != NSNotFound
            && selectedRow >= visibleRows.location
            && selectedRow < visibleRows.location + visibleRows.length

        isReplacingResults = true
        defer { isReplacingResults = false }
        results = newResults
        tableView.reloadData()

        let newResultIDs = newResults.map(\.record.id)
        let selectedRows = ResultIdentityRemapping.rowIndexes(
            recordIDs: selectedRecordIDs,
            resultRecordIDs: newResultIDs
        )
        tableView.selectRowIndexes(selectedRows, byExtendingSelection: false)
        if primaryRowWasVisible,
           let primaryRow = ResultIdentityRemapping.row(
               recordID: primaryRecordID,
               resultRecordIDs: newResultIDs
           ) {
            tableView.scrollRowToVisible(primaryRow)
        }

        let contextRow = ResultIdentityRemapping.row(
            recordID: contextMenuTargetRecordID,
            resultRecordIDs: newResultIDs
        )
        if tableView.contextMenuTargetRow != contextRow {
            tableView.contextMenuTargetRow = contextRow
        }
    }

    private func moveResultSelection(delta: Int) {
        pendingOpenSignature = nil
        guard !results.isEmpty else { return }

        let row: Int
        if tableView.selectedRow >= 0 {
            row = min(max(tableView.selectedRow + delta, 0), results.count - 1)
        } else if delta < 0 {
            row = results.count - 1
        } else {
            row = 0
        }

        selectResultRow(row)
    }

    private func openSelectedOrFirstResult() {
        let signature = currentSearchSignature()
        // A selected row was chosen by the user, so it need not wait for the final order.
        guard displayedSearchSignature == signature,
              displayedResultsAreFinal || tableView.selectedRow >= 0 else {
            pendingOpenSignature = signature
            return
        }
        pendingOpenSignature = nil
        guard !results.isEmpty else {
            recordCurrentSearchInHistory()
            return
        }

        if tableView.selectedRow < 0 {
            selectResultRow(0)
        }
        // Not the row of a context menu, which Return does not act on.
        open(selectedRecords())
    }

    private func currentSearchSignature() -> SearchSignature {
        SearchSignature(query: currentSearchText(), sort: sortSpec, includeHidden: showsHiddenFiles)
    }

    private func openPendingResult(for signature: SearchSignature) {
        guard pendingOpenSignature == signature else { return }
        pendingOpenSignature = nil
        guard signature == currentSearchSignature() else { return }
        openSelectedOrFirstResult()
    }

    private func selectResultRow(_ row: Int) {
        guard row >= 0, row < results.count else { return }

        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        updateActionButtons()
    }

    private func selectedRecord() -> FileRecord? {
        selectedRecords().first
    }

    private func selectedRecords() -> [FileRecord] {
        guard !isSearchHistoryModeActive else { return [] }
        return tableView.selectedRowIndexes.compactMap { row in
            guard row >= 0, row < results.count else { return nil }
            return results[row].record
        }
    }

    private func fileActionRecord() -> FileRecord? {
        fileActionRecords().first
    }

    /// The rows a new file action applies to. It takes the place of a pending Return.
    private func beginFileAction() -> [FileRecord] {
        pendingOpenSignature = nil
        return fileActionRecords()
    }

    private func fileActionRecords() -> [FileRecord] {
        fileActionRowIndexes().compactMap { row in
            guard row >= 0, row < results.count else { return nil }
            return results[row].record
        }
    }

    private func fileActionRow() -> Int? {
        fileActionRowIndexes().first
    }

    private func fileActionRowIndexes() -> IndexSet {
        guard !isSearchHistoryModeActive else { return [] }
        let resultRecordIDs = results.map(\.record.id)
        let contextMenuTargetRow = ResultIdentityRemapping.row(
            recordID: contextMenuTargetRecordID,
            resultRecordIDs: resultRecordIDs
        )
        return FileActionTargeting.rowIndexes(
            contextMenuTargetRow: contextMenuTargetRow,
            contextMenuTargetIsGone: contextMenuTargetRecordID != nil && contextMenuTargetRow == nil,
            selectedRowIndexes: tableView.selectedRowIndexes,
            rowCount: results.count
        )
    }

    private func highlightedPath(_ directoryPath: String, explanation: MatchExplanation?) -> NSAttributedString {
        let displayPath = AppSettings.displayPath(directoryPath)
        let attributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: cachedRegularFont
        ]
        return highlightedText(
            displayPath,
            field: .path,
            explanation: explanation,
            baseAttributes: attributes,
            originalPath: directoryPath
        )
    }

    private func highlightedText(
        _ text: String,
        field: MatchField,
        explanation: MatchExplanation?,
        baseAttributes: [NSAttributedString.Key: Any],
        originalPath: String? = nil
    ) -> NSAttributedString {
        let attributed = NSMutableAttributedString(string: text, attributes: baseAttributes)
        guard highlightsSearchText, let explanation else {
            return attributed
        }

        for span in explanation.spans where span.field == field || (field == .path && span.field == .ancestorPath) {
            guard let range = displayRange(for: span, in: text, originalPath: originalPath) else {
                continue
            }
            attributed.addAttributes(highlightAttributes(for: span.style), range: range)
        }

        return attributed
    }

    private func displayRange(for span: MatchSpan, in displayText: String, originalPath: String?) -> NSRange? {
        var location = span.location
        var length = span.length
        if
            let originalPath,
            displayText.hasPrefix("~"),
            originalPath.hasPrefix(cachedHomeDirectoryPath)
        {
            let homeUTF16Count = cachedHomeDirectoryUTF16Count
            let end = location + length
            if end <= homeUTF16Count {
                location = 0
                length = 1
            } else if location < homeUTF16Count {
                location = 0
                length = 1 + end - homeUTF16Count
            } else {
                location = 1 + (location - homeUTF16Count)
            }
        }

        guard location >= 0, length > 0, location + length <= displayText.utf16.count else {
            return nil
        }
        return NSRange(location: location, length: length)
    }

    private func resolvedAppearanceIsDark() -> Bool {
        if let cachedAppearanceIsDark {
            return cachedAppearanceIsDark
        }
        let isDark = AppTheme.isDarkAppearance(for: view)
        cachedAppearanceIsDark = isDark
        return isDark
    }

    private func highlightAttributes(for style: MatchSpanStyle) -> [NSAttributedString.Key: Any] {
        if let cached = cachedHighlightAttributes[style] {
            return cached
        }
        let color = highlightTextColor()
        let attributes: [NSAttributedString.Key: Any]
        switch style {
        case .contiguous:
            attributes = [
                .foregroundColor: color,
                .font: cachedBoldFont
            ]
        case .subsequence:
            attributes = [
                .foregroundColor: color,
                .font: cachedBoldFont,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
        case .typo:
            attributes = [
                .foregroundColor: color,
                .font: cachedBoldFont,
                .backgroundColor: color.withAlphaComponent(0.18)
            ]
        }
        cachedHighlightAttributes[style] = attributes
        return attributes
    }

    private func highlightTextColor() -> NSColor {
        resolvedAppearanceIsDark() ? .systemYellow : .systemOrange
    }

    private func matchLabel(for matchClass: MatchClass) -> String {
        switch matchClass {
        case .alias: "Alias"
        case .exact: "Exact"
        case .prefix: "Prefix"
        case .substring: "Text"
        case .near: "Near"
        case .weakPath: "Path"
        case .metadata: "Meta"
        }
    }

    private struct MatchPresentation {
        let label: String
        let title: String
        let scoreText: String
        let detail: String?
        let iconClass: MatchClass
    }

    private func matchPresentation(for explanation: MatchExplanation) -> MatchPresentation {
        let label = matchLabel(for: explanation.matchClass)
        if explanation.isAliasDerived {
            let sourceLabel = "Alias \(label.lowercased())"
            return MatchPresentation(
                label: sourceLabel,
                title: "\(sourceLabel) match",
                scoreText: "Ranks as \(label) - Score \(explanation.score.formatted())",
                detail: "Matched app metadata, not the visible bundle name.",
                iconClass: .alias
            )
        }

        return MatchPresentation(
            label: label,
            title: "\(label) match",
            scoreText: "Score \(explanation.score.formatted())",
            detail: nil,
            iconClass: explanation.matchClass
        )
    }

    private func matchIcon(for matchClass: MatchClass, accessibilityDescription: String) -> NSImage? {
        if let cached = cachedMatchIcons[matchClass] {
            return cached
        }
        let candidates: [String] = switch matchClass {
        case .alias:
            ["tag.circle.fill", "tag.circle", "tag.fill", "tag"]
        case .exact:
            ["checkmark.circle.fill", "checkmark.circle"]
        case .prefix:
            ["arrow.right.circle.fill", "arrow.right.circle"]
        case .substring:
            ["magnifyingglass.circle.fill", "magnifyingglass.circle", "magnifyingglass"]
        case .near:
            ["sparkles", "wand.and.stars", "waveform.path.ecg"]
        case .weakPath:
            ["folder.fill", "folder"]
        case .metadata:
            ["tag.fill", "tag"]
        }

        for symbolName in candidates {
            if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDescription) {
                image.isTemplate = true
                cachedMatchIcons[matchClass] = image
                return image
            }
        }
        return nil
    }

    private func matchColor(for explanation: MatchExplanation) -> NSColor {
        let baseColor = matchColor(for: explanation.quality)
        guard explanation.isAliasDerived else { return baseColor }

        let aliasColor = cachedMatchColor(for: .alias)
        return saturatedColor(
            blendedColor(baseColor, with: aliasColor, fraction: 0.42),
            multiplier: 1.12
        )
    }

    private func matchColor(for quality: MatchQuality) -> NSColor {
        cachedMatchColor(for: quality.matchClass)
    }

    private func cachedMatchColor(for matchClass: MatchClass) -> NSColor {
        if let cached = cachedMatchColors[matchClass] {
            return cached
        }
        let color = AppSettings.matchColor(
            for: matchClass,
            isDark: resolvedAppearanceIsDark(),
            defaults: defaults
        )
        cachedMatchColors[matchClass] = color
        return color
    }

    private func blendedColor(_ baseColor: NSColor, with overlayColor: NSColor, fraction: CGFloat) -> NSColor {
        let amount = max(0, min(fraction, 1))
        guard
            let base = baseColor.usingColorSpace(.sRGB),
            let overlay = overlayColor.usingColorSpace(.sRGB)
        else {
            return baseColor
        }

        return NSColor(
            srgbRed: base.redComponent * (1 - amount) + overlay.redComponent * amount,
            green: base.greenComponent * (1 - amount) + overlay.greenComponent * amount,
            blue: base.blueComponent * (1 - amount) + overlay.blueComponent * amount,
            alpha: base.alphaComponent
        )
    }

    private func saturatedColor(_ color: NSColor, multiplier: CGFloat) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color }

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        rgb.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        return NSColor(
            calibratedHue: hue,
            saturation: min(saturation * multiplier, 1),
            brightness: min(brightness * 1.03, 1),
            alpha: alpha
        )
    }

    private func sortSpec(for descriptor: NSSortDescriptor) -> SortSpec {
        guard
            let key = descriptor.key,
            let column = Column(rawValue: key)
        else {
            return sortSpec
        }

        return SortSpec(column: column.sortColumn, ascending: descriptor.ascending)
    }

    private func sortDescriptor(for spec: SortSpec) -> NSSortDescriptor {
        let column = Column.column(for: spec.column) ?? .name
        return NSSortDescriptor(key: column.rawValue, ascending: spec.ascending)
    }

    private func insertVisibleColumn(_ column: Column) {
        let identifier = NSUserInterfaceItemIdentifier(column.rawValue)
        guard tableView.tableColumn(withIdentifier: identifier) == nil else {
            return
        }

        tableView.addTableColumn(makeTableColumn(for: column))

        guard
            let fromIndex = tableView.tableColumns.firstIndex(where: { $0.identifier == identifier }),
            let toIndex = Column.allCases.filter({ visibleColumns.contains($0) }).firstIndex(of: column),
            fromIndex != toIndex
        else {
            return
        }

        tableView.moveColumn(fromIndex, toColumn: toIndex)
    }

    private func removeVisibleColumn(_ column: Column) {
        guard let tableColumn = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue)) else {
            return
        }

        tableView.removeTableColumn(tableColumn)
    }

    private func applySortFallbackIfNeeded(afterHiding column: Column) {
        guard column.sortColumn == sortSpec.column else { return }

        sortSpec = Self.defaultSortSpec
        tableView.sortDescriptors = [sortDescriptor(for: sortSpec)]
        saveSortSpec()
        scheduleSearch(force: true)
    }

    @objc private func openSettings(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.showSettings()
    }

    @objc private func openInsights(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.showInsights()
    }

    @objc private func searchFieldDidChange(_ sender: NSSearchField) {
        guard !searchFieldHasMarkedText else { return }
        let hadStatusPreview = statusPreviewSearchText != nil
        statusPreviewSearchText = nil
        // The field's action can arrive after a change that was already handled
        // (for example a recalled history entry or controlTextDidChange). Skip
        // redundant work and preserve history navigation.
        if !hadStatusPreview, lastHandledSearchText == untrimmedSearchText() {
            return
        }
        handleSearchTextChange(preservesHistoryNavigation: false)
    }

    private func handleSearchTextChange(preservesHistoryNavigation: Bool = false) {
        guard !isApplyingSearchHistory else { return }
        lastHandledSearchText = untrimmedSearchText()
        pendingOpenSignature = nil

        if !preservesHistoryNavigation {
            resetSearchHistoryNavigation()
        }

        if let historyQuery = SearchHistoryQuery.parse(untrimmedSearchText()) {
            cancelPendingSearchHistoryCommit()
            activeSearchToken?.cancel()
            activeSearchToken = nil
            pendingExactSearchRetrySignature = nil
            pendingPreviewSearchToken = nil
            activeSearchFullFinished = false
            activeSearchNeedsRetryAfterPreview = false
            isRefiningSearchResults = false
            activeSearchStartedAt = nil
            queryGeneration &+= 1
            stopSearchStatusTimer()
            showSearchHistoryResults(matching: historyQuery.searchText)
            updateSetupSuggestions()
            updateLoadingOverlay()
            updateStatus()
            updateActionButtons()
            updateMascotPersistentAnimation()
            return
        }

        if !searchHistoryContainer.isHidden, !preservesHistoryNavigation {
            searchHistoryModeDraft = nil
        }
        hideSearchHistoryResults()
        if !preservesHistoryNavigation {
            scheduleSearchHistoryCommit()
        }
        markSearchInputStarted()
        scheduleSearch()
        updateSetupSuggestions()
        updateLoadingOverlay()
        updateStatus()
        updateActionButtons()
    }

    @objc private func showSearchHistory(_ sender: Any?) {
        guard searchHistoryRetention != .disabled else {
            NSSound.beep()
            return
        }
        if isSearchHistoryModeActive {
            resetSearchHistoryNavigation()
            replaceSearchFieldText("history:", preservesHistoryNavigation: true)
            return
        }

        searchHistoryModeDraft = untrimmedSearchText()
        resetSearchHistoryNavigation()
        replaceSearchFieldText("history:", preservesHistoryNavigation: true)
    }

    private func showSearchHistoryResults(
        matching searchText: String,
        selectedQueries: Set<String> = [],
        selectedRow: Int = 0
    ) {
        searchHistoryMatches = searchHistory.matchingEntries(searchText, sort: searchHistorySort)
        scrollView.isHidden = true
        searchHistoryContainer.isHidden = false
        searchHistoryEmptyLabel.stringValue = searchHistory.entries.isEmpty
            ? "No search history yet"
            : "No matching searches"
        searchHistoryEmptyLabel.isHidden = !searchHistoryMatches.isEmpty
        searchHistoryTableView.reloadData()
        searchHistoryButton.nextKeyView = searchHistoryTableView

        if searchHistoryMatches.isEmpty {
            searchHistoryTableView.deselectAll(nil)
        } else {
            let matchingSelection = IndexSet(searchHistoryMatches.indices.filter {
                selectedQueries.contains(searchHistoryMatches[$0].query)
            })
            let row = min(max(selectedRow, 0), searchHistoryMatches.count - 1)
            let selection = matchingSelection.isEmpty ? IndexSet(integer: row) : matchingSelection
            searchHistoryTableView.selectRowIndexes(selection, byExtendingSelection: false)
            searchHistoryTableView.scrollRowToVisible(selection.first ?? row)
        }
    }

    private func updateSearchHistorySortFromTable() {
        guard
            let descriptor = searchHistoryTableView.sortDescriptors.first,
            let key = descriptor.key,
            let column = SearchHistoryColumn(rawValue: key),
            let historyQuery = SearchHistoryQuery.parse(untrimmedSearchText())
        else {
            return
        }

        let selectedQueries = Set<String>(searchHistoryTableView.selectedRowIndexes.compactMap { row -> String? in
            guard row >= 0, row < searchHistoryMatches.count else { return nil }
            return searchHistoryMatches[row].query
        })
        searchHistorySort = SearchHistorySort(column: column, ascending: descriptor.ascending)
        showSearchHistoryResults(matching: historyQuery.searchText, selectedQueries: selectedQueries)
    }

    private func hideSearchHistoryResults() {
        guard !searchHistoryContainer.isHidden else { return }
        searchHistoryContainer.isHidden = true
        scrollView.isHidden = false
        searchHistoryButton.nextKeyView = tableView
        searchHistoryMatches.removeAll(keepingCapacity: true)
        searchHistoryTableView.reloadData()
    }

    private func refreshSearchHistoryResultsIfNeeded() {
        guard let query = SearchHistoryQuery.parse(untrimmedSearchText()) else { return }
        showSearchHistoryResults(matching: query.searchText)
        updateStatus()
    }

    private func moveSearchHistorySelection(delta: Int) {
        guard !searchHistoryMatches.isEmpty else { return }

        let row: Int
        if searchHistoryTableView.selectedRow >= 0 {
            row = min(max(searchHistoryTableView.selectedRow + delta, 0), searchHistoryMatches.count - 1)
        } else {
            row = delta < 0 ? searchHistoryMatches.count - 1 : 0
        }

        searchHistoryTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        searchHistoryTableView.scrollRowToVisible(row)
    }

    @objc private func restoreDoubleClickedSearchHistoryEntry(_ sender: Any?) {
        guard searchHistoryTableView.clickedRow >= 0 else { return }
        restoreSearchHistoryEntry(atRow: searchHistoryTableView.clickedRow)
    }

    @objc private func restoreSelectedSearchHistoryEntry(_ sender: Any?) {
        restoreSearchHistoryEntry(atRow: searchHistoryTableView.selectedRow)
    }

    private func restoreSearchHistoryEntry(atRow row: Int) {
        guard row >= 0, row < searchHistoryMatches.count else {
            NSSound.beep()
            return
        }

        let query = searchHistoryMatches[row].query
        searchHistoryModeDraft = nil
        resetSearchHistoryNavigation()
        applySearchHistoryEntry(query)
        recordSearchInHistory(query)
    }

    private func cancelSearchHistoryMode() {
        let draft = searchHistoryModeDraft ?? ""
        searchHistoryModeDraft = nil
        resetSearchHistoryNavigation()
        applySearchHistoryEntry(draft)
    }

    @objc private func removeSelectedSearchHistoryEntries(_ sender: Any?) {
        let rows = searchHistoryActionRowIndexes()
        guard !rows.isEmpty else {
            NSSound.beep()
            return
        }

        let queries = rows.compactMap { row -> String? in
            guard row >= 0, row < searchHistoryMatches.count else { return nil }
            return searchHistoryMatches[row].query
        }
        guard searchHistory.remove(queries) else { return }
        let nextRow = rows.first ?? 0
        searchHistoryTableView.clearContextMenuTargetRow()
        persistSearchHistory()
        resetSearchHistoryNavigation()
        rebuildSearchHistoryMenu()
        if let historyQuery = SearchHistoryQuery.parse(untrimmedSearchText()) {
            showSearchHistoryResults(matching: historyQuery.searchText, selectedRow: nextRow)
            updateStatus()
        }
    }

    private func copySelectedSearchHistoryEntries() {
        let entries = searchHistoryActionRowIndexes().compactMap { row -> String? in
            guard row >= 0, row < searchHistoryMatches.count else { return nil }
            return searchHistoryMatches[row].query
        }
        guard !entries.isEmpty else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries.joined(separator: "\n"), forType: .string)
    }

    private func searchHistoryActionRowIndexes() -> IndexSet {
        guard isSearchHistoryModeActive else { return [] }
        return FileActionTargeting.rowIndexes(
            contextMenuTargetRow: searchHistoryTableView.contextMenuTargetRow,
            selectedRowIndexes: searchHistoryTableView.selectedRowIndexes,
            rowCount: searchHistoryMatches.count
        )
    }

    @objc private func recallPreviousSearch(_ sender: Any?) {
        searchHistoryModeDraft = nil
        let entries = searchHistory.entries
        guard !entries.isEmpty else {
            NSSound.beep()
            return
        }

        let currentText = untrimmedSearchText()
        let nextIndex: Int
        if let searchHistoryNavigationIndex {
            guard searchHistoryNavigationIndex + 1 < entries.count else {
                NSSound.beep()
                return
            }
            nextIndex = searchHistoryNavigationIndex + 1
        } else if let matchingIndex = searchHistory.index(matching: currentText) {
            guard matchingIndex + 1 < entries.count else {
                NSSound.beep()
                return
            }
            searchHistoryNavigationDraft = currentText
            nextIndex = matchingIndex + 1
        } else {
            searchHistoryNavigationDraft = currentText
            nextIndex = 0
        }

        searchHistoryNavigationIndex = nextIndex
        applySearchHistoryEntry(entries[nextIndex])
    }

    @objc private func recallNextSearch(_ sender: Any?) {
        guard let currentIndex = searchHistoryNavigationIndex else {
            NSSound.beep()
            return
        }

        if currentIndex > 0 {
            let nextIndex = currentIndex - 1
            searchHistoryNavigationIndex = nextIndex
            applySearchHistoryEntry(searchHistory.entries[nextIndex])
            return
        }

        let draft = searchHistoryNavigationDraft ?? ""
        searchHistoryNavigationIndex = nil
        searchHistoryNavigationDraft = nil
        applySearchHistoryEntry(draft)
    }

    @objc private func selectSearchHistoryEntry(_ sender: NSMenuItem) {
        guard
            let query = sender.representedObject as? String,
            let index = searchHistory.index(matching: query)
        else {
            return
        }

        searchHistoryModeDraft = nil
        searchHistoryNavigationDraft = untrimmedSearchText()
        searchHistoryNavigationIndex = index
        applySearchHistoryEntry(query)
    }

    @objc private func clearSearchHistory(_ sender: Any?) {
        cancelPendingSearchHistoryCommit()
        searchHistory.removeAll()
        persistSearchHistory()
        resetSearchHistoryNavigation()
        rebuildSearchHistoryMenu()
        refreshSearchHistoryResultsIfNeeded()
    }

    @objc private func toggleColumnVisibility(_ sender: NSMenuItem) {
        guard
            let rawColumn = sender.representedObject as? String,
            let column = Column(rawValue: rawColumn),
            column != .name
        else {
            return
        }

        if visibleColumns.contains(column) {
            visibleColumns.remove(column)
            removeVisibleColumn(column)
            applySortFallbackIfNeeded(afterHiding: column)
        } else {
            visibleColumns.insert(column)
            insertVisibleColumn(column)
        }

        saveVisibleColumns()
    }

    private func logFileAction(
        _ action: String,
        records: [FileRecord],
        level: DiagnosticLogLevel = .info,
        extraFields: [String: DiagnosticLogFieldValue] = [:]
    ) {
        recordCurrentSearchInHistory()
        var fields = extraFields.filter { _, value in
            level == .warning || level == .error || !isDiagnosticOnlyField(value)
        }
        fields["action"] = .publicString(action)
        fields["selectionCount"] = .publicInt(records.count)
        if level == .warning || level == .error {
            fields["paths"] = .pathArray(records.map(\.path))
        }

        var diagnosticFields = extraFields.filter { _, value in
            isDiagnosticOnlyField(value)
        }
        if level != .warning, level != .error {
            diagnosticFields["paths"] = .pathArray(records.map(\.path))
        }
        DiagnosticLogger.shared.log(
            level: level,
            category: "fileAction",
            event: "fileAction.\(action)",
            fields: fields,
            diagnosticFields: diagnosticFields
        )
    }

    private func isDiagnosticOnlyField(_ field: DiagnosticLogFieldValue) -> Bool {
        switch field.privacy {
        case .path, .pathArray, .query, .privateString:
            return true
        case .publicValue, .errorText:
            return false
        }
    }

    /// Table views also send their double action for clicks on the column headers.
    @objc private func openDoubleClickedRow(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, row < results.count else { return }
        pendingOpenSignature = nil
        open([results[row].record])
    }

    @objc private func openSelected(_ sender: Any?) {
        open(beginFileAction())
    }

    private func open(_ records: [FileRecord]) {
        guard !records.isEmpty else { return }
        index.recordFileAction(.open)
        var failedRecords: [FileRecord] = []
        for record in records where !openFile(record.url) {
            failedRecords.append(record)
        }
        logFileAction(
            "open",
            records: records,
            level: failedRecords.isEmpty ? .info : .warning,
            extraFields: [
                "success": .publicBool(failedRecords.isEmpty),
                "failureCount": .publicInt(failedRecords.count)
            ]
        )
    }

    @objc private func openSelectedWithApplication(_ sender: NSMenuItem) {
        let records = beginFileAction()
        guard
            let applicationURL = sender.representedObject as? URL,
            !records.isEmpty
        else {
            return
        }

        openRecords(records, with: applicationURL)
    }

    @objc private func openSelectedWithOtherApplication(_ sender: Any?) {
        let records = beginFileAction()
        guard !records.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.title = "Choose Application"
        panel.prompt = "Open"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let applicationURL = panel.url else { return }
            self?.openRecords(records, with: applicationURL)
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    private func openRecords(_ records: [FileRecord], with applicationURL: URL) {
        let urls = records.map(\.url)
        guard !urls.isEmpty else { return }

        index.recordFileAction(.open)
        logFileAction(
            "openWithApplication",
            records: records,
            extraFields: [
                "applicationPath": .path(applicationURL.path)
            ]
        )
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = true
        // LaunchServices calls this completion on a concurrent queue; omit it to avoid a main-actor callback trap.
        NSWorkspace.shared.open(
            urls,
            withApplicationAt: applicationURL,
            configuration: configuration,
            completionHandler: nil
        )
    }

    @objc private func revealSelected(_ sender: Any?) {
        let records = beginFileAction()
        let urls = records.map(\.url)
        guard !urls.isEmpty else { return }
        index.recordFileAction(.reveal)
        logFileAction("reveal", records: records)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private static func deduplicatedChosenFiles(_ records: [FileRecord]) -> [FileRecord] {
        let sorted = records.sorted { lhs, rhs in
            if lhs.path.count != rhs.path.count {
                return lhs.path.count < rhs.path.count
            }
            return lhs.path < rhs.path
        }
        var kept: [FileRecord] = []
        var keptDirectories: [String] = []
        var seenPaths = Set<String>()
        for record in sorted {
            let standardized = URL(fileURLWithPath: record.path).standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { continue }
            let coveredByAncestor = keptDirectories.contains { ancestor in
                ancestor == "/" || standardized.hasPrefix(ancestor + "/")
            }
            guard !coveredByAncestor else { continue }
            kept.append(record)
            if record.isDirectory {
                keptDirectories.append(standardized)
            }
        }
        return kept
    }

    struct TrashOutcome: Sendable {
        var trashedRecords: [FileRecord] = []
        var failures: [(record: FileRecord, message: String)] = []
    }

    /// The file that was at a path when the user chose it for an action that comes later.
    struct ChosenFile: Sendable {
        let record: FileRecord
        private let identity: Identity?

        private struct Identity: Equatable {
            let device: dev_t
            let inode: ino_t

            init?(path: String) {
                var info = stat()
                guard lstat(path, &info) == 0 else { return nil }
                device = info.st_dev
                inode = info.st_ino
            }
        }

        init(record: FileRecord) {
            self.record = record
            identity = Identity(path: record.path)
        }

        var isStillInPlace: Bool { identity != nil && Identity(path: record.path) == identity }
    }

    /// Requests wait for earlier ones, and another file can take a path meanwhile.
    nonisolated static func moveToTrash(_ targets: [ChosenFile]) -> TrashOutcome {
        var outcome = TrashOutcome()
        for target in targets {
            guard target.isStillInPlace else {
                outcome.failures.append((
                    target.record,
                    "\"\(target.record.name)\" was moved or replaced before it could be moved to the Trash."
                ))
                continue
            }
            do {
                try FileManager.default.trashItem(at: target.record.url, resultingItemURL: nil)
                outcome.trashedRecords.append(target.record)
            } catch {
                outcome.failures.append((target.record, error.localizedDescription))
            }
        }
        return outcome
    }

    @objc private func moveSelectedToTrash(_ sender: Any?) {
        let records = Self.deduplicatedChosenFiles(beginFileAction())
            .filter { !pathsBeingTrashed.contains($0.path) }
        guard !records.isEmpty else { return }
        pathsBeingTrashed.formUnion(records.map(\.path))

        // The Trash of another volume can take long to answer.
        let targets = records.map(ChosenFile.init)
        fileActionQueue.async { [weak self] in
            let outcome = Self.moveToTrash(targets)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pathsBeingTrashed.subtract(records.map(\.path))
                self.finishMovingToTrash(outcome)
            }
        }
    }

    private func finishMovingToTrash(_ outcome: TrashOutcome) {
        for failure in outcome.failures {
            logFileAction(
                "moveToTrashFailed",
                records: [failure.record],
                level: .error,
                extraFields: [
                    "error": .errorText(failure.message)
                ]
            )
        }

        if !outcome.trashedRecords.isEmpty {
            index.recordFileAction(.moveToTrash)
            logFileAction("moveToTrash", records: outcome.trashedRecords)
            if outcome.trashedRecords.contains(where: { Self.isApplicationBundle($0) || $0.isDirectory }) {
                applicationSearchCatalog.invalidate()
            }
            playMascotTransient(.fileChanged)
            index.update(paths: outcome.trashedRecords.map(\.path))
            scheduleSearch(force: true)
        }

        if let firstFailure = outcome.failures.first {
            presentError(
                outcome.failures.count == 1
                    ? "Could not move item to Trash."
                    : "Could not move \(outcome.failures.count) items to Trash.",
                informativeText: firstFailure.message
            )
        }
    }

    @objc private func getInfoSelected(_ sender: Any?) {
        guard let record = beginFileAction().first else { return }
        if FinderInfoPanel.show(path: record.path) {
            index.recordFileAction(.getInfo)
            logFileAction("getInfo", records: [record])
        } else {
            logFileAction("getInfoFailed", records: [record], level: .error)
            presentError(
                "Could not show item info.",
                informativeText: "Finder did not respond to the request."
            )
        }
    }

    @objc private func renameSelected(_ sender: Any?) {
        guard let record = beginFileAction().first else { return }
        let chosenFile = ChosenFile(record: record)

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.stringValue = record.name

        let alert = NSAlert()
        alert.messageText = "Rename"
        alert.informativeText = record.directoryPath
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.rename(chosenFile, to: field.stringValue)
        }

        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    private func rename(_ chosenFile: ChosenFile, to rawName: String) {
        let record = chosenFile.record
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != record.name else { return }
        guard !newName.contains("/") else {
            logFileAction(
                "renameRejected",
                records: [record],
                level: .warning,
                extraFields: [
                    "reason": .publicString("slashInName"),
                    "requestedName": .privateString(newName)
                ]
            )
            presentError("Could not rename item.", informativeText: "Names cannot contain slashes.")
            return
        }

        let destination = URL(fileURLWithPath: record.directoryPath, isDirectory: true).appendingPathComponent(newName)
        // A rename can change which file a path waiting for the Trash names. Links and
        // letter case can hide that the paths are related, so any rename has to wait.
        guard pathsBeingTrashed.isEmpty else {
            logFileAction(
                "renameRejected",
                records: [record],
                level: .warning,
                extraFields: ["reason": .publicString("beingTrashed")]
            )
            presentError(
                "Could not rename item.",
                informativeText: "Other items are still being moved to the Trash. Try again when that is done."
            )
            return
        }
        guard chosenFile.isStillInPlace else {
            logFileAction(
                "renameRejected",
                records: [record],
                level: .warning,
                extraFields: ["reason": .publicString("replaced")]
            )
            presentError(
                "Could not rename item.",
                informativeText: "\"\(record.name)\" was moved or replaced before it could be renamed."
            )
            return
        }
        let isSameFileCaseOnlyRename: Bool
        if FileManager.default.fileExists(atPath: destination.path) {
            let sourceID = try? record.url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            let destID = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            if let sourceID, let destID, sourceID.isEqual(destID) {
                isSameFileCaseOnlyRename = true
            } else {
                logFileAction(
                    "renameRejected",
                    records: [record],
                    level: .warning,
                    extraFields: [
                        "reason": .publicString("destinationExists"),
                        "destination": .path(destination.path)
                    ]
                )
                presentError("Could not rename item.", informativeText: "An item named \"\(newName)\" already exists.")
                return
            }
        } else {
            isSameFileCaseOnlyRename = false
        }

        do {
            if isSameFileCaseOnlyRename {
                do {
                    try FileManager.default.moveItem(at: record.url, to: destination)
                } catch {
                    let tempURL = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
                        .appendingPathComponent(".att-rename-\(UUID().uuidString)")
                    try FileManager.default.moveItem(at: record.url, to: tempURL)
                    do {
                        try FileManager.default.moveItem(at: tempURL, to: destination)
                    } catch {
                        try? FileManager.default.moveItem(at: tempURL, to: record.url)
                        throw error
                    }
                }
            } else {
                try FileManager.default.moveItem(at: record.url, to: destination)
            }
            index.recordFileAction(.rename)
            logFileAction(
                "rename",
                records: [record],
                extraFields: [
                    "destination": .path(destination.path)
                ]
            )
            if Self.isApplicationBundle(record) || destination.pathExtension.lowercased() == "app" || record.isDirectory {
                applicationSearchCatalog.invalidate()
            }
            playMascotTransient(.fileChanged)
            index.update(paths: [record.path, destination.path])
            scheduleSearch(force: true)
        } catch {
            logFileAction(
                "renameFailed",
                records: [record],
                level: .error,
                extraFields: [
                    "destination": .path(destination.path),
                    "error": .errorText(error.localizedDescription)
                ]
            )
            presentError("Could not rename item.", informativeText: error.localizedDescription)
        }
    }

    @objc private func quickLookSelected(_ sender: Any?) {
        let records = beginFileAction()
        let paths = records.map(\.path)
        guard !paths.isEmpty else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        process.arguments = ["-p"] + paths

        do {
            try process.run()
            index.recordFileAction(.quickLook)
            logFileAction("quickLook", records: records)
        } catch {
            logFileAction(
                "quickLookFailed",
                records: records,
                level: .error,
                extraFields: [
                    "error": .errorText(error.localizedDescription)
                ]
            )
            presentError("Could not Quick Look item.", informativeText: error.localizedDescription)
        }
    }

    @objc private func showMatchDetails(_ sender: Any?) {
        guard
            let row = fileActionRow(),
            row >= 0,
            row < results.count,
            let explanation = displayExplanation(for: results[row], schedulesAsyncExplanation: true)
        else {
            return
        }

        let placardView = MatchPlacardView(frame: NSRect(origin: .zero, size: NSSize(width: 316, height: 136)))
        placardView.configure(matchPlacard(for: explanation))

        let viewController = NSViewController()
        viewController.view = placardView
        viewController.preferredContentSize = NSSize(width: 316, height: 136)

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = viewController.preferredContentSize
        popover.contentViewController = viewController
        matchDetailsPopover?.close()
        matchDetailsPopover = popover

        let (anchorView, anchorRect) = matchDetailsAnchor(forRow: row)
        popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .maxX)
    }

    private func matchDetailsAnchor(forRow row: Int) -> (view: NSView, rect: NSRect) {
        if let matchColumn = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.match.rawValue }),
           let cell = tableView.view(atColumn: matchColumn, row: row, makeIfNecessary: false) {
            return (cell, cell.bounds)
        }

        let rowRect = tableView.rect(ofRow: row)
        return (tableView, rowRect.isEmpty ? tableView.bounds : rowRect)
    }

    @objc private func openTerminalHere(_ sender: NSMenuItem) {
        guard
            let serviceTitle = sender.representedObject as? String,
            let record = beginFileAction().first
        else {
            return
        }

        let directoryPath = terminalDirectoryPath(for: record)
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
        }
        pasteboard.clearContents()
        pasteboard.setString(directoryPath, forType: .string)
        pasteboard.setPropertyList([directoryPath], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))

        if !NSPerformService(serviceTitle, pasteboard) {
            logFileAction(
                "openTerminalFailed",
                records: [record],
                level: .error,
                extraFields: [
                    "serviceTitle": .publicString(serviceTitle),
                    "directoryPath": .path(directoryPath)
                ]
            )
            presentError("Could not open terminal here.", informativeText: "\(serviceTitle) is not available from Services.")
        } else {
            logFileAction(
                "openTerminal",
                records: [record],
                extraFields: [
                    "serviceTitle": .publicString(serviceTitle),
                    "directoryPath": .path(directoryPath)
                ]
            )
        }
    }

    @objc private func copy(_ sender: Any?) {
        if isSearchHistoryModeActive {
            copySelectedSearchHistoryEntries()
            return
        }
        copySelectedFiles()
    }

    private func copySelectedFiles() {
        let records = beginFileAction()
        guard !records.isEmpty else { return }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(records.map { $0.url as NSURL })
        pasteboard.setString(records.map(\.path).joined(separator: "\n"), forType: .string)
        index.recordFileAction(.copyFile)
        logFileAction("copyFile", records: records)
    }

    @objc private func copySelectedPath(_ sender: Any?) {
        let records = beginFileAction()
        guard !records.isEmpty else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(records.map(\.path).joined(separator: "\n"), forType: .string)
        index.recordFileAction(.copyPath)
        logFileAction("copyPath", records: records)
    }

    private func terminalDirectoryPath(for record: FileRecord) -> String {
        record.isDirectory ? record.path : record.directoryPath
    }

    private func isApplicationInstalled(bundleIdentifiers: [String], fallbackAppNames: [String]) -> Bool {
        for bundleIdentifier in bundleIdentifiers where NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil {
            return true
        }

        let homeApplications = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let applicationDirectories = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeApplications
        ]

        for directory in applicationDirectories {
            for appName in fallbackAppNames {
                let candidate = directory.appendingPathComponent(appName).appendingPathExtension("app")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return true
                }
            }
        }

        return false
    }

    private func presentError(_ message: String, informativeText: String) {
        playMascotTransient(.error)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = informativeText

        if let window = view.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func saveRoots() {
        AppSettings.saveIndexedRoots(indexedRoots, defaults: defaults)
    }

    private func saveSortSpec() {
        defaults.set(sortSpec.column.rawValue, forKey: DefaultsKey.sortColumn)
        defaults.set(sortSpec.ascending, forKey: DefaultsKey.sortAscending)
    }

    private func saveVisibleColumns() {
        let ordered = Column.allCases
            .filter { visibleColumns.contains($0) }
            .map(\.rawValue)
        defaults.set(ordered, forKey: DefaultsKey.visibleColumns)
        defaults.set(3, forKey: DefaultsKey.visibleColumnsSchema)
    }

    private static func loadSortSpec(defaults: UserDefaults) -> SortSpec {
        SearchSortPersistence.loadSortSpec(defaults: defaults)
    }

    private static func loadVisibleColumns(defaults: UserDefaults) -> Set<Column> {
        guard let saved = defaults.array(forKey: DefaultsKey.visibleColumns) as? [String] else {
            return defaultVisibleColumns
        }

        var columns = Set(saved.compactMap(Column.init(rawValue:)))
        columns.insert(.name)
        if defaults.integer(forKey: DefaultsKey.visibleColumnsSchema) < 2 {
            columns.insert(.match)
        }
        return columns
    }

    private static func rootDisplayNames(for paths: [String]) -> [String: String] {
        let standardizedPaths = paths.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path }
        var componentsByPath: [String: [String]] = [:]
        for path in standardizedPaths {
            let components = URL(fileURLWithPath: path, isDirectory: true)
                .pathComponents
                .filter { $0 != "/" }
            componentsByPath[path] = components.isEmpty ? [path] : components
        }

        var labels: [String: String] = [:]
        for path in standardizedPaths {
            let components = componentsByPath[path] ?? [path]
            var suffixLength = 1
            var label = defaultRootDisplayName(for: path)

            while suffixLength <= components.count {
                let candidate = components.suffix(suffixLength).joined(separator: "/")
                let isUnique = standardizedPaths.allSatisfy { otherPath in
                    guard otherPath != path, let otherComponents = componentsByPath[otherPath] else { return true }
                    return otherComponents.suffix(suffixLength).joined(separator: "/") != candidate
                }
                label = candidate
                if isUnique { break }
                suffixLength += 1
            }

            labels[path] = label
        }

        return labels
    }

    private static func defaultRootDisplayName(for path: String) -> String {
        guard !path.isEmpty else { return "" }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return url.lastPathComponent.isEmpty ? path : url.lastPathComponent
    }

    private static func kindName(for record: FileRecord) -> String {
        if isApplicationBundle(record) {
            return "Application"
        }
        return record.isDirectory ? "Folder" : "File"
    }

    private static func isApplicationBundle(_ record: FileRecord) -> Bool {
        record.isDirectory && record.fileExtension == "app"
    }

    private static func normalizedSortSpec(_ spec: SortSpec, visibleColumns: Set<Column>) -> SortSpec {
        SearchSortPersistence.normalizedSortSpec(
            spec,
            visibleSortColumns: Set(visibleColumns.map(\.sortColumn))
        )
    }

    private static func initialSortSpec(defaults: UserDefaults, visibleColumns: Set<Column>) -> SortSpec {
        SearchSortPersistence.initialSortSpec(
            defaults: defaults,
            visibleSortColumns: Set(visibleColumns.map(\.sortColumn))
        )
    }
}
