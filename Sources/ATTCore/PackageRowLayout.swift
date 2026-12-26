import Foundation

/// One row in the form the package writer stores it.
struct PackageRowFields {
    let id: UInt64
    let path: String
    let name: String
    let normalizedName: String
    let directoryPath: String
    let fileExtension: String
    let sizeBytes: UInt64
    let modifiedTime: TimeInterval
    let createdTime: TimeInterval?
    let isDirectory: Bool
    let isHidden: Bool
    let volumeName: String
    var isVirtual = false
}

extension PackageRowFields {
    /// A package stores only the name of a row that has a parent. The parent may spell
    /// the folder in another Unicode form, and the path lookup must match what is read.
    init(record: FileRecord, parentPath: String?, isVirtual: Bool = false) {
        let directoryPath = parentPath ?? record.directoryPath
        self.init(
            id: record.id,
            path: parentPath.map { MappedRecordStore.join(directory: $0, name: record.name) } ?? record.path,
            name: record.name,
            normalizedName: record.normalizedName,
            directoryPath: directoryPath,
            fileExtension: record.fileExtension,
            sizeBytes: record.sizeBytes,
            modifiedTime: record.modifiedTime,
            createdTime: record.createdTime,
            isDirectory: record.isDirectory,
            isHidden: record.isHidden,
            volumeName: record.volumeName,
            isVirtual: isVirtual
        )
    }
}

/// The records a package is written from: the kept rows of an existing store,
/// followed by newer records.
///
/// The writer reads rows from the store one at a time. An index of millions of
/// files would otherwise need several gigabytes just to be saved.
struct RecordPackageRecordSource {
    let estimatedRecordCount: Int
    fileprivate let base: RecordStore
    /// The records held in memory.
    let appended: [FileRecord]
    private var excludedBaseRows: PackedRowBitSet

    init(records: [FileRecord]) {
        self.init(base: EmptyRecordStore.shared, appended: records, estimatedRecordCount: records.count)
    }

    init(store requestedStore: RecordStore) {
        // As an overlay, only the replaced rows are held in memory.
        let store = requestedStore is ReplacingRecordStore
            ? OverlayRecordStore(base: requestedStore, upserts: [], deletedRows: [])
            : requestedStore
        let estimatedRecordCount = store.storedResultCount ?? store.count
        if let overlay = store as? OverlayRecordStore, Self.supportsRowAccess(overlay.searchBaseStore) {
            self.init(
                base: overlay.searchBaseStore,
                appended: overlay.searchUpserts,
                estimatedRecordCount: estimatedRecordCount
            )
            for row in overlay.deletedBaseRows {
                excludedBaseRows.insert(row)
            }
        } else if Self.supportsRowAccess(store) {
            self.init(base: store, appended: [], estimatedRecordCount: estimatedRecordCount)
        } else {
            var records: [FileRecord] = []
            records.reserveCapacity(estimatedRecordCount)
            store.forEachResultRecord { records.append($0) }
            self.init(records: records)
        }
    }

    private init(base: RecordStore, appended: [FileRecord], estimatedRecordCount: Int) {
        self.base = base
        self.appended = appended
        self.estimatedRecordCount = max(estimatedRecordCount, 0)
        self.excludedBaseRows = PackedRowBitSet(bitCount: base.count)
    }

    /// Everything outside `rootPaths`, plus `records`.
    func replacingSubtrees(atPaths rootPaths: [String], with records: some Collection<FileRecord>) -> Self {
        func isReplaced(_ path: String) -> Bool {
            rootPaths.contains { RootAttributionMatcher.matches(path: path, rootPath: $0) }
        }

        var source = Self(
            base: base,
            appended: appended.filter { !isReplaced($0.path) } + records,
            estimatedRecordCount: estimatedRecordCount + records.count
        )
        source.excludedBaseRows = excludedBaseRows

        guard let mapped = base as? MappedRecordStore else {
            for row in 0..<base.count where isReplaced(base.path(at: row)) {
                source.excludedBaseRows.insert(row)
            }
            return source
        }

        // A stored row follows its parent, so only rows that can start a replaced
        // subtree need their path.
        let rootNames = Set(rootPaths.map { ($0 as NSString).lastPathComponent })
        var replacedRows = PackedRowBitSet(bitCount: mapped.count)
        for row in 0..<mapped.count {
            let parent = mapped.parentRowID(at: row)
            let isReplacedRow: Bool
            if let parent, replacedRows.contains(parent) {
                isReplacedRow = true
            } else if parent == nil || rootNames.contains(mapped.name(at: row)) {
                isReplacedRow = isReplaced(mapped.path(at: row))
            } else {
                isReplacedRow = false
            }
            if isReplacedRow {
                replacedRows.insert(row)
                source.excludedBaseRows.insert(row)
            }
        }
        return source
    }

    fileprivate func includesBaseRow(_ row: Int) -> Bool {
        !excludedBaseRows.contains(row) && base.isResultRow(at: row)
    }

    private static func supportsRowAccess(_ store: RecordStore) -> Bool {
        store is MappedRecordStore || store is HeapPagedRecordStore
    }
}

/// The depth-first row order of a package and each row's parent.
///
/// A node is a source row (base rows first, then appended records) or a virtual
/// directory that connects a row to its indexed root. Only node numbers are held
/// for each row; paths are read when siblings need sorting.
struct PackageRowLayout {
    struct Diagnostics: Equatable, Sendable {
        let sourceRecordCount: Int
        let resultRowCount: Int
        let virtualRowCount: Int
        let ancestorPathProbeCount: Int
    }

    let diagnostics: Diagnostics
    /// The parent of each package row, or -1.
    let parentRows: [Int32]
    private let source: RecordPackageRecordSource
    private let nodes: [Int32]
    private let virtualDirectories: [FileRecord]

    var count: Int { nodes.count }

    init(source: RecordPackageRecordSource, roots: [String]) {
        var builder = PackageRowLayoutBuilder(source: source)
        builder.addAncestors(ofRoots: roots)
        builder.linkRows()
        let nodes = builder.makeDepthFirstOrder()

        var rowsByNode = [Int32](repeating: -1, count: builder.parents.count)
        for (row, node) in nodes.enumerated() {
            rowsByNode[Int(node)] = Int32(row)
        }
        self.parentRows = nodes.map { node in
            let parent = builder.parents[Int(node)]
            return parent < 0 ? -1 : rowsByNode[Int(parent)]
        }
        self.source = source
        self.nodes = nodes
        self.virtualDirectories = builder.virtualDirectories

        let virtualRowCount = nodes.reduce(into: 0) { count, node in
            if Int(node) >= builder.sourceRowCount { count += 1 }
        }
        self.diagnostics = Diagnostics(
            sourceRecordCount: builder.sourceRecordCount,
            resultRowCount: nodes.count - virtualRowCount,
            virtualRowCount: virtualRowCount,
            ancestorPathProbeCount: builder.ancestorPathProbeCount
        )
    }

    /// Pass the parent's path when it is known so it is not rebuilt for each row.
    func fields(at row: Int, parentPath: String?) -> PackageRowFields {
        let node = Int(nodes[row])
        let baseCount = source.base.count
        if node < baseCount {
            if let mapped = source.base as? MappedRecordStore {
                return mapped.packageRowFields(at: node, parentPath: parentPath)
            }
            return PackageRowFields(record: source.base.record(at: node), parentPath: parentPath)
        }
        let appendedIndex = node - baseCount
        if appendedIndex < source.appended.count {
            return PackageRowFields(record: source.appended[appendedIndex], parentPath: parentPath)
        }
        return PackageRowFields(
            record: virtualDirectories[appendedIndex - source.appended.count],
            parentPath: parentPath,
            isVirtual: true
        )
    }
}

private struct PackageRowLayoutBuilder {
    private static let noParent: Int32 = -1
    /// Not part of the package: excluded, superseded, or a duplicate.
    private static let absent: Int32 = -2

    let sourceRowCount: Int
    private(set) var parents: [Int32]
    private(set) var virtualDirectories: [FileRecord] = []
    private(set) var sourceRecordCount = 0
    private(set) var ancestorPathProbeCount = 0

    private let source: RecordPackageRecordSource
    private let mapped: MappedRecordStore?
    private let baseCount: Int
    /// Rows that have no stored path lookup, sorted by path hash.
    private let rowsByPathHash: [(hash: UInt64, node: Int32)]
    private var virtualNodesByPath: [String: Int32] = [:]

    init(source: RecordPackageRecordSource) {
        self.source = source
        mapped = source.base as? MappedRecordStore
        baseCount = source.base.count
        sourceRowCount = baseCount + source.appended.count
        parents = Array(repeating: Self.absent, count: sourceRowCount)

        var rowsByPathHash: [(hash: UInt64, node: Int32)] = []
        rowsByPathHash.reserveCapacity(source.appended.count + (mapped == nil ? baseCount : 0))
        if mapped == nil {
            for row in 0..<baseCount where source.includesBaseRow(row) {
                rowsByPathHash.append((FileRecord.stableID(for: source.base.path(at: row)), Int32(row)))
            }
        }
        for (offset, record) in source.appended.enumerated() {
            rowsByPathHash.append((FileRecord.stableID(for: record.path), Int32(baseCount + offset)))
        }
        rowsByPathHash.sort {
            $0.hash != $1.hash ? $0.hash < $1.hash : $0.node < $1.node
        }
        self.rowsByPathHash = rowsByPathHash
    }

    // MARK: Parents

    /// Roots keep their complete ancestor chain even when the root itself is
    /// already represented by a real row.
    mutating func addAncestors(ofRoots roots: [String]) {
        for root in roots {
            var path = Self.normalizedPath(root)
            while let currentPath = path {
                ancestorPathProbeCount += 1
                if node(forPath: currentPath) == nil {
                    addVirtualDirectory(currentPath)
                }
                path = Self.parentPath(of: currentPath)
            }
        }
    }

    mutating func linkRows() {
        if let mapped {
            linkMappedRows(mapped)
        } else {
            linkRecords(0..<baseCount) { [source] in source.base.record(at: $0) }
        }
        linkRecords(baseCount..<sourceRowCount) { [source, baseCount] in source.appended[$0 - baseCount] }

        for directory in virtualDirectories {
            parents.append(node(forPath: directory.directoryPath) ?? Self.noParent)
        }
    }

    private mutating func linkMappedRows(_ mapped: MappedRecordStore) {
        // Children of a replaced or removed directory all resolve to the same node.
        var replacementParents: [Int: Int32] = [:]
        for row in 0..<baseCount where source.includesBaseRow(row) {
            sourceRecordCount += 1
            guard let parent = mapped.parentRowID(at: row) else {
                let directoryPath = mapped.directoryPath(at: row)
                parents[row] = directoryPath == mapped.path(at: row)
                    ? Self.noParent
                    : parentNode(forDirectoryPath: directoryPath)
                continue
            }
            if source.includesBaseRow(parent) {
                parents[row] = Int32(parent)
            } else if let replacement = replacementParents[parent] {
                parents[row] = replacement
            } else {
                let replacement = parentNode(forDirectoryPath: mapped.path(at: parent))
                replacementParents[parent] = replacement
                parents[row] = replacement
            }
        }
    }

    private mutating func linkRecords(_ nodes: Range<Int>, record: (Int) -> FileRecord) {
        var lastDirectory: (path: String, node: Int32)?
        for node in nodes where node >= baseCount || source.includesBaseRow(node) {
            sourceRecordCount += 1
            let record = record(node)
            if record.directoryPath == record.path {
                parents[node] = Self.noParent
            } else if let lastDirectory, lastDirectory.path == record.directoryPath {
                parents[node] = lastDirectory.node
            } else {
                let parent = parentNode(forDirectoryPath: record.directoryPath)
                lastDirectory = (record.directoryPath, parent)
                parents[node] = parent
            }
        }
    }

    /// Finds the directory's node, adding virtual directories up to the first
    /// ancestor that already exists.
    private mutating func parentNode(forDirectoryPath directoryPath: String) -> Int32 {
        if let node = node(forPath: directoryPath) {
            return node
        }
        var path = Self.normalizedPath(directoryPath)
        while let currentPath = path {
            ancestorPathProbeCount += 1
            guard node(forPath: currentPath) == nil else { break }
            addVirtualDirectory(currentPath)
            path = Self.parentPath(of: currentPath)
        }
        return node(forPath: directoryPath) ?? Self.noParent
    }

    private mutating func addVirtualDirectory(_ path: String) {
        virtualNodesByPath[path] = Int32(sourceRowCount + virtualDirectories.count)
        virtualDirectories.append(Self.virtualDirectoryRecord(path: path))
    }

    private func node(forPath path: String) -> Int32? {
        if let node = storedNode(forPath: path) ?? virtualNodesByPath[path] {
            return node
        }
        // Path hashes cover bytes, but equal names can differ in Unicode form.
        guard !path.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        return storedNode(forPath: path.precomposedStringWithCanonicalMapping)
            ?? storedNode(forPath: path.decomposedStringWithCanonicalMapping)
    }

    private func storedNode(forPath path: String) -> Int32? {
        let hash = FileRecord.stableID(for: path)
        var low = 0
        var high = rowsByPathHash.count
        while low < high {
            let middle = (low + high) / 2
            if rowsByPathHash[middle].hash <= hash {
                low = middle + 1
            } else {
                high = middle
            }
        }
        // The newest record for a path is the last one.
        while low > 0, rowsByPathHash[low - 1].hash == hash {
            low -= 1
            let node = rowsByPathHash[low].node
            if self.path(ofNode: node) == path { return node }
        }
        if let row = mapped?.rowID(forPath: path), source.includesBaseRow(row) {
            return Int32(row)
        }
        return nil
    }

    private func path(ofNode node: Int32) -> String {
        let index = Int(node)
        if index < baseCount { return source.base.path(at: index) }
        if index < sourceRowCount { return source.appended[index - baseCount].path }
        return virtualDirectories[index - sourceRowCount].path
    }

    // MARK: Order

    mutating func makeDepthFirstOrder() -> [Int32] {
        var resortedParents = Set<Int32>()
        while true {
            var children = ChildLists(parents: parents, noParent: Self.noParent)
            let duplicates = sortSiblings(&children, resortedParents: resortedParents)
            guard !duplicates.isEmpty else { return depthFirstOrder(children) }

            // Two spellings of one path can both be present, such as a name in
            // composed and decomposed Unicode. Keep the newest and give it the
            // children of the others, whose own children may then collide.
            for node in parents.indices {
                if let kept = duplicates[parents[node]] {
                    parents[node] = kept
                }
            }
            for (duplicate, kept) in duplicates {
                parents[Int(duplicate)] = Self.absent
                resortedParents.insert(kept)
            }
        }
    }

    /// Sorts each group of siblings by path and returns the nodes that repeat a
    /// sibling's path, each with the node that is kept.
    private func sortSiblings(
        _ children: inout ChildLists,
        resortedParents: Set<Int32>
    ) -> [Int32: Int32] {
        var duplicates: [Int32: Int32] = [:]
        // Mapped rows are already in package order, so only groups that gained
        // another node need their paths.
        let firstUnsortedNode = mapped == nil ? 0 : Int32(baseCount)

        func sort(_ group: inout ArraySlice<Int32>) {
            var siblings = group.map { (path: path(ofNode: $0), node: $0) }
            siblings.sort { $0.path != $1.path ? $0.path < $1.path : $0.node < $1.node }
            var start = 0
            while start < siblings.count {
                var end = start + 1
                while end < siblings.count, siblings[end].path == siblings[start].path { end += 1 }
                if end - start > 1 {
                    let run = siblings[start..<end]
                    let kept = (run.last { Int($0.node) < sourceRowCount } ?? siblings[end - 1]).node
                    for sibling in run where sibling.node != kept {
                        duplicates[sibling.node] = kept
                    }
                }
                start = end
            }
            for (offset, index) in group.indices.enumerated() {
                group[index] = siblings[offset].node
            }
        }

        if children.topLevel.count > 1 {
            sort(&children.topLevel[...])
        }
        for parent in parents.indices {
            let range = children.range(of: parent)
            guard
                range.count > 1,
                resortedParents.contains(Int32(parent))
                    || children.nodes[range].contains(where: { $0 >= firstUnsortedNode })
            else { continue }
            sort(&children.nodes[range])
        }
        return duplicates
    }

    private func depthFirstOrder(_ children: ChildLists) -> [Int32] {
        let nodeCount = children.topLevel.count + children.nodes.count
        var order: [Int32] = []
        order.reserveCapacity(nodeCount)
        var visited = PackedRowBitSet(bitCount: parents.count)
        var pending: [Int32] = []

        func visit(from start: Int32) {
            pending.append(start)
            while let node = pending.popLast() {
                guard visited.insert(Int(node)) else { continue }
                order.append(node)
                pending.append(contentsOf: children.nodes[children.range(of: Int(node))].reversed())
            }
        }

        children.topLevel.forEach(visit)
        if order.count < nodeCount {
            // Records that name each other as parents are not reachable from the top.
            let unreached = parents.indices
                .filter { parents[$0] != Self.absent && !visited.contains($0) }
                .map { (path: path(ofNode: Int32($0)), node: Int32($0)) }
                .sorted { $0.path < $1.path }
            unreached.forEach { visit(from: $0.node) }
        }
        return order
    }

    /// The children of every node, stored in one array.
    private struct ChildLists {
        var topLevel: [Int32] = []
        var nodes: [Int32]
        private var starts: [Int32]

        init(parents: [Int32], noParent: Int32) {
            var starts = [Int32](repeating: 0, count: parents.count + 1)
            for parent in parents where parent >= 0 {
                starts[Int(parent) + 1] += 1
            }
            for index in 1..<starts.count {
                starts[index] += starts[index - 1]
            }
            var nodes = [Int32](repeating: 0, count: Int(starts[parents.count]))
            var next = starts
            for (node, parent) in parents.enumerated() {
                if parent >= 0 {
                    nodes[Int(next[Int(parent)])] = Int32(node)
                    next[Int(parent)] += 1
                } else if parent == noParent {
                    topLevel.append(Int32(node))
                }
            }
            self.nodes = nodes
            self.starts = starts
        }

        func range(of parent: Int) -> Range<Int> {
            Int(starts[parent])..<Int(starts[parent + 1])
        }
    }

    // MARK: Paths

    /// Returns nil for the filesystem root, which never needs a virtual row.
    private static func normalizedPath(_ path: String) -> String? {
        let components = path.split(separator: "/")
        guard !components.isEmpty else { return nil }
        return "/" + components.joined(separator: "/")
    }

    private static func parentPath(of path: String) -> String? {
        guard let separator = path.lastIndex(of: "/"), separator != path.startIndex else { return nil }
        return String(path[..<separator])
    }

    /// `path` is normalized, so its components are split without `URL`, which can
    /// change their Unicode form.
    private static func virtualDirectoryRecord(path: String) -> FileRecord {
        let name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
        return FileRecord(
            id: FileRecord.stableID(for: "att-virtual:\(path)"),
            path: path,
            name: name,
            directoryPath: parentPath(of: path) ?? "/",
            fileExtension: FuzzyMatcher.normalize((name as NSString).pathExtension),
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
}
