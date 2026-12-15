import Foundation

protocol SearchRecordReadable {
    var path: String { get }
    var name: String { get }
    var directoryPath: String { get }
    var fileExtension: String { get }
    var sizeBytes: UInt64 { get }
    var modifiedTime: TimeInterval { get }
    var createdTime: TimeInterval? { get }
    var isDirectory: Bool { get }
    var isHidden: Bool { get }
    var volumeName: String { get }
    var normalizedName: String { get }
    var normalizedPath: String { get }
    var normalizedDirectoryPath: String { get }
    var rootPath: String? { get }
}

extension SearchRecordReadable {
    var rootPath: String? { nil }

    var normalizedDirectoryPath: String {
        let suffix = "/" + normalizedName
        guard normalizedPath.hasSuffix(suffix) else {
            return FuzzyMatcher.normalize(directoryPath)
        }
        return String(normalizedPath.dropLast(suffix.count))
    }
}

extension FileRecord: SearchRecordReadable {}
extension RecordSearchView: SearchRecordReadable {}

public enum FuzzyMatcher {
    public struct ParsedQuery: Sendable {
        let positive: [QueryClause]
        let negative: [QueryClause]

        public var hasExclusions: Bool { !negative.isEmpty }

        var isEmpty: Bool {
            positive.isEmpty && negative.isEmpty
        }
    }

    struct QueryClause: Sendable {
        let alternatives: [QueryPart]
    }

    struct SearchPattern: Sendable {
        let token: String
        fileprivate let wildcardTokens: [WildcardToken]

        func matchesWildcard(_ text: String) -> Bool {
            FuzzyMatcher.wildcardMatches(text, tokens: wildcardTokens)
        }

        var wildcardLiterals: [String]? {
            FuzzyMatcher.exactWildcardLiteralAlternatives(wildcardTokens)
        }
    }

    enum QueryPart: Sendable {
        case text(field: QueryField, pattern: SearchPattern, mode: MatchMode)
        case fileExtension(SearchPattern, mode: MatchMode)
        case kind(String)
    }

    enum QueryField: Sendable {
        case any
        case name
        case path
    }

    enum MatchMode: Sendable {
        case fuzzy
        case exact
        case wildcard
    }

    public static func normalize(_ value: String) -> String {
        if value.utf8.allSatisfy({ $0 < 128 }) { return value.lowercased() }
        return value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .precomposedStringWithCanonicalMapping
    }

    static func scoreNormalizedText(_ text: String, matching token: String) -> Int? {
        guard !token.isEmpty, !text.isEmpty else { return nil }
        if text == token { return 10_000 }
        if text.hasPrefix(token) { return 8_000 - (text.count - token.count) }
        if let range = text.range(of: token) {
            return 6_000 - text.distance(from: text.startIndex, to: range.lowerBound)
        }
        return subsequenceScore(text: text, token: token)
    }

    public static func parse(_ query: String) -> ParsedQuery {
        let rawParts = splitQuery(query)
        var positives: [QueryClause] = []
        var negatives: [QueryClause] = []

        for raw in rawParts {
            let parsed = parseClause(raw)
            guard !parsed.clause.alternatives.isEmpty else {
                continue
            }

            if parsed.isNegative {
                negatives.append(parsed.clause)
            } else {
                positives.append(parsed.clause)
            }
        }

        return ParsedQuery(positive: positives, negative: negatives)
    }

    public static func score(record: FileRecord, query: String) -> Int? {
        let parsed = parse(query)
        return score(record: record, parsedQuery: parsed)
    }

    public static func score(record: FileRecord, parsedQuery: ParsedQuery) -> Int? {
        guard !parsedQuery.isEmpty else { return 0 }
        return explain(record: record, parsedQuery: parsedQuery)?.score
    }

    static func score(record: RecordSearchView, parsedQuery: ParsedQuery) -> Int? {
        guard !parsedQuery.isEmpty else { return 0 }
        return explain(record: record, parsedQuery: parsedQuery)?.score
    }

    public static func explain(record: FileRecord, query: String) -> MatchExplanation? {
        explain(record: record, parsedQuery: parse(query))
    }

    public static func explain(record: FileRecord, parsedQuery: ParsedQuery) -> MatchExplanation? {
        explainReadable(record: record, parsedQuery: parsedQuery)
    }

    static func explain(record: RecordSearchView, parsedQuery: ParsedQuery) -> MatchExplanation? {
        explainReadable(record: record, parsedQuery: parsedQuery)
    }

    private static func explainReadable<Record: SearchRecordReadable>(record: Record, parsedQuery: ParsedQuery) -> MatchExplanation? {
        guard !parsedQuery.isEmpty else { return nil }

        var total = 0
        var spans: [MatchSpan] = []
        var best: MatchExplanation?
        for clause in parsedQuery.positive {
            guard let explanation = explain(clause: clause, record: record) else {
                return nil
            }
            total += explanation.score
            spans.append(contentsOf: explanation.spans)
            if bestMatch(explanation, beats: best) {
                best = explanation
            }
        }

        for negative in parsedQuery.negative where literalNegativeMatches(clause: negative, record: record) {
            return nil
        }

        let depthPenalty = pathDepthPenalty(record.path)
        let hiddenPenalty = record.isHidden ? 35 : 0
        let finalScore = total - depthPenalty - hiddenPenalty
        if parsedQuery.positive.isEmpty {
            return MatchExplanation(
                matchClass: .metadata,
                score: finalScore,
                field: .name,
                reason: "Did not match excluded terms"
            )
        }
        guard let best else { return nil }
        let reason = parsedQuery.positive.count == 1
            ? best.reason
            : "Matched all query terms"
        return MatchExplanation(
            matchClass: best.matchClass,
            score: finalScore,
            field: best.field,
            reason: reason,
            spans: spans
        )
    }

    static func pathDepthPenalty(_ path: String) -> Int {
        var penalty = 0
        for byte in path.utf8 where byte == UInt8(ascii: "/") {
            penalty += 4
            if penalty == 120 { break }
        }
        return penalty
    }

    public static func primaryHighlightToken(for query: String) -> String? {
        for clause in parse(query).positive {
            for part in clause.alternatives {
                switch part {
                case .text(_, let pattern, _):
                    return pattern.token.removingWildcardSyntax
                case .fileExtension(let pattern, _):
                    return pattern.token.removingWildcardSyntax
                case .kind:
                    continue
                }
            }
        }
        return nil
    }

    private static func score<Record: SearchRecordReadable>(clause: QueryClause, record: Record) -> Int? {
        explain(clause: clause, record: record)?.score
    }

    private static func score<Record: SearchRecordReadable>(part: QueryPart, record: Record) -> Int? {
        explain(part: part, record: record)?.score
    }

    private static func explain<Record: SearchRecordReadable>(clause: QueryClause, record: Record) -> MatchExplanation? {
        var best: MatchExplanation?
        for part in clause.alternatives {
            if let candidate = explain(part: part, record: record), bestMatch(candidate, beats: best) {
                best = candidate
            }
        }
        return best
    }

    private static func explain<Record: SearchRecordReadable>(part: QueryPart, record: Record) -> MatchExplanation? {
        switch part {
        case .fileExtension(let pattern, let mode):
            return extensionExplanation(record: record, pattern: pattern, mode: mode)
        case .kind(let token):
            return kindExplanation(record: record, token: token)
        case .text(let field, let pattern, let mode):
            return textExplanation(record: record, field: field, pattern: pattern, mode: mode)
        }
    }

    private static func literalNegativeMatches<Record: SearchRecordReadable>(
        clause: QueryClause,
        record: Record
    ) -> Bool {
        clause.alternatives.contains { part in
            switch part {
            case .text(let field, let pattern, let mode):
                switch mode {
                case .exact:
                    return exactExplanation(record: record, field: field, token: pattern.token) != nil
                case .wildcard:
                    return wildcardExplanation(record: record, field: field, pattern: pattern) != nil
                case .fuzzy:
                    switch field {
                    case .any:
                        return record.normalizedName.contains(pattern.token)
                            || record.normalizedDirectoryPath.contains(pattern.token)
                    case .name:
                        return record.normalizedName.contains(pattern.token)
                    case .path:
                        return record.normalizedDirectoryPath.contains(pattern.token)
                    }
                }
            case .fileExtension(let pattern, let mode):
                return extensionExplanation(record: record, pattern: pattern, mode: mode) != nil
            case .kind(let token):
                return kindExplanation(record: record, token: token) != nil
            }
        }
    }

    private static func textScore<Record: SearchRecordReadable>(record: Record, field: QueryField, pattern: SearchPattern, mode: MatchMode) -> Int? {
        textExplanation(record: record, field: field, pattern: pattern, mode: mode)?.score
    }

    private static func textExplanation<Record: SearchRecordReadable>(
        record: Record,
        field: QueryField,
        pattern: SearchPattern,
        mode: MatchMode
    ) -> MatchExplanation? {
        let token = pattern.token
        guard !token.isEmpty else { return nil }

        switch mode {
        case .exact:
            return exactExplanation(record: record, field: field, token: token)
        case .wildcard:
            return wildcardExplanation(record: record, field: field, pattern: pattern)
        case .fuzzy:
            if tokenContainsPathSeparator(token) {
                return structuredPathExplanation(record: record, field: field, token: token)
            }

            switch field {
            case .any:
                let nameMatch = stringExplanation(
                    text: record.normalizedName,
                    sourceText: record.name,
                    field: .name,
                    token: token,
                    basenameBias: true
                )
                // Every filename class outranks weakPath. In particular, a
                // literal prefix must not pay for typo matching every ancestor.
                if let nameMatch { return nameMatch }
                return fuzzyPathExplanation(record: record, pattern: pattern).map {
                    adjustedExplanation($0, scoreDelta: -400, preferredClass: .weakPath)
                }
            case .name:
                return stringExplanation(
                    text: record.normalizedName,
                    sourceText: record.name,
                    field: .name,
                    token: token,
                    basenameBias: true
                )
            case .path:
                return fuzzyPathExplanation(record: record, pattern: pattern)
            }
        }
    }

    private static func structuredPathScore<Record: SearchRecordReadable>(record: Record, field: QueryField, token: String) -> Int? {
        structuredPathExplanation(record: record, field: field, token: token)?.score
    }

    private static func structuredPathExplanation<Record: SearchRecordReadable>(
        record: Record,
        field: QueryField,
        token: String
    ) -> MatchExplanation? {
        switch field {
        case .name:
            return nil
        case .any, .path:
            let path = field == .path ? record.normalizedDirectoryPath : record.normalizedPath
            guard let match = structuredPathMatches(path: path, pattern: token) else {
                return nil
            }
            let base = field == .path ? 4_500 : 4_100
            let anchorBonus = match.startsAtRoot ? 450 : 0
            let consumedBonus = min(match.matchedSegments * 90, 720)
            let score = base + anchorBonus + consumedBonus - min(match.startSegment * 80, 800)
            return MatchExplanation(
                matchClass: .weakPath,
                score: score,
                field: .path,
                reason: "Path matched \"\(token)\""
            )
        }
    }

    private static func fuzzyPathScore<Record: SearchRecordReadable>(record: Record, pattern: SearchPattern) -> Int? {
        fuzzyPathExplanation(record: record, pattern: pattern)?.score
    }

    private static func fuzzyPathExplanation<Record: SearchRecordReadable>(
        record: Record,
        pattern: SearchPattern
    ) -> MatchExplanation? {
        if let exactPathMatch = exactExplanation(record: record, field: .path, token: pattern.token) {
            return adjustedExplanation(exactPathMatch, preferredClass: .weakPath, preferredField: .ancestorPath)
        }

        guard pattern.token.count <= 3 else { return nil }
        return shortPathExplanation(
            source: record.directoryPath, normalized: record.normalizedDirectoryPath, token: pattern.token
        )
    }

    static func shortPathMatches(source: String, normalized: String, token: String) -> Bool {
        normalized.contains(token) || shortPathExplanation(source: source, normalized: normalized, token: token) != nil
    }

    private static func shortPathExplanation(source: String, normalized: String, token: String) -> MatchExplanation? {
        var best: MatchExplanation?
        for component in pathComponentsWithRanges(source, normalizedPath: normalized) {
            if let match = stringExplanation(
                text: component.normalized,
                sourceText: component.source,
                field: .ancestorPath,
                token: token,
                basenameBias: false,
                baseUTF16Offset: component.utf16Offset
            ) {
                let adjusted = adjustedExplanation(match, preferredClass: .weakPath, preferredField: .ancestorPath)
                if bestMatch(adjusted, beats: best) {
                    best = adjusted
                }
            }
        }
        return best
    }

    private static func extensionScore(_ extensionValue: String, pattern: SearchPattern, mode: MatchMode) -> Int? {
        extensionExplanation(extensionValue, pattern: pattern, mode: mode)?.score
    }

    static func extensionExplanation(_ extensionValue: String, pattern: SearchPattern, mode: MatchMode) -> MatchExplanation? {
        let token = pattern.token
        guard !token.isEmpty else { return nil }

        switch mode {
        case .exact:
            guard extensionValue == token else { return nil }
            return MatchExplanation(
                matchClass: .exact,
                score: 4_900,
                field: .fileExtension,
                reason: "Extension exactly matched \"\(token)\"",
                spans: [MatchSpan(field: .fileExtension, location: 0, length: extensionValue.utf16.count, style: .contiguous)]
            )
        case .wildcard:
            guard pattern.matchesWildcard(extensionValue) else { return nil }
            return MatchExplanation(
                matchClass: .substring,
                score: 4_700,
                field: .fileExtension,
                reason: "Extension matched wildcard \"\(token)\""
            )
        case .fuzzy:
            if extensionValue == token {
                return MatchExplanation(
                    matchClass: .exact,
                    score: 4_800,
                    field: .fileExtension,
                    reason: "Extension exactly matched \"\(token)\"",
                    spans: [MatchSpan(field: .fileExtension, location: 0, length: extensionValue.utf16.count, style: .contiguous)]
                )
            }
            if extensionValue.hasPrefix(token) {
                return MatchExplanation(
                    matchClass: .prefix,
                    score: 3_600,
                    field: .fileExtension,
                    reason: "Extension starts with \"\(token)\"",
                    spans: [MatchSpan(field: .fileExtension, location: 0, length: token.utf16.count, style: .contiguous)]
                )
            }
            return nil
        }
    }

    static func extensionExplanation<Record: SearchRecordReadable>(
        record: Record,
        pattern: SearchPattern,
        mode: MatchMode
    ) -> MatchExplanation? {
        if mode == .exact,
           record.fileExtension.isEmpty,
           record.normalizedName == "." + pattern.token {
            return MatchExplanation(
                matchClass: .exact,
                score: 4_900,
                field: .name,
                reason: "Dotfile exactly matched \".\(pattern.token)\"",
                spans: [
                    MatchSpan(
                        field: .name,
                        location: 0,
                        length: record.name.utf16.count,
                        style: .contiguous
                    )
                ]
            )
        }
        if pattern.token.contains("."), mode == .exact {
            let suffix = "." + pattern.token
            guard record.normalizedName.hasSuffix(suffix) else { return nil }
            return MatchExplanation(
                matchClass: .exact,
                score: 4_900,
                field: .fileExtension,
                reason: "Extension exactly matched \"\(pattern.token)\"",
                spans: [
                    MatchSpan(
                        field: .fileExtension,
                        location: max(record.name.utf16.count - suffix.utf16.count, 0),
                        length: suffix.utf16.count,
                        style: .contiguous
                    )
                ]
            )
        }
        return extensionExplanation(record.fileExtension, pattern: pattern, mode: mode)
    }

    private static func kindScore<Record: SearchRecordReadable>(record: Record, token: String) -> Int? {
        kindExplanation(record: record, token: token)?.score
    }

    private static func kindExplanation<Record: SearchRecordReadable>(record: Record, token: String) -> MatchExplanation? {
        let values: [String]
        if record.isDirectory && record.fileExtension == "app" {
            values = ["app", "application", "folder", "directory", "dir"]
        } else {
            values = record.isDirectory ? ["folder", "directory", "dir"] : ["file"]
        }
        guard values.contains(where: { $0.hasPrefix(token) }) else { return nil }
        return MatchExplanation(
            matchClass: .metadata,
            score: 4_400,
            field: .kind,
            reason: "Kind matched \"\(token)\""
        )
    }

    private static func exactScore<Record: SearchRecordReadable>(record: Record, field: QueryField, token: String) -> Int? {
        exactExplanation(record: record, field: field, token: token)?.score
    }

    private static func exactExplanation<Record: SearchRecordReadable>(
        record: Record,
        field: QueryField,
        token: String
    ) -> MatchExplanation? {
        func explanation(
            normalizedText: String,
            sourceText: String,
            field: MatchField,
            base: Int,
            baseUTF16Offset: Int = 0
        ) -> MatchExplanation? {
            guard let range = normalizedText.range(of: token) else { return nil }
            let start = normalizedText.distance(from: normalizedText.startIndex, to: range.lowerBound)
            let end = normalizedText.distance(from: normalizedText.startIndex, to: range.upperBound)
            let boundaryBonus = isBoundary(in: normalizedText, at: range.lowerBound) ? 500 : 0
            let score = base + boundaryBonus - min(start * 10, 900)
            let matchClass: MatchClass = normalizedText == token ? .exact : (start == 0 ? .prefix : .substring)
            return MatchExplanation(
                matchClass: matchClass,
                score: score,
                field: field,
                reason: reason(for: field, token: token, kind: matchClass),
                spans: [span(field: field, sourceText: sourceText, start: start, end: end, style: .contiguous, baseUTF16Offset: baseUTF16Offset)]
            )
        }

        switch field {
        case .any:
            let nameMatch = explanation(normalizedText: record.normalizedName, sourceText: record.name, field: .name, base: 5_200)
            let pathMatch = explanation(normalizedText: record.normalizedDirectoryPath, sourceText: record.directoryPath, field: .path, base: 3_700)
            return bestExplanation([nameMatch, pathMatch].compactMap { $0 })
        case .name:
            return explanation(normalizedText: record.normalizedName, sourceText: record.name, field: .name, base: 5_200)
        case .path:
            return explanation(normalizedText: record.normalizedDirectoryPath, sourceText: record.directoryPath, field: .path, base: 4_000)
        }
    }

    private static func wildcardExplanation<Record: SearchRecordReadable>(
        record: Record,
        field: QueryField,
        pattern: SearchPattern
    ) -> MatchExplanation? {
        func nameExplanation() -> MatchExplanation? {
            guard !tokenContainsPathSeparator(pattern.token) else { return nil }
            let text = record.normalizedName
            guard pattern.matchesWildcard(text) else { return nil }
            return MatchExplanation(
                matchClass: .substring,
                score: 5_100 - min(text.count, 300),
                field: .name,
                reason: reason(for: .name, token: pattern.token, kind: .substring)
            )
        }

        switch field {
        case .any:
            return nameExplanation() ?? pathWildcardExplanation(record.normalizedPath, pattern: pattern, base: 3_900)
        case .name:
            return nameExplanation()
        case .path:
            return pathWildcardExplanation(record.normalizedDirectoryPath, pattern: pattern, base: 4_100)
        }
    }

    private static func pathWildcardExplanation(_ path: String, pattern searchPattern: SearchPattern, base: Int) -> MatchExplanation? {
        let pattern = searchPattern.token
        if tokenContainsPathSeparator(pattern) || pattern.contains("**") {
            guard let match = structuredPathMatches(path: path, pattern: pattern) else {
                return nil
            }
            let anchorBonus = match.startsAtRoot ? 450 : 0
            let consumedBonus = min(match.matchedSegments * 80, 640)
            let exactLiteralBonus = min(match.exactLiteralSegments * 120, 960)
            let fuzzyPrefixPenalty = min(match.fuzzyPrefixSegments * 500, 1_500)
            let score = base
                + anchorBonus
                + consumedBonus
                + exactLiteralBonus
                - fuzzyPrefixPenalty
                - min(match.startSegment * 70, 700)
            // Literal path components accept prefixes for abbreviated queries. Keep that
            // fallback below a wildcard path whose literal components all match exactly.
            let matchClass: MatchClass = match.exactLiteralSegments > 0 && match.fuzzyPrefixSegments == 0
                ? .substring
                : .weakPath
            return MatchExplanation(
                matchClass: matchClass,
                score: score,
                field: .path,
                reason: "Path matched \"\(pattern)\""
            )
        }

        guard searchPattern.matchesWildcard(path) else { return nil }
        return MatchExplanation(
            matchClass: .weakPath,
            score: base - min(path.count, 300),
            field: .path,
            reason: "Path matched wildcard \"\(pattern)\""
        )
    }

    private static func parseClause(_ raw: String) -> (isNegative: Bool, clause: QueryClause) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, QueryClause(alternatives: []))
        }

        let isNegative = (trimmed.hasPrefix("!") || trimmed.hasPrefix("-")) && trimmed.count > 1
        let body = isNegative ? String(trimmed.dropFirst()) : trimmed
        let alternatives = parseAlternatives(from: body)

        return (isNegative, QueryClause(alternatives: alternatives))
    }

    private static func parseAlternatives(from body: String) -> [QueryPart] {
        if let scoped = splitScopedTerm(body) {
            let values = splitFieldValues(scoped.value, field: scoped.field)
            return values.compactMap { parsePart(field: scoped.field, rawValue: $0) }
        }

        return splitAlternatives(body).flatMap { parseUnscopedParts(rawValue: $0) }
    }

    private static func parseUnscopedParts(rawValue: String) -> [QueryPart] {
        let parsed = parsePattern(rawValue, allowsBareCharacterClasses: false)
        guard !parsed.pattern.token.isEmpty else { return [] }

        if parsed.mode == .wildcard, parsed.pattern.token.hasPrefix("*."), parsed.pattern.token.count > 2 {
            // A compound suffix needs the basename. The extension field only
            // stores the portion after the final period.
            if parsed.pattern.token.dropFirst(2).contains(".") {
                return [.text(field: .name, pattern: parsed.pattern, mode: .wildcard)]
            }
            return [.fileExtension(
                makeSearchPattern(normalizedExtensionToken(parsed.pattern.token), mode: parsed.mode),
                mode: parsed.mode
            )]
        }

        guard
            parsed.mode == .fuzzy,
            parsed.pattern.token.hasPrefix("."),
            parsed.pattern.token.count > 1
        else {
            return [.text(field: .any, pattern: parsed.pattern, mode: parsed.mode)]
        }

        let extensionToken = String(parsed.pattern.token.dropFirst())
        return [.fileExtension(makeSearchPattern(extensionToken, mode: .exact), mode: .exact)]
    }

    private static func parsePart(field: ScopedField, rawValue: String) -> QueryPart? {
        let parsed = parsePattern(rawValue, allowsBareCharacterClasses: field == .fileExtension)
        guard !parsed.pattern.token.isEmpty else { return nil }

        switch field {
        case .name:
            return .text(field: .name, pattern: parsed.pattern, mode: parsed.mode)
        case .path:
            return .text(field: .path, pattern: parsed.pattern, mode: parsed.mode)
        case .fileExtension:
            let extensionToken = normalizedExtensionToken(parsed.pattern.token)
            guard !extensionToken.isEmpty else { return nil }
            let mode: MatchMode = parsed.mode == .fuzzy ? .exact : parsed.mode
            if mode == .wildcard, extensionToken.contains(".") {
                return .text(field: .name, pattern: makeSearchPattern("*." + extensionToken, mode: .wildcard), mode: .wildcard)
            }
            return .fileExtension(makeSearchPattern(extensionToken, mode: mode), mode: mode)
        case .kind:
            return .kind(parsed.pattern.token)
        }
    }

    private static func normalizedExtensionToken(_ token: String) -> String {
        if token.hasPrefix("*.") {
            return String(token.dropFirst(2))
        }
        if token.hasPrefix(".") {
            return String(token.dropFirst())
        }
        return token
    }

    private enum ScopedField {
        case name
        case path
        case fileExtension
        case kind
    }

    private static func splitScopedTerm(_ body: String) -> (field: ScopedField, value: String)? {
        guard let colon = body.firstIndex(of: ":") else { return nil }

        let prefix = normalize(String(body[..<colon]))
        guard let field = scopedField(for: prefix) else { return nil }

        let valueStart = body.index(after: colon)
        return (field, String(body[valueStart...]))
    }

    private static func scopedField(for prefix: String) -> ScopedField? {
        switch prefix {
        case "name", "file", "filename", "basename":
            return .name
        case "path", "folder", "dir", "directory":
            return .path
        case "ext", "extension", "suffix":
            return .fileExtension
        case "kind", "type":
            return .kind
        default:
            return nil
        }
    }

    private static func splitFieldValues(_ value: String, field: ScopedField) -> [String] {
        switch field {
        case .fileExtension, .kind:
            return splitAlternatives(value).flatMap { splitCommaSeparated($0) }
        case .name, .path:
            return splitAlternatives(value)
        }
    }

    private static func parsePattern(
        _ rawValue: String,
        allowsBareCharacterClasses: Bool = true
    ) -> (pattern: SearchPattern, mode: MatchMode) {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var mode: MatchMode = .fuzzy

        if value.hasPrefix("\"") {
            value.removeFirst()
            if value.hasSuffix("\"") {
                value.removeLast()
            }
            mode = .exact
        } else if value.hasSuffix("\"") {
            value.removeLast()
            mode = .exact
        } else if containsWildcardSyntax(value, allowsBareCharacterClasses: allowsBareCharacterClasses) {
            mode = .wildcard
        }

        let token = normalize(expandingCurrentUserHome(in: value))
        return (makeSearchPattern(token, mode: mode), mode)
    }

    private static func expandingCurrentUserHome(in value: String) -> String {
        guard value == "~" || value.hasPrefix("~/") else {
            return value
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return value == "~" ? home : home + value.dropFirst()
    }

    private static func makeSearchPattern(_ token: String, mode: MatchMode) -> SearchPattern {
        SearchPattern(token: token, wildcardTokens: mode == .wildcard ? wildcardTokens(from: token) : [])
    }

    private static func splitAlternatives(_ value: String) -> [String] {
        split(value, separators: ["|"])
    }

    private static func splitCommaSeparated(_ value: String) -> [String] {
        split(value, separators: [",", ";"])
    }

    private static func split(_ value: String, separators: Set<Character>) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false

        for char in value {
            if char == "\"" {
                current.append(char)
                inQuote.toggle()
            } else if separators.contains(char) && !inQuote {
                if !current.isEmpty {
                    parts.append(current)
                    current = ""
                }
            } else {
                current.append(char)
            }
        }

        if !current.isEmpty {
            parts.append(current)
        }

        return parts
    }

    private static func bestExplanation(_ matches: [MatchExplanation]) -> MatchExplanation? {
        matches.max { lhs, rhs in
            if lhs.quality != rhs.quality {
                return lhs.quality < rhs.quality
            }
            return lhs.score < rhs.score
        }
    }

    private static func bestMatch(_ candidate: MatchExplanation, beats current: MatchExplanation?) -> Bool {
        guard let current else { return true }
        if candidate.quality != current.quality {
            return candidate.quality > current.quality
        }
        return candidate.score > current.score
    }

    private static func adjustedExplanation(
        _ explanation: MatchExplanation,
        scoreDelta: Int = 0,
        preferredClass: MatchClass? = nil,
        preferredField: MatchField? = nil
    ) -> MatchExplanation {
        let score = explanation.score + scoreDelta
        let field = preferredField ?? explanation.field
        let matchClass = preferredClass ?? explanation.matchClass
        let reason: String
        if matchClass == .weakPath && field == .ancestorPath {
            reason = "Path ancestor matched \"\(primaryToken(from: explanation.reason) ?? "query")\""
        } else if matchClass == .weakPath && field == .path {
            reason = "Path matched \"\(primaryToken(from: explanation.reason) ?? "query")\""
        } else {
            reason = explanation.reason
        }
        return MatchExplanation(
            matchClass: matchClass,
            score: score,
            field: field,
            reason: reason,
            spans: explanation.spans.map { span in
                MatchSpan(field: field, location: span.location, length: span.length, style: span.style)
            },
            isAliasDerived: explanation.isAliasDerived
        )
    }

    private static func primaryToken(from reason: String) -> String? {
        guard let first = reason.firstIndex(of: "\"") else { return nil }
        let afterFirst = reason.index(after: first)
        guard let second = reason[afterFirst...].firstIndex(of: "\"") else { return nil }
        return String(reason[afterFirst..<second])
    }

    private static func scoreString(_ text: String, pattern: SearchPattern, basenameBias: Bool) -> Int? {
        stringExplanation(
            text: text,
            sourceText: text,
            field: basenameBias ? .name : .path,
            token: pattern.token,
            basenameBias: basenameBias
        )?.score
    }

    private static func stringExplanation(
        text: String,
        sourceText: String,
        field: MatchField,
        token: String,
        basenameBias: Bool,
        baseUTF16Offset: Int = 0
    ) -> MatchExplanation? {
        guard !token.isEmpty, !text.isEmpty else { return nil }

        if text == token {
            let score = basenameBias ? 10_000 : 8_700
            return MatchExplanation(
                matchClass: .exact,
                score: score,
                field: field,
                reason: reason(for: field, token: token, kind: .exact),
                spans: [span(field: field, sourceText: sourceText, start: 0, end: text.count, style: .contiguous, baseUTF16Offset: baseUTF16Offset)]
            )
        }

        if text.hasPrefix(token) {
            let score = (basenameBias ? 9_200 : 8_000) - min(text.count, 300)
            return MatchExplanation(
                matchClass: .prefix,
                score: score,
                field: field,
                reason: reason(for: field, token: token, kind: .prefix),
                spans: [span(field: field, sourceText: sourceText, start: 0, end: token.count, style: .contiguous, baseUTF16Offset: baseUTF16Offset)]
            )
        }

        if let range = text.range(of: token) {
            let offset = text.distance(from: text.startIndex, to: range.lowerBound)
            let boundaryBonus = isBoundary(in: text, at: range.lowerBound) ? 650 : 0
            let score = (basenameBias ? 7_700 : 6_900) + boundaryBonus - min(offset * 12, 900)
            let end = text.distance(from: text.startIndex, to: range.upperBound)
            return MatchExplanation(
                matchClass: .substring,
                score: score,
                field: field,
                reason: reason(for: field, token: token, kind: .substring),
                spans: [span(field: field, sourceText: sourceText, start: offset, end: end, style: .contiguous, baseUTF16Offset: baseUTF16Offset)]
            )
        }

        if let acronym = acronymExplanation(
            text: text,
            sourceText: sourceText,
            field: field,
            token: token,
            baseUTF16Offset: baseUTF16Offset
        ) {
            return acronym
        }

        if token.count <= 3 {
            if let short = shortTokenSubsequenceExplanation(
                text: text,
                sourceText: sourceText,
                field: field,
                token: token,
                baseUTF16Offset: baseUTF16Offset
            ) {
                return short
            }
        }

        return typoExplanation(
            text: text,
            sourceText: sourceText,
            field: field,
            token: token,
            baseUTF16Offset: baseUTF16Offset
        )
    }

    private static func acronymExplanation(
        text: String,
        sourceText: String,
        field: MatchField,
        token: String,
        baseUTF16Offset: Int
    ) -> MatchExplanation? {
        let textChars = Array(text)
        let sourceChars = Array(sourceText)
        let tokenChars = Array(token)
        guard tokenChars.count <= textChars.count else { return nil }
        var tokenIndex = 0
        var positions: [Int] = []
        for offset in textChars.indices {
            guard tokenIndex < tokenChars.count else { break }
            if textChars[offset] == tokenChars[tokenIndex],
               isBoundary(in: textChars, sourceChars: sourceChars, atCharacterOffset: offset) {
                positions.append(offset)
                tokenIndex += 1
            }
        }

        guard tokenIndex == tokenChars.count, let first = positions.first, let last = positions.last else {
            return nil
        }

        let score = 6_400 - min(first * 8, 600) - min((last - first) * 4, 700)
        return MatchExplanation(
            matchClass: .near,
            score: score,
            field: field,
            reason: reason(for: field, token: token, kind: .near),
            spans: positions.map {
                span(field: field, sourceText: sourceText, start: $0, end: $0 + 1, style: .subsequence, baseUTF16Offset: baseUTF16Offset)
            }
        )
    }

    private static func shortTokenSubsequenceExplanation(
        text: String,
        sourceText: String,
        field: MatchField,
        token: String,
        baseUTF16Offset: Int
    ) -> MatchExplanation? {
        let textChars = Array(text)
        let sourceChars = Array(sourceText)
        let tokenChars = Array(token)
        var tokenIndex = 0
        var positions: [Int] = []
        var lastMatch = 0
        var gapPenalty = 0
        var contiguousRuns = 0
        var currentRun = 0

        for (index, char) in textChars.enumerated() {
            guard tokenIndex < tokenChars.count else { break }
            if char == tokenChars[tokenIndex] {
                positions.append(index)
                if tokenIndex > 0 {
                    let gap = index - lastMatch - 1
                    gapPenalty += gap
                    currentRun = gap == 0 ? currentRun + 1 : 1
                } else {
                    currentRun = 1
                }
                contiguousRuns = max(contiguousRuns, currentRun)
                lastMatch = index
                tokenIndex += 1
            }
        }

        guard tokenIndex == tokenChars.count, let first = positions.first, let last = positions.last else {
            return nil
        }

        let spanWidth = last - first + 1
        let startsAtBoundary = isBoundary(in: textChars, sourceChars: sourceChars, atCharacterOffset: first)
        let endsAtBoundary = isBoundary(in: textChars, sourceChars: sourceChars, atCharacterOffset: last)
        guard spanWidth <= token.count + 1 || startsAtBoundary || endsAtBoundary else {
            return nil
        }

        let boundaryBonus = startsAtBoundary ? 450 : 0
        let compactnessBonus = contiguousRuns * 70
        let score = 5_500 + boundaryBonus + compactnessBonus - min(gapPenalty * 24, 1_600) - min(first * 8, 700)
        return MatchExplanation(
            matchClass: .near,
            score: score,
            field: field,
            reason: reason(for: field, token: token, kind: .near),
            spans: positions.map {
                span(field: field, sourceText: sourceText, start: $0, end: $0 + 1, style: .subsequence, baseUTF16Offset: baseUTF16Offset)
            }
        )
    }

    private static func typoExplanation(
        text: String,
        sourceText: String,
        field: MatchField,
        token: String,
        baseUTF16Offset: Int
    ) -> MatchExplanation? {
        let tokenChars = Array(token)
        let length = tokenChars.count
        guard length >= 3 else { return nil }
        let maxDistance = length <= 5 ? 1 : 2
        var best: MatchExplanation?

        for component in componentsWithRanges(sourceText, normalizedText: text) {
            let componentLength = component.normalized.count
            if length == 3, componentLength >= length {
                let componentChars = Array(component.normalized)
                let sourceChars = Array(component.source)
                for start in 0...(componentLength - length) {
                    guard isBoundary(in: componentChars, sourceChars: sourceChars, atCharacterOffset: start) else {
                        continue
                    }
                    let end = start + length
                    guard boundedDamerauLevenshtein(componentChars[start..<end], tokenChars, limit: 1) != nil else { continue }
                    let score = 4_300 - min(start * 12, 500)
                    let candidate = MatchExplanation(
                        matchClass: .near,
                        score: score,
                        field: field,
                        reason: reason(for: field, token: token, kind: .near),
                        spans: [
                            span(
                                field: field,
                                sourceText: component.source,
                                start: start,
                                end: end,
                                style: .typo,
                                baseUTF16Offset: baseUTF16Offset + component.utf16Offset
                            )
                        ]
                    )
                    if bestMatch(candidate, beats: best) {
                        best = candidate
                    }
                }
            }

            guard abs(componentLength - length) <= maxDistance else { continue }
            guard let distance = boundedDamerauLevenshtein(Array(component.normalized)[...], tokenChars, limit: maxDistance) else { continue }
            let score = 4_500 - (distance * 500) - min(componentLength, 100)
            let candidate = MatchExplanation(
                matchClass: .near,
                score: score,
                field: field,
                reason: reason(for: field, token: token, kind: .near),
                spans: [
                    MatchSpan(
                        field: field,
                        location: baseUTF16Offset + component.utf16Offset,
                        length: component.source.utf16.count,
                        style: .typo
                    )
                ]
            )
            if bestMatch(candidate, beats: best) {
                best = candidate
            }
        }

        return best
    }

    private static func subsequenceScore(text: String, token: String) -> Int? {
        let textChars = Array(text)
        let tokenChars = Array(token)
        var tokenIndex = 0
        var firstMatch: Int?
        var lastMatch = 0
        var gapPenalty = 0
        var contiguousRuns = 0
        var currentRun = 0

        for (index, char) in textChars.enumerated() {
            guard tokenIndex < tokenChars.count else { break }
            if char == tokenChars[tokenIndex] {
                if firstMatch == nil {
                    firstMatch = index
                }
                if tokenIndex > 0 {
                    let gap = index - lastMatch - 1
                    gapPenalty += gap
                    currentRun = gap == 0 ? currentRun + 1 : 1
                } else {
                    currentRun = 1
                }
                contiguousRuns = max(contiguousRuns, currentRun)
                lastMatch = index
                tokenIndex += 1
            }
        }

        guard tokenIndex == tokenChars.count, let firstMatch else {
            return nil
        }

        let boundaryBonus = firstMatch == 0 ? 450 : 0
        let compactnessBonus = contiguousRuns * 70
        return 5_500 + boundaryBonus + compactnessBonus - min(gapPenalty * 18, 1_400) - min(firstMatch * 8, 700)
    }

    private struct ComponentWithRange {
        let source: String
        let normalized: String
        let utf16Offset: Int
    }

    private static func componentsWithRanges(_ sourceText: String, normalizedText: String) -> [ComponentWithRange] {
        splitComponentsWithRanges(sourceText, normalizedText: normalizedText, separators: isComponentSeparator)
    }

    private static func pathComponentsWithRanges(_ sourcePath: String, normalizedPath: String) -> [ComponentWithRange] {
        splitComponentsWithRanges(sourcePath, normalizedText: normalizedPath, separators: isComponentSeparator)
    }

    private static func splitComponentsWithRanges(
        _ sourceText: String,
        normalizedText: String,
        separators: (Character) -> Bool
    ) -> [ComponentWithRange] {
        var components: [ComponentWithRange] = []
        var start = sourceText.startIndex

        func appendComponent(endingAt end: String.Index) {
            guard start < end else { return }
            let source = String(sourceText[start..<end])
            let entireText = start == sourceText.startIndex && end == sourceText.endIndex
            components.append(ComponentWithRange(
                source: source,
                normalized: entireText ? normalizedText : normalize(source),
                utf16Offset: start.utf16Offset(in: sourceText)
            ))
        }

        for index in sourceText.indices where separators(sourceText[index]) {
            appendComponent(endingAt: index)
            start = sourceText.index(after: index)
        }
        appendComponent(endingAt: sourceText.endIndex)

        if components.isEmpty, !normalizedText.isEmpty {
            components.append(ComponentWithRange(source: sourceText, normalized: normalizedText, utf16Offset: 0))
        }
        return components
    }

    private static func span(
        field: MatchField,
        sourceText: String,
        start: Int,
        end: Int,
        style: MatchSpanStyle,
        baseUTF16Offset: Int = 0
    ) -> MatchSpan {
        let lower = sourceText.index(sourceText.startIndex, offsetBy: max(start, 0), limitedBy: sourceText.endIndex)
            ?? sourceText.endIndex
        let upper = sourceText.index(lower, offsetBy: max(end - max(start, 0), 0), limitedBy: sourceText.endIndex)
            ?? sourceText.endIndex
        let location = lower.utf16Offset(in: sourceText)
        return MatchSpan(
            field: field, location: baseUTF16Offset + location,
            length: upper.utf16Offset(in: sourceText) - location, style: style
        )
    }

    private static func reason(for field: MatchField, token: String, kind: MatchClass) -> String {
        let quoted = "\"\(token)\""
        switch (field, kind) {
        case (.name, .exact):
            return "Name exactly matched \(quoted)"
        case (.name, .prefix):
            return "Name starts with \(quoted)"
        case (.name, .substring):
            return "Name contains \(quoted)"
        case (.name, .near):
            return "Name nearly matched \(quoted)"
        case (.path, .weakPath), (.ancestorPath, .weakPath):
            return "Path ancestor matched \(quoted)"
        case (.path, _), (.ancestorPath, _):
            return "Path matched \(quoted)"
        case (.fileExtension, .exact):
            return "Extension exactly matched \(quoted)"
        case (.fileExtension, .prefix):
            return "Extension starts with \(quoted)"
        case (.kind, _):
            return "Kind matched \(quoted)"
        default:
            return "Matched \(quoted)"
        }
    }

    private static func isComponentSeparator(_ char: Character) -> Bool {
        char == "/" || char == "\\" || char == "-" || char == "_" || char == "." || char == " "
    }

    private static func isBoundary(in text: String, at index: String.Index) -> Bool {
        if index == text.startIndex {
            return true
        }
        let previous = text[text.index(before: index)]
        return isComponentSeparator(previous)
    }

    private static func isBoundary(
        in textChars: [Character],
        sourceChars: [Character],
        atCharacterOffset offset: Int
    ) -> Bool {
        guard offset > 0 else { return true }
        if offset < textChars.count, isComponentSeparator(textChars[offset - 1]) {
            return true
        }

        guard offset > 0, offset < sourceChars.count else { return false }
        let previous = sourceChars[offset - 1]
        let current = sourceChars[offset]
        if isComponentSeparator(previous) {
            return true
        }
        let previousScalar = previous.unicodeScalars.first
        let currentScalar = current.unicodeScalars.first
        let nextScalar = offset + 1 < sourceChars.count ? sourceChars[offset + 1].unicodeScalars.first : nil
        let previousIsLowerOrDigit = previousScalar.map {
            CharacterSet.lowercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0)
        } ?? false
        let previousIsUpper = previousScalar.map { CharacterSet.uppercaseLetters.contains($0) } ?? false
        let currentIsUpper = currentScalar.map { CharacterSet.uppercaseLetters.contains($0) } ?? false
        let nextIsLower = nextScalar.map { CharacterSet.lowercaseLetters.contains($0) } ?? false
        return (previousIsLowerOrDigit && currentIsUpper) || (previousIsUpper && currentIsUpper && nextIsLower)
    }

    fileprivate enum WildcardToken: Sendable {
        case star
        case single
        case literal(Character)
        case characterClass(Set<Character>, ranges: [ClosedRange<UInt32>], inverted: Bool)

        func matches(_ character: Character) -> Bool {
            switch self {
            case .star:
                return true
            case .single:
                return true
            case .literal(let expected):
                return character == expected
            case .characterClass(let members, let ranges, let inverted):
                var contains = members.contains(character)
                if !contains, !ranges.isEmpty, character.unicodeScalars.count == 1,
                   let scalar = character.unicodeScalars.first {
                    contains = ranges.contains { $0.contains(scalar.value) }
                }
                return inverted ? !contains : contains
            }
        }
    }

    private static func containsWildcardSyntax(
        _ value: String,
        allowsBareCharacterClasses: Bool = true
    ) -> Bool {
        value.contains("*") || value.contains("?") || (allowsBareCharacterClasses && value.contains("[") && wildcardTokens(from: value).contains {
            if case .characterClass = $0 {
                return true
            }
            return false
        })
    }

    private static func exactWildcardLiteralAlternatives(_ tokens: [WildcardToken], maxAlternatives: Int = 128) -> [String]? {
        var alternatives = [""]

        for token in tokens {
            switch token {
            case .star, .single:
                return nil
            case .literal(let character):
                for index in alternatives.indices {
                    alternatives[index].append(character)
                }
            case .characterClass(var members, let ranges, let inverted):
                guard !inverted else { return nil }
                let limit = maxAlternatives / alternatives.count
                guard members.count <= limit else { return nil }
                for range in ranges {
                    guard range.count <= limit else { return nil }
                    for value in range {
                        if let scalar = UnicodeScalar(value) { members.insert(Character(scalar)) }
                    }
                    guard members.count <= limit else { return nil }
                }
                let sortedMembers = members.sorted { String($0) < String($1) }
                guard !sortedMembers.isEmpty, alternatives.count * sortedMembers.count <= maxAlternatives else {
                    return nil
                }

                var expanded: [String] = []
                expanded.reserveCapacity(alternatives.count * sortedMembers.count)
                for alternative in alternatives {
                    for member in sortedMembers {
                        expanded.append(alternative + String(member))
                    }
                }
                alternatives = expanded
            }
        }

        var seen = Set<String>()
        return alternatives.filter { seen.insert($0).inserted }
    }

    private static func wildcardMatches(_ text: String, tokens: [WildcardToken]) -> Bool {
        guard !tokens.isEmpty else { return false }
        // Only the latest star needs to grow on a mismatch. It can absorb
        // anything an earlier star could have consumed after reaching it.
        var cursor = text.startIndex
        var token = 0
        var afterStar: Int?
        var starEnd = cursor
        while cursor < text.endIndex {
            if token < tokens.count, case .star = tokens[token] {
                token += 1
                if token == tokens.count { return true }
                afterStar = token
                starEnd = cursor
            } else if token < tokens.count, tokens[token].matches(text[cursor]) {
                token += 1
                text.formIndex(after: &cursor)
            } else if let afterStar {
                text.formIndex(after: &starEnd)
                cursor = starEnd
                token = afterStar
            } else {
                return false
            }
        }
        while token < tokens.count, case .star = tokens[token] { token += 1 }
        return token == tokens.count
    }

    private static func wildcardTokens(from pattern: String) -> [WildcardToken] {
        let characters = Array(pattern)
        var tokens: [WildcardToken] = []
        var index = 0

        while index < characters.count {
            let character = characters[index]
            switch character {
            case "*":
                tokens.append(.star)
                index += 1
            case "?":
                tokens.append(.single)
                index += 1
            case "[":
                if let parsed = wildcardCharacterClass(in: characters, startIndex: index) {
                    tokens.append(parsed.token)
                    index = parsed.nextIndex
                } else {
                    tokens.append(.literal(character))
                    index += 1
                }
            default:
                tokens.append(.literal(character))
                index += 1
            }
        }

        return tokens
    }

    private static func wildcardCharacterClass(
        in characters: [Character],
        startIndex: Int
    ) -> (token: WildcardToken, nextIndex: Int)? {
        var index = startIndex + 1
        guard index < characters.count else { return nil }

        var inverted = false
        if characters[index] == "!" || characters[index] == "^" {
            inverted = true
            index += 1
        }

        var members = Set<Character>()
        var ranges: [ClosedRange<UInt32>] = []
        var previous: Character?
        var hasMember = false

        while index < characters.count {
            let character = characters[index]
            if character == "]", hasMember {
                return (.characterClass(members, ranges: ranges, inverted: inverted), index + 1)
            }

            if
                character == "-",
                let previousMember = previous,
                index + 1 < characters.count,
                characters[index + 1] != "]",
                previousMember.unicodeScalars.count == 1,
                characters[index + 1].unicodeScalars.count == 1,
                let start = previousMember.unicodeScalars.first,
                let end = characters[index + 1].unicodeScalars.first,
                start.value <= end.value
            {
                ranges.append(start.value...end.value)
                previous = characters[index + 1]
                hasMember = true
                index += 2
                continue
            }

            members.insert(character)
            previous = character
            hasMember = true
            index += 1
        }

        return nil
    }

    private struct StructuredPathMatch {
        let startSegment: Int
        let matchedSegments: Int
        let startsAtRoot: Bool
        let exactLiteralSegments: Int
        let fuzzyPrefixSegments: Int
    }

    private struct StructuredPathResolution {
        let endSegment: Int
        let exactLiteralSegments: Int
        let fuzzyPrefixSegments: Int
    }

    private enum StructuredSegmentMatch {
        case exactLiteral
        case fuzzyPrefix
        case wildcard
    }

    private static func structuredPathMatches(path: String, pattern rawPattern: String) -> StructuredPathMatch? {
        let pattern = rawPattern.replacingOccurrences(of: "\\", with: "/")
        let path = path.replacingOccurrences(of: "\\", with: "/")
        let isRootAnchored = pattern.hasPrefix("/")
        let pathSegments = splitPathSegments(from: path)
        let patternSegments = splitPathSegments(from: pattern)

        guard !patternSegments.isEmpty, !pathSegments.isEmpty else {
            return nil
        }

        if isRootAnchored {
            return structuredPathMatches(
                pathSegments: pathSegments,
                patternSegments: patternSegments,
                startSegment: 0,
                startsAtRoot: path.hasPrefix("/")
            )
        }

        for start in pathSegments.indices {
            if let match = structuredPathMatches(
                pathSegments: pathSegments,
                patternSegments: patternSegments,
                startSegment: start,
                startsAtRoot: false
            ) {
                return match
            }
        }

        return nil
    }

    private static func structuredPathMatches(
        pathSegments: [String],
        patternSegments: [String],
        startSegment: Int,
        startsAtRoot: Bool
    ) -> StructuredPathMatch? {
        var memo: Set<Int> = []

        func memoKey(patternIndex: Int, pathIndex: Int) -> Int {
            (patternIndex << 16) | pathIndex
        }

        func match(patternIndex: Int, pathIndex: Int) -> StructuredPathResolution? {
            if patternIndex == patternSegments.count {
                return StructuredPathResolution(
                    endSegment: pathIndex,
                    exactLiteralSegments: 0,
                    fuzzyPrefixSegments: 0
                )
            }

            let key = memoKey(patternIndex: patternIndex, pathIndex: pathIndex)
            if memo.contains(key) {
                return nil
            }

            let patternSegment = patternSegments[patternIndex]
            if patternSegment == "**" {
                if patternIndex == patternSegments.count - 1 {
                    return StructuredPathResolution(
                        endSegment: pathSegments.count,
                        exactLiteralSegments: 0,
                        fuzzyPrefixSegments: 0
                    )
                }

                for nextPathIndex in pathIndex...pathSegments.count {
                    if let resolution = match(patternIndex: patternIndex + 1, pathIndex: nextPathIndex) {
                        return resolution
                    }
                }

                memo.insert(key)
                return nil
            }

            guard pathIndex < pathSegments.count else {
                memo.insert(key)
                return nil
            }

            guard let segmentMatch = structuredSegmentMatch(
                pathSegments[pathIndex],
                pattern: patternSegment
            ) else {
                memo.insert(key)
                return nil
            }

            if let resolution = match(patternIndex: patternIndex + 1, pathIndex: pathIndex + 1) {
                var exactLiteralSegments = resolution.exactLiteralSegments
                var fuzzyPrefixSegments = resolution.fuzzyPrefixSegments
                switch segmentMatch {
                case .exactLiteral:
                    exactLiteralSegments += 1
                case .fuzzyPrefix:
                    fuzzyPrefixSegments += 1
                case .wildcard:
                    break
                }
                return StructuredPathResolution(
                    endSegment: resolution.endSegment,
                    exactLiteralSegments: exactLiteralSegments,
                    fuzzyPrefixSegments: fuzzyPrefixSegments
                )
            }

            memo.insert(key)
            return nil
        }

        guard let resolution = match(patternIndex: 0, pathIndex: startSegment) else {
            return nil
        }

        return StructuredPathMatch(
            startSegment: startSegment,
            matchedSegments: max(resolution.endSegment - startSegment, 0),
            startsAtRoot: startsAtRoot,
            exactLiteralSegments: resolution.exactLiteralSegments,
            fuzzyPrefixSegments: resolution.fuzzyPrefixSegments
        )
    }

    private static func structuredSegmentMatch(_ segment: String, pattern: String) -> StructuredSegmentMatch? {
        if containsWildcardSyntax(pattern) {
            return wildcardMatches(segment, tokens: wildcardTokens(from: pattern)) ? .wildcard : nil
        }
        if segment == pattern {
            return .exactLiteral
        }
        return segment.hasPrefix(pattern) ? .fuzzyPrefix : nil
    }

    private static func splitPathSegments(from value: String) -> [String] {
        value.split { $0 == "/" || $0 == "\\" }.map(String.init)
    }

    private static func tokenContainsPathSeparator(_ token: String) -> Bool {
        token.contains("/") || token.contains("\\")
    }

    private static func splitQuery(_ query: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false

        for char in query {
            if char == "\"" {
                current.append(char)
                inQuote.toggle()
            } else if char.isWhitespace && !inQuote {
                if !current.isEmpty {
                    parts.append(current)
                    current = ""
                }
            } else {
                current.append(char)
            }
        }

        if !current.isEmpty {
            parts.append(current)
        }

        guard parts.contains("|") else { return parts }

        var combined: [String] = []
        var index = 0
        while index < parts.count {
            guard parts[index] != "|" else {
                index += 1
                continue
            }

            var clause = parts[index]
            while index + 2 < parts.count, parts[index + 1] == "|", parts[index + 2] != "|" {
                clause += "|" + parts[index + 2]
                index += 2
            }
            combined.append(clause)
            index += 1
        }
        return combined
    }

    private static func boundedDamerauLevenshtein(_ a: ArraySlice<Character>, _ b: [Character], limit: Int) -> Int? {
        guard abs(a.count - b.count) <= limit else { return nil }
        guard !a.isEmpty else { return b.count <= limit ? b.count : nil }
        guard !b.isEmpty else { return a.count <= limit ? a.count : nil }

        var previousPrevious = Array(repeating: 0, count: b.count + 1)
        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            current[0] = i
            var rowMinimum = current[0]
            // An edit path within the limit cannot leave this diagonal band.
            let lower = max(1, i - limit)
            let upper = min(b.count, i + limit)
            if lower > 1 { current[lower - 1] = limit + 1 }
            if upper < b.count { current[upper + 1] = limit + 1 }
            let index = a.startIndex + i - 1
            for j in lower...upper {
                let cost = a[index] == b[j - 1] ? 0 : 1
                var value = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
                if i > 1, j > 1, a[index] == b[j - 2], a[index - 1] == b[j - 1] {
                    value = min(value, previousPrevious[j - 2] + 1)
                }
                current[j] = value
                rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > limit {
                return nil
            }
            swap(&previousPrevious, &previous)
            swap(&previous, &current)
        }

        let distance = previous[b.count]
        return distance <= limit ? distance : nil
    }
}

private extension String {
    var removingWildcardSyntax: String {
        filter { $0 != "*" && $0 != "?" && $0 != "[" && $0 != "]" && $0 != "!" && $0 != "^" }
    }
}
