import Foundation
import Testing
@testable @_spi(ATTInternal) import ATTCore

@Suite("Instance data directory")
struct InstanceDataDirectoryTests {
    @Test("a second running copy works on its own clone of the index")
    func secondCopyUsesClone() async throws {
        let fileManager = FileManager.default
        let supportRoot = try #require(fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let applicationName = "AllTheThingsTests-\(UUID().uuidString)"
        defer { try? fileManager.removeItem(at: supportRoot.appendingPathComponent(applicationName)) }
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("AllTheThingsTests-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }
        func add(_ name: String) throws -> String {
            let url = root.appendingPathComponent(name)
            try "x".write(to: url, atomically: true, encoding: .utf8)
            return url.path
        }
        func names(_ index: FileIndex) -> [String] {
            index.search(SearchRequest(
                query: "name:Shared", sort: SortSpec(column: .name, ascending: true)
            ), maxResults: 10).results.map(\.record.name)
        }
        func wait(until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < deadline {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Timed out")
        }
        func update(_ index: FileIndex, _ path: String) async throws {
            let done = DispatchSemaphore(value: 0)
            index.update(paths: [path]) { done.signal() }
            try await wait { done.wait(timeout: .now()) == .success }
        }

        var first: InstanceDataDirectory? = InstanceDataDirectory.claim(applicationName: applicationName)
        #expect(first?.name == applicationName)
        #expect(first?.isShared == true)
        _ = try add("Shared1.txt")
        let firstIndex = FileIndex(applicationName: applicationName, loadsSnapshotImmediately: false)
        firstIndex.replaceRootsAndRebuild([root], mode: .fresh)
        try await wait { !firstIndex.currentStats().isIndexing && firstIndex.currentDiagnostics().recordStoreKind == .mapped }
        // This one is only in the journal.
        try await update(firstIndex, try add("Shared2.txt"))
        let cursors = try #require(first?.url).appendingPathComponent(InstanceDataDirectory.cursorFileName)
        try "cursors".write(to: cursors, atomically: true, encoding: .utf8)

        let second = try #require(InstanceDataDirectory.claim(applicationName: applicationName))
        #expect(!second.isShared)
        #expect(second.name.hasPrefix("\(applicationName)/"))
        #expect(second.url == supportRoot.appendingPathComponent(second.name, isDirectory: true))
        #expect(try String(
            contentsOf: second.url.appendingPathComponent(InstanceDataDirectory.cursorFileName), encoding: .utf8
        ) == "cursors")
        let secondIndex = FileIndex(applicationName: second.name)
        #expect(secondIndex.dataDirectoryURL.standardizedFileURL == second.url.standardizedFileURL)
        #expect(names(secondIndex) == ["Shared1.txt", "Shared2.txt"])

        // Each copy saves its own changes, and neither removes those of the other.
        let third = try add("Shared3.txt")
        try await update(secondIndex, third)
        secondIndex.persistSnapshotForTesting()
        #expect(names(.reopenedWithoutScan(applicationName: applicationName)) == ["Shared1.txt", "Shared2.txt"])
        try await update(firstIndex, third)
        #expect(names(.reopenedWithoutScan(applicationName: applicationName)) == ["Shared1.txt", "Shared2.txt", "Shared3.txt"])

        // A copy that quits removes its clone, and one that crashed is cleaned up later.
        var crashed: InstanceDataDirectory? = InstanceDataDirectory.claim(applicationName: applicationName)
        let crashedURL = try #require(crashed?.url)
        crashed = nil
        #expect(fileManager.fileExists(atPath: crashedURL.path))
        let fourth = try #require(InstanceDataDirectory.claim(applicationName: applicationName))
        #expect(!fileManager.fileExists(atPath: crashedURL.path))
        #expect(fileManager.fileExists(atPath: second.url.path))
        fourth.removeIfTemporary()
        #expect(!fileManager.fileExists(atPath: fourth.url.path))
        first?.removeIfTemporary()
        #expect(fileManager.fileExists(atPath: cursors.path))
        first = nil
        #expect(InstanceDataDirectory.claim(applicationName: applicationName)?.isShared == true)

        // A copy that is about to quit still holds the lock for a moment.
        let held = open(cursors.deletingLastPathComponent().appendingPathComponent("instance.lock").path, O_RDWR | O_EXLOCK)
        #expect(held >= 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { close(held) }
        #expect(InstanceDataDirectory.claim(applicationName: applicationName, timeout: 20)?.isShared == true)
    }

    @Test("a copy that cannot have its own folder never shares the one in use")
    func copyWithoutOwnFolderIsRefused() throws {
        let fileManager = FileManager.default
        let supportRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AllTheThingsTests-\(UUID().uuidString)", isDirectory: true)
        let shared = supportRoot.appendingPathComponent("App", isDirectory: true)
        try fileManager.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: supportRoot) }
        // A file in place of the folder for further copies.
        try "x".write(
            to: shared.appendingPathComponent(InstanceDataDirectory.instancesFolderName), atomically: true, encoding: .utf8
        )
        func claim(otherCopyIsRunning: Bool) -> InstanceDataDirectory? {
            InstanceDataDirectory.claim(
                applicationName: "App", otherCopyIsRunning: otherCopyIsRunning, supportRoot: supportRoot
            )
        }
        var first = claim(otherCopyIsRunning: false)
        #expect(first?.isShared == true)
        #expect(claim(otherCopyIsRunning: true) == nil)
        first = nil

        // Without locks, only a copy that runs alone may use the shared folder.
        let lockFile = shared.appendingPathComponent(InstanceDataDirectory.lockFileName)
        try fileManager.removeItem(at: lockFile)
        try fileManager.createDirectory(at: lockFile, withIntermediateDirectories: true)
        #expect(claim(otherCopyIsRunning: true) == nil)
        #expect(claim(otherCopyIsRunning: false)?.isShared == true)
    }
}
