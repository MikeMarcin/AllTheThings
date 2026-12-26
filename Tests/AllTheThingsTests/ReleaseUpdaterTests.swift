@testable import AllTheThings
import Foundation
import Testing

@Suite("Release updater")
struct ReleaseUpdaterTests {
    @Test("automatic updates prefer ZIP and retain DMG fallback")
    func automaticUpdatesPreferZip() {
        #expect(ReleaseUpdater.preferredAssetNameForTesting([
            "AllTheThings.dmg",
            "AllTheThings.tar.gz",
            "AllTheThings.zip"
        ]) == "AllTheThings.zip")
        #expect(ReleaseUpdater.preferredAssetNameForTesting([
            "AllTheThings.tar.gz",
            "AllTheThings.dmg"
        ]) == "AllTheThings.dmg")
    }

    @Test("completed update telemetry merges phase and helper data before clearing pending state")
    @MainActor
    func completedUpdateTelemetryPersistsAcrossRelaunch() throws {
        let suiteName = "ReleaseUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updater = ReleaseUpdater(defaults: defaults)
        let startedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        let completedAt = startedAt.addingTimeInterval(40)
        updater.stagePendingInstallTelemetryForTesting(
            startedAt: startedAt,
            targetVersion: "2.0.0",
            assetName: "AllTheThings.dmg",
            phaseRecord: PendingUpdatePhaseRecord(
                assetType: "dmg",
                downloadDuration: 10,
                preparationDuration: 3,
                validationDuration: 2,
                helperLaunchDuration: 0.1,
                cleanupWarning: true
            )
        )

        let summary = try #require(updater.completePendingInstallTelemetryForTesting(
            currentVersion: "2.0.0",
            completedAt: completedAt,
            receipt: [
                "installMethod": "copy",
                "replacementDuration": "4"
            ]
        ))

        #expect(summary.completedAt == completedAt)
        #expect(summary.targetVersion == "2.0.0")
        #expect(summary.currentVersion == "2.0.0")
        #expect(summary.targetReached)
        #expect(summary.assetName == "AllTheThings.dmg")
        #expect(summary.assetType == "dmg")
        #expect(summary.totalDuration == 40)
        #expect(summary.downloadDuration == 10)
        #expect(summary.preparationDuration == 3)
        #expect(summary.validationDuration == 2)
        #expect(summary.helperLaunchDuration == 0.1)
        #expect(summary.replacementDuration == 4)
        #expect(summary.installMethod == "copy")
        #expect(summary.cleanupWarning == true)
        #expect(ReleaseUpdater.lastUpdateSummary(defaults: defaults) == summary)
        #expect(!updater.hasPendingInstallTelemetryForTesting())
    }

    @Test("legacy pending telemetry remains readable and untrusted receipt fields are ignored")
    @MainActor
    func legacyPendingUpdateTelemetryRemainsReadable() throws {
        let suiteName = "ReleaseUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updater = ReleaseUpdater(defaults: defaults)
        let startedAt = Date(timeIntervalSinceReferenceDate: 2_000)
        updater.stagePendingInstallTelemetryForTesting(
            startedAt: startedAt,
            targetVersion: "3.0.0",
            assetName: "AllTheThings.zip",
            phaseRecord: nil
        )

        let summary = try #require(updater.completePendingInstallTelemetryForTesting(
            currentVersion: "2.9.0",
            completedAt: startedAt.addingTimeInterval(12),
            receipt: [
                "installMethod": "force",
                "replacementDuration": "-1"
            ]
        ))

        #expect(!summary.targetReached)
        #expect(summary.assetType == "zip")
        #expect(summary.totalDuration == 12)
        #expect(summary.downloadDuration == nil)
        #expect(summary.installMethod == nil)
        #expect(summary.replacementDuration == nil)
        #expect(summary.cleanupWarning == nil)
        #expect(ReleaseUpdater.lastUpdateSummary(defaults: defaults) == summary)
    }

    @Test("only the latest completed update summary is retained")
    @MainActor
    func latestCompletedUpdateSummaryReplacesPreviousSummary() throws {
        let suiteName = "ReleaseUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updater = ReleaseUpdater(defaults: defaults)
        let firstStart = Date(timeIntervalSinceReferenceDate: 3_000)
        updater.stagePendingInstallTelemetryForTesting(
            startedAt: firstStart,
            targetVersion: "4.0.0",
            assetName: "AllTheThings.zip",
            phaseRecord: nil
        )
        let first = try #require(updater.completePendingInstallTelemetryForTesting(
            currentVersion: "4.0.0",
            completedAt: firstStart.addingTimeInterval(8)
        ))

        let secondStart = Date(timeIntervalSinceReferenceDate: 4_000)
        updater.stagePendingInstallTelemetryForTesting(
            startedAt: secondStart,
            targetVersion: "4.1.0",
            assetName: "AllTheThings.tar.gz",
            phaseRecord: PendingUpdatePhaseRecord(assetType: "archive")
        )
        let second = try #require(updater.completePendingInstallTelemetryForTesting(
            currentVersion: "4.1.0",
            completedAt: secondStart.addingTimeInterval(6),
            receipt: [
                "installMethod": "move",
                "replacementDuration": "1"
            ]
        ))

        #expect(first.targetVersion == "4.0.0")
        #expect(second.targetVersion == "4.1.0")
        #expect(second.installMethod == "move")
        #expect(ReleaseUpdater.lastUpdateSummary(defaults: defaults) == second)
    }

    @Test("malformed completed update telemetry is ignored")
    func malformedCompletedUpdateTelemetryIsIgnored() throws {
        let suiteName = "ReleaseUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        ReleaseUpdater.setLastUpdateSummaryDataForTesting(Data([0x00, 0x01]), defaults: defaults)

        #expect(ReleaseUpdater.lastUpdateSummary(defaults: defaults) == nil)
    }

    @Test("DMG attach plist retains the mounted device identifier")
    func diskImageAttachPlistRetainsDeviceIdentifier() throws {
        let mountPoint = URL(fileURLWithPath: "/tmp/AllTheThings-Update-Test/mount", isDirectory: true)
        let plist = try plistString([
            "system-entities": [
                ["dev-entry": "/dev/disk42"],
                ["dev-entry": "/dev/disk42s1", "mount-point": mountPoint.path]
            ]
        ])

        let mounted = ReleaseUpdater.mountedDiskImageForTesting(
            attachPlist: plist,
            fallbackMountPoint: URL(fileURLWithPath: "/tmp/fallback", isDirectory: true)
        )
        #expect(mounted.deviceIdentifier == "/dev/disk42s1")
        #expect(mounted.mountPoint == mountPoint)
    }

    @Test("DMG cleanup retries normal detach without force")
    func diskImageCleanupRetriesWithoutForce() {
        let successfulDetach = ReleaseUpdater.detachDiskImageForTesting(
            deviceIdentifier: "/dev/disk42s1",
            mountPoint: URL(fileURLWithPath: "/tmp/AllTheThings-Update-Test/mount", isDirectory: true),
            failuresBeforeSuccess: 2
        )

        #expect(successfulDetach.succeeded)
        #expect(successfulDetach.arguments.count == 3)
        #expect(successfulDetach.arguments.allSatisfy { $0 == ["detach", "/dev/disk42s1", "-quiet"] })
        #expect(successfulDetach.arguments.allSatisfy { !$0.contains("-force") })

        let failedDetach = ReleaseUpdater.detachDiskImageForTesting(
            deviceIdentifier: "/dev/disk43s1",
            mountPoint: URL(fileURLWithPath: "/tmp/AllTheThings-Update-Test/mount", isDirectory: true),
            failuresBeforeSuccess: 3
        )
        #expect(!failedDetach.succeeded)
        #expect(failedDetach.arguments.count == 3)
        #expect(failedDetach.arguments.allSatisfy { !$0.contains("-force") })
    }

    @Test("stale mount cleanup only selects updater-owned temporary directories")
    func staleMountCleanupSelectionIsScoped() throws {
        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AllTheThings-Update-\(UUID().uuidString)", isDirectory: true)
        let mountPoint = workDirectory.appendingPathComponent("mount", isDirectory: true)
        try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: workDirectory)
        }

        let oldDate = Date().addingTimeInterval(-2 * 60 * 60)
        try fileManager.setAttributes(
            [.creationDate: oldDate, .modificationDate: oldDate],
            ofItemAtPath: workDirectory.path
        )

        #expect(ReleaseUpdater.staleUpdateWorkDirectoryForTesting(
            mountPoint: mountPoint,
            now: Date()
        ) == workDirectory.standardizedFileURL)
        #expect(ReleaseUpdater.staleUpdateWorkDirectoryForTesting(
            mountPoint: URL(fileURLWithPath: "/Volumes/AllTheThings", isDirectory: true),
            now: Date()
        ) == nil)
    }

    @Test("install helper moves on the same volume and keeps copy rollback")
    func installHelperContainsFastMoveAndCopyFallback() throws {
        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AllTheThingsTests-Update-Helper-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: workDirectory)
        }

        let contents = try ReleaseUpdater.installHelperContentsForTesting(
            preparedAppURL: workDirectory.appendingPathComponent("New.app", isDirectory: true),
            currentAppURL: workDirectory.appendingPathComponent("Installed.app", isDirectory: true),
            workDirectory: workDirectory
        )

        #expect(contents.contains("/usr/bin/stat -f %d"))
        #expect(contents.contains("move_app \"${new_app}\" \"${app_path}\" \"${installed_identity}\""))
        #expect(contents.contains("/usr/bin/ditto \"${new_app}\" \"${copied_app}\""))
        #expect(contents.contains("replacementDuration="))
        #expect(contents.contains("move_app \"${backup_path}\" \"${app_path}\" \"${previous_identity}\""))
        #expect(!contents.contains("-force"))
        _ = try ReleaseUpdater.runCommandForTesting(
            "/bin/zsh",
            arguments: ["-n", workDirectory.appendingPathComponent("install-update.zsh").path]
        )
    }

    enum UpdateLaunch: CaseIterable {
        case refused, crashes, cannotBeConfirmed, folderInPlaceOfReceipt, startsSlowly, succeeds
        /// It crashes too, but by then another app has taken its place.
        case crashesAfterBeingReplaced
        /// Another app takes the place of the old one before the update is installed.
        case replacedBeforeInstall
        /// The same, but before the old app is moved away.
        case replacedBeforeBackup
        /// Another app appears just as the update is moved, so the update lands inside it.
        case replacedDuringInstall

        var isReplaced: Bool {
            switch self {
            case .crashesAfterBeingReplaced, .replacedBeforeInstall, .replacedBeforeBackup, .replacedDuringInstall: true
            default: false
            }
        }

        var opensUpdate: Bool { self != .cannotBeConfirmed && self != .folderInPlaceOfReceipt }
    }

    @Test("install helper restores the previous app unless the update launches", arguments: UpdateLaunch.allCases)
    func installHelperRestoresPreviousAppUnlessUpdateLaunches(launch: UpdateLaunch) throws {
        let updateStays = launch == .succeeds || launch == .startsSlowly
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("AllTheThingsTests-Update-Rollback-\(UUID().uuidString)", isDirectory: true)
        let workDirectory = directory.appendingPathComponent("work", isDirectory: true)
        let installedApp = directory.appendingPathComponent("Installed.app", isDirectory: true)
        let newApp = workDirectory.appendingPathComponent("New.app", isDirectory: true)
        // A file in place of the receipt's folder makes the receipt impossible to write.
        let receipt = launch == .cannotBeConfirmed
            ? directory.appendingPathComponent("open.zsh/receipt.txt")
            : directory.appendingPathComponent("receipt.txt")
        if launch == .folderInPlaceOfReceipt {
            try fileManager.createDirectory(at: receipt, withIntermediateDirectories: true)
        }
        let opened = directory.appendingPathComponent("opened.txt")
        let opener = directory.appendingPathComponent("open.zsh")
        try fileManager.createDirectory(at: installedApp, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: newApp, withIntermediateDirectories: true)
        defer {
            let stop = Process()
            stop.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            stop.arguments = ["-f", directory.lastPathComponent]
            try? stop.run()
            stop.waitUntilExit()
            try? fileManager.removeItem(at: directory)
        }
        try "old".write(to: installedApp.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        try "new".write(to: newApp.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        let executable = newApp.appendingPathComponent("Contents/MacOS/New")
        try fileManager.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: executable, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
        let launchCommand = switch launch {
        case .refused: "exit 1"
        case .crashes: "\"$1/Contents/MacOS/New\" 1 &"
        case .crashesAfterBeingReplaced:
            "\"$1/Contents/MacOS/New\" 1 & /bin/sleep 0.3; /bin/mv \"$1\" \"$1.moved\"; /bin/mkdir \"$1\"; print -n other > \"$1/version\""
        case .cannotBeConfirmed, .folderInPlaceOfReceipt, .replacedBeforeInstall, .replacedBeforeBackup,
             .replacedDuringInstall: "exit 0"
        case .startsSlowly: "\"$1/Contents/MacOS/New\" 300 &"
        case .succeeds: "/bin/rm '\(receipt.path)'"
        }
        // Records each app it is asked to open. A launched app removes the receipt.
        try """
        #!/bin/zsh
        version=$(<"$1/version")
        print -r -- "${version}" >> '\(opened.path)'
        [[ "${version}" == old ]] && exit 0
        \(launchCommand)
        """.write(to: opener, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)

        let mover = directory.appendingPathComponent("mv.zsh")
        try """
        #!/bin/zsh
        app='\(installedApp.path)'
        replaces_app=0
        if [[ '\(launch)' == replacedBefore* && "$2" == "${app}" && ! -e "${app}.first" ]]; then
            /usr/bin/touch "${app}.first"
            replaces_app=1
        fi
        put_other_app() {
            /bin/mkdir "${app}"
            print -n other > "${app}/version"
        }
        if (( replaces_app )) && [[ '\(launch)' == replacedBeforeBackup ]]; then
            /bin/mv "${app}" "${app}.moved"
            put_other_app
        fi
        if [[ '\(launch)' == replacedDuringInstall && "$3" == "${app}" && ! -e "${app}.first" ]]; then
            /usr/bin/touch "${app}.first"
            put_other_app
        fi
        /bin/mv "$@" || exit 1
        if (( replaces_app )) && [[ '\(launch)' == replacedBeforeInstall ]]; then
            put_other_app
        fi
        """.write(to: mover, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mover.path)

        let exitedProcess = Process()
        exitedProcess.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exitedProcess.run()
        exitedProcess.waitUntilExit()

        let helper = try ReleaseUpdater.writeInstallHelperForTesting(
            preparedAppURL: newApp,
            currentAppURL: installedApp,
            workDirectory: workDirectory,
            receiptURL: receipt,
            exitedProcessIdentifier: exitedProcess.processIdentifier,
            openCommandURL: opener,
            moveCommandURL: mover,
            launchTimeout: 3
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [helper.path]
        try process.run()
        process.waitUntilExit()

        let version = try String(contentsOf: installedApp.appendingPathComponent("version"), encoding: .utf8)
        let openedVersions = ((try? String(contentsOf: opened, encoding: .utf8)) ?? "").split(separator: "\n")
        let leftovers = try fileManager.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains("previous-update") }
        if launch.isReplaced {
            #expect(version == "other")
            #expect(try fileManager.contentsOfDirectory(atPath: installedApp.path) == ["version"])
            #expect(openedVersions == (launch == .crashesAfterBeingReplaced ? ["new"] : []))
            #expect(process.terminationStatus == 1)
            // Without the old app at hand, there is nothing to keep.
            #expect(leftovers.count == (launch == .replacedBeforeBackup ? 0 : 1))
            let backup = launch == .replacedBeforeBackup
                ? directory.appendingPathComponent("Installed.app.moved/version")
                : directory.appendingPathComponent(leftovers.first ?? "").appendingPathComponent("Installed.app/version")
            #expect(try String(contentsOf: backup, encoding: .utf8) == "old")
            return
        }
        #expect(version == (updateStays ? "new" : "old"))
        #expect(openedVersions == (updateStays ? ["new"] : launch.opensUpdate ? ["new", "old"] : ["old"]))
        #expect(process.terminationStatus == (updateStays ? 0 : 1))
        #expect(fileManager.fileExists(atPath: receipt.path) == (launch == .startsSlowly || launch == .folderInPlaceOfReceipt))
        #expect(leftovers.isEmpty)
    }

    @Test("updates that cannot run on this Mac are rejected")
    func incompatibleUpdatesAreRejected() {
        let system = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 1)
        func reason(_ minimum: String?, _ architectures: [Int]) -> UpdateIncompatibility? {
            UpdateIncompatibility.reason(
                minimumSystemVersion: minimum,
                executableArchitectures: architectures,
                systemVersion: system,
                architecture: NSBundleExecutableArchitectureARM64
            )
        }
        let arm = [NSBundleExecutableArchitectureARM64]

        #expect(reason("15.0", arm) == nil)
        #expect(reason("15.4.1", arm) == nil)
        #expect(reason("15", arm) == nil)
        #expect(reason(nil, arm) == nil)
        #expect(reason("15.4.2", arm) == .requiresSystemVersion("15.4.2"))
        #expect(reason("16.0", arm) == .requiresSystemVersion("16.0"))
        #expect(reason("newer", arm) == .requiresSystemVersion("newer"))
        #expect(reason("15.0", [NSBundleExecutableArchitectureX86_64]) == .unsupportedArchitecture)
        #expect(reason("15.0", []) == .unsupportedArchitecture)
    }

    @Test("automatic update checks are due once a day")
    func automaticUpdateChecksAreDueOnceADay() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        #expect(ReleaseUpdater.isAutomaticCheckDue(lastCheckDate: nil, now: now))
        #expect(!ReleaseUpdater.isAutomaticCheckDue(lastCheckDate: now.addingTimeInterval(-86_399), now: now))
        #expect(ReleaseUpdater.isAutomaticCheckDue(lastCheckDate: now.addingTimeInterval(-86_400), now: now))
        #expect(ReleaseUpdater.isAutomaticCheckDue(lastCheckDate: now.addingTimeInterval(3_600), now: now))
    }

    @Test("command runner drains large stdout and stderr")
    func commandRunnerDrainsLargeStdoutAndStderr() throws {
        let script = """
        for i in {1..6000}; do
          print -r -- "stdout-${i}-abcdefghijklmnopqrstuvwxyz"
          print -ru2 -- "stderr-${i}-abcdefghijklmnopqrstuvwxyz"
        done
        """

        let output = try ReleaseUpdater.runCommandForTesting("/bin/zsh", arguments: ["-c", script])

        #expect(output.contains("stdout-6000-abcdefghijklmnopqrstuvwxyz"))
        #expect(output.contains("stderr-6000-abcdefghijklmnopqrstuvwxyz"))
    }

    @Test("failed download removes update work directory")
    func failedDownloadRemovesUpdateWorkDirectory() async throws {
        let fileManager = FileManager.default
        let temporaryPayload = fileManager.temporaryDirectory
            .appendingPathComponent("AllTheThingsTests-Update-Payload-\(UUID().uuidString)", isDirectory: false)
        try "payload".write(to: temporaryPayload, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryPayload)
        }

        let downloadURL = try #require(URL(string: "https://example.test/AllTheThings.zip"))
        let response = try #require(HTTPURLResponse(
            url: downloadURL,
            statusCode: 500,
            httpVersion: nil,
            headerFields: nil
        ))
        let before = updateWorkDirectories()

        do {
            _ = try await ReleaseUpdater.downloadForTesting(
                assetName: "AllTheThings.zip",
                downloadURL: downloadURL
            ) { _ in
                (temporaryPayload, response)
            }
            Issue.record("Expected failed download to throw")
        } catch {
            // Expected path.
        }

        let after = updateWorkDirectories()
        #expect(after.subtracting(before).isEmpty)
    }

    private func updateWorkDirectories() -> Set<String> {
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
        let contents = (try? fileManager.contentsOfDirectory(
            at: temporaryDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        return Set(contents
            .filter { $0.lastPathComponent.hasPrefix("AllTheThings-Update-") }
            .map(\.path))
    }

    private func plistString(_ value: Any) throws -> String {
        let data = try PropertyListSerialization.data(
            fromPropertyList: value,
            format: .xml,
            options: 0
        )
        return String(decoding: data, as: UTF8.self)
    }

    @Test("version comparison orders SemVer prereleases and fails closed on non-numeric tags")
    func versionComparisonOrdersPrereleasesAndFailsClosed() {
        #expect(ReleaseUpdater.releaseIsNewer("v1.2.3", than: "1.2.3-beta.1"))
        #expect(!ReleaseUpdater.releaseIsNewer("v1.2.3-beta.1", than: "1.2.3"))
        #expect(ReleaseUpdater.releaseIsNewer("1.2.3-beta.10", than: "1.2.3-beta.2"))
        #expect(!ReleaseUpdater.releaseIsNewer("1.2.3-beta.2", than: "1.2.3-beta.10"))
        #expect(!ReleaseUpdater.releaseIsNewer("nightly", than: "1.2.3"))
        #expect(!ReleaseUpdater.releaseIsNewer("1.2.3", than: "dev"))
    }

    @Test("update URL validation requires HTTPS with a host")
    func updateURLValidationRequiresHTTPSWithHost() throws {
        #expect(ReleaseUpdater.isValidHTTPSURL(try #require(URL(string: "https://github.com/example/release.dmg"))))
        #expect(!ReleaseUpdater.isValidHTTPSURL(try #require(URL(string: "http://github.com/example/release.dmg"))))
        #expect(!ReleaseUpdater.isValidHTTPSURL(try #require(URL(string: "file:///tmp/release.dmg"))))
        #expect(!ReleaseUpdater.isValidHTTPSURL(try #require(URL(string: "https:///missing-host"))))
    }
}
