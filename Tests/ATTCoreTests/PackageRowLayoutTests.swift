import Foundation
import Testing
@testable import ATTCore

@Suite("Package row layout")
struct PackageRowLayoutTests {
    private static let root = "/workspace/project"

    @Test("a package holds the same rows whichever store it is written from", arguments: 0..<12)
    func packageMatchesModelForEveryStore(seed: Int) throws {
        var random = SeededRandom(state: UInt64(seed) &+ 1)
        let initial = Self.randomRecords(count: 220, using: &random)
        let roots = [Self.root, "\(Self.root)/d1/d2", "/other"]

        try withTemporaryDirectory { directory in
            let mapped = try write(RecordPackageRecordSource(records: initial), roots: roots, in: directory)
            expect(mapped, holds: initial, roots: roots)
            let heap = HeapPagedRecordStore(records: initial, buildsPathIndex: false)
            expect(
                try write(RecordPackageRecordSource(store: heap), roots: roots, in: directory),
                holds: initial,
                roots: roots
            )

            // Deletions leave children without their directory, and upserts replace
            // directories, add to existing ones and create new ones.
            let deleted = initial.filter { _ in random.next(below: 6) == 0 }.map(\.path)
            let upserts = Self.randomRecords(count: 60, size: 7, using: &random)
            var changed = Dictionary(uniqueKeysWithValues: initial.map { ($0.path, $0) })
            deleted.forEach { changed[$0] = nil }
            upserts.forEach { changed[$0.path] = $0 }

            for base in [mapped as RecordStore, HeapPagedRecordStore(records: initial)] {
                let overlay = OverlayRecordStore(
                    base: base,
                    upserts: upserts,
                    deletedRows: Set(deleted.compactMap { base.rowID(forPath: $0) })
                )
                expect(
                    try write(RecordPackageRecordSource(store: overlay), roots: roots, in: directory),
                    holds: Array(changed.values),
                    roots: roots
                )

                for store in [base, overlay] {
                    let replaced = (0..<store.count)
                        .filter { store.isResultRow(at: $0) && random.next(below: 5) == 0 }
                        .map { row in
                            let old = store.record(at: row)
                            return (row, Self.record(old.path, isDirectory: old.isDirectory, size: old.sizeBytes + 1))
                        }
                    let source = RecordPackageRecordSource(store: ReplacingRecordStore(
                        base: store,
                        replacements: Dictionary(uniqueKeysWithValues: replaced)
                    ))
                    #expect(source.appended.count <= replaced.count + store.overlayCount)
                    let records = Dictionary(uniqueKeysWithValues: store.allRecords().map { ($0.path, $0) })
                        .merging(replaced.map { ($0.1.path, $0.1) }) { _, new in new }
                    expect(
                        try write(source, roots: roots, in: directory),
                        holds: Array(records.values),
                        roots: roots
                    )
                }

                let rescannedRoot = "\(Self.root)/d1"
                let rescanned = Self.randomRecords(count: 40, size: 9, using: &random)
                    .filter { $0.path.hasPrefix(rescannedRoot + "/") }
                let merged = changed.values.filter {
                    $0.path != rescannedRoot && !$0.path.hasPrefix(rescannedRoot + "/")
                } + rescanned
                expect(
                    try write(
                        RecordPackageRecordSource(store: overlay)
                            .replacingSubtrees(atPaths: [rescannedRoot], with: rescanned),
                        roots: roots,
                        in: directory
                    ),
                    holds: merged,
                    roots: roots
                )
            }
        }
    }

    @Test("replacing the filesystem root drops every retained row")
    func replacingFilesystemRoot() throws {
        try withTemporaryDirectory { directory in
            let old = [Self.record("/a", isDirectory: true), Self.record("/a/old.txt")]
            let new = [Self.record("/b", isDirectory: true), Self.record("/b/new.txt")]
            let mapped = try write(RecordPackageRecordSource(records: old), roots: ["/"], in: directory)
            expect(
                try write(
                    RecordPackageRecordSource(store: mapped).replacingSubtrees(atPaths: ["/"], with: new),
                    roots: ["/"],
                    in: directory
                ),
                holds: new,
                roots: ["/"]
            )
        }
    }

    @Test("the newest record wins when a path appears twice")
    func newestDuplicateWins() throws {
        try withTemporaryDirectory { directory in
            let records = [
                Self.record("/a", isDirectory: true),
                Self.record("/a/file.txt", size: 1),
                Self.record("/a/file.txt", size: 2),
                Self.record("/a/sub", isDirectory: true),
                Self.record("/a/sub/child.txt"),
                Self.record("/a/sub", isDirectory: true, size: 3)
            ]
            let store = try write(RecordPackageRecordSource(records: records), roots: ["/a"], in: directory)
            expect(store, holds: records, roots: ["/a"])
        }
    }

    @Test("a directory spelled in both Unicode forms becomes one directory")
    func mergesCanonicallyEquivalentDirectories() throws {
        try withTemporaryDirectory { directory in
            let composed = "/a/caf\u{e9}"
            let decomposed = "/a/cafe\u{301}"
            let base = try write(
                RecordPackageRecordSource(records: [
                    Self.record("/a", isDirectory: true),
                    Self.record(composed, isDirectory: true),
                    Self.record("\(composed)/b", isDirectory: true),
                    Self.record("\(composed)/b/one.txt"),
                    Self.record("\(composed)/z.txt")
                ]),
                roots: ["/a"],
                in: directory
            )
            let source = RecordPackageRecordSource(store: base).replacingSubtrees(atPaths: [], with: [
                Self.record(decomposed, isDirectory: true),
                Self.record("\(decomposed)/b", isDirectory: true),
                Self.record("\(decomposed)/b/two.txt"),
                Self.record("\(decomposed)/m.txt")
            ])
            let store = try write(source, roots: ["/a"], in: directory)
            #expect((0..<store.count).map { store.path(at: $0) } == [
                "/a", decomposed, "\(decomposed)/b", "\(decomposed)/b/one.txt", "\(decomposed)/b/two.txt",
                "\(decomposed)/m.txt", "\(decomposed)/z.txt"
            ])
            #expect(store.rowID(forPath: "\(decomposed)/b/one.txt") == 3)
        }
    }

    @Test("a row is found by the path it is read with when its folder is spelled differently")
    func findsRowsOfDifferentlySpelledFolders() throws {
        try withTemporaryDirectory { directory in
            let composed = "/a/caf\u{e9}"
            let store = try write(
                RecordPackageRecordSource(records: [
                    Self.record("/a", isDirectory: true),
                    Self.record(composed, isDirectory: true),
                    Self.record("/a/cafe\u{301}/re\u{301}sume\u{301}.txt")
                ]),
                roots: ["/a"],
                in: directory
            )
            let path = "\(composed)/re\u{301}sume\u{301}.txt"
            #expect(store.path(at: 2).utf8.elementsEqual(path.utf8))
            #expect(store.rowID(forPath: path) == 2)
            // A deletion can name the file the way it was reported, not as it is stored.
            #expect(store.rowID(forPath: "/a/cafe\u{301}/re\u{301}sume\u{301}.txt") == 2)
            #expect(store.rowID(forPath: "\(composed)/r\u{e9}sum\u{e9}.txt") == 2)
            #expect(store.rowID(forPath: "\(composed)/r\u{e9}sum\u{e9}") == nil)
        }
    }

    @Test("an index root is found when it is spelled differently", arguments: ["/caf\u{e9}", "/Volumes/caf\u{e9}"])
    func findsDifferentlySpelledRoots(root: String) throws {
        try withTemporaryDirectory { directory in
            let store = try write(
                RecordPackageRecordSource(records: [
                    Self.record(root, isDirectory: true),
                    Self.record("\(root)/file.txt")
                ]),
                roots: [root],
                in: directory
            )
            let decomposed = root.decomposedStringWithCanonicalMapping
            #expect(store.rowID(forPath: decomposed).map(store.path) == root)
            #expect(store.rowID(forPath: "\(decomposed)/file.txt").map(store.path) == "\(root)/file.txt")
            #expect(store.rowID(forPath: "\(decomposed)/missing.txt") == nil)
        }
    }

    @Test("paths built for many rows equal the stored paths")
    func buildsManyRowPaths() throws {
        var random = SeededRandom(state: 1)
        let records = Self.randomRecords(count: 220, using: &random)
        try withTemporaryDirectory { directory in
            let store = try write(RecordPackageRecordSource(records: records), roots: [Self.root], in: directory)
            var paths = RowPathBuilder(store: store)
            for row in (0..<store.count).reversed() { #expect(paths.path(at: row) == store.path(at: row)) }
        }
    }

    @Test("a temporary posting index leaves no file behind")
    func temporaryPostingsLeaveNoFile() throws {
        let name = "att-test-postings-\(UUID().uuidString)"
        let postings = try #require(try MappedIntPostingIndex.build(from: [1: [2, 3], 7: [4]], temporaryName: name))
        #expect(postings.keyCount == 2)
        #expect(postings.postingCount == 3)
        let files = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())
        #expect(!files.contains { $0.hasPrefix(name) })
    }

    @Test("every store finds the start of a name that ends in combining marks")
    func storesMatchCombiningMarks() throws {
        try withTemporaryDirectory { directory in
            let record = Self.record("/a/हिन्दी.txt")
            let heap = HeapPagedRecordStore(records: [record], buildsPathIndex: false)
            let mapped = try write(RecordPackageRecordSource(records: [record]), roots: [], in: directory)
            let overlay = OverlayRecordStore(base: EmptyRecordStore.shared, upserts: [record], deletedRows: [])
            let replacing = ReplacingRecordStore(base: heap, replacements: [0: record])
            for store in [heap, mapped, overlay, replacing] as [RecordStore] {
                let row = try #require((0..<store.count).first { store.path(at: $0) == record.path })
                #expect(store.normalizedName(at: row, contains: "हिन्द"))
                #expect(store.normalizedName(at: row, contains: Array("हिन्द".utf8)))
                #expect(!store.normalizedName(at: row, contains: Array("हिन्दू".utf8)))
            }
        }
    }

    @Test("empty sources still write their roots")
    func emptySource() throws {
        try withTemporaryDirectory { directory in
            expect(try write(RecordPackageRecordSource(records: []), roots: ["/a/b"], in: directory), holds: [], roots: ["/a/b"])
            expect(try write(RecordPackageRecordSource(store: EmptyRecordStore.shared), roots: [], in: directory), holds: [], roots: [])
        }
    }

    // MARK: Support

    /// Compares a package with a direct model: every path and its ancestors,
    /// sorted by path components.
    private func expect(
        _ store: MappedRecordStore,
        holds records: [FileRecord],
        roots: [String],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let recordsByPath = Dictionary(records.map { ($0.path, $0) }) { _, newest in newest }
        var paths = Set(recordsByPath.keys)
        for path in roots + recordsByPath.keys {
            var parent = path == "/" ? "" : (roots.contains(path) ? path : Self.parent(of: path))
            while !parent.isEmpty, parent != "/" {
                paths.insert(parent)
                parent = Self.parent(of: parent)
            }
        }
        let expectedPaths = paths.sorted {
            $0.split(separator: "/").lexicographicallyPrecedes($1.split(separator: "/"))
        }
        let actualPaths = (0..<store.count).map { store.path(at: $0) }
        #expect(actualPaths == expectedPaths, sourceLocation: sourceLocation)
        guard actualPaths == expectedPaths else { return }

        for (row, path) in expectedPaths.enumerated() {
            #expect(store.isVirtual(at: row) == (recordsByPath[path] == nil), sourceLocation: sourceLocation)
            #expect(store.rowID(forPath: path) == row, sourceLocation: sourceLocation)
            if let record = recordsByPath[path] {
                #expect(store.record(at: row) == record, sourceLocation: sourceLocation)
            }
            let parent = Self.parent(of: path)
            #expect(store.parentRowID(at: row).map { expectedPaths[$0] } == (paths.contains(parent) ? parent : nil))
            let subtree = expectedPaths.indices.filter { expectedPaths[$0] == path || expectedPaths[$0].hasPrefix(path + "/") }
            #expect(store.subtreeEnd(at: row) == subtree.last.map { $0 + 1 }, sourceLocation: sourceLocation)
            let ownRoot = roots
                .filter { RootAttributionMatcher.matches(path: path, rootPath: $0) }
                .max { $0.count < $1.count }
            #expect(store.rootPath(at: row) == ownRoot, sourceLocation: sourceLocation)
        }
        #expect(store.storedResultCount == recordsByPath.count, sourceLocation: sourceLocation)
        let rootFileCounts = store.storedRootAttribution?.roots.map(\.trackedFileCount) ?? []
        #expect(rootFileCounts == roots.map { root in
            expectedPaths.indices.filter { row in
                store.rootPath(at: row) == root && recordsByPath[expectedPaths[row]]?.isDirectory == false
            }.count
        }, sourceLocation: sourceLocation)
    }

    private func write(
        _ source: RecordPackageRecordSource,
        roots: [String],
        in directory: URL
    ) throws -> MappedRecordStore {
        let url = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try MappedRecordStore.writePackage(
            recordSource: source,
            roots: roots,
            exclusionPatterns: [],
            packageURL: url
        )
        return try MappedRecordStore(packageURL: url)
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AllTheThings-RowLayout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    /// Unique paths in a small name space, so directories often collide with
    /// earlier records, are missing, or have names that sort around "/".
    private static func randomRecords(count: Int, size: UInt64 = 0, using random: inout SeededRandom) -> [FileRecord] {
        let directories = ["d1", "d2", "d1.x", "d1 b", ".hid", "d\u{e9}"]
        let files = ["a.txt", "B.swift", "é.md", "z", ".env", "日本.txt"]
        var records: [String: FileRecord] = [:]
        for _ in 0..<count {
            var path = random.next(below: 8) == 0 ? "/elsewhere" : root
            for _ in 0..<random.next(below: 5) {
                path += "/" + directories[random.next(below: directories.count)]
            }
            let isDirectory = random.next(below: 3) == 0
            if !isDirectory {
                path += "/" + files[random.next(below: files.count)]
            }
            records[path] = record(path, isDirectory: isDirectory, size: size + UInt64(random.next(below: 100)))
        }
        return records.keys.sorted { FileRecord.stableID(for: $0) < FileRecord.stableID(for: $1) }.map { records[$0]! }
    }

    private static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    private static func record(_ path: String, isDirectory: Bool = false, size: UInt64 = 0) -> FileRecord {
        let name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
        return FileRecord(
            id: FileRecord.stableID(for: path),
            path: path,
            name: name,
            directoryPath: parent(of: path),
            fileExtension: isDirectory ? "" : (name as NSString).pathExtension.lowercased(),
            sizeBytes: size,
            modifiedTime: TimeInterval(size),
            createdTime: size % 2 == 0 ? nil : 7,
            isDirectory: isDirectory,
            isHidden: name.hasPrefix("."),
            volumeName: size % 3 == 0 ? "Data" : "Disk",
            normalizedName: FuzzyMatcher.normalize(name),
            normalizedPath: FuzzyMatcher.normalize(path)
        )
    }
}

private struct SeededRandom {
    var state: UInt64

    mutating func next(below bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
}
