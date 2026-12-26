import CoreServices
@_spi(ATTInternal) import ATTCore
import Foundation

struct FileSystemEvent: Sendable {
    let path: String
    let flags: FSEventStreamEventFlags
    let eventID: FSEventStreamEventId

    init(path: String, flags: FSEventStreamEventFlags, eventID: FSEventStreamEventId) {
        self.path = IndexedPathMapper.normalized(path)
        self.flags = flags
        self.eventID = eventID
    }

    /// Builds the events of one stream callback, spelled the way the index stores paths.
    static func events(
        paths: [String],
        flags: UnsafeBufferPointer<FSEventStreamEventFlags>,
        eventIDs: UnsafeBufferPointer<FSEventStreamEventId>,
        pathMapper: IndexedPathMapper
    ) -> [FileSystemEvent] {
        zip(paths, zip(flags, eventIDs)).flatMap { path, details in
            pathMapper.storedPaths(for: path).map {
                FileSystemEvent(path: $0, flags: details.0, eventID: details.1)
            }
        }
    }

    var historyReplayCompleted: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0
    }

    var historyIsUnsafe: Bool {
        invalidatesEntireStream
            || flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0
    }

    var invalidatesEntireStream: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped) != 0
            || flags & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped) != 0
            || flags & FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped) != 0
    }

    var eventIDsWrapped: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped) != 0
    }

    /// A root can appear after its stream started, as a new folder or on a new volume.
    var mayIntroduceRoot: Bool {
        flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount
        ) != 0
    }

    var requiresRecursiveRescan: Bool {
        flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagMount
                | kFSEventStreamEventFlagUnmount
        ) != 0 || historyIsUnsafe
    }

    var itemIsDirectory: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0
    }

    var itemWasCreated: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated) != 0
    }

    var itemWasRemoved: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved) != 0
    }

    var itemWasRenamed: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0
    }

    /// New and renamed directories can arrive with an already-populated subtree.
    /// Coalescing can combine removal with creation or rename flags at one path;
    /// recursive lookup remains cheap when that final path is absent.
    var mayIntroduceDirectorySubtree: Bool {
        itemIsDirectory && (itemWasCreated || itemWasRenamed)
    }

    var itemChangeRequiresDirectoryScope: Bool {
        itemWasRemoved || itemWasRenamed
    }

    func merging(_ other: FileSystemEvent) -> FileSystemEvent {
        FileSystemEvent(
            path: path,
            flags: flags | other.flags,
            eventID: max(eventID, other.eventID)
        )
    }
}

enum ApplicationSearchEventFilter {
    static func shouldInvalidate(events: [FileSystemEvent], roots: [URL]) -> Bool {
        let rootPaths = roots.map { $0.standardizedFileURL.path }
        guard !rootPaths.isEmpty else { return false }
        return events.contains { event in
            if event.historyIsUnsafe {
                return true
            }
            guard let matchedRoot = rootPaths.first(where: { root in
                root == "/" || event.path == root || event.path.hasPrefix(root + "/")
            }) else {
                return false
            }
            if event.path == matchedRoot || event.requiresRecursiveRescan {
                return true
            }
            let lowerPath = event.path.lowercased()
            if lowerPath.hasSuffix("/.ds_store") {
                return false
            }
            if lowerPath.contains(".app/contents/") {
                return lowerPath.hasSuffix(".app/contents/info.plist")
            }
            return true
        }
    }
}

struct FSEventRootMatcher {
    private struct Root {
        let path: String
        let descendantPrefix: String
    }

    let rootPaths: [String]
    private let roots: [Root]

    init(rootPaths: [String]) {
        let standardizedRoots = rootPaths.enumerated().map { offset, path in
            (offset: offset, path: URL(fileURLWithPath: path).standardizedFileURL.path)
        }
        let orderedRoots = standardizedRoots.sorted { lhs, rhs in
            if lhs.path.count != rhs.path.count {
                return lhs.path.count > rhs.path.count
            }
            return lhs.offset < rhs.offset
        }
        self.rootPaths = orderedRoots.map(\.path)
        roots = self.rootPaths.map { rootPath in
            Root(
                path: rootPath,
                descendantPrefix: rootPath == "/" ? "/" : rootPath + "/"
            )
        }
    }

    func matchingRoot(for path: String) -> String? {
        roots.first { root in
            root.path == "/" || path == root.path || path.hasPrefix(root.descendantPrefix)
        }?.path
    }
}

enum FSEventCursorAdvances {
    static func latestByRoot(
        events: [FileSystemEvent],
        rootPaths: [String],
        wrappedBaselineEventID: UInt64? = nil
    ) -> [String: UInt64] {
        guard !events.isEmpty, !rootPaths.isEmpty else { return [:] }

        let rootMatcher = FSEventRootMatcher(rootPaths: rootPaths)
        if
            let wrappedBaselineEventID,
            events.contains(where: \.eventIDsWrapped)
        {
            return Dictionary(uniqueKeysWithValues: rootMatcher.rootPaths.map { ($0, wrappedBaselineEventID) })
        }

        var latestByRoot: [String: UInt64] = [:]
        for event in events {
            if event.historyIsUnsafe {
                for root in rootMatcher.rootPaths {
                    latestByRoot[root] = max(latestByRoot[root] ?? 0, UInt64(event.eventID))
                }
                continue
            }

            guard let root = rootMatcher.matchingRoot(for: event.path) else {
                continue
            }
            latestByRoot[root] = max(latestByRoot[root] ?? 0, UInt64(event.eventID))
        }
        return latestByRoot
    }
}

enum FSEventDefaultExclusionPolicy {
    private static let orderedRules = FileExclusionRules.defaultPatterns.filter(isOrderSensitive)

    static func matches(_ patterns: [String]) -> Bool {
        patterns.count == FileExclusionRules.defaultPatterns.count
            && Set(patterns) == Set(FileExclusionRules.defaultPatterns)
            && Array(patterns.prefix(orderedRules.count)) == orderedRules
    }

    private static func isOrderSensitive(_ pattern: String) -> Bool {
        pattern == ".git/*" || pattern.hasPrefix("!")
    }
}

enum FSEventIndexFilter {
    struct Instrumentation: Equatable, Sendable {
        var defaultFastPathDecisionCount = 0
        var compiledQueryBuildCount = 0
        var compiledDecisionCount = 0
        var redundantCoalescingEventCountAvoided = 0
    }

    struct Context: Sendable {
        let rootPaths: [String]
        let rootMatcher: FSEventRootMatcher
        let exclusionPatterns: [String]
        let activePatterns: Set<String>
        let usesKnownExclusionFastPath: Bool
        let eventsArePreCoalesced: Bool

        init(
            rootPaths: [String],
            exclusionPatterns: [String],
            eventsArePreCoalesced: Bool = false
        ) {
            self.rootPaths = rootPaths
            rootMatcher = FSEventRootMatcher(rootPaths: rootPaths)
            self.exclusionPatterns = exclusionPatterns
            self.eventsArePreCoalesced = eventsArePreCoalesced
            activePatterns = Set(exclusionPatterns)
            usesKnownExclusionFastPath = FSEventDefaultExclusionPolicy.matches(exclusionPatterns)
        }
    }

    static func indexableEvents(
        _ events: [FileSystemEvent],
        rootPaths: [String],
        exclusionPatterns: [String]
    ) -> [FileSystemEvent] {
        indexableEvents(
            events,
            context: Context(rootPaths: rootPaths, exclusionPatterns: exclusionPatterns)
        )
    }

    static func indexableEvents(
        _ events: [FileSystemEvent],
        context: Context
    ) -> [FileSystemEvent] {
        var instrumentation = Instrumentation()
        return indexableEvents(events, context: context, instrumentation: &instrumentation)
    }

    static func indexableEvents(
        _ events: [FileSystemEvent],
        context: Context,
        instrumentation: inout Instrumentation
    ) -> [FileSystemEvent] {
        guard !events.isEmpty else { return [] }
        let candidateEvents: [FileSystemEvent]
        if context.eventsArePreCoalesced {
            instrumentation.redundantCoalescingEventCountAvoided += events.count
            candidateEvents = events
        } else {
            candidateEvents = coalescedEventsByPath(events)
        }
        var exclusionDecision: ((String, Bool) -> FileExclusionRules.Decision)?
        var filteredEvents: [FileSystemEvent] = []
        filteredEvents.reserveCapacity(candidateEvents.count)

        for event in candidateEvents {
            if event.requiresRecursiveRescan {
                filteredEvents.append(event)
                continue
            }
            if context.usesKnownExclusionFastPath {
                instrumentation.defaultFastPathDecisionCount += 1
                let matchPath: String
                if let matchedRoot = context.rootMatcher.matchingRoot(for: event.path) {
                    matchPath = Self.relativeEventPath(event.path, within: matchedRoot)
                } else {
                    matchPath = event.path
                }
                if isKnownExcludedEventPath(
                    matchPath,
                    activePatterns: context.activePatterns,
                    isDirectory: event.itemIsDirectory
                ) {
                    continue
                }
                filteredEvents.append(event)
                continue
            }
            if exclusionDecision == nil {
                exclusionDecision = FileExclusionRules(patterns: context.exclusionPatterns)
                    .makeDecisionEvaluator(roots: context.rootPaths)
                instrumentation.compiledQueryBuildCount += 1
            }
            guard let exclusionDecision, shouldQueue(
                event,
                exclusionDecision: exclusionDecision,
                instrumentation: &instrumentation
            ) else {
                continue
            }
            filteredEvents.append(event)
        }

        return filteredEvents
    }

    private static func coalescedEventsByPath(_ events: [FileSystemEvent]) -> [FileSystemEvent] {
        guard events.count > 1 else { return events }

        var coalescedEvents: [FileSystemEvent] = []
        var indexesByPath: [String: Int] = [:]
        coalescedEvents.reserveCapacity(events.count)
        indexesByPath.reserveCapacity(events.count)

        for event in events {
            if let existingIndex = indexesByPath[event.path] {
                let existing = coalescedEvents[existingIndex]
                coalescedEvents[existingIndex] = existing.merging(event)
            } else {
                indexesByPath[event.path] = coalescedEvents.count
                coalescedEvents.append(event)
            }
        }

        return coalescedEvents
    }

    static func relativeEventPath(_ path: String, within rootPath: String) -> String {
        guard rootPath != "/" else { return path }
        if path == rootPath {
            return "/"
        }
        let prefix = rootPath + "/"
        if path.hasPrefix(prefix) {
            return "/" + String(path.dropFirst(prefix.count))
        }
        return path
    }

    static func isKnownExcludedEventPath(
        _ path: String,
        activePatterns: Set<String>,
        isDirectory: Bool = false
    ) -> Bool {
        let lowerPath = path.lowercased()
        let lastComponent = lastPathComponent(in: lowerPath)

        if activePatterns.contains(".git/*"), containsComponent(".git", in: lowerPath) {
            let isReincluded = lowerPath.hasSuffix("/.git")
                || containsPathFragment("/.git/hooks", in: lowerPath)
                || containsPathFragment("/.git/info", in: lowerPath)
                || lowerPath.hasSuffix("/.git/config")
                || lowerPath.hasSuffix("/.git/head")
                || lowerPath.hasSuffix("/.git/description")
            if !isReincluded {
                return true
            }
        }
        if activePatterns.contains(".hg/store/"),
           containsDirectoryPathFragment("/.hg/store", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".svn/pristine/"),
           containsDirectoryPathFragment("/.svn/pristine", in: lowerPath, isDirectory: isDirectory) {
            return true
        }

        if activePatterns.contains("node_modules/"),
           containsDirectoryComponent("node_modules", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("DerivedData/"),
           containsDirectoryComponent("deriveddata", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".gradle/caches/"),
           containsDirectoryPathFragment("/.gradle/caches", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".dart_tool/"),
           containsDirectoryComponent(".dart_tool", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".next/cache/"),
           containsDirectoryPathFragment("/.next/cache", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".parcel-cache/"),
           containsDirectoryComponent(".parcel-cache", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".turbo/"),
           containsDirectoryComponent(".turbo", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("*.app/Contents/_CodeSignature/"),
           containsDirectoryPathFragment(
               ".app/contents/_codesignature",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Xcode.app/Contents/Developer/Platforms/"),
           containsDirectoryPathFragment(
               "/xcode.app/contents/developer/platforms",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Xcode.app/Contents/Developer/Toolchains/"),
           containsDirectoryPathFragment(
               "/xcode.app/contents/developer/toolchains",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Engine/Binaries/ThirdParty/DotNet/"),
           containsDirectoryPathFragment(
               "/engine/binaries/thirdparty/dotnet",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Engine/Binaries/ThirdParty/Python3/"),
           containsDirectoryPathFragment(
               "/engine/binaries/thirdparty/python3",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Engine/DerivedDataCache/"),
           containsDirectoryPathFragment(
               "/engine/deriveddatacache",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Engine/Intermediate/"),
           containsDirectoryPathFragment(
               "/engine/intermediate",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Engine/Saved/"),
           containsDirectoryPathFragment("/engine/saved", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if lowerPath.contains("/.build/") {
            if activePatterns.contains(".build/**/index/store/"),
               containsNestedBuildIndexStore(in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/debug/"),
               containsDirectoryPathFragment("/.build/debug", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/release/"),
               containsDirectoryPathFragment("/.build/release", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/plugins/"),
               containsDirectoryPathFragment("/.build/plugins", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/artifacts/"),
               containsDirectoryPathFragment("/.build/artifacts", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/*/debug/"),
               containsBuildNestedDirectory("debug", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/*/release/"),
               containsBuildNestedDirectory("release", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/*/index/"),
               containsBuildNestedDirectory("index", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
            if activePatterns.contains(".build/*/ModuleCache/"),
               containsBuildNestedDirectory("modulecache", in: lowerPath, isDirectory: isDirectory) {
                return true
            }
        }
        if activePatterns.contains("CMakeFiles/"),
           containsDirectoryComponent("cmakefiles", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("Testing/Temporary/"),
           containsDirectoryPathFragment("/testing/temporary", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("buck-out/"),
           containsDirectoryComponent("buck-out", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("bazel-out/"),
           containsDirectoryComponent("bazel-out", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".buckd/"),
           containsDirectoryComponent(".buckd", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("build/.cmake/api/"),
           containsDirectoryPathFragment("/build/.cmake/api", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if
            (activePatterns.contains("build/_deps/") || activePatterns.contains("build/**/_deps/")),
            containsBuildDependencyDirectory(in: lowerPath, isDirectory: isDirectory)
        {
            return true
        }
        if
            activePatterns.contains("build/**/*.tmp*"),
            lastComponent.contains(".tmp"),
            containsNestedBuildTemporary(in: lowerPath)
        {
            return true
        }
        if activePatterns.contains("*.o"), lastComponent.hasSuffix(".o") {
            return true
        }
        if activePatterns.contains("*.pyc"), lastComponent.hasSuffix(".pyc") {
            return true
        }
        if activePatterns.contains("*.pyo"), lastComponent.hasSuffix(".pyo") {
            return true
        }
        if activePatterns.contains("*.gcda"), lastComponent.hasSuffix(".gcda") {
            return true
        }
        if activePatterns.contains("*.gcno"), lastComponent.hasSuffix(".gcno") {
            return true
        }
        if activePatterns.contains("*.profraw"), lastComponent.hasSuffix(".profraw") {
            return true
        }
        if activePatterns.contains("*.profdata"), lastComponent.hasSuffix(".profdata") {
            return true
        }
        if activePatterns.contains("*.dSYM/"),
           lowerPath.contains(".dsym/") || (isDirectory && lowerPath.hasSuffix(".dsym")) {
            return true
        }
        if activePatterns.contains(".venv/"),
           containsDirectoryComponent(".venv", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("venv/"),
           containsDirectoryComponent("venv", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".tox/"),
           containsDirectoryComponent(".tox", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains("__pycache__/"),
           containsDirectoryComponent("__pycache__", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".pytest_cache/"),
           containsDirectoryComponent(".pytest_cache", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".mypy_cache/"),
           containsDirectoryComponent(".mypy_cache", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".ruff_cache/"),
           containsDirectoryComponent(".ruff_cache", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".cache/"),
           containsDirectoryComponent(".cache", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(FileExclusionRules.applicationDataDirectoryPattern),
           containsDirectoryPathFragment(
               "/library/application support/allthethings",
               in: lowerPath,
               isDirectory: isDirectory
           ) {
            return true
        }
        if activePatterns.contains("Library/Caches/"),
           containsDirectoryPathFragment("/library/caches", in: lowerPath, isDirectory: isDirectory) {
            return true
        }
        if activePatterns.contains(".Trash/"),
           containsDirectoryComponent(".trash", in: lowerPath, isDirectory: isDirectory) {
            return true
        }

        return false
    }

    private static func lastPathComponent(in lowerPath: String) -> Substring {
        guard let slashIndex = lowerPath.lastIndex(of: "/") else {
            return Substring(lowerPath)
        }
        return lowerPath[lowerPath.index(after: slashIndex)...]
    }

    private static func containsComponent(_ component: String, in lowerPath: String) -> Bool {
        lowerPath.hasSuffix("/" + component) || lowerPath.contains("/" + component + "/")
    }

    private static func containsDirectoryComponent(
        _ component: String,
        in lowerPath: String,
        isDirectory: Bool
    ) -> Bool {
        lowerPath.contains("/" + component + "/")
            || (isDirectory && lowerPath.hasSuffix("/" + component))
    }

    private static func containsPathFragment(_ fragment: String, in lowerPath: String) -> Bool {
        lowerPath.contains(fragment + "/") || lowerPath.hasSuffix(fragment)
    }

    private static func containsDirectoryPathFragment(
        _ fragment: String,
        in lowerPath: String,
        isDirectory: Bool
    ) -> Bool {
        lowerPath.contains(fragment + "/")
            || (isDirectory && lowerPath.hasSuffix(fragment))
    }

    private static func containsBuildNestedDirectory(
        _ directory: String,
        in lowerPath: String,
        isDirectory: Bool
    ) -> Bool {
        let components = lowerPath.split(separator: "/", omittingEmptySubsequences: true)
        for index in components.indices
            where components[index] == ".build"
                && index + 2 < components.count
                && components[index + 2] == Substring(directory) {
            return index + 2 < components.count - 1 || isDirectory
        }
        return false
    }

    private static func containsNestedBuildIndexStore(in lowerPath: String, isDirectory: Bool) -> Bool {
        let components = lowerPath.split(separator: "/", omittingEmptySubsequences: true)
        for buildIndex in components.indices where components[buildIndex] == ".build" {
            guard buildIndex + 2 < components.count else { continue }
            for index in (buildIndex + 1)..<(components.count - 1)
                where components[index] == "index" && components[index + 1] == "store" {
                return index + 1 < components.count - 1 || isDirectory
            }
        }
        return false
    }

    private static func containsNestedBuildTemporary(in lowerPath: String) -> Bool {
        let components = lowerPath.split(separator: "/", omittingEmptySubsequences: true)
        return components.indices.contains { index in
            components[index] == "build" && index + 1 < components.count
        }
    }

    private static func containsBuildDependencyDirectory(in lowerPath: String, isDirectory: Bool) -> Bool {
        let components = lowerPath.split(separator: "/", omittingEmptySubsequences: true)
        for buildIndex in components.indices where components[buildIndex] == "build" {
            guard buildIndex + 1 < components.count else { continue }
            for dependencyIndex in (buildIndex + 1)..<components.count
                where components[dependencyIndex] == "_deps" {
                return dependencyIndex < components.count - 1 || isDirectory
            }
        }
        return false
    }

    private static func shouldQueue(
        _ event: FileSystemEvent,
        exclusionDecision: (String, Bool) -> FileExclusionRules.Decision,
        instrumentation: inout Instrumentation
    ) -> Bool {
        if event.itemIsDirectory {
            instrumentation.compiledDecisionCount += 1
            return exclusionDecision(event.path, true) != .prune
        }

        instrumentation.compiledDecisionCount += 1
        let fileDecision = exclusionDecision(event.path, false)
        if fileDecision != .prune {
            return true
        }

        instrumentation.compiledDecisionCount += 1
        let directoryDecision = exclusionDecision(event.path, true)
        return directoryDecision != .prune
    }
}

struct FSEventReconciliationScopeRouting: Equatable, Sendable {
    let directoryPaths: [String]
    let updatePaths: [String]

    var isEmpty: Bool {
        directoryPaths.isEmpty && updatePaths.isEmpty
    }
}

struct FSEventLiveRefreshScopeRouting: Equatable, Sendable {
    let exactPaths: [String]
    let recursivePaths: [String]

    var isEmpty: Bool {
        exactPaths.isEmpty && recursivePaths.isEmpty
    }
}

/// A component trie keeps scope collapsing and coverage checks proportional to path
/// depth instead of comparing every path with every queued scope.
struct FSEventPathScopeIndex {
    struct Instrumentation: Equatable, Sendable {
        var insertedPathCount = 0
        var coverageQueryCount = 0
        var componentVisitCount = 0
    }

    private struct Node {
        var children: [Substring: Int] = [:]
        var scopePath: String?
    }

    private var nodes = [Node()]
    private(set) var instrumentation = Instrumentation()

    mutating func insert(_ path: String) {
        instrumentation.insertedPathCount += 1
        var nodeIndex = 0

        if nodes[nodeIndex].scopePath != nil {
            return
        }

        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            instrumentation.componentVisitCount += 1
            if let childIndex = nodes[nodeIndex].children[component] {
                nodeIndex = childIndex
            } else {
                let childIndex = nodes.count
                nodes.append(Node())
                nodes[nodeIndex].children[component] = childIndex
                nodeIndex = childIndex
            }

            if nodes[nodeIndex].scopePath != nil {
                return
            }
        }

        nodes[nodeIndex].scopePath = path
        // A newly inserted parent supersedes any descendant scopes already present.
        nodes[nodeIndex].children.removeAll(keepingCapacity: false)
    }

    mutating func containsScope(covering path: String) -> Bool {
        instrumentation.coverageQueryCount += 1
        var nodeIndex = 0
        if nodes[nodeIndex].scopePath != nil {
            return true
        }

        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            instrumentation.componentVisitCount += 1
            guard let childIndex = nodes[nodeIndex].children[component] else {
                return false
            }
            nodeIndex = childIndex
            if nodes[nodeIndex].scopePath != nil {
                return true
            }
        }

        return false
    }

    var collapsedScopes: [String] {
        var scopes: [String] = []
        var pendingNodeIndexes = [0]
        while let nodeIndex = pendingNodeIndexes.popLast() {
            if let scopePath = nodes[nodeIndex].scopePath {
                scopes.append(scopePath)
            } else {
                pendingNodeIndexes.append(contentsOf: nodes[nodeIndex].children.values)
            }
        }
        return scopes.sorted()
    }

    static func collapse(_ paths: Set<String>) -> [String] {
        var index = FSEventPathScopeIndex()
        for path in paths {
            index.insert(path)
        }
        return index.collapsedScopes
    }
}

enum FSEventLiveRefreshScopeRouter {
    static func route(events: [FileSystemEvent], rootPaths: [String]) -> FSEventLiveRefreshScopeRouting {
        let rootMatcher = FSEventRootMatcher(rootPaths: rootPaths)
        var exactPaths = Set<String>()
        var recursivePaths = Set<String>()

        for event in events {
            let path = event.path
            if event.invalidatesEntireStream {
                recursivePaths.formUnion(rootMatcher.rootPaths)
                continue
            }

            guard let rootPath = rootMatcher.matchingRoot(for: path) else {
                if event.requiresRecursiveRescan {
                    recursivePaths.formUnion(rootMatcher.rootPaths)
                }
                continue
            }

            if event.historyIsUnsafe {
                recursivePaths.insert(rootPath)
            } else if event.requiresRecursiveRescan {
                recursivePaths.insert(recursiveScope(for: event, path: path, rootPath: rootPath))
            } else if event.mayIntroduceDirectorySubtree {
                recursivePaths.insert(path)
            } else {
                exactPaths.insert(path)
            }
        }

        var recursiveScopeIndex = FSEventPathScopeIndex()
        for scope in recursivePaths {
            recursiveScopeIndex.insert(scope)
        }
        // Keep individual changes beneath recursive scopes so the index can publish
        // them before traversing the containing directory.
        exactPaths.subtract(recursivePaths)

        return FSEventLiveRefreshScopeRouting(
            exactPaths: exactPaths.sorted(),
            recursivePaths: recursiveScopeIndex.collapsedScopes
        )
    }

    private static func recursiveScope(
        for event: FileSystemEvent,
        path: String,
        rootPath: String
    ) -> String {
        guard path != rootPath else { return rootPath }
        if event.itemIsDirectory {
            return path
        }

        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        guard pathIsWithinRoot(parent, root: rootPath) else {
            return rootPath
        }
        return parent
    }

    private static func pathIsWithinRoot(_ path: String, root: String) -> Bool {
        root == "/" || path == root || path.hasPrefix(root + "/")
    }
}

enum FSEventReconciliationScopeRouter {
    static func route(paths: [String], fileManager: FileManager = .default) -> FSEventReconciliationScopeRouting {
        route(paths: paths) { path in
            var isDirectory = ObjCBool(false)
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else {
                return false
            }
            return isDirectory.boolValue
        }
    }

    static func route(paths: [String], isDirectory: (String) -> Bool) -> FSEventReconciliationScopeRouting {
        var seen = Set<String>()
        var directoryPaths: [String] = []
        var updatePaths: [String] = []

        for rawPath in paths {
            let path = IndexedPathMapper.normalized(rawPath)
            guard seen.insert(path).inserted else { continue }
            if isDirectory(path) {
                directoryPaths.append(path)
            } else {
                updatePaths.append(path)
            }
        }

        if !directoryPaths.isEmpty && !updatePaths.isEmpty {
            var directoryScopeIndex = FSEventPathScopeIndex()
            for directoryPath in directoryPaths {
                directoryScopeIndex.insert(directoryPath)
            }
            updatePaths.removeAll { updatePath in
                directoryScopeIndex.containsScope(covering: updatePath)
            }
        }

        return FSEventReconciliationScopeRouting(
            directoryPaths: directoryPaths,
            updatePaths: updatePaths
        )
    }
}

final class FileSystemWatcher {
    struct StreamConfiguration: Equatable, Sendable {
        static let interactive = StreamConfiguration(latency: 0.05, usesNoDefer: true)
        static let background = StreamConfiguration(latency: 3.0, usesNoDefer: false)

        let latency: TimeInterval
        let usesNoDefer: Bool

        var flags: UInt32 {
            var flags = UInt32(kFSEventStreamCreateFlagUseCFTypes)
                | UInt32(kFSEventStreamCreateFlagFileEvents)
                | UInt32(kFSEventStreamCreateFlagWatchRoot)
            if usesNoDefer {
                flags |= UInt32(kFSEventStreamCreateFlagNoDefer)
            }
            return flags
        }
    }

    final class EventSink: @unchecked Sendable {
        static let maximumEventsPerDelivery = 2_048

        let pathMapper: IndexedPathMapper
        private let lock = NSLock()
        private let eventHandler: @MainActor @Sendable ([FileSystemEvent]) -> Void
        private var pendingEventsByPath: [String: FileSystemEvent] = [:]
        private var isDeliveryScheduled = false
        private var isActive = true

        init(
            pathMapper: IndexedPathMapper = IndexedPathMapper(rootPaths: []),
            eventHandler: @escaping @MainActor @Sendable ([FileSystemEvent]) -> Void
        ) {
            self.pathMapper = pathMapper
            self.eventHandler = eventHandler
        }

        func deliver(_ events: [FileSystemEvent]) {
            guard !events.isEmpty else { return }

            let shouldSchedule = lock.withLock { () -> Bool in
                guard isActive else { return false }
                for event in events {
                    if let pendingEvent = pendingEventsByPath[event.path] {
                        pendingEventsByPath[event.path] = pendingEvent.merging(event)
                    } else {
                        pendingEventsByPath[event.path] = event
                    }
                }
                guard !isDeliveryScheduled else { return false }
                isDeliveryScheduled = true
                return true
            }
            guard shouldSchedule else { return }

            Task { @MainActor [weak self] in
                self?.flush()
            }
        }

        func drainPendingEventsAndInvalidate() -> [FileSystemEvent] {
            lock.withLock {
                isActive = false
                isDeliveryScheduled = false
                let drained = pendingEventsByPath.values.sorted { lhs, rhs in
                    if lhs.eventID != rhs.eventID {
                        return lhs.eventID < rhs.eventID
                    }
                    return lhs.path < rhs.path
                }
                pendingEventsByPath.removeAll(keepingCapacity: false)
                return drained
            }
        }

        func invalidate() {
            lock.withLock {
                isActive = false
                pendingEventsByPath.removeAll(keepingCapacity: false)
                isDeliveryScheduled = false
            }
        }

        @MainActor
        private func flush() {
            let delivery = lock.withLock { () -> (events: [FileSystemEvent], hasMore: Bool) in
                guard isActive else { return ([], false) }
                let events: [FileSystemEvent]
                if pendingEventsByPath.count <= Self.maximumEventsPerDelivery {
                    events = pendingEventsByPath.values.sorted { lhs, rhs in
                        if lhs.eventID != rhs.eventID {
                            return lhs.eventID < rhs.eventID
                        }
                        return lhs.path < rhs.path
                    }
                    pendingEventsByPath.removeAll(keepingCapacity: true)
                } else {
                    let ordered = pendingEventsByPath.values.sorted { lhs, rhs in
                        if lhs.eventID != rhs.eventID {
                            return lhs.eventID < rhs.eventID
                        }
                        return lhs.path < rhs.path
                    }
                    events = Array(ordered.prefix(Self.maximumEventsPerDelivery))
                    for event in events {
                        pendingEventsByPath.removeValue(forKey: event.path)
                    }
                }
                let hasMore = !pendingEventsByPath.isEmpty
                if !hasMore {
                    isDeliveryScheduled = false
                }
                return (events, hasMore)
            }
            guard !delivery.events.isEmpty else { return }
            eventHandler(delivery.events)
            guard delivery.hasMore else { return }
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.flush()
            }
        }
    }

    private static let retainContext: CFAllocatorRetainCallBack = { info in
        guard let info else { return nil }
        _ = Unmanaged<AnyObject>.fromOpaque(info).retain()
        return info
    }

    private static let releaseContext: CFAllocatorReleaseCallBack = { info in
        guard let info else { return }
        Unmanaged<AnyObject>.fromOpaque(info).release()
    }

    private let stateQueue = DispatchQueue(label: "att.fsevents.state", qos: .utility)
    private let callbackQueue = DispatchQueue(label: "att.fsevents.callback", qos: .utility)
    private var stream: FSEventStreamRef?
    private var eventSink: EventSink?
    private var rootPaths: [String] = []
    private var streamConfiguration: StreamConfiguration?
    private var streamSinceWhen: FSEventStreamEventId?

    deinit {
        stop()
    }

    func start(
        roots: [URL],
        configuration: StreamConfiguration = .interactive,
        sinceWhen requestedSinceWhen: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        rootsMayHaveMoved: Bool = false,
        eventHandler: @escaping @MainActor @Sendable ([FileSystemEvent]) -> Void
    ) {
        let paths = roots.map { $0.standardizedFileURL.path }
        guard !paths.isEmpty else { return }

        stateQueue.sync {
            if stream != nil,
               paths == rootPaths,
               configuration == streamConfiguration,
               requestedSinceWhen == streamSinceWhen,
               !resolvedRootsHaveChanged(rootsMayHaveMoved: rootsMayHaveMoved) {
                return
            }

            let isSameRootReconfiguration = stream != nil
                && paths == rootPaths
                && requestedSinceWhen == FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
            var effectiveSinceWhen = requestedSinceWhen
            if isSameRootReconfiguration, let existingStream = stream {
                let latestDeliveredEventID = FSEventStreamGetLatestEventId(existingStream)
                if latestDeliveredEventID != FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                   latestDeliveredEventID > 0 {
                    effectiveSinceWhen = latestDeliveredEventID
                }
            }
            let preservedEvents = stopWithoutLock(preservePendingEvents: isSameRootReconfiguration)

            let sink = EventSink(pathMapper: IndexedPathMapper(rootPaths: paths), eventHandler: eventHandler)
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(sink).toOpaque(),
                retain: Self.retainContext,
                release: Self.releaseContext,
                copyDescription: nil
            )

            let callback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, eventIDs in
                guard let info else { return }
                let sink = Unmanaged<EventSink>.fromOpaque(info).takeUnretainedValue()
                let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
                let flags = UnsafeBufferPointer(start: eventFlags, count: eventCount)
                let ids = UnsafeBufferPointer(start: eventIDs, count: eventCount)
                sink.deliver(FileSystemEvent.events(
                    paths: paths,
                    flags: flags,
                    eventIDs: ids,
                    pathMapper: sink.pathMapper
                ))
            }

            let createdStream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                paths as CFArray,
                effectiveSinceWhen,
                configuration.latency,
                configuration.flags
            )

            guard let createdStream else { return }
            eventSink = sink
            stream = createdStream
            rootPaths = paths
            streamConfiguration = configuration
            streamSinceWhen = requestedSinceWhen
            if !preservedEvents.isEmpty {
                sink.deliver(preservedEvents)
            }
            FSEventStreamSetDispatchQueue(createdStream, callbackQueue)
            guard FSEventStreamStart(createdStream) else {
                _ = stopWithoutLock(preservePendingEvents: false)
                return
            }
        }
    }

    /// A stream reports changes only below the real paths its roots had when it started.
    /// Resolving waits for the volume, so roots that were found stay as they are until an
    /// event says otherwise.
    private func resolvedRootsHaveChanged(rootsMayHaveMoved: Bool) -> Bool {
        guard let pathMapper = eventSink?.pathMapper,
              rootsMayHaveMoved || !pathMapper.unresolvedRootPaths.isEmpty
        else {
            return false
        }
        return IndexedPathMapper(rootPaths: rootPaths) != pathMapper
    }

    func stop() {
        stateQueue.sync {
            _ = stopWithoutLock(preservePendingEvents: false)
        }
    }

    func sinceWhenForTesting() -> FSEventStreamEventId? {
        stateQueue.sync { streamSinceWhen }
    }

    @discardableResult
    private func stopWithoutLock(preservePendingEvents: Bool) -> [FileSystemEvent] {
        guard let stream else { return [] }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        callbackQueue.sync {}
        let preservedEvents: [FileSystemEvent]
        if preservePendingEvents {
            preservedEvents = eventSink?.drainPendingEventsAndInvalidate() ?? []
        } else {
            eventSink?.invalidate()
            preservedEvents = []
        }
        FSEventStreamRelease(stream)
        self.stream = nil
        eventSink = nil
        rootPaths = []
        streamConfiguration = nil
        streamSinceWhen = nil
        return preservedEvents
    }
}

protocol FSEventHistoryReplayCancellable: AnyObject, Sendable {
    func cancel()
}

enum FSEventHistoryReplayCompletion: String, Sendable, Equatable {
    case completed
    case failed
    case timedOut
}

protocol FSEventHistoryReplaySource: AnyObject, Sendable {
    @discardableResult
    func replay(
        roots: [URL],
        sinceEventID: FSEventStreamEventId,
        timeout: TimeInterval,
        eventHandler: @escaping @Sendable ([FileSystemEvent]) -> Void,
        completion: @escaping @Sendable (FSEventHistoryReplayCompletion) -> Void
    ) -> FSEventHistoryReplayCancellable?
}

final class FSEventStreamHistoryReplaySource: FSEventHistoryReplaySource {
    func replay(
        roots: [URL],
        sinceEventID: FSEventStreamEventId,
        timeout: TimeInterval = 30,
        eventHandler: @escaping @Sendable ([FileSystemEvent]) -> Void,
        completion: @escaping @Sendable (FSEventHistoryReplayCompletion) -> Void
    ) -> FSEventHistoryReplayCancellable? {
        let session = FSEventHistoryReplaySession(
            roots: roots,
            sinceEventID: sinceEventID,
            timeout: timeout,
            eventHandler: eventHandler,
            completion: completion
        )
        guard session.start() else { return nil }
        return session
    }
}

enum FSEventReconciliationAction: Equatable, Sendable {
    case reconcile(paths: [String], baselineEventID: UInt64)
    case upToDate(baselineEventID: UInt64)
    case fullReconcile(paths: [String]?, baselineEventID: UInt64)
}

final class FSEventReconciliationCoordinator: @unchecked Sendable {
    private let cursorStore: FSEventCursorStore
    private let replaySource: FSEventHistoryReplaySource
    private let timeout: TimeInterval
    private let currentEventID: @Sendable () -> UInt64

    init(
        cursorStore: FSEventCursorStore = .default,
        replaySource: FSEventHistoryReplaySource = FSEventStreamHistoryReplaySource(),
        timeout: TimeInterval = 30,
        currentEventID: @escaping @Sendable () -> UInt64 = { UInt64(FSEventsGetCurrentEventId()) }
    ) {
        self.cursorStore = cursorStore
        self.replaySource = replaySource
        self.timeout = timeout
        self.currentEventID = currentEventID
    }

    @discardableResult
    func reconcile(
        roots: [URL],
        exclusions: FileExclusionRules = FileExclusionRules(),
        completion: @escaping @MainActor @Sendable (FSEventReconciliationAction) -> Void
    ) -> FSEventHistoryReplayCancellable? {
        let rootPaths = roots.map { $0.standardizedFileURL.path }
        guard !rootPaths.isEmpty else {
            Task { @MainActor in completion(.upToDate(baselineEventID: currentEventID())) }
            return nil
        }

        let cursors = cursorStore.eventIDs(for: rootPaths)
        guard cursors.count == rootPaths.count, let sinceEventID = cursors.values.min(), sinceEventID > 0 else {
            let baselineEventID = currentEventID()
            Task { @MainActor in
                completion(.fullReconcile(paths: nil, baselineEventID: baselineEventID))
            }
            return nil
        }

        let collector = FSEventHistoryReplayCollector(
            rootPaths: rootPaths,
            exclusions: exclusions,
            baselineEventID: sinceEventID
        )
        guard let session = replaySource.replay(
            roots: roots,
            sinceEventID: FSEventStreamEventId(sinceEventID),
            timeout: timeout,
            eventHandler: { [cursorStore] events in
                if events.contains(where: \.eventIDsWrapped) {
                    cursorStore.invalidate(roots: rootPaths)
                }
                collector.ingest(events)
            },
            completion: { [currentEventID] result in
                let action = collector.action(completion: result, currentEventID: currentEventID())
                Task { @MainActor in
                    completion(action)
                }
            }
        ) else {
            let baselineEventID = currentEventID()
            Task { @MainActor in
                completion(.fullReconcile(paths: nil, baselineEventID: baselineEventID))
            }
            return nil
        }

        return session
    }
}

private final class FSEventHistoryReplayCollector: @unchecked Sendable {
    private static let maximumHistoricalReconciliationPaths = 5_000

    private let rootMatcher: FSEventRootMatcher
    private let rootPaths: [String]
    private let exclusions: FileExclusionRules
    private var exclusionEvaluator: ((String, Bool) -> FileExclusionRules.Decision)?
    private let activeExclusionPatterns: Set<String>
    private let usesKnownExclusionFastPath: Bool
    private let lock = NSLock()
    private var reconciliationPaths = Set<String>()
    private var fallbackRootPaths = Set<String>()
    private var requiresGlobalFallback = false
    private var invalidatedEntireStream = false
    private var sawHistoryDone = false
    private var replayBaselineEventID: UInt64
    private var rawEventCount = 0
    private var droppedExcludedEventCount = 0
    private var recursiveEventCount = 0

    init(rootPaths: [String], exclusions: FileExclusionRules, baselineEventID: UInt64) {
        let rootMatcher = FSEventRootMatcher(rootPaths: rootPaths)
        self.rootMatcher = rootMatcher
        self.rootPaths = rootMatcher.rootPaths
        self.exclusions = exclusions
        replayBaselineEventID = baselineEventID
        activeExclusionPatterns = Set(exclusions.patterns)
        usesKnownExclusionFastPath = FSEventDefaultExclusionPolicy.matches(exclusions.patterns)
    }

    func ingest(_ events: [FileSystemEvent]) {
        lock.lock()
        defer { lock.unlock() }

        rawEventCount += events.count

        for event in events {
            replayBaselineEventID = max(replayBaselineEventID, UInt64(event.eventID))
            if event.historyReplayCompleted {
                sawHistoryDone = true
                if !event.historyIsUnsafe {
                    continue
                }
            }

            if requiresGlobalFallback {
                if event.invalidatesEntireStream {
                    invalidatedEntireStream = true
                }
                continue
            }

            if event.invalidatesEntireStream {
                invalidatedEntireStream = true
                fallbackRootPaths.formUnion(rootPaths)
                continue
            }

            guard let rootPath = matchingRoot(for: event.path) else {
                requiresGlobalFallback = true
                continue
            }

            if event.historyIsUnsafe {
                fallbackRootPaths.insert(rootPath)
                continue
            }

            // MustScanSubDirs describes this directory's subtree, even when
            // historical events omit ItemIsDir. Only unsafe history requires
            // expanding the repair to the watched root.
            if event.requiresRecursiveRescan {
                recursiveEventCount += 1
            }
            let isDirectory = event.itemIsDirectory || event.requiresRecursiveRescan
            let decision: FileExclusionRules.Decision
            if usesKnownExclusionFastPath {
                if FSEventIndexFilter.isKnownExcludedEventPath(
                    FSEventIndexFilter.relativeEventPath(event.path, within: rootPath),
                    activePatterns: activeExclusionPatterns,
                    isDirectory: isDirectory
                ) {
                    droppedExcludedEventCount += 1
                    continue
                }
                decision = .index
            } else {
                decision = exclusionDecision(for: event)
            }
            guard decision != .prune else {
                droppedExcludedEventCount += 1
                continue
            }

            reconciliationPaths.insert(reconciliationScope(for: event, rootPath: rootPath, decision: decision))

            guard reconciliationPaths.count < Self.maximumHistoricalReconciliationPaths else {
                let collapsedParentScopes = Set(reconciliationPaths.map {
                    parentScope(for: $0, rootPath: matchingRoot(for: $0) ?? rootPath)
                })
                let collapsedPaths = Set(Self.collapsedPaths(collapsedParentScopes))
                if collapsedPaths.count < Self.maximumHistoricalReconciliationPaths {
                    reconciliationPaths = collapsedPaths
                } else {
                    reconciliationPaths.removeAll(keepingCapacity: false)
                    requiresGlobalFallback = true
                }
                continue
            }
        }
    }

    func action(completion: FSEventHistoryReplayCompletion, currentEventID: UInt64) -> FSEventReconciliationAction {
        lock.lock()
        let action: FSEventReconciliationAction
        let collapsedScopeCount: Int
        let keptScopeCount = reconciliationPaths.count + fallbackRootPaths.count
        let loggedRawEventCount = rawEventCount
        let loggedDroppedExcludedEventCount = droppedExcludedEventCount
        let loggedRequiresGlobalFallback = requiresGlobalFallback
        let loggedRecursiveEventCount = recursiveEventCount
        let loggedFallbackRootCount = fallbackRootPaths.count
        let loggedInvalidatedEntireStream = invalidatedEntireStream
        let loggedSawHistoryDone = sawHistoryDone

        if completion != .completed || !sawHistoryDone {
            action = .fullReconcile(paths: nil, baselineEventID: currentEventID)
            collapsedScopeCount = 0
        } else if requiresGlobalFallback {
            action = .fullReconcile(paths: nil, baselineEventID: currentEventID)
            collapsedScopeCount = 0
        } else if !fallbackRootPaths.isEmpty {
            let paths = Self.collapsedPaths(fallbackRootPaths.union(reconciliationPaths))
            let baselineEventID = invalidatedEntireStream ? currentEventID : replayBaselineEventID
            action = .fullReconcile(paths: paths, baselineEventID: baselineEventID)
            collapsedScopeCount = paths.count
        } else if reconciliationPaths.isEmpty {
            action = .upToDate(baselineEventID: replayBaselineEventID)
            collapsedScopeCount = 0
        } else {
            let paths = Self.collapsedPaths(reconciliationPaths)
            action = .reconcile(paths: paths, baselineEventID: replayBaselineEventID)
            collapsedScopeCount = paths.count
        }
        lock.unlock()

        DiagnosticLogger.shared.log(
            category: "fsevents",
            event: "fsevents.reconciliationFiltered",
            fields: [
                "rawEventCount": .publicInt(loggedRawEventCount),
                "droppedExcludedEventCount": .publicInt(loggedDroppedExcludedEventCount),
                "keptScopeCount": .publicInt(keptScopeCount),
                "collapsedScopeCount": .publicInt(collapsedScopeCount),
                "requiresGlobalFallback": .publicBool(loggedRequiresGlobalFallback),
                "recursiveEventCount": .publicInt(loggedRecursiveEventCount),
                "fallbackRootCount": .publicInt(loggedFallbackRootCount),
                "streamInvalidated": .publicBool(loggedInvalidatedEntireStream),
                "sawHistoryDone": .publicBool(loggedSawHistoryDone),
                "replayCompletion": .publicString(completion.rawValue)
            ]
        )

        return action
    }

    private func matchingRoot(for path: String) -> String? {
        rootMatcher.matchingRoot(for: path)
    }

    private func exclusionDecision(for event: FileSystemEvent) -> FileExclusionRules.Decision {
        let evaluator: (String, Bool) -> FileExclusionRules.Decision
        if let exclusionEvaluator {
            evaluator = exclusionEvaluator
        } else {
            let newEvaluator = exclusions.makeDecisionEvaluator(roots: rootPaths)
            exclusionEvaluator = newEvaluator
            evaluator = newEvaluator
        }

        let isDirectory = event.itemIsDirectory || event.requiresRecursiveRescan
        let decision = evaluator(event.path, isDirectory)
        guard decision == .prune, !isDirectory else { return decision }

        let directoryDecision = evaluator(event.path, true)
        return directoryDecision == .index ? directoryDecision : decision
    }

    private func reconciliationScope(
        for event: FileSystemEvent,
        rootPath: String,
        decision: FileExclusionRules.Decision
    ) -> String {
        let path = event.path
        guard path != rootPath else { return rootPath }

        if event.itemIsDirectory || event.requiresRecursiveRescan || decision == .skipButDescend {
            return path
        }

        if event.itemChangeRequiresDirectoryScope {
            return parentScope(for: path, rootPath: rootPath)
        }

        return path
    }

    private func parentScope(for path: String, rootPath: String) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        if rootPath == "/" {
            return parent.isEmpty ? "/" : parent
        }
        guard parent != "/", parent == rootPath || parent.hasPrefix(rootPath + "/") else {
            return rootPath
        }
        return parent
    }

    private static func collapsedPaths(_ paths: Set<String>) -> [String] {
        FSEventPathScopeIndex.collapse(paths)
    }
}

private final class FSEventHistoryReplaySession: FSEventHistoryReplayCancellable, @unchecked Sendable {
    private static let retainContext: CFAllocatorRetainCallBack = { info in
        guard let info else { return nil }
        _ = Unmanaged<AnyObject>.fromOpaque(info).retain()
        return info
    }

    private static let releaseContext: CFAllocatorReleaseCallBack = { info in
        guard let info else { return }
        Unmanaged<AnyObject>.fromOpaque(info).release()
    }

    private let queue = DispatchQueue(label: "att.fsevents.history", qos: .utility)
    private let roots: [URL]
    private let pathMapper: IndexedPathMapper
    private let sinceEventID: FSEventStreamEventId
    private let timeout: TimeInterval
    private let eventHandler: @Sendable ([FileSystemEvent]) -> Void
    private let completion: @Sendable (FSEventHistoryReplayCompletion) -> Void
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var timeoutWorkItem: DispatchWorkItem?
    private var didFinish = false

    init(
        roots: [URL],
        sinceEventID: FSEventStreamEventId,
        timeout: TimeInterval,
        eventHandler: @escaping @Sendable ([FileSystemEvent]) -> Void,
        completion: @escaping @Sendable (FSEventHistoryReplayCompletion) -> Void
    ) {
        self.roots = roots
        pathMapper = IndexedPathMapper(rootPaths: roots.map { $0.standardizedFileURL.path })
        self.sinceEventID = sinceEventID
        self.timeout = timeout
        self.eventHandler = eventHandler
        self.completion = completion
    }

    deinit {
        cancel()
    }

    func start() -> Bool {
        let paths = roots.map { $0.standardizedFileURL.path }
        guard !paths.isEmpty else { return false }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: Self.retainContext,
            release: Self.releaseContext,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, eventIDs in
            guard let info else { return }
            let session = Unmanaged<FSEventHistoryReplaySession>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            let flags = UnsafeBufferPointer(start: eventFlags, count: eventCount)
            let ids = UnsafeBufferPointer(start: eventIDs, count: eventCount)
            session.handle(FileSystemEvent.events(
                paths: paths,
                flags: flags,
                eventIDs: ids,
                pathMapper: session.pathMapper
            ))
        }

        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes)
            | UInt32(kFSEventStreamCreateFlagFileEvents)
            | UInt32(kFSEventStreamCreateFlagNoDefer)

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            sinceEventID,
            0.05,
            flags
        ) else {
            return false
        }

        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.finish(.timedOut)
        }

        lock.lock()
        self.stream = stream
        self.timeoutWorkItem = timeoutWorkItem
        lock.unlock()

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            finish(.failed, notifiesCompletion: false)
            return false
        }

        queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)

        return true
    }

    func cancel() {
        finish(.failed, notifiesCompletion: false)
    }

    private func handle(_ events: [FileSystemEvent]) {
        guard !events.isEmpty else { return }
        let isFinished = lock.withLock { didFinish }
        guard !isFinished else { return }
        eventHandler(events)
        if events.contains(where: \.historyReplayCompleted) {
            finish(.completed)
        }
    }

    private func finish(_ result: FSEventHistoryReplayCompletion, notifiesCompletion: Bool = true) {
        let streamToClose: FSEventStreamRef?
        let timeoutToCancel: DispatchWorkItem?
        lock.lock()
        if didFinish {
            lock.unlock()
            return
        }
        didFinish = true
        streamToClose = stream
        stream = nil
        timeoutToCancel = timeoutWorkItem
        timeoutWorkItem = nil
        lock.unlock()

        timeoutToCancel?.cancel()
        if let streamToClose {
            FSEventStreamStop(streamToClose)
            FSEventStreamInvalidate(streamToClose)
            FSEventStreamRelease(streamToClose)
        }

        if notifiesCompletion {
            completion(result)
        }
    }
}

final class FSEventCursorStore: @unchecked Sendable {
    static let `default` = FSEventCursorStore(url: defaultURL())

    /// The cursors that belong to the index stored in `dataDirectory`.
    static func store(inDataDirectory dataDirectory: URL) -> FSEventCursorStore {
        let url = dataDirectory.appendingPathComponent(defaultURL().lastPathComponent, isDirectory: false)
        return url.standardizedFileURL == `default`.url.standardizedFileURL
            ? .default
            : FSEventCursorStore(url: url)
    }

    private let url: URL
    private let fileManager: FileManager
    private let deferredUpdateInterval: TimeInterval
    private let saveQueue = DispatchQueue(label: "att.fsevents.cursor-save", qos: .utility)
    private let lock = NSLock()
    private var cachedCursors: [String: UInt64]?
    private var pendingUpdates: [String: UInt64] = [:]
    private var pendingSave: DispatchWorkItem?

    init(
        url: URL,
        fileManager: FileManager = .default,
        deferredUpdateInterval: TimeInterval = 30
    ) {
        self.url = url
        self.fileManager = fileManager
        self.deferredUpdateInterval = deferredUpdateInterval
    }

    deinit {
        flushPendingUpdates()
    }

    func eventID(for root: String) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        let key = key(for: root)
        let persisted = load()[key]
        let pending = pendingUpdates[key]
        guard persisted != nil || pending != nil else { return nil }
        return max(persisted ?? 0, pending ?? 0)
    }

    func eventIDs(for roots: [String]) -> [String: UInt64] {
        lock.lock()
        defer { lock.unlock() }

        let cursors = load()
        var result: [String: UInt64] = [:]
        for root in roots {
            let key = key(for: root)
            let persisted = cursors[key]
            let pending = pendingUpdates[key]
            guard persisted != nil || pending != nil else { continue }
            result[root] = max(persisted ?? 0, pending ?? 0)
        }
        return result
    }

    func update(_ latestByRoot: [String: UInt64]) {
        guard !latestByRoot.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        pendingSave?.cancel()
        pendingSave = nil
        var cursors = load()
        merge(pendingUpdates, into: &cursors)
        pendingUpdates.removeAll(keepingCapacity: true)
        for (root, eventID) in latestByRoot {
            let key = key(for: root)
            cursors[key] = max(cursors[key] ?? 0, eventID)
        }
        save(cursors)
    }

    func updateDeferred(_ latestByRoot: [String: UInt64]) {
        guard !latestByRoot.isEmpty else { return }

        lock.lock()
        for (root, eventID) in latestByRoot {
            let key = key(for: root)
            pendingUpdates[key] = max(pendingUpdates[key] ?? 0, eventID)
        }
        guard !pendingUpdates.isEmpty else {
            lock.unlock()
            return
        }
        guard pendingSave == nil else {
            lock.unlock()
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.flushPendingUpdates()
        }
        pendingSave = workItem
        lock.unlock()
        saveQueue.asyncAfter(deadline: .now() + deferredUpdateInterval, execute: workItem)
    }

    func flushPendingUpdates() {
        lock.lock()
        defer { lock.unlock() }

        pendingSave?.cancel()
        pendingSave = nil
        guard !pendingUpdates.isEmpty else { return }

        var cursors = load()
        merge(pendingUpdates, into: &cursors)
        pendingUpdates.removeAll(keepingCapacity: true)
        save(cursors)
    }

    func markBaseline(for roots: [String], eventID: UInt64 = UInt64(FSEventsGetCurrentEventId())) {
        lock.lock()
        defer { lock.unlock() }

        pendingSave?.cancel()
        pendingSave = nil
        var cursors = load()
        merge(pendingUpdates, into: &cursors)
        pendingUpdates.removeAll(keepingCapacity: true)
        for root in roots {
            let key = key(for: root)
            cursors[key] = max(cursors[key] ?? 0, eventID)
            cursors.removeValue(forKey: buildKey(for: root))
        }
        save(cursors)
    }

    /// Records that a fresh index build scans `roots` from `eventID` on. Until
    /// `markBaseline` confirms the saved index, the roots have no cursor, so an
    /// interrupted build leads to a full reconciliation of the older index.
    func beginIndexBuild(for roots: [String], eventID: UInt64) {
        lock.lock()
        defer { lock.unlock() }

        pendingSave?.cancel()
        pendingSave = nil
        var cursors = load()
        merge(pendingUpdates, into: &cursors)
        pendingUpdates.removeAll(keepingCapacity: true)
        for root in roots {
            cursors.removeValue(forKey: key(for: root))
            // A scan checkpoint of an earlier interrupted build may still be resumed.
            let buildKey = buildKey(for: root)
            cursors[buildKey] = min(cursors[buildKey] ?? eventID, eventID)
        }
        save(cursors)
    }

    /// The event ID from which an interrupted build of all `roots` must catch up.
    func interruptedIndexBuildEventID(for roots: [String]) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }

        let cursors = load()
        let eventIDs = roots.compactMap { cursors[buildKey(for: $0)] }
        guard eventIDs.count == roots.count else { return nil }
        return eventIDs.min()
    }

    func invalidate(roots: [String]) {
        guard !roots.isEmpty else { return }

        var rescheduledWorkItem: DispatchWorkItem?
        lock.lock()
        pendingSave?.cancel()
        pendingSave = nil
        var cursors = load()
        for root in roots {
            let key = key(for: root)
            cursors.removeValue(forKey: key)
            cursors.removeValue(forKey: buildKey(for: root))
            pendingUpdates.removeValue(forKey: key)
        }
        save(cursors)
        if !pendingUpdates.isEmpty {
            let workItem = DispatchWorkItem { [weak self] in
                self?.flushPendingUpdates()
            }
            pendingSave = workItem
            rescheduledWorkItem = workItem
        }
        lock.unlock()

        if let rescheduledWorkItem {
            saveQueue.asyncAfter(deadline: .now() + deferredUpdateInterval, execute: rescheduledWorkItem)
        }
    }

    private func merge(_ updates: [String: UInt64], into cursors: inout [String: UInt64]) {
        for (key, eventID) in updates {
            cursors[key] = max(cursors[key] ?? 0, eventID)
        }
    }

    private func load() -> [String: UInt64] {
        if let cachedCursors {
            return cachedCursors
        }
        let loaded: [String: UInt64]
        if let data = try? Data(contentsOf: url),
           let cursors = try? JSONDecoder().decode([String: UInt64].self, from: data) {
            loaded = cursors
        } else {
            loaded = [:]
        }
        cachedCursors = loaded
        return loaded
    }

    private func save(_ cursors: [String: UInt64]) {
        cachedCursors = cursors
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(cursors)
            try data.write(to: url, options: .atomic)
        } catch {
            // FSEvents will fall back to current events if the cursor sidecar cannot be written.
        }
    }

    private func key(for root: String) -> String {
        "root-\(FileRecordStableHash.hash(root))"
    }

    private func buildKey(for root: String) -> String {
        "build-\(FileRecordStableHash.hash(root))"
    }

    private static func defaultURL() -> URL {
        let supportRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return supportRoot
            .appendingPathComponent("AllTheThings", isDirectory: true)
            .appendingPathComponent(InstanceDataDirectory.cursorFileName, isDirectory: false)
    }
}

private enum FileRecordStableHash {
    static func hash(_ value: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}
