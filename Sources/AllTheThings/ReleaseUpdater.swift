import AppKit
import ATTCore
import Darwin
import Foundation
import Security

struct PendingUpdatePhaseRecord: Codable, Equatable, Sendable {
    let assetType: String
    var downloadDuration: TimeInterval?
    var preparationDuration: TimeInterval?
    var validationDuration: TimeInterval?
    var helperLaunchDuration: TimeInterval?
    var cleanupWarning: Bool?

    init(
        assetType: String,
        downloadDuration: TimeInterval? = nil,
        preparationDuration: TimeInterval? = nil,
        validationDuration: TimeInterval? = nil,
        helperLaunchDuration: TimeInterval? = nil,
        cleanupWarning: Bool? = nil
    ) {
        self.assetType = assetType
        self.downloadDuration = downloadDuration
        self.preparationDuration = preparationDuration
        self.validationDuration = validationDuration
        self.helperLaunchDuration = helperLaunchDuration
        self.cleanupWarning = cleanupWarning
    }
}

struct LastUpdateSummary: Codable, Equatable, Sendable {
    let completedAt: Date
    let targetVersion: String
    let currentVersion: String
    let targetReached: Bool
    let assetName: String
    let assetType: String?
    let totalDuration: TimeInterval
    let downloadDuration: TimeInterval?
    let preparationDuration: TimeInterval?
    let validationDuration: TimeInterval?
    let helperLaunchDuration: TimeInterval?
    let replacementDuration: TimeInterval?
    let installMethod: String?
    let cleanupWarning: Bool?
}

/// Why a downloaded app cannot run on this Mac.
enum UpdateIncompatibility: Equatable, Sendable {
    case requiresSystemVersion(String)
    case unsupportedArchitecture

    static var currentArchitecture: Int {
#if arch(arm64)
        NSBundleExecutableArchitectureARM64
#else
        NSBundleExecutableArchitectureX86_64
#endif
    }

    static func reason(
        minimumSystemVersion: String?,
        executableArchitectures: [Int],
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        architecture: Int = currentArchitecture
    ) -> UpdateIncompatibility? {
        if let minimumSystemVersion {
            var required = minimumSystemVersion.split(separator: ".").map { Int($0) ?? .max }
            required += Array(repeating: 0, count: max(3 - required.count, 0))
            let current = [systemVersion.majorVersion, systemVersion.minorVersion, systemVersion.patchVersion]
            if current.lexicographicallyPrecedes(required.prefix(3)) {
                return .requiresSystemVersion(minimumSystemVersion)
            }
        }
        return executableArchitectures.contains(architecture) ? nil : .unsupportedArchitecture
    }
}

@MainActor
final class ReleaseUpdater {
    static let shared = ReleaseUpdater()

    private enum DefaultsKey {
        static let automaticallyCheck = "ATTAutomaticallyCheckForUpdates"
        static let lastCheckDate = "ATTLastUpdateCheckDate"
        static let skippedReleaseTag = "ATTSkippedReleaseTag"
        static let installStartedAt = "ATTUpdateInstallStartedAt"
        static let installTargetVersion = "ATTUpdateInstallTargetVersion"
        static let installAssetName = "ATTUpdateInstallAssetName"
        static let pendingPhaseRecord = "ATTUpdatePendingPhaseRecordV1"
        static let lastUpdateSummary = "ATTLastUpdateSummaryV1"
    }

    private enum UpdateError: LocalizedError {
        case noPublishedReleases
        case unexpectedStatusCode(Int)
        case missingResponse
        case unsupportedAsset(String)
        case appBundleNotFound
        case missingBundleIdentifier(URL)
        case mismatchedBundleIdentifier(expected: String, actual: String)
        case downloadedAppIsNotNewer(downloaded: String, current: String)
        case incompatibleApp(UpdateIncompatibility)
        case invalidURL(URL)
        case downloadFailed(Int)
        case commandFailed(command: String, status: Int32, output: String)
        case codeSignatureInvalid(URL, OSStatus)
        case installPathNotWritable(URL)
        case installedAppChanged(URL)
        case helperLaunchFailed(Error)

        var errorDescription: String? {
            switch self {
            case .noPublishedReleases:
                return "No published releases are available yet."
            case .unexpectedStatusCode(let statusCode):
                return "GitHub returned HTTP \(statusCode)."
            case .missingResponse:
                return "GitHub did not return an HTTP response."
            case .unsupportedAsset(let name):
                return "AllTheThings cannot install this release asset: \(name)."
            case .appBundleNotFound:
                return "The downloaded release did not contain an app bundle."
            case .missingBundleIdentifier(let url):
                return "The downloaded app is missing a bundle identifier: \(url.lastPathComponent)."
            case let .mismatchedBundleIdentifier(expected, actual):
                return "The downloaded app has bundle identifier \(actual), but expected \(expected)."
            case let .downloadedAppIsNotNewer(downloaded, current):
                return "The downloaded app is version \(downloaded), which is not newer than \(current)."
            case .incompatibleApp(.requiresSystemVersion(let version)):
                return "The update requires macOS \(version) or later."
            case .incompatibleApp(.unsupportedArchitecture):
                return "The update does not support this Mac's processor."
            case .invalidURL(let url):
                return "The update URL is not valid: \(url.absoluteString)."
            case .downloadFailed(let statusCode):
                return "The update download failed with HTTP \(statusCode)."
            case let .commandFailed(command, status, output):
                let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                if detail.isEmpty {
                    return "\(command) failed with exit code \(status)."
                }

                return "\(command) failed with exit code \(status): \(detail)"
            case let .codeSignatureInvalid(url, status):
                return "The downloaded app failed code signature verification: \(url.lastPathComponent) (\(ReleaseUpdater.securityErrorDescription(status)))."
            case .installPathNotWritable(let url):
                return "AllTheThings cannot replace the app at \(url.path). Move it to a writable folder, such as /Applications for your user account, then try again."
            case .installedAppChanged(let url):
                return "The app at \(url.path) was replaced or moved after it was opened. Quit AllTheThings, open it again, then try again."
            case .helperLaunchFailed(let error):
                return "Could not start the installer: \(error.localizedDescription)"
            }
        }
    }

    private struct GitHubRelease: Decodable, Sendable {
        let htmlURL: URL
        let tagName: String
        let name: String?
        let draft: Bool
        let prerelease: Bool
        let publishedAt: Date?
        let assets: [GitHubAsset]

        var displayName: String {
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }

            return tagName
        }

        var installAsset: GitHubAsset? {
            assets.first(where: { $0.isZipArchive }) ??
                assets.first(where: { $0.isDiskImage }) ??
                assets.first(where: { $0.isDownloadableArchive })
        }

        enum CodingKeys: String, CodingKey {
            case htmlURL = "html_url"
            case tagName = "tag_name"
            case name
            case draft
            case prerelease
            case publishedAt = "published_at"
            case assets
        }
    }

    private struct GitHubAsset: Decodable, Sendable {
        let name: String
        let contentType: String?
        let browserDownloadURL: URL

        private var lowercasedName: String {
            name.lowercased()
        }

        var isDiskImage: Bool {
            lowercasedName.hasSuffix(".dmg") || contentType == "application/x-apple-diskimage"
        }

        var isZipArchive: Bool {
            lowercasedName.hasSuffix(".zip") ||
                contentType == "application/zip" ||
                contentType == "application/x-zip-compressed"
        }

        var isDownloadableArchive: Bool {
            lowercasedName.hasSuffix(".tar.gz") ||
                lowercasedName.hasSuffix(".tgz") ||
                contentType == "application/gzip" ||
                contentType == "application/x-gzip"
        }

        enum CodingKeys: String, CodingKey {
            case name
            case contentType = "content_type"
            case browserDownloadURL = "browser_download_url"
        }
    }

    private struct ReleaseVersion: Comparable {
        enum PrereleaseIdentifier: Comparable {
            case numeric(Int)
            case alphanumeric(String)

            static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
                switch (lhs, rhs) {
                case let (.numeric(left), .numeric(right)):
                    return left < right
                case let (.alphanumeric(left), .alphanumeric(right)):
                    return left < right
                case (.numeric, .alphanumeric):
                    return true
                case (.alphanumeric, .numeric):
                    return false
                }
            }
        }

        let components: [Int]
        let prerelease: [PrereleaseIdentifier]

        init?(_ rawValue: String) {
            var text = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.first == "v" || text.first == "V" {
                text.removeFirst()
            }
            if let buildPlusIndex = text.firstIndex(of: "+") {
                text = String(text[..<buildPlusIndex])
            }
            guard !text.isEmpty else { return nil }

            let corePart: Substring
            let prereleasePart: Substring?
            if let dashIndex = text.firstIndex(of: "-") {
                corePart = text[..<dashIndex]
                let rest = text[text.index(after: dashIndex)...]
                guard !rest.isEmpty else { return nil }
                prereleasePart = rest
            } else {
                corePart = text[...]
                prereleasePart = nil
            }

            let rawCoreComponents = corePart.split(separator: ".", omittingEmptySubsequences: false)
            guard !rawCoreComponents.isEmpty else { return nil }
            var parsedComponents: [Int] = []
            parsedComponents.reserveCapacity(rawCoreComponents.count)
            for part in rawCoreComponents {
                guard !part.isEmpty,
                      part.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let value = Int(part) else {
                    return nil
                }
                parsedComponents.append(value)
            }

            var parsedPrerelease: [PrereleaseIdentifier] = []
            if let prereleasePart {
                let identifiers = prereleasePart.split(separator: ".", omittingEmptySubsequences: false)
                guard !identifiers.isEmpty else { return nil }
                for identifier in identifiers {
                    guard !identifier.isEmpty else { return nil }
                    if identifier.allSatisfy({ $0.isASCII && $0.isNumber }),
                       let numericValue = Int(identifier) {
                        parsedPrerelease.append(.numeric(numericValue))
                    } else {
                        parsedPrerelease.append(.alphanumeric(String(identifier)))
                    }
                }
            }

            components = parsedComponents
            prerelease = parsedPrerelease
        }

        static func == (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
            let count = max(lhs.components.count, rhs.components.count)
            for index in 0..<count {
                let left = index < lhs.components.count ? lhs.components[index] : 0
                let right = index < rhs.components.count ? rhs.components[index] : 0
                if left != right {
                    return false
                }
            }
            return lhs.prerelease == rhs.prerelease
        }

        static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
            let count = max(lhs.components.count, rhs.components.count)
            for index in 0..<count {
                let left = index < lhs.components.count ? lhs.components[index] : 0
                let right = index < rhs.components.count ? rhs.components[index] : 0

                if left != right {
                    return left < right
                }
            }

            switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
            case (true, true):
                return false
            case (false, true):
                return true
            case (true, false):
                return false
            case (false, false):
                let commonCount = min(lhs.prerelease.count, rhs.prerelease.count)
                for index in 0..<commonCount {
                    if lhs.prerelease[index] != rhs.prerelease[index] {
                        return lhs.prerelease[index] < rhs.prerelease[index]
                    }
                }
                return lhs.prerelease.count < rhs.prerelease.count
            }
        }
    }

    private struct DownloadedAsset: Sendable {
        let archiveURL: URL
        let workDirectory: URL
    }

    private struct PreparedUpdate: Sendable {
        let appURL: URL
        let workDirectory: URL
        let cleanupWarning: Bool
    }

    private struct MountedDiskImage: Sendable {
        let deviceIdentifier: String?
        let mountPoint: URL

        var detachTarget: String {
            deviceIdentifier ?? mountPoint.path
        }
    }

    private struct CommandResult: Sendable {
        let standardOutput: String
        let standardError: String

        var combinedOutput: String {
            [standardOutput, standardError].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private nonisolated static let latestReleaseURL = URL(string: "https://api.github.com/repos/MikeMarcin/AllTheThings/releases/latest")!
    private nonisolated static let releasesURL = URL(string: "https://github.com/MikeMarcin/AllTheThings/releases")!
    private nonisolated static let checkInterval: TimeInterval = 24 * 60 * 60
    private nonisolated static let automaticCheckPollInterval: TimeInterval = 60 * 60
    private nonisolated static let appName = "AllTheThings"
    private nonisolated static let staleUpdateMinimumAge: TimeInterval = 60 * 60

    private let defaults: UserDefaults
    private var activeCheck: Task<Void, Never>?
    private var activeInstall: Task<Void, Never>?
    private var progressWindowController: UpdateProgressWindowController?
    private var automaticCheckTimer: Timer?
    private var automaticCheckWindow: (@MainActor () -> NSWindow?)?
    /// An update found while no window was open to show it in.
    private var deferredRelease: GitHubRelease?
    /// The version that the last update should have installed but did not.
    private var failedInstallVersion: String?
    /// Tells this app from another one that is put at the same path later.
    private let launchIdentity = ReleaseUpdater.appIdentity(at: Bundle.main.bundleURL)
    private var isPresentingAlert = false

    var automaticallyChecksForUpdates: Bool {
        get {
            defaults.bool(forKey: DefaultsKey.automaticallyCheck)
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.automaticallyCheck)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            DefaultsKey.automaticallyCheck: true
        ])
    }

    nonisolated static func lastUpdateSummary(defaults: UserDefaults = .standard) -> LastUpdateSummary? {
        guard
            let data = defaults.data(forKey: DefaultsKey.lastUpdateSummary),
            let summary = try? JSONDecoder().decode(LastUpdateSummary.self, from: data),
            isValid(summary)
        else {
            return nil
        }
        return summary
    }

    func performLaunchMaintenance() {
        Task.detached(priority: .utility) {
            Self.cleanupStaleUpdateMounts()
        }
    }

    private func recordCompletedInstallIfNeeded() {
        let currentVersion = currentBundleVersion()
        let receipt = Self.loadInstallReceipt(at: Self.installReceiptURL())
        guard let summary = completePendingInstallTelemetry(
            currentVersion: currentVersion,
            completedAt: Date(),
            receipt: receipt
        ) else {
            return
        }
        if Self.releaseIsNewer(summary.targetVersion, than: summary.currentVersion) {
            failedInstallVersion = summary.targetVersion
        }

        var fields: [String: DiagnosticLogFieldValue] = [
            "assetName": .publicString(summary.assetName),
            "targetVersion": .publicString(summary.targetVersion),
            "currentVersion": .publicString(summary.currentVersion),
            "targetReached": .publicBool(summary.targetReached),
            "elapsed": .publicDouble(summary.totalDuration)
        ]
        if let assetType = summary.assetType {
            fields["assetType"] = .publicString(assetType)
        }
        if let method = summary.installMethod {
            fields["installMethod"] = .publicString(method)
        }
        if let duration = summary.replacementDuration {
            fields["replacementDuration"] = .publicDouble(duration)
        }
        if let cleanupWarning = summary.cleanupWarning {
            fields["cleanupWarning"] = .publicBool(cleanupWarning)
        }
        if let duration = summary.downloadDuration {
            fields["downloadDuration"] = .publicDouble(duration)
        }
        if let duration = summary.preparationDuration {
            fields["preparationDuration"] = .publicDouble(duration)
        }
        if let duration = summary.validationDuration {
            fields["validationDuration"] = .publicDouble(duration)
        }
        if let duration = summary.helperLaunchDuration {
            fields["helperLaunchDuration"] = .publicDouble(duration)
        }

        DiagnosticLogger.shared.log(
            category: "updates",
            event: "updates.installCompleted",
            fields: fields
        )
    }

    /// Records how a pending install ended, and tells a waiting install helper that
    /// this version started, so that it can remove the previous one. A version that
    /// crashes earlier leaves the record to the one that is restored.
    func confirmLaunch() {
        let receiptURL = Self.installReceiptURL()
        // Another copy may start while the helper waits for the updated one.
        if !Self.isReceiptOfOtherApp(at: receiptURL, identity: launchIdentity) {
            recordCompletedInstallIfNeeded()
            // Unlike `removeItem`, this never removes a folder and its contents.
            unlink(receiptURL.path)
        }
        presentDeferredAlerts()
    }

    /// Only a recent receipt counts, because no helper waits for long. Helpers of
    /// earlier versions do not write which app they installed.
    nonisolated static func isReceiptOfOtherApp(at url: URL, identity: String?, now: Date = Date()) -> Bool {
        guard let identity,
              let installed = loadInstallReceipt(at: url)?["appIdentity"],
              let written = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else {
            return false
        }
        return installed != identity && abs(now.timeIntervalSince(written)) < 600
    }

    /// The volume and file numbers of the bundle and its Info.plist, or nil without both.
    /// The install helper builds the same text.
    nonisolated static func appIdentity(at url: URL) -> String? {
        var identity = ""
        for path in [url.path, url.appendingPathComponent("Contents/Info.plist").path] {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            identity += "\(info.st_dev):\(info.st_ino),"
        }
        return identity
    }

    private func completePendingInstallTelemetry(
        currentVersion: String,
        completedAt: Date,
        receipt: [String: String]?
    ) -> LastUpdateSummary? {
        guard let startedAt = defaults.object(forKey: DefaultsKey.installStartedAt) as? Date else {
            return nil
        }

        let targetVersion = defaults.string(forKey: DefaultsKey.installTargetVersion) ?? "unknown"
        let assetName = defaults.string(forKey: DefaultsKey.installAssetName) ?? "unknown"
        let phaseRecord = Self.pendingPhaseRecord(defaults: defaults)
        let replacementDuration = Self.normalizedDuration(
            receipt?["replacementDuration"].flatMap(Double.init)
        )
        let installMethod = receipt?["installMethod"].flatMap(Self.normalizedInstallMethod)
        let summary = LastUpdateSummary(
            completedAt: completedAt,
            targetVersion: targetVersion,
            currentVersion: currentVersion,
            targetReached: currentVersion == targetVersion,
            assetName: assetName,
            assetType: phaseRecord?.assetType ?? Self.assetTypeName(forAssetName: assetName),
            totalDuration: max(0, completedAt.timeIntervalSince(startedAt)),
            downloadDuration: phaseRecord?.downloadDuration,
            preparationDuration: phaseRecord?.preparationDuration,
            validationDuration: phaseRecord?.validationDuration,
            helperLaunchDuration: phaseRecord?.helperLaunchDuration,
            replacementDuration: replacementDuration,
            installMethod: installMethod,
            cleanupWarning: phaseRecord?.cleanupWarning
        )

        guard Self.saveLastUpdateSummary(summary, defaults: defaults), defaults.synchronize() else {
            return nil
        }
        clearPendingInstallTelemetry()
        return summary
    }

    private func clearPendingInstallTelemetry() {
        defaults.removeObject(forKey: DefaultsKey.installStartedAt)
        defaults.removeObject(forKey: DefaultsKey.installTargetVersion)
        defaults.removeObject(forKey: DefaultsKey.installAssetName)
        defaults.removeObject(forKey: DefaultsKey.pendingPhaseRecord)
        defaults.synchronize()
    }

    /// Checks now and then regularly while the app runs. `window` returns the window
    /// in which to announce updates.
    func startAutomaticChecks(window: @escaping @MainActor () -> NSWindow?) {
        automaticCheckWindow = window
        automaticCheckTimer?.invalidate()
        let timer = Timer(timeInterval: Self.automaticCheckPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumeAutomaticChecks()
            }
        }
        timer.tolerance = Self.automaticCheckPollInterval / 10
        RunLoop.main.add(timer, forMode: .common)
        automaticCheckTimer = timer
        resumeAutomaticChecks()
    }

    /// Shows what could not be shown while the app was in the background.
    func resumeAutomaticChecks() {
        presentDeferredAlerts()
        checkAutomaticallyIfNeeded()
    }

    private func checkAutomaticallyIfNeeded() {
        guard
            automaticallyChecksForUpdates,
            activeCheck == nil,
            activeInstall == nil,
            deferredRelease == nil,
            !isPresentingAlert,
            Self.isAutomaticCheckDue(
                lastCheckDate: defaults.object(forKey: DefaultsKey.lastCheckDate) as? Date,
                now: Date()
            )
        else {
            return
        }

        checkForUpdates(presentingWindow: automaticCheckWindow?(), userInitiated: false)
    }

    nonisolated static func isAutomaticCheckDue(lastCheckDate: Date?, now: Date) -> Bool {
        guard let lastCheckDate else { return true }
        // A date in the future comes from a clock that was wrong.
        let elapsed = now.timeIntervalSince(lastCheckDate)
        return elapsed < 0 || elapsed >= checkInterval
    }

    /// The window for an announcement the user did not ask for, if one is in use.
    private func windowForAnnouncement() -> NSWindow? {
        guard
            NSApp.isActive,
            let window = automaticCheckWindow?(),
            window.isVisible,
            !window.isMiniaturized,
            window.attachedSheet == nil
        else {
            return nil
        }
        return window
    }

    private func presentDeferredAlerts() {
        guard !isPresentingAlert, activeInstall == nil, let window = windowForAnnouncement() else { return }
        if let version = failedInstallVersion {
            failedInstallVersion = nil
            showInstallDidNotFinishAlert(version: version, presentingWindow: window)
        } else if let release = deferredRelease {
            deferredRelease = nil
            handle(release: release, presentingWindow: window, userInitiated: false)
        }
    }

    func checkForUpdates(presentingWindow: NSWindow?, userInitiated: Bool) {
        DiagnosticLogger.shared.log(
            category: "updates",
            event: "updates.checkRequested",
            fields: [
                "userInitiated": .publicBool(userInitiated)
            ]
        )
        activeCheck?.cancel()
        activeCheck = Task { [weak self, weak presentingWindow] in
            await self?.performCheck(presentingWindow: presentingWindow, userInitiated: userInitiated)
            guard !Task.isCancelled else { return }
            self?.activeCheck = nil
        }
    }

    private func performCheck(presentingWindow: NSWindow?, userInitiated: Bool) async {
        do {
            let release = try await Self.fetchLatestRelease()
            guard !Task.isCancelled else { return }

            defaults.set(Date(), forKey: DefaultsKey.lastCheckDate)
            DiagnosticLogger.shared.log(
                category: "updates",
                event: "updates.checkFinished",
                fields: [
                    "userInitiated": .publicBool(userInitiated),
                    "tagName": .publicString(release.tagName),
                    "assetCount": .publicInt(release.assets.count),
                    "hasInstallAsset": .publicBool(release.installAsset != nil)
                ]
            )
            handle(release: release, presentingWindow: presentingWindow, userInitiated: userInitiated)
        } catch UpdateError.noPublishedReleases {
            guard !Task.isCancelled else { return }

            defaults.set(Date(), forKey: DefaultsKey.lastCheckDate)
            DiagnosticLogger.shared.log(
                level: .warning,
                category: "updates",
                event: "updates.noPublishedReleases",
                fields: [
                    "userInitiated": .publicBool(userInitiated)
                ]
            )
            if userInitiated {
                showNoReleasesAlert(presentingWindow: presentingWindow)
            }
        } catch {
            guard !Task.isCancelled else { return }

            DiagnosticLogger.shared.log(
                level: .error,
                category: "updates",
                event: "updates.checkFailed",
                fields: [
                    "userInitiated": .publicBool(userInitiated),
                    "error": .errorText(error.localizedDescription)
                ]
            )
            if userInitiated {
                showUpdateCheckFailedAlert(error: error, presentingWindow: presentingWindow)
            }
        }
    }

    private nonisolated static func fetchLatestRelease() async throws -> GitHubRelease {
        var request = URLRequest(url: latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AllTheThings update checker", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw UpdateError.missingResponse
        }

        switch httpResponse.statusCode {
        case 200:
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(GitHubRelease.self, from: data)
        case 404:
            throw UpdateError.noPublishedReleases
        default:
            throw UpdateError.unexpectedStatusCode(httpResponse.statusCode)
        }
    }

    private func handle(release: GitHubRelease, presentingWindow: NSWindow?, userInitiated: Bool) {
        guard !release.draft, !release.prerelease else {
            if userInitiated {
                showUpToDateAlert(release: release, presentingWindow: presentingWindow)
            }
            return
        }

        let currentVersion = currentBundleVersion()
        guard Self.releaseIsNewer(release.tagName, than: currentVersion) else {
            if userInitiated {
                showUpToDateAlert(release: release, presentingWindow: presentingWindow)
            }
            return
        }

        if !userInitiated,
           defaults.string(forKey: DefaultsKey.skippedReleaseTag) == release.tagName {
            return
        }

        var presentingWindow = presentingWindow
        if userInitiated {
            deferredRelease = nil
        } else {
            guard !isPresentingAlert, activeInstall == nil, let window = windowForAnnouncement() else {
                deferredRelease = release
                return
            }
            presentingWindow = window
        }
        showUpdateAvailableAlert(
            release: release,
            currentVersion: currentVersion,
            presentingWindow: presentingWindow
        )
    }

    nonisolated static func releaseIsNewer(_ releaseTag: String, than currentVersion: String) -> Bool {
        guard let releaseVersion = ReleaseVersion(releaseTag),
              let current = ReleaseVersion(currentVersion) else {
            return false
        }
        return releaseVersion > current
    }

    nonisolated static func isValidHTTPSURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host?.isEmpty ?? true)
    }

    private func openReleasePage(_ url: URL) {
        NSWorkspace.shared.open(Self.isValidHTTPSURL(url) ? url : Self.releasesURL)
    }

    private func currentBundleVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    private func showUpdateAvailableAlert(
        release: GitHubRelease,
        currentVersion: String,
        presentingWindow: NSWindow?
    ) {
        let alert = NSAlert()
        alert.messageText = "AllTheThings \(release.displayName) is available"

        guard let asset = release.installAsset else {
            alert.informativeText = "You are running \(currentVersion). This release does not include an installable app archive."
            present(alert, presentingWindow: presentingWindow, actions: [
                ("View Release", { [weak self] in self?.openReleasePage(release.htmlURL) }),
                ("Later", {}),
                ("Skip This Version", { [weak self] in self?.skip(release) })
            ])
            return
        }

        alert.informativeText = "You are running \(currentVersion). AllTheThings will download the update, replace this app, and relaunch."
        present(alert, presentingWindow: presentingWindow, actions: [
            ("Install Update", { [weak self] in
                self?.install(release: release, asset: asset, presentingWindow: presentingWindow)
            }),
            ("Later", {}),
            ("View Release", { [weak self] in self?.openReleasePage(release.htmlURL) }),
            ("Skip This Version", { [weak self] in self?.skip(release) })
        ])
    }

    /// Stops announcing this release. A manual check still offers it.
    private func skip(_ release: GitHubRelease) {
        defaults.set(release.tagName, forKey: DefaultsKey.skippedReleaseTag)
    }

    private func install(release: GitHubRelease, asset: GitHubAsset, presentingWindow: NSWindow?) {
        if activeInstall != nil {
            progressWindowController?.window?.makeKeyAndOrderFront(nil)
            return
        }
        activeCheck?.cancel()
        activeCheck = nil

        let progressController = UpdateProgressWindowController { [weak self] in
            self?.activeInstall?.cancel()
        }
        progressController.show(attachedTo: presentingWindow)
        progressWindowController = progressController

        activeInstall = Task { [weak self, weak presentingWindow] in
            guard let self else { return }

            do {
                try await self.performInstall(asset: asset)
            } catch where Task.isCancelled || error is CancellationError {
                self.progressWindowController?.closeProgress()
                self.progressWindowController = nil
            } catch {
                self.progressWindowController?.closeProgress()
                self.progressWindowController = nil
                self.showUpdateInstallFailedAlert(
                    error: error,
                    release: release,
                    presentingWindow: presentingWindow
                )
            }

            self.activeInstall = nil
        }
    }

    private func performInstall(asset: GitHubAsset) async throws {
        var workDirectory: URL?
        var shouldCleanUp = true
        let installStartedAt = Date()
        var phaseRecord = PendingUpdatePhaseRecord(assetType: Self.assetTypeName(asset))

        DiagnosticLogger.shared.log(
            category: "updates",
            event: "updates.installStarted",
            fields: [
                "assetName": .publicString(asset.name),
                "assetType": .publicString(Self.assetTypeName(asset))
            ]
        )

        do {
            progressWindowController?.updateStatus("Downloading \(asset.name)...")
            let downloadStartedAt = Date()
            let downloaded = try await Self.download(asset: asset) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    self?.progressWindowController?.updateProgress(fraction)
                }
            }
            workDirectory = downloaded.workDirectory
            phaseRecord.downloadDuration = logInstallPhase(
                "download",
                startedAt: downloadStartedAt,
                asset: asset
            )

            try Task.checkCancellation()
            progressWindowController?.updateProgress(nil)
            progressWindowController?.updateStatus("Preparing update...")
            let preparationStartedAt = Date()
            let prepared = try await Task.detached(priority: .userInitiated) {
                try Self.prepareDownloadedApp(downloaded: downloaded, asset: asset)
            }.value
            phaseRecord.preparationDuration = logInstallPhase(
                "preparation",
                startedAt: preparationStartedAt,
                asset: asset
            )
            phaseRecord.cleanupWarning = prepared.cleanupWarning

            try Task.checkCancellation()
            progressWindowController?.updateStatus("Validating update...")
            let currentAppURL = Bundle.main.bundleURL
            let currentVersion = currentBundleVersion()
            guard let currentBundleIdentifier = Bundle.main.bundleIdentifier else {
                throw UpdateError.missingBundleIdentifier(currentAppURL)
            }

            guard let preparedIdentity = Self.appIdentity(at: prepared.appURL) else {
                throw UpdateError.appBundleNotFound
            }
            let validationStartedAt = Date()
            let downloadedVersion = try await Task.detached(priority: .userInitiated) {
                try Self.validatePreparedApp(
                    at: prepared.appURL,
                    expectedBundleIdentifier: currentBundleIdentifier,
                    currentAppURL: currentAppURL,
                    currentVersion: currentVersion
                )
            }.value
            phaseRecord.validationDuration = logInstallPhase(
                "validation",
                startedAt: validationStartedAt,
                asset: asset
            )

            try Self.preflightInstallPermissions(currentAppURL: currentAppURL)
            guard let launchIdentity, Self.appIdentity(at: currentAppURL) == launchIdentity else {
                throw UpdateError.installedAppChanged(currentAppURL)
            }

            try Task.checkCancellation()
            progressWindowController?.disableCancellation()
            progressWindowController?.updateStatus("Installing and restarting...")
            let helperURL = try Self.writeInstallHelper(
                preparedAppURL: prepared.appURL,
                preparedIdentity: preparedIdentity,
                currentAppURL: currentAppURL,
                currentIdentity: launchIdentity,
                workDirectory: prepared.workDirectory,
                receiptURL: Self.installReceiptURL()
            )
            defaults.set(installStartedAt, forKey: DefaultsKey.installStartedAt)
            defaults.set(downloadedVersion, forKey: DefaultsKey.installTargetVersion)
            defaults.set(asset.name, forKey: DefaultsKey.installAssetName)
            Self.savePendingPhaseRecord(phaseRecord, defaults: defaults)
            defaults.synchronize()
            let helperStartedAt = Date()
            do {
                try Self.launchInstallHelper(at: helperURL)
            } catch {
                clearPendingInstallTelemetry()
                throw error
            }
            phaseRecord.helperLaunchDuration = logInstallPhase(
                "helperLaunch",
                startedAt: helperStartedAt,
                asset: asset
            )
            Self.savePendingPhaseRecord(phaseRecord, defaults: defaults)

            shouldCleanUp = false
            defaults.removeObject(forKey: DefaultsKey.skippedReleaseTag)
            defaults.synchronize()
            progressWindowController?.closeProgress()
            progressWindowController = nil
            FSEventCursorStore.default.flushPendingUpdates()
            DiagnosticLogger.shared.flush()
            Darwin.exit(EXIT_SUCCESS)
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            DiagnosticLogger.shared.log(
                level: cancelled ? .info : .error,
                category: "updates",
                event: cancelled ? "updates.installCancelled" : "updates.installFailed",
                fields: [
                    "assetName": .publicString(asset.name),
                    "assetType": .publicString(Self.assetTypeName(asset)),
                    "elapsed": .publicDouble(max(0, Date().timeIntervalSince(installStartedAt))),
                    "error": .errorText(error.localizedDescription)
                ]
            )
            if shouldCleanUp, let workDirectory {
                try? FileManager.default.removeItem(at: workDirectory)
            }
            throw error
        }
    }

    @discardableResult
    private func logInstallPhase(_ phase: String, startedAt: Date, asset: GitHubAsset) -> TimeInterval {
        let duration = max(0, Date().timeIntervalSince(startedAt))
        DiagnosticLogger.shared.log(
            category: "updates",
            event: "updates.installPhaseCompleted",
            fields: [
                "phase": .publicString(phase),
                "assetName": .publicString(asset.name),
                "assetType": .publicString(Self.assetTypeName(asset)),
                "duration": .publicDouble(duration)
            ]
        )
        return duration
    }

    private nonisolated static func download(
        asset: GitHubAsset,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DownloadedAsset {
        let observer = DownloadProgressObserver(progress: progress)
        return try await download(asset: asset) { request in
            try await URLSession.shared.download(for: request, delegate: observer)
        }
    }

    private nonisolated static func download(
        asset: GitHubAsset,
        using downloadHandler: (URLRequest) async throws -> (URL, URLResponse)
    ) async throws -> DownloadedAsset {
        guard isValidHTTPSURL(asset.browserDownloadURL) else {
            throw UpdateError.invalidURL(asset.browserDownloadURL)
        }

        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("\(appName)-Update-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)

        do {
            var request = URLRequest(url: asset.browserDownloadURL)
            request.setValue("AllTheThings update installer", forHTTPHeaderField: "User-Agent")

            let (temporaryURL, response) = try await downloadHandler(request)
            var movedTemporaryFile = false
            defer {
                if !movedTemporaryFile {
                    try? fileManager.removeItem(at: temporaryURL)
                }
            }
            if let httpResponse = response as? HTTPURLResponse,
               !(200..<300).contains(httpResponse.statusCode) {
                throw UpdateError.downloadFailed(httpResponse.statusCode)
            }

            let destination = workDirectory.appendingPathComponent(sanitizedFileName(asset.name), isDirectory: false)
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: temporaryURL, to: destination)
            movedTemporaryFile = true

            return DownloadedAsset(archiveURL: destination, workDirectory: workDirectory)
        } catch {
            try? fileManager.removeItem(at: workDirectory)
            throw error
        }
    }

    private nonisolated static func prepareDownloadedApp(
        downloaded: DownloadedAsset,
        asset: GitHubAsset
    ) throws -> PreparedUpdate {
        if asset.isZipArchive {
            return try prepareZipUpdate(downloaded: downloaded)
        }

        if asset.isDiskImage {
            return try prepareDiskImageUpdate(downloaded: downloaded)
        }

        if asset.isDownloadableArchive {
            return try prepareTarUpdate(downloaded: downloaded)
        }

        throw UpdateError.unsupportedAsset(asset.name)
    }

    private nonisolated static func prepareZipUpdate(downloaded: DownloadedAsset) throws -> PreparedUpdate {
        let extractionDirectory = downloaded.workDirectory.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
        _ = try runCommand("/usr/bin/ditto", arguments: [
            "-x",
            "-k",
            downloaded.archiveURL.path,
            extractionDirectory.path
        ])

        let appURL = try findAppBundle(in: extractionDirectory)
        return PreparedUpdate(
            appURL: appURL,
            workDirectory: downloaded.workDirectory,
            cleanupWarning: false
        )
    }

    private nonisolated static func prepareTarUpdate(downloaded: DownloadedAsset) throws -> PreparedUpdate {
        let extractionDirectory = downloaded.workDirectory.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
        _ = try runCommand("/usr/bin/tar", arguments: [
            "-xzf",
            downloaded.archiveURL.path,
            "-C",
            extractionDirectory.path
        ])

        let appURL = try findAppBundle(in: extractionDirectory)
        return PreparedUpdate(
            appURL: appURL,
            workDirectory: downloaded.workDirectory,
            cleanupWarning: false
        )
    }

    private nonisolated static func prepareDiskImageUpdate(downloaded: DownloadedAsset) throws -> PreparedUpdate {
        let fileManager = FileManager.default
        let mountPoint = downloaded.workDirectory.appendingPathComponent("mount", isDirectory: true)
        let payloadDirectory = downloaded.workDirectory.appendingPathComponent("payload", isDirectory: true)
        try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: payloadDirectory, withIntermediateDirectories: true)

        let attachResult = try runCommandResult("/usr/bin/hdiutil", arguments: [
            "attach",
            downloaded.archiveURL.path,
            "-nobrowse",
            "-readonly",
            "-plist",
            "-mountpoint",
            mountPoint.path
        ])
        let mountedImage = mountedDiskImage(
            fromAttachPlist: attachResult.standardOutput,
            fallbackMountPoint: mountPoint
        )
        var didAttemptDetach = false
        defer {
            if !didAttemptDetach {
                _ = detachDiskImageBestEffort(mountedImage)
            }
        }

        let mountedAppURL = try findAppBundle(in: mountedImage.mountPoint)
        let copiedAppURL = payloadDirectory.appendingPathComponent(mountedAppURL.lastPathComponent, isDirectory: true)
        _ = try runCommand("/usr/bin/ditto", arguments: [
            mountedAppURL.path,
            copiedAppURL.path
        ])

        let detached = detachDiskImageBestEffort(mountedImage)
        didAttemptDetach = true
        return PreparedUpdate(
            appURL: copiedAppURL,
            workDirectory: downloaded.workDirectory,
            cleanupWarning: !detached
        )
    }

    private nonisolated static func validatePreparedApp(
        at appURL: URL,
        expectedBundleIdentifier: String,
        currentAppURL: URL,
        currentVersion: String
    ) throws -> String {
        guard let bundle = Bundle(url: appURL) else {
            throw UpdateError.appBundleNotFound
        }

        guard let bundleIdentifier = bundle.bundleIdentifier else {
            throw UpdateError.missingBundleIdentifier(appURL)
        }

        guard bundleIdentifier == expectedBundleIdentifier else {
            throw UpdateError.mismatchedBundleIdentifier(
                expected: expectedBundleIdentifier,
                actual: bundleIdentifier
            )
        }

        let downloadedVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        guard releaseIsNewer(downloadedVersion, than: currentVersion) else {
            throw UpdateError.downloadedAppIsNotNewer(
                downloaded: downloadedVersion,
                current: currentVersion
            )
        }

        if let incompatibility = UpdateIncompatibility.reason(
            minimumSystemVersion: bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String,
            executableArchitectures: bundle.executableArchitectures?.map(\.intValue) ?? []
        ) {
            throw UpdateError.incompatibleApp(incompatibility)
        }

        try validateCodeSignature(candidateURL: appURL, currentAppURL: currentAppURL)
        return downloadedVersion
    }

    private nonisolated static func validateCodeSignature(candidateURL: URL, currentAppURL: URL) throws {
        let candidateCode = try staticCode(for: candidateURL)
        let currentCode = try staticCode(for: currentAppURL)
        let strictFlags = SecCSFlags(
            rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        )

        var requirement: SecRequirement?
        var status = SecCodeCopyDesignatedRequirement(currentCode, SecCSFlags(), &requirement)
        guard status == errSecSuccess, let requirement else {
            throw UpdateError.codeSignatureInvalid(currentAppURL, status)
        }

        status = SecStaticCodeCheckValidity(candidateCode, strictFlags, requirement)
        guard status == errSecSuccess else {
            throw UpdateError.codeSignatureInvalid(candidateURL, status)
        }
    }

    private nonisolated static func staticCode(for url: URL) throws -> SecStaticCode {
        var staticCode: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode)
        guard status == errSecSuccess, let staticCode else {
            throw UpdateError.codeSignatureInvalid(url, status)
        }

        return staticCode
    }

    private nonisolated static func preflightInstallPermissions(currentAppURL: URL) throws {
        let fileManager = FileManager.default
        let parentURL = currentAppURL.deletingLastPathComponent()

        guard fileManager.isWritableFile(atPath: parentURL.path) else {
            throw UpdateError.installPathNotWritable(parentURL)
        }

        if fileManager.fileExists(atPath: currentAppURL.path),
           !fileManager.isWritableFile(atPath: currentAppURL.path) {
            throw UpdateError.installPathNotWritable(currentAppURL)
        }
    }

    private nonisolated static func writeInstallHelper(
        preparedAppURL: URL,
        preparedIdentity: String,
        currentAppURL: URL,
        currentIdentity: String,
        workDirectory: URL,
        receiptURL: URL,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        openCommandURL: URL = URL(fileURLWithPath: "/usr/bin/open"),
        moveCommandURL: URL = URL(fileURLWithPath: "/bin/mv"),
        launchTimeout: Int = 60
    ) throws -> URL {
        let helperURL = workDirectory.appendingPathComponent("install-update.zsh", isDirectory: false)
        let script = """
        #!/bin/zsh
        set -euo pipefail

        app_path=\(shellQuoted(currentAppURL.path))
        previous_identity=\(shellQuoted(currentIdentity))
        new_app=\(shellQuoted(preparedAppURL.path))
        installed_identity=\(shellQuoted(preparedIdentity))
        work_dir=\(shellQuoted(workDirectory.path))
        receipt_path=\(shellQuoted(receiptURL.path))
        receipt_dir=\(shellQuoted(receiptURL.deletingLastPathComponent().path))
        open_command=\(shellQuoted(openCommandURL.path))
        move_command=\(shellQuoted(moveCommandURL.path))
        pid=\(processIdentifier)
        log_path="${work_dir}/install.log"
        wait_deadline=$(( $(/bin/date +%s) + 15 ))

        # Tells an app from another item put at the same path. Empty for anything else.
        app_identity() {
            local identity
            if identity="$(/usr/bin/stat -n -f '%d:%i,' "$1" "$1/Contents/Info.plist" 2>/dev/null)"; then
                print -r -- "${identity}"
            fi
        }

        # Moves the app with an identity to a free path on the same volume. If anything
        # else is at either path, that item stays, and so does the app.
        move_app() {
            local source="$1" target="$2" identity="$3"
            if [[ -z "${identity}" || "$(app_identity "${source}")" != "${identity}" ]] \\
                || [[ -e "${target}" || -L "${target}" ]]; then
                return 1
            fi
            "${move_command}" -n "${source}" "${target}" || return 1
            if [[ "$(app_identity "${target}")" == "${identity}" ]]; then
                return 0
            fi
            local misplaced="${target}"
            if [[ "$(app_identity "${target}/${source:t}")" == "${identity}" ]]; then
                # A folder that appeared at the target took the app in.
                misplaced="${target}/${source:t}"
            elif [[ "${target}" == "${app_path}" ]]; then
                # Another item took the place of the app after the move. It stays there.
                return 1
            fi
            # Otherwise, another item took the place of the source and was moved instead.
            if [[ -e "${source}" || -L "${source}" ]] || ! "${move_command}" -n "${misplaced}" "${source}"; then
                keeps_private_dir=1
            fi
            return 1
        }

        app_is_present() {
            [[ -e "${app_path}" || -L "${app_path}" ]]
        }

        keeps_private_dir=0

        {
            echo "Waiting for AllTheThings process ${pid} to exit"
            while /bin/kill -0 "${pid}" 2>/dev/null; do
                if (( $(/bin/date +%s) >= wait_deadline )); then
                    echo "Process ${pid} did not exit; sending SIGTERM"
                    /bin/kill "${pid}" 2>/dev/null || true
                    /bin/sleep 2

                    if /bin/kill -0 "${pid}" 2>/dev/null; then
                        echo "Process ${pid} did not terminate; sending SIGKILL"
                        /bin/kill -9 "${pid}" 2>/dev/null || true
                    fi
                fi

                /bin/sleep 0.2
            done

            if [[ ! -d "${new_app}" ]]; then
                echo "Updated app is missing: ${new_app}"
                exit 1
            fi

            # Only this script uses this folder, so everything but the app path is private.
            private_dir="$(/usr/bin/mktemp -d "${app_path}.previous-update-XXXXXX")"
            backup_path="${private_dir}/previous.app"
            copied_app="${private_dir}/incoming.app"
            failed_app="${private_dir}/failed.app"

            remove_private_dir() {
                if (( keeps_private_dir == 0 )); then
                    /bin/rm -rf "${private_dir}"
                fi
            }

            if app_is_present && ! move_app "${app_path}" "${backup_path}" "${previous_identity}"; then
                echo "Another item was put at ${app_path}; it is kept, and the update is not installed"
                remove_private_dir
                exit 1
            fi

            replacement_started=$(/bin/date +%s)
            install_method="copy"
            installed=0
            /usr/bin/xattr -dr com.apple.quarantine "${new_app}" 2>/dev/null || true
            new_device=$(/usr/bin/stat -f %d "${new_app}" 2>/dev/null || true)
            target_device=$(/usr/bin/stat -f %d "${private_dir}" 2>/dev/null || true)
            if [[ -n "${new_device}" && "${new_device}" == "${target_device}" ]]; then
                if move_app "${new_app}" "${app_path}" "${installed_identity}"; then
                    install_method="move"
                    installed=1
                fi
            elif ! app_is_present && [[ "$(app_identity "${new_app}")" == "${installed_identity}" ]] \\
                && /usr/bin/ditto "${new_app}" "${copied_app}" \\
                && [[ "$(app_identity "${new_app}")" == "${installed_identity}" ]]; then
                installed_identity="$(app_identity "${copied_app}")"
                if move_app "${copied_app}" "${app_path}" "${installed_identity}"; then
                    installed=1
                fi
            fi

            restore_previous_app() {
                if app_is_present && ! move_app "${app_path}" "${failed_app}" "${installed_identity}"; then
                    keeps_private_dir=1
                elif [[ -d "${backup_path}" ]] \\
                    && ! move_app "${backup_path}" "${app_path}" "${previous_identity}"; then
                    keeps_private_dir=1
                fi
                if (( keeps_private_dir )); then
                    echo "Another item was put at ${app_path}; it is kept, and so is the previous version in ${private_dir}"
                    return 0
                fi
                remove_private_dir
                if app_is_present; then
                    "${open_command}" "${app_path}" || true
                fi
            }

            if (( installed == 0 )); then
                restore_previous_app
                exit 1
            fi

            replacement_finished=$(/bin/date +%s)
            receipt_tmp="${receipt_path}.tmp.$$"
            /bin/mkdir -p "${receipt_dir}" 2>/dev/null || true
            replacement_duration=$(( replacement_finished - replacement_started ))
            # Without a receipt, nothing would tell whether the updated app launched.
            # A folder in its place would take the receipt in without an error.
            if [[ -d "${receipt_path}" ]] || ! {
                print -rl -- "installMethod=${install_method}" "replacementDuration=${replacement_duration}" \\
                    "appIdentity=${installed_identity}" \\
                    > "${receipt_tmp}" && /bin/mv "${receipt_tmp}" "${receipt_path}"
            }; then
                echo "The install receipt could not be written; restoring the previous version"
                /bin/rm -f "${receipt_tmp}" || true
                restore_previous_app
                exit 1
            fi
            if [[ "$(app_identity "${app_path}")" != "${installed_identity}" ]] \\
                || ! "${open_command}" "${app_path}"; then
                echo "The updated app did not open; restoring the previous version"
                /bin/rm -f "${receipt_path}" || true
                restore_previous_app
                exit 1
            fi

            # The updated app removes the receipt once it has launched. Until then,
            # it can still crash even though the system agreed to open it.
            app_is_running() {
                local processes="$(/bin/ps -axww -o comm=)"
                # Without a list there is no reason to give up on the updated app.
                [[ -z "${processes}" || "${processes}" == *"${app_path}/Contents/MacOS/"*
                    || "${processes}" == *"${app_path:A}/Contents/MacOS/"* ]]
            }
            was_running=0
            launch_deadline=$(( $(/bin/date +%s) + \(launchTimeout) ))
            while [[ -e "${receipt_path}" ]] && (( $(/bin/date +%s) < launch_deadline )); do
                if app_is_running; then
                    was_running=1
                elif (( was_running )); then
                    break
                fi
                /bin/sleep 0.5
            done
            if [[ -e "${receipt_path}" ]] && ! app_is_running; then
                echo "The updated app quit before it finished launching; restoring the previous version"
                /bin/rm -f "${receipt_path}" || true
                restore_previous_app
                exit 1
            fi
            remove_private_dir
            /bin/rm -rf "${work_dir}"
        } >> "${log_path}" 2>&1
        """

        try script.write(to: helperURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperURL.path)
        return helperURL
    }

    private nonisolated static func launchInstallHelper(at helperURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [helperURL.path]

        do {
            try process.run()
        } catch {
            throw UpdateError.helperLaunchFailed(error)
        }
    }

    private nonisolated static func findAppBundle(in directory: URL) throws -> URL {
        let canonicalRoot = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot == "/" ? "/" : canonicalRoot + "/"
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw UpdateError.appBundleNotFound
        }

        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: Set(resourceKeys))
            if values?.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard url.pathExtension == "app", values?.isDirectory == true else { continue }
            let canonicalCandidate = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalCandidate.hasPrefix(rootPrefix) else { continue }
            return url
        }

        throw UpdateError.appBundleNotFound
    }

    private nonisolated static func assetTypeName(_ asset: GitHubAsset) -> String {
        if asset.isZipArchive { return "zip" }
        if asset.isDiskImage { return "dmg" }
        return "archive"
    }

    private nonisolated static func assetTypeName(forAssetName assetName: String) -> String? {
        let lowercasedName = assetName.lowercased()
        if lowercasedName.hasSuffix(".zip") { return "zip" }
        if lowercasedName.hasSuffix(".dmg") { return "dmg" }
        if lowercasedName.hasSuffix(".tar.gz") || lowercasedName.hasSuffix(".tgz") {
            return "archive"
        }
        return nil
    }

    private nonisolated static func pendingPhaseRecord(defaults: UserDefaults) -> PendingUpdatePhaseRecord? {
        guard
            let data = defaults.data(forKey: DefaultsKey.pendingPhaseRecord),
            let record = try? JSONDecoder().decode(PendingUpdatePhaseRecord.self, from: data),
            isValid(record)
        else {
            return nil
        }
        return record
    }

    @discardableResult
    private nonisolated static func savePendingPhaseRecord(
        _ record: PendingUpdatePhaseRecord,
        defaults: UserDefaults
    ) -> Bool {
        guard
            isValid(record),
            let data = try? JSONEncoder().encode(record)
        else {
            return false
        }
        defaults.set(data, forKey: DefaultsKey.pendingPhaseRecord)
        return true
    }

    @discardableResult
    private nonisolated static func saveLastUpdateSummary(
        _ summary: LastUpdateSummary,
        defaults: UserDefaults
    ) -> Bool {
        guard
            isValid(summary),
            let data = try? JSONEncoder().encode(summary)
        else {
            return false
        }
        defaults.set(data, forKey: DefaultsKey.lastUpdateSummary)
        return true
    }

    private nonisolated static func normalizedInstallMethod(_ value: String) -> String? {
        switch value {
        case "move", "copy":
            return value
        default:
            return nil
        }
    }

    private nonisolated static func normalizedDuration(_ value: TimeInterval?) -> TimeInterval? {
        guard let value, isValidDuration(value) else { return nil }
        return value
    }

    private nonisolated static func isValid(_ record: PendingUpdatePhaseRecord) -> Bool {
        !record.assetType.isEmpty && areValidDurations([
            record.downloadDuration,
            record.preparationDuration,
            record.validationDuration,
            record.helperLaunchDuration
        ])
    }

    private nonisolated static func isValid(_ summary: LastUpdateSummary) -> Bool {
        isValidDuration(summary.totalDuration) && areValidDurations([
            summary.downloadDuration,
            summary.preparationDuration,
            summary.validationDuration,
            summary.helperLaunchDuration,
            summary.replacementDuration
        ])
    }

    private nonisolated static func areValidDurations(_ values: [TimeInterval?]) -> Bool {
        values.compactMap { $0 }.allSatisfy(isValidDuration)
    }

    private nonisolated static func isValidDuration(_ value: TimeInterval) -> Bool {
        value.isFinite && value >= 0
    }

    private nonisolated static func mountedDiskImage(
        fromAttachPlist plist: String,
        fallbackMountPoint: URL
    ) -> MountedDiskImage {
        let canonicalFallbackPath = fallbackMountPoint.resolvingSymlinksInPath().standardizedFileURL.path
        let entities = propertyListDictionary(from: plist)?["system-entities"] as? [[String: Any]] ?? []
        let mountedEntity = entities.first { entity in
            guard let mountPath = entity["mount-point"] as? String else { return false }
            return mountPath == fallbackMountPoint.path
                || URL(fileURLWithPath: mountPath, isDirectory: true)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                    .path == canonicalFallbackPath
        } ?? entities.first { $0["mount-point"] != nil }
        let mountPoint = (mountedEntity?["mount-point"] as? String)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fallbackMountPoint
        return MountedDiskImage(
            deviceIdentifier: mountedEntity?["dev-entry"] as? String,
            mountPoint: mountPoint
        )
    }

    private nonisolated static func mountedDiskImages(fromInfoPlist plist: String) -> [MountedDiskImage] {
        guard let images = propertyListDictionary(from: plist)?["images"] as? [[String: Any]] else {
            return []
        }

        return images.flatMap { image -> [MountedDiskImage] in
            guard let entities = image["system-entities"] as? [[String: Any]] else { return [] }
            return entities.compactMap { entity in
                guard let mountPoint = entity["mount-point"] as? String else { return nil }
                return MountedDiskImage(
                    deviceIdentifier: entity["dev-entry"] as? String,
                    mountPoint: URL(fileURLWithPath: mountPoint, isDirectory: true)
                )
            }
        }
    }

    private nonisolated static func propertyListDictionary(from plist: String) -> [String: Any]? {
        guard
            let data = plist.data(using: .utf8),
            let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil)
        else {
            return nil
        }
        return propertyList as? [String: Any]
    }

    @discardableResult
    private nonisolated static func detachDiskImageBestEffort(
        _ image: MountedDiskImage,
        retryDelays: [TimeInterval] = [0, 0.25, 1],
        commandRunner: (String, [String]) throws -> Void = { executable, arguments in
            _ = try runCommand(executable, arguments: arguments)
        },
        sleeper: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> Bool {
        var lastError: Error?

        for delay in retryDelays {
            if delay > 0 {
                sleeper(delay)
            }
            do {
                try commandRunner("/usr/bin/hdiutil", [
                    "detach",
                    image.detachTarget,
                    "-quiet"
                ])
                return true
            } catch {
                lastError = error
            }
        }

        DiagnosticLogger.shared.log(
            level: .warning,
            category: "updates",
            event: "updates.diskImageDetachFailed",
            fields: [
                "attemptCount": .publicInt(retryDelays.count),
                "error": .errorText(lastError?.localizedDescription ?? "Unknown detach error")
            ],
            diagnosticFields: [
                "mountPoint": .path(image.mountPoint.path)
            ]
        )
        return false
    }

    private nonisolated static func cleanupStaleUpdateMounts(
        fileManager: FileManager = .default,
        now: Date = Date()
    ) {
        var activeCanonicalMountPaths = Set<String>()
        if let result = try? runCommandResult("/usr/bin/hdiutil", arguments: ["info", "-plist"]) {
            var handledTargets = Set<String>()
            for image in mountedDiskImages(fromInfoPlist: result.standardOutput) {
                let canonicalMountPath = image.mountPoint.resolvingSymlinksInPath().standardizedFileURL.path
                guard handledTargets.insert(image.detachTarget).inserted else {
                    activeCanonicalMountPaths.insert(canonicalMountPath)
                    continue
                }
                guard let workDirectory = staleUpdateWorkDirectory(
                    for: image.mountPoint,
                    fileManager: fileManager,
                    now: now
                ) else {
                    activeCanonicalMountPaths.insert(canonicalMountPath)
                    continue
                }
                guard detachDiskImageBestEffort(image), !isMounted(image.mountPoint) else {
                    activeCanonicalMountPaths.insert(canonicalMountPath)
                    continue
                }

                try? fileManager.removeItem(at: workDirectory)
                DiagnosticLogger.shared.log(
                    category: "updates",
                    event: "updates.staleDiskImageDetached",
                    diagnosticFields: [
                        "mountPoint": .path(image.mountPoint.path)
                    ]
                )
            }
        }

        let temporaryDirectory = fileManager.temporaryDirectory.standardizedFileURL
        guard let children = try? fileManager.contentsOfDirectory(
            at: temporaryDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey],
            options: []
        ) else {
            return
        }

        let prefix = "\(appName)-Update-"
        for candidate in children where candidate.lastPathComponent.hasPrefix(prefix) {
            let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey])
            guard values?.isDirectory == true else { continue }
            let lastTouched = [values?.creationDate, values?.contentModificationDate].compactMap { $0 }.max()
            guard let lastTouched, now.timeIntervalSince(lastTouched) >= staleUpdateMinimumAge else {
                continue
            }
            let canonicalCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            let candidatePrefix = canonicalCandidate + "/"
            let hasActiveMount = activeCanonicalMountPaths.contains {
                $0 == canonicalCandidate || $0.hasPrefix(candidatePrefix)
            }
            guard !hasActiveMount else { continue }
            try? fileManager.removeItem(at: candidate)
        }
    }

    private nonisolated static func staleUpdateWorkDirectory(
        for mountPoint: URL,
        fileManager: FileManager,
        now: Date
    ) -> URL? {
        let temporaryDirectory = fileManager.temporaryDirectory.standardizedFileURL
        let canonicalTemporaryDirectory = temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let canonicalPath = mountPoint.resolvingSymlinksInPath().standardizedFileURL.path
        let temporaryPrefix = canonicalTemporaryDirectory.path.hasSuffix("/")
            ? canonicalTemporaryDirectory.path
            : canonicalTemporaryDirectory.path + "/"
        guard !canonicalPath.hasPrefix("/Volumes/"), canonicalPath.hasPrefix(temporaryPrefix) else { return nil }

        let relativePath = String(canonicalPath.dropFirst(temporaryPrefix.count))
        guard let directoryName = relativePath.split(separator: "/").first,
              directoryName.hasPrefix("\(appName)-Update-") else {
            return nil
        }

        let workDirectory = temporaryDirectory.appendingPathComponent(String(directoryName), isDirectory: true)
        let values = try? workDirectory.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let lastTouched = [values?.creationDate, values?.contentModificationDate].compactMap { $0 }.max()
        guard let lastTouched,
              now.timeIntervalSince(lastTouched) >= staleUpdateMinimumAge else {
            return nil
        }
        return workDirectory
    }

    private nonisolated static func isMounted(_ mountPoint: URL) -> Bool {
        guard let result = try? runCommandResult("/usr/bin/hdiutil", arguments: ["info", "-plist"]) else {
            return true
        }
        let targetPath = mountPoint.resolvingSymlinksInPath().standardizedFileURL.path
        return mountedDiskImages(fromInfoPlist: result.standardOutput).contains {
            $0.mountPoint.resolvingSymlinksInPath().standardizedFileURL.path == targetPath
        }
    }

    private nonisolated static func installReceiptURL(fileManager: FileManager = .default) -> URL {
        let supportRoot = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return supportRoot
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent("update-install-receipt.txt", isDirectory: false)
    }

    private nonisolated static func loadInstallReceipt(at url: URL) -> [String: String]? {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }

        return contents.split(whereSeparator: \.isNewline).reduce(into: [:]) { fields, line in
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            fields[pair[0]] = pair[1]
        }
    }

    @discardableResult
    private nonisolated static func runCommand(_ executablePath: String, arguments: [String]) throws -> String {
        try runCommandResult(executablePath, arguments: arguments).combinedOutput
    }

    private nonisolated static func runCommandResult(
        _ executablePath: String,
        arguments: [String]
    ) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let outputBuffer = CommandOutputBuffer()
        let errorBuffer = CommandOutputBuffer()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let drainGroup = DispatchGroup()
        let outputHandle = outputPipe.fileHandleForReading
        let errorHandle = errorPipe.fileHandleForReading

        drainGroup.enter()
        outputHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                if outputBuffer.markFinished() {
                    drainGroup.leave()
                }
            } else {
                outputBuffer.append(chunk)
            }
        }
        drainGroup.enter()
        errorHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                if errorBuffer.markFinished() {
                    drainGroup.leave()
                }
            } else {
                errorBuffer.append(chunk)
            }
        }

        do {
            try process.run()
        } catch {
            outputHandle.readabilityHandler = nil
            errorHandle.readabilityHandler = nil
            if outputBuffer.markFinished() {
                drainGroup.leave()
            }
            if errorBuffer.markFinished() {
                drainGroup.leave()
            }
            try? outputHandle.close()
            try? errorHandle.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()
            throw error
        }
        try? outputPipe.fileHandleForWriting.close()
        try? errorPipe.fileHandleForWriting.close()
        process.waitUntilExit()

        _ = drainGroup.wait(timeout: .now() + 10)
        outputHandle.readabilityHandler = nil
        errorHandle.readabilityHandler = nil
        if outputBuffer.markFinished() {
            drainGroup.leave()
        }
        if errorBuffer.markFinished() {
            drainGroup.leave()
        }
        try? outputHandle.close()
        try? errorHandle.close()

        let output = outputBuffer.string()
        let error = errorBuffer.string()
        let result = CommandResult(standardOutput: output, standardError: error)
        guard process.terminationStatus == 0 else {
            throw UpdateError.commandFailed(
                command: URL(fileURLWithPath: executablePath).lastPathComponent,
                status: process.terminationStatus,
                output: result.combinedOutput
            )
        }

        return result
    }

    private final class CommandOutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var finished = false

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.withLock {
                data.append(chunk)
            }
        }

        func markFinished() -> Bool {
            lock.withLock {
                guard !finished else { return false }
                finished = true
                return true
            }
        }

        func string() -> String {
            let snapshot = lock.withLock { data }
            return String(data: snapshot, encoding: .utf8) ?? ""
        }
    }

#if DEBUG
    func stagePendingInstallTelemetryForTesting(
        startedAt: Date,
        targetVersion: String,
        assetName: String,
        phaseRecord: PendingUpdatePhaseRecord?
    ) {
        defaults.set(startedAt, forKey: DefaultsKey.installStartedAt)
        defaults.set(targetVersion, forKey: DefaultsKey.installTargetVersion)
        defaults.set(assetName, forKey: DefaultsKey.installAssetName)
        if let phaseRecord {
            Self.savePendingPhaseRecord(phaseRecord, defaults: defaults)
        } else {
            defaults.removeObject(forKey: DefaultsKey.pendingPhaseRecord)
        }
        defaults.synchronize()
    }

    func completePendingInstallTelemetryForTesting(
        currentVersion: String,
        completedAt: Date,
        receipt: [String: String]? = nil
    ) -> LastUpdateSummary? {
        completePendingInstallTelemetry(
            currentVersion: currentVersion,
            completedAt: completedAt,
            receipt: receipt
        )
    }

    func hasPendingInstallTelemetryForTesting() -> Bool {
        defaults.object(forKey: DefaultsKey.installStartedAt) != nil ||
            defaults.object(forKey: DefaultsKey.installTargetVersion) != nil ||
            defaults.object(forKey: DefaultsKey.installAssetName) != nil ||
            defaults.object(forKey: DefaultsKey.pendingPhaseRecord) != nil
    }

    nonisolated static func setLastUpdateSummaryDataForTesting(_ data: Data, defaults: UserDefaults) {
        defaults.set(data, forKey: DefaultsKey.lastUpdateSummary)
    }

    nonisolated static func preferredAssetNameForTesting(_ assetNames: [String]) -> String? {
        let assets = assetNames.map { name in
            GitHubAsset(
                name: name,
                contentType: nil,
                browserDownloadURL: URL(string: "https://example.test/\(name)")!
            )
        }
        return GitHubRelease(
            htmlURL: URL(string: "https://example.test/release")!,
            tagName: "1.0.0",
            name: nil,
            draft: false,
            prerelease: false,
            publishedAt: nil,
            assets: assets
        ).installAsset?.name
    }

    nonisolated static func mountedDiskImageForTesting(
        attachPlist: String,
        fallbackMountPoint: URL
    ) -> (deviceIdentifier: String?, mountPoint: URL) {
        let image = mountedDiskImage(fromAttachPlist: attachPlist, fallbackMountPoint: fallbackMountPoint)
        return (image.deviceIdentifier, image.mountPoint)
    }

    nonisolated static func detachDiskImageForTesting(
        deviceIdentifier: String?,
        mountPoint: URL,
        failuresBeforeSuccess: Int
    ) -> (succeeded: Bool, arguments: [[String]]) {
        var arguments: [[String]] = []
        let image = MountedDiskImage(deviceIdentifier: deviceIdentifier, mountPoint: mountPoint)
        let succeeded = detachDiskImageBestEffort(
            image,
            retryDelays: [0, 0, 0],
            commandRunner: { _, commandArguments in
                arguments.append(commandArguments)
                if arguments.count <= failuresBeforeSuccess {
                    throw CocoaError(.fileWriteUnknown)
                }
            },
            sleeper: { _ in }
        )
        return (succeeded, arguments)
    }

    nonisolated static func staleUpdateWorkDirectoryForTesting(
        mountPoint: URL,
        now: Date = Date()
    ) -> URL? {
        staleUpdateWorkDirectory(for: mountPoint, fileManager: .default, now: now)
    }

    nonisolated static func installHelperContentsForTesting(
        preparedAppURL: URL,
        currentAppURL: URL,
        workDirectory: URL
    ) throws -> String {
        let helperURL = try writeInstallHelper(
            preparedAppURL: preparedAppURL,
            preparedIdentity: "1:2,1:3,",
            currentAppURL: currentAppURL,
            currentIdentity: "1:4,1:5,",
            workDirectory: workDirectory,
            receiptURL: workDirectory.appendingPathComponent("receipt.txt")
        )
        return try String(contentsOf: helperURL, encoding: .utf8)
    }

    nonisolated static func writeInstallHelperForTesting(
        preparedAppURL: URL,
        preparedIdentity: String,
        currentAppURL: URL,
        currentIdentity: String,
        workDirectory: URL,
        receiptURL: URL,
        exitedProcessIdentifier: Int32,
        openCommandURL: URL,
        moveCommandURL: URL,
        launchTimeout: Int
    ) throws -> URL {
        try writeInstallHelper(
            preparedAppURL: preparedAppURL,
            preparedIdentity: preparedIdentity,
            currentAppURL: currentAppURL,
            currentIdentity: currentIdentity,
            workDirectory: workDirectory,
            receiptURL: receiptURL,
            processIdentifier: exitedProcessIdentifier,
            openCommandURL: openCommandURL,
            moveCommandURL: moveCommandURL,
            launchTimeout: launchTimeout
        )
    }

    nonisolated static func runCommandForTesting(_ executablePath: String, arguments: [String]) throws -> String {
        try runCommand(executablePath, arguments: arguments)
    }

    nonisolated static func downloadForTesting(
        assetName: String,
        downloadURL: URL,
        contentType: String? = nil,
        using downloadHandler: (URLRequest) async throws -> (URL, URLResponse)
    ) async throws -> URL {
        let downloaded = try await download(
            asset: GitHubAsset(
                name: assetName,
                contentType: contentType,
                browserDownloadURL: downloadURL
            ),
            using: downloadHandler
        )
        return downloaded.workDirectory
    }
#endif

    private nonisolated static func sanitizedFileName(_ name: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "/:")
        let parts = name.components(separatedBy: invalidCharacters)
        let sanitized = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? "update-archive" : sanitized
    }

    private nonisolated static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private nonisolated static func securityErrorDescription(_ status: OSStatus) -> String {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return "\(message) \(status)"
        }

        return "OSStatus \(status)"
    }

    private func showNoReleasesAlert(presentingWindow: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "No releases are published yet"
        alert.informativeText = "The update checker is configured for MikeMarcin/AllTheThings, but GitHub does not currently list any published releases."
        alert.addButton(withTitle: "Open Releases")
        alert.addButton(withTitle: "OK")

        present(alert, presentingWindow: presentingWindow) { response in
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.open(Self.releasesURL)
            }
        }
    }

    private func showUpToDateAlert(release: GitHubRelease, presentingWindow: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "AllTheThings is up to date"
        alert.informativeText = "The latest published GitHub release is \(release.displayName)."
        alert.addButton(withTitle: "OK")
        present(alert, presentingWindow: presentingWindow)
    }

    private func showUpdateCheckFailedAlert(error: Error, presentingWindow: NSWindow?) {
        let alert = NSAlert(error: error)
        alert.messageText = "Could not check for updates"
        present(alert, presentingWindow: presentingWindow)
    }

    private func showUpdateInstallFailedAlert(
        error: Error,
        release: GitHubRelease,
        presentingWindow: NSWindow?
    ) {
        let alert = NSAlert(error: error)
        alert.messageText = "Could not install update"
        alert.addButton(withTitle: "View Release")
        alert.addButton(withTitle: "OK")
        present(alert, presentingWindow: presentingWindow) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.openReleasePage(release.htmlURL)
            }
        }
    }

    private func showInstallDidNotFinishAlert(version: String, presentingWindow: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "AllTheThings \(version) was not installed"
        alert.informativeText = "The update could not be completed, so AllTheThings is still running version \(currentBundleVersion())."
        present(alert, presentingWindow: presentingWindow, actions: [
            ("OK", {}),
            ("View Releases", { NSWorkspace.shared.open(Self.releasesURL) })
        ])
    }

    /// Shows one button for each action. Escape chooses "Later".
    private func present(
        _ alert: NSAlert,
        presentingWindow: NSWindow?,
        actions: [(title: String, perform: @MainActor () -> Void)]
    ) {
        for action in actions {
            let button = alert.addButton(withTitle: action.title)
            if action.title == "Later" {
                button.keyEquivalent = "\u{1b}"
            }
        }
        present(alert, presentingWindow: presentingWindow) { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard actions.indices.contains(index) else { return }
            actions[index].perform()
        }
    }

    private func present(
        _ alert: NSAlert,
        presentingWindow: NSWindow?,
        completion: ((NSApplication.ModalResponse) -> Void)? = nil
    ) {
        isPresentingAlert = true
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            self?.isPresentingAlert = false
            completion?(response)
        }
        if let presentingWindow, presentingWindow.isVisible {
            alert.beginSheetModal(for: presentingWindow, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }
}

/// Reports how much of a download has arrived, as a fraction from 0 to 1.
private final class DownloadProgressObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?
    private var reportedPercent = -1

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.progress.observe(\.fractionCompleted) { [weak self] taskProgress, _ in
            self?.report(taskProgress.fractionCompleted)
        }
        lock.withLock { self.observation = observation }
    }

    private func report(_ fraction: Double) {
        let percent = Int(fraction * 100)
        let isNew = lock.withLock { () -> Bool in
            guard percent > reportedPercent else { return false }
            reportedPercent = percent
            return true
        }
        if isNew {
            progress(fraction)
        }
    }
}

@MainActor
private final class UpdateProgressWindowController: NSWindowController {
    private let statusLabel = NSTextField(labelWithString: "Preparing update...")
    private let progressIndicator = NSProgressIndicator()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let onCancel: () -> Void

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel

        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2

        progressIndicator.style = .bar
        progressIndicator.isIndeterminate = true
        progressIndicator.maxValue = 1
        progressIndicator.startAnimation(nil)

        cancelButton.keyEquivalent = "\u{1b}"

        let contentView = NSView()
        for view in [statusLabel, progressIndicator, cancelButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 24),
            statusLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            progressIndicator.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 14),
            progressIndicator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            progressIndicator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            cancelButton.topAnchor.constraint(equalTo: progressIndicator.bottomAnchor, constant: 16),
            cancelButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            cancelButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20)
        ])

        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 150),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Updating AllTheThings"
        window.contentView = contentView
        window.isReleasedWhenClosed = false

        super.init(window: window)
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func cancel(_ sender: Any?) {
        cancelButton.isEnabled = false
        updateStatus("Cancelling...")
        onCancel()
    }

    func disableCancellation() {
        cancelButton.isEnabled = false
    }

    /// Pass `nil` while the remaining work cannot be measured.
    func updateProgress(_ fraction: Double?) {
        if let fraction {
            progressIndicator.isIndeterminate = false
            progressIndicator.doubleValue = fraction
        } else {
            progressIndicator.isIndeterminate = true
            progressIndicator.startAnimation(nil)
        }
    }

    func show(attachedTo presentingWindow: NSWindow?) {
        guard let window else { return }

        if let presentingWindow, presentingWindow.isVisible {
            presentingWindow.beginSheet(window)
        } else {
            window.center()
            showWindow(nil)
            NSApp.activate()
        }
    }

    func updateStatus(_ status: String) {
        statusLabel.stringValue = status
    }

    func closeProgress() {
        guard let window else { return }

        if let sheetParent = window.sheetParent {
            sheetParent.endSheet(window)
        } else {
            close()
        }
    }
}
