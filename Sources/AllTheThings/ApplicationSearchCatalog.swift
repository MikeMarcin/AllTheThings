import ATTCore
import Foundation

struct ApplicationSearchQuery: Equatable, Sendable {
    let searchText: String

    static func parse(_ query: String) -> ApplicationSearchQuery? {
        let parts = splitQuery(query)
        var appValues: [String] = []
        var remaining: [String] = []

        for part in parts {
            guard let colon = part.firstIndex(of: ":") else {
                remaining.append(part)
                continue
            }
            let prefix = part[..<colon].lowercased()
            guard ["app", "apps", "application", "applications"].contains(prefix) else {
                remaining.append(part)
                continue
            }
            appValues.append(String(part[part.index(after: colon)...]))
        }

        guard !appValues.isEmpty else { return nil }
        let nonemptyAppValues = appValues.filter { !$0.isEmpty }
        return ApplicationSearchQuery(searchText: (remaining + nonemptyAppValues).joined(separator: " "))
    }

    private static func splitQuery(_ query: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false

        for character in query.trimmingCharacters(in: .whitespacesAndNewlines) {
            if character == "\"" {
                current.append(character)
                inQuote.toggle()
            } else if character.isWhitespace, !inQuote {
                if !current.isEmpty {
                    parts.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty {
            parts.append(current)
        }
        return parts
    }
}

final class ApplicationSearchCatalog: @unchecked Sendable {
    private struct AppEntry {
        let record: FileRecord
        let rootPath: String
        let aliases: [AppAlias]
        let appName: String
        let normalizedAppName: String

        init(record: FileRecord, rootPath: String, aliases: [AppAlias]) {
            self.record = record
            self.rootPath = rootPath
            self.aliases = aliases
            appName = record.name.removingAppExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            normalizedAppName = FuzzyMatcher.normalize(appName)
        }
    }

    private struct AppAlias {
        let value: String
        let source: String
    }

    private let fileManager: FileManager
    private let lock = NSLock()
    private var cachedRootPaths: [String] = []
    private var cachedEntries: [AppEntry] = []
    private var cacheGeneration: UInt64 = 0

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        cacheGeneration &+= 1
        cachedRootPaths = []
        cachedEntries = []
    }

    func search(
        queryText: String,
        roots: [URL],
        sort: SortSpec,
        maxResults: Int = 2_000,
        shouldCancel: () -> Bool = { false }
    ) -> SearchResponse? {
        let startedAt = Date()
        guard let entries = appEntries(for: roots, shouldCancel: shouldCancel) else { return nil }

        let trimmedQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryIsEmpty = trimmedQuery.isEmpty
        let parsedQuery = FuzzyMatcher.parse(trimmedQuery)
        // Only the parsed matcher evaluates exclusions. Raw name and compact
        // alias matches could otherwise put an excluded app back in the list.
        let matchAppNames = !queryIsEmpty && !parsedQuery.hasExclusions
        let normalizedQuery = matchAppNames ? FuzzyMatcher.normalize(trimmedQuery) : ""
        let aliasQuery = matchAppNames ? Self.compactAlias(trimmedQuery) : ""
        var results: [SearchResult] = []
        results.reserveCapacity(min(entries.count, max(maxResults, 0)))

        for entry in entries {
            if shouldCancel() {
                return nil
            }

            let appNameMatch = matchAppNames ? Self.appNameExplanation(
                entry: entry,
                query: trimmedQuery,
                normalizedQuery: normalizedQuery
            ) : nil
            let recordMatch = queryIsEmpty ? nil : FuzzyMatcher.explain(record: entry.record, parsedQuery: parsedQuery)
            let aliasMatch = matchAppNames ? Self.aliasExplanation(
                aliases: entry.aliases,
                query: trimmedQuery,
                normalizedQuery: aliasQuery
            ) : nil
            let match = Self.bestAppExplanation(
                appNameMatch: appNameMatch,
                recordMatch: recordMatch,
                aliasMatch: aliasMatch
            )
            guard queryIsEmpty || match != nil else { continue }

            results.append(SearchResult(
                record: entry.record,
                score: match?.score ?? 0,
                match: match,
                rootPath: entry.rootPath
            ))
        }

        let totalMatches = results.count
        results.sort { lhs, rhs in
            Self.compare(lhs, rhs, sort: sort, queryIsEmpty: queryIsEmpty)
        }
        if maxResults >= 0, results.count > maxResults {
            results = Array(results.prefix(maxResults))
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        return SearchResponse(
            results: results,
            totalMatches: totalMatches,
            elapsed: elapsed,
            snapshotRevision: nil,
            usesIndexedCandidates: true,
            executionProfile: SearchExecutionProfile(
                executionPath: .applicationCatalog,
                indexesUsed: [.applicationCatalog],
                candidateCount: entries.count,
                scannedRowCount: entries.count,
                elapsed: elapsed
            )
        )
    }

    private func appEntries(for roots: [URL], shouldCancel: () -> Bool) -> [AppEntry]? {
        let standardizedRoots = roots.map(\.standardizedFileURL)
        let rootPaths = standardizedRoots.map(\.path)

        let (cached, generation) = lock.withLock {
            (rootPaths == cachedRootPaths ? cachedEntries : nil, cacheGeneration)
        }
        if let cached { return cached }

        guard !shouldCancel() else { return nil }

        var entries: [AppEntry] = []
        var seenAppPaths = Set<String>()
        var visitedDirectories = Set<String>()

        for root in standardizedRoots {
            if shouldCancel() {
                return nil
            }

            if root.pathExtension.lowercased() == "app" {
                guard seenAppPaths.insert(root.path).inserted else { continue }
                if let record = Self.appRecord(for: root) {
                    entries.append(AppEntry(
                        record: record,
                        rootPath: root.path,
                        aliases: Self.aliases(for: root, record: record)
                    ))
                }
                continue
            }

            let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
            guard visitedDirectories.insert(canonicalRoot).inserted else { continue }
            guard scan(
                root,
                rootPath: root.path,
                entries: &entries,
                seenAppPaths: &seenAppPaths,
                visitedDirectories: &visitedDirectories,
                shouldCancel: shouldCancel
            ) else {
                return nil
            }
        }

        entries.sort { lhs, rhs in
            if lhs.record.normalizedName != rhs.record.normalizedName {
                return lhs.record.normalizedName < rhs.record.normalizedName
            }
            return lhs.record.path < rhs.record.path
        }
        guard !shouldCancel() else { return nil }
        return lock.withLock {
            // An event may have invalidated this scan while the lock was released.
            guard generation == cacheGeneration else { return nil }
            if rootPaths == cachedRootPaths { return cachedEntries }
            cachedRootPaths = rootPaths
            cachedEntries = entries
            return entries
        }
    }

    private static let scanResourceKeys: [URLResourceKey] = [
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .isPackageKey
    ]
    private static let scanResourceKeySet = Set(scanResourceKeys)

    private static func appRecord(for url: URL, isSymbolicLink: Bool? = nil) -> FileRecord? {
        let symlink: Bool
        if let isSymbolicLink {
            symlink = isSymbolicLink
        } else {
            symlink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
        }
        if symlink {
            let resolved = url.resolvingSymlinksInPath()
            guard let resolvedValues = try? resolved.resourceValues(forKeys: FileRecord.resourceKeys),
                  resolvedValues.isDirectory == true else {
                return nil
            }
            return FileRecord(url: url, resourceValues: resolvedValues)
        }
        guard let values = try? url.resourceValues(forKeys: FileRecord.resourceKeys),
              values.isDirectory == true else {
            return nil
        }
        return FileRecord(url: url, resourceValues: values)
    }

    @discardableResult
    private func scan(
        _ directory: URL,
        rootPath: String,
        entries: inout [AppEntry],
        seenAppPaths: inout Set<String>,
        visitedDirectories: inout Set<String>,
        shouldCancel: () -> Bool
    ) -> Bool {
        guard !shouldCancel() else { return false }
        let children = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Self.scanResourceKeys,
            options: [.skipsHiddenFiles]
        )) ?? []

        for child in children {
            if shouldCancel() {
                return false
            }

            guard let values = try? child.resourceValues(forKeys: Self.scanResourceKeySet) else { continue }
            let isSymbolicLink = values.isSymbolicLink ?? false
            let isDirectory = values.isDirectory ?? false
            let standardized = child.standardizedFileURL

            if standardized.pathExtension.lowercased() == "app" {
                guard isDirectory || isSymbolicLink else { continue }
                guard seenAppPaths.insert(standardized.path).inserted else { continue }
                if let record = Self.appRecord(for: standardized, isSymbolicLink: isSymbolicLink) {
                    entries.append(AppEntry(
                        record: record,
                        rootPath: rootPath,
                        aliases: Self.aliases(for: standardized, record: record)
                    ))
                }
                continue
            }

            guard isDirectory, !isSymbolicLink, values.isPackage != true else { continue }
            let canonicalChild = standardized.resolvingSymlinksInPath().standardizedFileURL.path
            guard visitedDirectories.insert(canonicalChild).inserted else { continue }

            guard scan(
                standardized,
                rootPath: rootPath,
                entries: &entries,
                seenAppPaths: &seenAppPaths,
                visitedDirectories: &visitedDirectories,
                shouldCancel: shouldCancel
            ) else {
                return false
            }
        }

        return true
    }

    private static func compare(_ lhs: SearchResult, _ rhs: SearchResult, sort: SortSpec, queryIsEmpty: Bool) -> Bool {
        let ascending = sort.ascending

        func ordered<T: Comparable>(_ left: T, _ right: T) -> Bool? {
            guard left != right else { return nil }
            return ascending ? left < right : left > right
        }

        if !queryIsEmpty {
            let lhsQuality = lhs.match?.quality ?? MatchQuality(matchClass: .metadata, scoreBin: 0)
            let rhsQuality = rhs.match?.quality ?? MatchQuality(matchClass: .metadata, scoreBin: 0)
            if lhsQuality != rhsQuality {
                return lhsQuality > rhsQuality
            }

            let lhsAliasDerived = lhs.match?.isAliasDerived ?? false
            let rhsAliasDerived = rhs.match?.isAliasDerived ?? false
            if lhsAliasDerived != rhsAliasDerived {
                return !lhsAliasDerived
            }
        }

        let primary: Bool?
        switch sort.column {
        case .relevance:
            if queryIsEmpty {
                primary = ordered(lhs.record.modifiedTime, rhs.record.modifiedTime)
            } else {
                primary = nil
            }
        case .name:
            primary = ordered(lhs.record.normalizedName, rhs.record.normalizedName)
        case .path:
            primary = ordered(lhs.record.normalizedPath, rhs.record.normalizedPath)
        case .modified:
            primary = ordered(lhs.record.modifiedTime, rhs.record.modifiedTime)
        case .created:
            primary = ordered(lhs.record.createdTime ?? 0, rhs.record.createdTime ?? 0)
        case .size:
            primary = ordered(lhs.record.sizeBytes, rhs.record.sizeBytes)
        case .fileExtension:
            primary = ordered(lhs.record.fileExtension, rhs.record.fileExtension)
        case .kind:
            primary = ordered(kindName(for: lhs.record), kindName(for: rhs.record))
        case .volume:
            primary = ordered(lhs.record.volumeName, rhs.record.volumeName)
        case .root:
            primary = ordered(lhs.rootPath ?? "", rhs.rootPath ?? "")
        }

        if let primary {
            return primary
        }

        if lhs.record.normalizedName != rhs.record.normalizedName {
            return lhs.record.normalizedName < rhs.record.normalizedName
        }

        return lhs.record.path < rhs.record.path
    }

    private static func kindName(for record: FileRecord) -> String {
        record.isDirectory && record.fileExtension == "app" ? "Application" : (record.isDirectory ? "Folder" : "File")
    }

    private static func bestExplanation(_ lhs: MatchExplanation?, _ rhs: MatchExplanation?) -> MatchExplanation? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case let (lhs?, nil):
            return lhs
        case let (nil, rhs?):
            return rhs
        case let (lhs?, rhs?):
            if lhs.quality != rhs.quality {
                return lhs.quality > rhs.quality ? lhs : rhs
            }
            return lhs.score >= rhs.score ? lhs : rhs
        }
    }

    private static func bestAppExplanation(
        appNameMatch: MatchExplanation?,
        recordMatch: MatchExplanation?,
        aliasMatch: MatchExplanation?
    ) -> MatchExplanation? {
        return bestExplanation(bestExplanation(appNameMatch, recordMatch), aliasMatch)
    }

    private static func appNameExplanation(entry: AppEntry, query: String, normalizedQuery: String) -> MatchExplanation? {
        let appName = entry.appName
        let normalizedAppName = entry.normalizedAppName
        guard !normalizedAppName.isEmpty, !normalizedQuery.isEmpty else { return nil }

        if normalizedAppName == normalizedQuery {
            return MatchExplanation(
                matchClass: .exact,
                score: 11_800,
                field: .name,
                reason: "App name exactly matched \"\(query)\"",
                spans: [
                    MatchSpan(
                        field: .name,
                        location: 0,
                        length: appName.utf16.count,
                        style: .contiguous
                    )
                ]
            )
        }

        if normalizedAppName.hasPrefix(normalizedQuery) {
            return MatchExplanation(
                matchClass: .prefix,
                score: 9_700,
                field: .name,
                reason: "App name starts with \"\(query)\"",
                spans: [
                    MatchSpan(
                        field: .name,
                        location: 0,
                        length: min(appName.utf16.count, query.utf16.count),
                        style: .contiguous
                    )
                ]
            )
        }

        return nil
    }

    private static func aliasExplanation(aliases: [AppAlias], query: String, normalizedQuery: String) -> MatchExplanation? {
        guard !normalizedQuery.isEmpty else { return nil }

        var best: MatchExplanation?
        for alias in aliases {
            let explanation: MatchExplanation?
            if alias.value == normalizedQuery {
                explanation = MatchExplanation(
                    matchClass: .exact,
                    score: 9_600,
                    field: .name,
                    reason: "App alias from \(alias.source) exactly matched \"\(query)\"",
                    isAliasDerived: true
                )
            } else if alias.value.hasPrefix(normalizedQuery) {
                explanation = MatchExplanation(
                    matchClass: .prefix,
                    score: 7_600 - min(alias.value.count, 300),
                    field: .name,
                    reason: "App alias from \(alias.source) starts with \"\(query)\"",
                    isAliasDerived: true
                )
            } else {
                explanation = nil
            }

            best = bestExplanation(best, explanation)
        }

        return best
    }

    private static func aliases(for appURL: URL, record: FileRecord) -> [AppAlias] {
        var builder = AliasBuilder()
        builder.addNameAliases(record.name.removingAppExtension, source: "app name")

        guard let info = infoPlist(for: appURL) else {
            return builder.aliases
        }

        if let identifier = stringValue(for: "CFBundleIdentifier", in: info) {
            for component in identifierComponents(identifier) {
                builder.add(component, source: "bundle identifier")
            }
        }

        for key in ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"] {
            if let value = stringValue(for: key, in: info) {
                builder.addNameAliases(value, source: key)
            }
        }

        for urlType in urlTypes(in: info) {
            if let urlName = stringValue(for: "CFBundleURLName", in: urlType) {
                builder.addNameAliases(urlName, source: "URL name")
            }
            for scheme in stringArrayValue(for: "CFBundleURLSchemes", in: urlType) {
                builder.add(scheme, source: "URL scheme")
            }
        }

        return builder.aliases
    }

    private static func infoPlist(for appURL: URL) -> [String: Any]? {
        let infoURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard
            let data = try? Data(contentsOf: infoURL),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
            let dictionary = plist as? [String: Any]
        else {
            return nil
        }

        return dictionary
    }

    private static func urlTypes(in info: [String: Any]) -> [[String: Any]] {
        guard let types = info["CFBundleURLTypes"] else { return [] }
        if let dictionaries = types as? [[String: Any]] {
            return dictionaries
        }
        if let dictionaries = types as? [NSDictionary] {
            return dictionaries.compactMap { $0 as? [String: Any] }
        }
        return []
    }

    private static func stringValue(for key: String, in dictionary: [String: Any]) -> String? {
        guard let value = dictionary[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stringArrayValue(for key: String, in dictionary: [String: Any]) -> [String] {
        guard let values = dictionary[key] else { return [] }
        if let strings = values as? [String] {
            return strings
        }
        if let strings = values as? NSArray {
            return strings.compactMap { $0 as? String }
        }
        return []
    }

    private static func identifierComponents(_ identifier: String) -> [String] {
        let ignored = Set(["com", "org", "net", "io", "app", "apps"])
        return identifier
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !ignored.contains(compactAlias($0)) }
    }

    private static func generatedNameAliases(from value: String) -> [String] {
        let words = aliasWords(from: value)
        guard !words.isEmpty else { return [] }

        var aliases: [String] = []
        aliases.append(words.joined())

        if words.count > 1 {
            aliases.append(words.map { String($0.prefix(1)) }.joined())
        }

        if words.count > 2, let last = words.last {
            aliases.append(words.dropLast().map { String($0.prefix(1)) }.joined() + last)
        }

        return aliases
    }

    private static func aliasWords(from value: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previousWasLowercaseOrDigit = false

        func appendCurrent() {
            guard !current.isEmpty else { return }
            words.append(current)
            current = ""
        }

        for scalar in value.unicodeScalars {
            let character = Character(scalar)
            if CharacterSet.alphanumerics.contains(scalar) {
                let string = String(character)
                let isUppercase = string.rangeOfCharacter(from: .uppercaseLetters) != nil
                let isLowercaseOrDigit = string.rangeOfCharacter(from: .lowercaseLetters) != nil
                    || string.rangeOfCharacter(from: .decimalDigits) != nil
                if isUppercase, previousWasLowercaseOrDigit {
                    appendCurrent()
                }
                current += string.lowercased()
                previousWasLowercaseOrDigit = isLowercaseOrDigit
            } else {
                appendCurrent()
                previousWasLowercaseOrDigit = false
            }
        }
        appendCurrent()

        return words
    }

    private static func compactAlias(_ value: String) -> String {
        FuzzyMatcher.normalize(value)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private struct AliasBuilder {
        private var seen = Set<String>()
        private(set) var aliases: [AppAlias] = []

        mutating func add(_ value: String, source: String) {
            let alias = ApplicationSearchCatalog.compactAlias(value)
            guard alias.count >= 2, seen.insert(alias).inserted else { return }
            aliases.append(AppAlias(value: alias, source: source))
        }

        mutating func addNameAliases(_ value: String, source: String) {
            add(value, source: source)
            for alias in ApplicationSearchCatalog.generatedNameAliases(from: value) {
                add(alias, source: source)
            }
        }
    }
}

private extension String {
    var removingAppExtension: String {
        guard lowercased().hasSuffix(".app") else { return self }
        return String(dropLast(4))
    }
}
