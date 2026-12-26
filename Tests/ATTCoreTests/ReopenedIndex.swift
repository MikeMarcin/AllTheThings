import Foundation
@testable import ATTCore

extension FileIndex {
    /// Opens the saved index as it is. An index opened normally then scans its folders in the
    /// background, which can change the results before a test reads them. For example, it
    /// removes files that exist only in the test.
    static func reopenedWithoutScan(applicationName: String) -> FileIndex {
        let index = FileIndex(applicationName: applicationName, loadsSnapshotImmediately: false)
        index.onBackgroundReconciliationRequested = { _ in }
        _ = index.loadSnapshotInBackground()
        index.waitForMaintenanceRequestsForTesting()
        return index
    }
}
