import Darwin
import Foundation

/// Rewrites file-system event paths into the spelling the index stores.
///
/// FSEvents reports real paths, such as `/private/var/folders/x`, while a root is
/// stored the way it was chosen, such as `/var/folders/x`. The rewrite never asks
/// whether the file exists: `standardizedFileURL` drops `/private` only for files
/// that still exist, so a deletion would keep a path that matches nothing.
@_spi(ATTInternal)
public struct IndexedPathMapper: Equatable, Sendable {
    private struct Alias: Equatable, Sendable {
        let realPath: String
        let rootPath: String
        /// The root is a link the scanner records without following.
        let rootIsLink: Bool
    }

    public let rootPaths: [String]
    /// Roots that could not be resolved, for example on an unmounted volume.
    public let unresolvedRootPaths: [String]
    private let aliases: [Alias]

    public init(rootPaths: [String]) {
        self.rootPaths = rootPaths
        var aliases: [Alias] = []
        var unresolvedRootPaths: [String] = []
        for rootPath in rootPaths where rootPath != "/" {
            guard let resolved = realpath(rootPath, nil) else {
                unresolvedRootPaths.append(rootPath)
                continue
            }
            defer { free(resolved) }
            let realPath = String(
                decoding: UnsafeRawBufferPointer(start: resolved, count: strnlen(resolved, Int(PATH_MAX))),
                as: UTF8.self
            )
            guard !realPath.utf8.elementsEqual(rootPath.utf8) else { continue }
            var status = stat()
            let isLink = lstat(rootPath, &status) == 0 && status.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK)
            aliases.append(Alias(realPath: realPath, rootPath: rootPath, rootIsLink: isLink))
        }
        self.aliases = aliases
        self.unresolvedRootPaths = unresolvedRootPaths
    }

    /// The stored spellings of `rawPath`: one per root that reaches it, or the
    /// normalized path itself when no root does.
    public func storedPaths(for rawPath: String) -> [String] {
        let path = Self.normalized(rawPath)
        guard !aliases.isEmpty else { return [path] }

        var paths = rootPaths.contains { Self.suffix(of: path, below: $0) != nil } ? [path] : []
        for alias in aliases {
            guard let suffix = Self.suffix(of: path, below: alias.realPath) else { continue }
            let stored = alias.rootIsLink ? alias.rootPath : alias.rootPath + suffix
            if !paths.contains(stored) {
                paths.append(stored)
            }
        }
        return paths.isEmpty ? [path] : paths
    }

    /// Removes empty, `.` and `..` components and a trailing slash, by text alone.
    public static func normalized(_ path: String) -> String {
        guard needsNormalization(path) else { return path }
        let absolute = path.utf8.first == UInt8(ascii: "/") ? path : URL(fileURLWithPath: path).path
        var components: [Substring] = []
        for component in absolute.utf8.split(separator: UInt8(ascii: "/")).map(Substring.init) {
            switch component {
            case ".":
                continue
            case "..":
                _ = components.popLast()
            default:
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    private static func needsNormalization(_ path: String) -> Bool {
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        var path = path
        return path.withUTF8 { bytes in
            guard bytes.first == slash else { return true }
            guard bytes.count > 1 else { return false }
            var start = 1
            for index in 1...bytes.count where index == bytes.count || bytes[index] == slash {
                let length = index - start
                if length == 0
                    || length == 1 && bytes[start] == dot
                    || length == 2 && bytes[start] == dot && bytes[start + 1] == dot {
                    return true
                }
                start = index + 1
            }
            return false
        }
    }

    /// The part of `path` after `root`, with its leading slash, or nil when outside it.
    private static func suffix(of path: String, below root: String) -> Substring? {
        guard root != "/" else { return Substring(path) }
        let pathBytes = path.utf8
        guard pathBytes.starts(with: root.utf8) else { return nil }
        let rest = pathBytes.dropFirst(root.utf8.count)
        guard rest.isEmpty || rest.first == UInt8(ascii: "/") else { return nil }
        return Substring(rest)
    }
}

/// Detects a path whose spelling differs from the name on disk only by case.
///
/// On a case-insensitive volume `lstat("Foo")` succeeds after `Foo` was renamed to
/// `foo`, so a successful lookup alone does not prove that `Foo` still exists.
enum OnDiskNameCase {
    static func differs(path: String, belowRoots rootPaths: [String]) -> Bool {
        guard let storedPath = fullPath(of: path) else { return false }
        let relativeCount = rootPaths.compactMap { root -> Int? in
            guard RootAttributionMatcher.matches(path: path, rootPath: root) else { return nil }
            return components(path).count - components(root).count
        }.max() ?? 1
        guard relativeCount > 0 else { return false }

        let requested = components(path).suffix(relativeCount)
        let stored = components(storedPath).suffix(relativeCount)
        // Hard links and firmlinks can report another name entirely; only a pure
        // case difference says that the requested name is gone.
        guard requested.count == stored.count,
              requested != stored,
              zip(requested, stored).allSatisfy({ $0 == $1 || $0.lowercased() == $1.lowercased() })
        else {
            return false
        }
        // The directory's volume decides, and `pathconf` would follow a symbolic link.
        let directory = (path as NSString).deletingLastPathComponent
        return pathconf(directory, Int32(_PC_CASE_SENSITIVE)) == 0
    }

    private static func components(_ path: String) -> [Substring] {
        path.utf8.split(separator: UInt8(ascii: "/")).map(Substring.init)
    }

    private static func fullPath(of path: String) -> String? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_FULLPATH)
        let headerSize = MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
        var buffer = [UInt8](repeating: 0, count: headerSize + Int(PATH_MAX))
        let result = buffer.withUnsafeMutableBytes {
            getattrlist(path, &attributes, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { return nil }
        return buffer.withUnsafeBytes { bytes in
            let referenceOffset = MemoryLayout<UInt32>.size
            let reference = bytes.loadUnaligned(fromByteOffset: referenceOffset, as: attrreference_t.self)
            let start = referenceOffset + Int(reference.attr_dataoffset)
            let length = Int(reference.attr_length)
            guard start >= headerSize, length > 0, start + length <= bytes.count else { return nil }
            return String(decoding: bytes[start..<(start + length)].prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
