import Darwin
import Foundation

/// Gives each running copy of the app its own data folder.
///
/// The index, its journal and the event cursors can have only one writer. When the user
/// allows several copies, the first one owns the shared folder. Each further copy starts
/// from a clone of it, which takes no extra space until the two differ, and which is
/// removed when that copy quits.
@_spi(ATTInternal)
public final class InstanceDataDirectory {
    public static let cursorFileName = "fsevents-cursors.json"
    static let lockFileName = "instance.lock"
    static let instancesFolderName = "Instances"

    /// Relative to the application support folder.
    public let name: String
    public let url: URL
    public let isShared: Bool
    private let lockDescriptor: Int32?

    private init(name: String, url: URL, isShared: Bool, lockDescriptor: Int32?) {
        self.name = name
        self.url = url
        self.isShared = isShared
        self.lockDescriptor = lockDescriptor
    }

    deinit {
        if let lockDescriptor { close(lockDescriptor) }
    }

    /// The claim lasts as long as the returned object, and ends with the process.
    /// `timeout` is how long to wait for a copy that may be about to quit.
    /// Returns nil when another copy uses the shared folder and this one cannot have its own.
    public static func claim(
        applicationName: String = "AllTheThings",
        timeout: TimeInterval = 0,
        otherCopyIsRunning: Bool = false,
        supportRoot: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) -> InstanceDataDirectory? {
        let root = supportRoot ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let shared = root.appendingPathComponent(applicationName, isDirectory: true)
        let instances = shared.appendingPathComponent(instancesFolderName, isDirectory: true)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var sharedLock = lock(shared)
        while case .inUse = sharedLock, ProcessInfo.processInfo.systemUptime < deadline {
            usleep(50_000)
            sharedLock = lock(shared)
        }
        removeUnusedInstances(in: instances)
        switch sharedLock {
        case .acquired(let descriptor):
            return InstanceDataDirectory(name: applicationName, url: shared, isShared: true, lockDescriptor: descriptor)
        case .unavailable where !otherCopyIsRunning:
            // Some network volumes have no locks. One copy alone does not need any.
            return InstanceDataDirectory(name: applicationName, url: shared, isShared: true, lockDescriptor: nil)
        case .inUse, .unavailable:
            // A copy that starts at the same time can remove the new folder as unused.
            for _ in 0..<5 {
                let folderName = UUID().uuidString
                let folder = instances.appendingPathComponent(folderName, isDirectory: true)
                guard case .acquired(let descriptor) = lock(folder) else { continue }
                cloneIndex(from: shared, to: folder)
                return InstanceDataDirectory(
                    name: "\(applicationName)/\(instancesFolderName)/\(folderName)",
                    url: folder,
                    isShared: false,
                    lockDescriptor: descriptor
                )
            }
            return nil
        }
    }

    /// Call when the app quits. The next copy to start does this for one that crashed.
    public func removeIfTemporary() {
        guard !isShared else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private enum LockResult {
        case acquired(Int32), inUse, unavailable
    }

    private static func lock(_ folder: URL) -> LockResult {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(
            folder.appendingPathComponent(lockFileName).path,
            O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC,
            0o600
        )
        guard descriptor >= 0 else { return errno == EWOULDBLOCK ? .inUse : .unavailable }
        return .acquired(descriptor)
    }

    private static func removeUnusedInstances(in instances: URL) {
        let fileManager = FileManager.default
        let names = (try? fileManager.contentsOfDirectory(atPath: instances.path)) ?? []
        for name in names where UUID(uuidString: name) != nil {
            let folder = instances.appendingPathComponent(name, isDirectory: true)
            guard case .acquired(let descriptor) = lock(folder) else { continue }
            try? fileManager.removeItem(at: folder)
            close(descriptor)
        }
    }

    /// Clones a consistent index, or nothing. Without one, the new copy builds its own.
    private static func cloneIndex(from shared: URL, to folder: URL) {
        let package = SnapshotLayout.packageURL(in: shared)
        func packageInode() -> ino_t? {
            var info = stat()
            return lstat(package.path, &info) == 0 ? info.st_ino : nil
        }
        let changes = StructuralDeltaStore(supportDirectory: shared)
        // Something older always comes before what it is merged into, so nothing is missed:
        // changes after the cursors are found again, and the journal can be applied twice.
        let names = [cursorFileName]
            + changes.cloneOrder.map(\.lastPathComponent)
            + [package.lastPathComponent]
        for _ in 0..<3 {
            guard let inode = packageInode() else { return }
            let isComplete = names.allSatisfy { name in
                let source = shared.appendingPathComponent(name).path
                return clonefile(source, folder.appendingPathComponent(name).path, 0) == 0
                    || (errno == ENOENT && name != package.lastPathComponent)
            }
            // The changes belong to the package that was there from start to end.
            if isComplete, packageInode() == inode { return }
            for name in names {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }
}
