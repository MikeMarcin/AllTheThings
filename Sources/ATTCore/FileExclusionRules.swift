import Foundation

public struct FileExclusionRules: @unchecked Sendable {
    public static let applicationDataDirectoryPattern = "Library/Application Support/AllTheThings/"

    public static let defaultPatterns = [
        ".git/*",
        "!.git/config",
        "!.git/HEAD",
        "!.git/description",
        "!.git/hooks/**",
        "!.git/info/**",
        ".hg/store/",
        ".svn/pristine/",
        "node_modules/",
        "DerivedData/",
        ".gradle/caches/",
        ".dart_tool/",
        ".next/cache/",
        ".parcel-cache/",
        ".turbo/",
        "*.app/Contents/_CodeSignature/",
        "Xcode.app/Contents/Developer/Platforms/",
        "Xcode.app/Contents/Developer/Toolchains/",
        "Engine/Binaries/ThirdParty/DotNet/",
        "Engine/Binaries/ThirdParty/Python3/",
        "Engine/DerivedDataCache/",
        "Engine/Intermediate/",
        "Engine/Saved/",
        "CMakeFiles/",
        "Testing/Temporary/",
        ".build/**/index/store/",
        ".build/debug/",
        ".build/release/",
        ".build/*/debug/",
        ".build/*/release/",
        ".build/*/index/",
        ".build/*/ModuleCache/",
        ".build/plugins/",
        ".build/artifacts/",
        "buck-out/",
        "bazel-out/",
        ".buckd/",
        "build/.cmake/api/",
        "build/_deps/",
        "build/**/_deps/",
        "build/**/*.tmp*",
        "*.o",
        "*.pyc",
        "*.pyo",
        "*.dSYM/",
        "*.gcda",
        "*.gcno",
        "*.profraw",
        "*.profdata",
        ".venv/",
        "venv/",
        ".tox/",
        "__pycache__/",
        ".pytest_cache/",
        ".mypy_cache/",
        ".ruff_cache/",
        ".cache/",
        applicationDataDirectoryPattern,
        "Library/Caches/",
        ".Trash/"
    ]

    public let patterns: [String]
    private let rules: [Rule]
    private let fastPrunableDirectoryComponents: Set<String>
    // FileIndex copies this value into concurrent scan workers; the reference lock keeps
    // those copies coordinated while they share Rule instances and regex matchers.
    private let decisionLock = NSLock()

    public enum Decision: Sendable, Equatable {
        case index
        case skipButDescend
        case prune

        public var shouldIndex: Bool {
            self == .index
        }

        public var shouldDescend: Bool {
            self != .prune
        }
    }

    public init(patterns: [String] = Self.defaultPatterns) {
        self.patterns = patterns
        let compiledRules = patterns.compactMap(Rule.init(rawPattern:))
        self.rules = compiledRules
        self.fastPrunableDirectoryComponents = Self.computeFastPrunableDirectoryComponents(from: compiledRules)
    }

    public func canPruneDirectoryComponentBeforeStat(_ component: String) -> Bool {
        fastPrunableDirectoryComponents.contains(component.lowercased())
    }

    public func excludes(url: URL, roots: [String], isDirectory: Bool? = nil) -> Bool {
        decision(url: url, roots: roots, isDirectory: isDirectory) != .index
    }

    public func decision(url: URL, roots: [String], isDirectory: Bool? = nil) -> Decision {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        let relativePaths = Self.relativePaths(for: path, roots: roots)
        let effectiveIsDirectory = isDirectory ?? standardized.hasDirectoryPath

        decisionLock.lock()
        defer { decisionLock.unlock() }

        var excluded = false
        var finalMatchingRuleIndex: Int?
        var finalMatchingRule: Rule?

        for (index, rule) in rules.enumerated() {
            let matchesTarget = rule.matches(
                relativePaths: relativePaths,
                isDirectory: effectiveIsDirectory
            )
            let matchesIgnoredAncestor = !matchesTarget && rule.matchesIgnoredAncestor(of: relativePaths)
            guard matchesTarget || matchesIgnoredAncestor else { continue }

            excluded = !rule.isNegated
            finalMatchingRuleIndex = index
            finalMatchingRule = rule
        }

        guard effectiveIsDirectory else {
            return excluded ? .prune : .index
        }

        if finalMatchingRule?.isTraversalOnlyDirectoryReinclude == true {
            return .skipButDescend
        }

        guard excluded else { return .index }
        guard let finalMatchingRuleIndex else { return .prune }

        for rule in rules.dropFirst(finalMatchingRuleIndex + 1)
            where rule.mayReincludeDescendant(of: relativePaths) {
            return .skipButDescend
        }

        return .prune
    }

    private static func relativePaths(for path: String, roots: [String]) -> [String] {
        let normalizedPath = normalizedPathValue(path)
        var relativePaths: [String] = []

        for root in roots.map(normalizedPathValue).sorted(by: { $0.count > $1.count }) {
            if normalizedPath == root {
                relativePaths.append("")
            } else if root == "/", normalizedPath.hasPrefix("/") {
                relativePaths.append(String(normalizedPath.dropFirst()))
            } else if normalizedPath.hasPrefix(root + "/") {
                relativePaths.append(String(normalizedPath.dropFirst(root.count + 1)))
            }
        }

        return relativePaths.isEmpty ? [normalizedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))] : relativePaths
    }

    private static func normalizedPathValue(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var normalized = path.precomposedForExclusionMatching
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static let fastPruneDirectoryComponents: Set<String> = [
        "node_modules",
        "deriveddata",
        ".turbo",
        "cmakefiles",
        "buck-out",
        "bazel-out",
        ".buckd",
        ".venv",
        "venv",
        ".tox",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        ".cache",
        ".trash"
    ]

    private static func computeFastPrunableDirectoryComponents(from rules: [Rule]) -> Set<String> {
        var prunable = Set<String>()
        for (index, rule) in rules.enumerated() {
            guard let component = rule.fastPrunableComponent,
                  Self.fastPruneDirectoryComponents.contains(component) else {
                continue
            }
            let laterRules = rules.dropFirst(index + 1)
            let canBeReincluded = laterRules.contains { laterRule in
                laterRule.isNegated && laterRule.mayReincludeComponentOrDescendant(component)
            }
            if !canBeReincluded {
                prunable.insert(component)
            }
        }
        return prunable
    }

    private final class Rule: @unchecked Sendable {
        let isNegated: Bool
        let isTraversalOnlyDirectoryReinclude: Bool
        let fastPrunableComponent: String?
        private let isDirectoryOnlyWildcard: Bool
        private let isDirectoryPattern: Bool
        private let isAnchored: Bool
        private let containsSlash: Bool
        private let literalPrefix: String
        private let hasPartialComponentLiteralPrefix: Bool
        private let regex: NSRegularExpression

        init?(rawPattern: String) {
            var pattern = rawPattern.precomposedForExclusionMatching.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty, !pattern.hasPrefix("#") else { return nil }

            if pattern.hasSuffix("\r") {
                pattern.removeLast()
            }

            if pattern.hasPrefix("\\#") {
                pattern.removeFirst()
            }

            if pattern.hasPrefix("\\!") {
                isNegated = false
                pattern.removeFirst()
            } else if pattern.hasPrefix("!") {
                isNegated = true
                pattern.removeFirst()
            } else {
                isNegated = false
            }

            pattern = pattern.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty else { return nil }

            isDirectoryPattern = pattern.hasSuffix("/")
            while pattern.hasSuffix("/") {
                pattern.removeLast()
            }

            var anchored = false
            if pattern.hasPrefix("/") {
                anchored = true
                pattern.removeFirst()
            }

            while pattern.hasPrefix("./") {
                pattern.removeFirst(2)
            }

            guard !pattern.isEmpty else { return nil }

            isAnchored = anchored
            containsSlash = pattern.contains("/")
            isDirectoryOnlyWildcard = isNegated && isDirectoryPattern && !containsSlash && pattern == "*"
            isTraversalOnlyDirectoryReinclude = isDirectoryOnlyWildcard
                || (isNegated && pattern.hasSuffix("/**"))
            let prefix = Self.literalPrefix(for: pattern)
            literalPrefix = prefix
            hasPartialComponentLiteralPrefix = !prefix.isEmpty
                && !prefix.hasSuffix("/")
                && prefix.count < pattern.count
            if !isNegated, !isAnchored, !containsSlash,
               !pattern.contains("*"), !pattern.contains("?"), !pattern.contains("["), !pattern.contains("\\") {
                fastPrunableComponent = pattern.lowercased()
            } else {
                fastPrunableComponent = nil
            }

            do {
                regex = try NSRegularExpression(pattern: Self.regexPattern(for: pattern), options: [.caseInsensitive])
            } catch {
                return nil
            }
        }

        func matches(
            relativePaths: [String],
            isDirectory: Bool
        ) -> Bool {
            for relativePath in relativePaths where matches(relativePath: relativePath, isDirectory: isDirectory) {
                return true
            }

            return false
        }

        func mayReincludeDescendant(of relativePaths: [String]) -> Bool {
            guard isNegated, !isDirectoryOnlyWildcard else {
                return false
            }

            if !containsSlash {
                if isAnchored {
                    return relativePaths.contains(where: \.isEmpty)
                }
                return true
            }

            let prefix = literalPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            guard !prefix.isEmpty else { return true }

            return relativePaths.contains { relativePath in
                Self.pathsMayOverlapForDescendant(
                    rulePrefix: prefix,
                    directoryPath: relativePath.lowercased(),
                    isAnchored: isAnchored,
                    hasPartialComponentPrefix: hasPartialComponentLiteralPrefix
                )
            }
        }

        func mayReincludeComponentOrDescendant(_ lowercasedComponent: String) -> Bool {
            guard isNegated, !isDirectoryOnlyWildcard else {
                return false
            }
            if !containsSlash {
                return true
            }
            let prefix = literalPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            guard !prefix.isEmpty else { return true }
            return Self.pathsMayOverlapForDescendant(
                rulePrefix: prefix,
                directoryPath: lowercasedComponent,
                isAnchored: false,
                hasPartialComponentPrefix: hasPartialComponentLiteralPrefix
            )
        }

        func matchesIgnoredAncestor(of relativePaths: [String]) -> Bool {
            guard !isNegated else { return false }

            return relativePaths.contains { relativePath in
                let components = Self.components(for: relativePath)
                guard components.count > 1 else { return false }

                if !containsSlash {
                    let ancestorComponents = components.dropLast()
                    if isAnchored {
                        guard let firstAncestor = ancestorComponents.first else { return false }
                        return matchesWholeString(String(firstAncestor))
                    }

                    return ancestorComponents.contains { matchesWholeString(String($0)) }
                }

                var ancestor = ""
                for component in components.dropLast() {
                    if ancestor.isEmpty {
                        ancestor = String(component)
                    } else {
                        ancestor += "/"
                        ancestor += String(component)
                    }
                    if matchesPathCandidate(ancestor) {
                        return true
                    }
                }

                return false
            }
        }

        private func matches(relativePath: String, isDirectory: Bool) -> Bool {
            if !containsSlash {
                if isAnchored {
                    return matchesPath(relativePath, isDirectory: isDirectory)
                }

                return matchesComponentPattern(relativePath: relativePath, isDirectory: isDirectory)
            }

            return matchesPath(relativePath, isDirectory: isDirectory)
        }

        private func matchesComponentPattern(relativePath: String, isDirectory: Bool) -> Bool {
            let components = Self.components(for: relativePath)
            guard let targetComponent = components.last else { return false }

            if isNegated {
                if isDirectoryPattern, !isDirectory {
                    return false
                }
                return matchesWholeString(targetComponent)
            }

            if isDirectoryPattern {
                let directoryComponents = isDirectory ? components : components.dropLast()
                return directoryComponents.contains { matchesWholeString($0) }
            }

            return components.contains { matchesWholeString($0) }
        }

        private func matchesPath(_ relativePath: String, isDirectory: Bool) -> Bool {
            guard !relativePath.isEmpty else { return false }

            if isNegated {
                if isDirectoryPattern, !isDirectory {
                    return false
                }
                return matchesPathCandidate(relativePath)
            }

            if isDirectoryPattern {
                let prefixes = directoryPrefixes(for: relativePath, isDirectory: isDirectory)
                return prefixes.contains { matchesPathCandidate($0) }
            }

            return matchesPathCandidate(relativePath)
        }

        private func directoryPrefixes(for relativePath: String, isDirectory: Bool) -> [String] {
            let components = Self.components(for: relativePath)
            guard !components.isEmpty else { return [] }

            let prefixCount = isDirectory ? components.count : max(components.count - 1, 0)
            guard prefixCount > 0 else { return [] }

            return (1...prefixCount).map { components.prefix($0).joined(separator: "/") }
        }

        private func matchesPathCandidate(_ candidate: String) -> Bool {
            if matchesWholeString(candidate) {
                return true
            }

            guard !isAnchored else { return false }

            let components = Self.components(for: candidate)
            guard components.count > 1 else { return false }

            for index in 1..<components.count where matchesWholeString(components[index...].joined(separator: "/")) {
                return true
            }

            return false
        }

        private func matchesWholeString(_ value: String) -> Bool {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            return regex.firstMatch(in: value, options: [], range: range) != nil
        }

        private static func regexPattern(for pattern: String) -> String {
            var output = "^"
            var index = pattern.startIndex

            while index < pattern.endIndex {
                let character = pattern[index]
                let nextIndex = pattern.index(after: index)

                if character == "\\", nextIndex < pattern.endIndex {
                    output += NSRegularExpression.escapedPattern(for: String(pattern[nextIndex]))
                    index = pattern.index(after: nextIndex)
                } else if character == "/",
                   nextIndex < pattern.endIndex,
                   pattern[nextIndex] == "*" {
                    let secondStar = pattern.index(after: nextIndex)
                    if secondStar < pattern.endIndex, pattern[secondStar] == "*",
                       pattern.index(after: secondStar) == pattern.endIndex {
                        output += "(?:/.*)?"
                        index = pattern.endIndex
                    } else {
                        output += "/"
                        index = nextIndex
                    }
                } else if character == "*" {
                    if nextIndex < pattern.endIndex, pattern[nextIndex] == "*" {
                        let afterDoubleStar = pattern.index(after: nextIndex)
                        if afterDoubleStar < pattern.endIndex, pattern[afterDoubleStar] == "/" {
                            output += "(?:.*/)?"
                            index = pattern.index(after: afterDoubleStar)
                        } else {
                            output += ".*"
                            index = afterDoubleStar
                        }
                    } else {
                        output += "[^/]*"
                        index = nextIndex
                    }
                } else if character == "?" {
                    output += "[^/]"
                    index = nextIndex
                } else if character == "[", let characterClass = regexCharacterClass(in: pattern, from: index) {
                    output += characterClass.pattern
                    index = characterClass.endIndex
                } else {
                    output += NSRegularExpression.escapedPattern(for: String(character))
                    index = nextIndex
                }
            }

            output += "$"
            return output
        }

        private static func literalPrefix(for pattern: String) -> String {
            var output = ""
            var index = pattern.startIndex

            while index < pattern.endIndex {
                let character = pattern[index]
                if character == "\\" {
                    let nextIndex = pattern.index(after: index)
                    guard nextIndex < pattern.endIndex else {
                        output.append(character)
                        break
                    }
                    output.append(pattern[nextIndex])
                    index = pattern.index(after: nextIndex)
                    continue
                }
                if character == "*" || character == "?" || character == "[" {
                    break
                }
                output.append(character)
                index = pattern.index(after: index)
            }

            return output
        }

        private static func regexCharacterClass(
            in pattern: String,
            from startIndex: String.Index
        ) -> (pattern: String, endIndex: String.Index)? {
            var index = pattern.index(after: startIndex)
            guard index < pattern.endIndex else { return nil }

            var output = "["
            var hasContent = false
            if pattern[index] == "!" || pattern[index] == "^" {
                output += "^/"
                index = pattern.index(after: index)
            }

            while index < pattern.endIndex {
                let character = pattern[index]
                let nextIndex = pattern.index(after: index)

                if character == "]", hasContent {
                    output += "]"
                    return (output, nextIndex)
                }

                guard character != "/" else { return nil }
                output += escapedCharacterClassLiteral(character)
                hasContent = true
                index = nextIndex
            }

            return nil
        }

        private static func escapedCharacterClassLiteral(_ character: Character) -> String {
            switch character {
            case "\\":
                return "\\\\"
            case "[":
                return "\\["
            case "]":
                return "\\]"
            default:
                return String(character)
            }
        }

        private static func pathsMayOverlapForDescendant(
            rulePrefix: String,
            directoryPath: String,
            isAnchored: Bool,
            hasPartialComponentPrefix: Bool
        ) -> Bool {
            guard !directoryPath.isEmpty else { return true }
            func overlaps(_ candidateDirectory: String) -> Bool {
                if rulePrefix == candidateDirectory
                    || rulePrefix.hasPrefix(candidateDirectory + "/")
                    || candidateDirectory.hasPrefix(rulePrefix + "/") {
                    return true
                }
                if hasPartialComponentPrefix, candidateDirectory.hasPrefix(rulePrefix) {
                    return true
                }
                return false
            }

            if overlaps(directoryPath) {
                return true
            }
            guard !isAnchored else { return false }

            let components = directoryPath.split(separator: "/")
            return components.indices.contains { start in
                let suffix = components[start...].joined(separator: "/")
                return overlaps(suffix)
            }
        }

        private static func components(for path: String) -> [String] {
            path.split(separator: "/").map(String.init)
        }
    }
}

extension String {
    /// Regular expressions compare code points, but a volume can store `é` as one
    /// code point or two, so patterns and paths must agree on a form first.
    var precomposedForExclusionMatching: String {
        utf8.allSatisfy { $0 < 128 } ? self : precomposedStringWithCanonicalMapping
    }
}
