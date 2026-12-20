import ArcCore
import ArcSync
import CloudKit
import Darwin
import Foundation

/// This entry point is intentionally separate from normal Arc and the one-shot verification harness.
enum TrackerSyncDevelopmentUI {
    static let flag = "--tracker-sync-development-ui"

    struct Invocation {
        let trackerID: UUID
        let database: TrackerSyncDevelopmentDatabase
        let traceOrdering: Bool

        init(arguments: [String], environment: [String: String]) throws {
            guard arguments.count == 2, arguments[0] == TrackerSyncDevelopmentUI.flag,
                let trackerID = UUID(uuidString: arguments[1])
            else {
                throw ArcError.invalidArgument("Usage: ArcApp \(TrackerSyncDevelopmentUI.flag) <tracker UUID>")
            }
            guard environment["ARC_SYNC_PREVIEW_SESSION"] == nil else {
                throw ArcError.invalidArgument("Unset ARC_SYNC_PREVIEW_SESSION before opening Development sync.")
            }
            self.trackerID = trackerID
            database = try TrackerSyncDevelopmentDatabase(
                trackerID: trackerID, path: environment[ArcDatabase.pathEnvironmentKey])
            #if DEBUG
                traceOrdering = environment["ARC_TRACKER_SYNC_TRACE_ORDERING"] == "1"
            #else
                traceOrdering = false
            #endif
        }
    }

    @MainActor static func open(
        arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (ArcStore, TrackerSyncSession) {
        let invocation = try Invocation(arguments: arguments, environment: environment)
        let container = try TrackerSyncDevelopment.signedDevelopmentContainer()
        let store = try invocation.database.openUIStore(container: container)
        let lock = try invocation.database.lockUISession()
        let trackerID = invocation.trackerID
        let configuration = TrackerSyncSession.Configuration(
            mode: .development(trackerID), container: container,
            account: { lease in
                try await CloudKitTrackerSyncTransport.account(in: CKContainer(identifier: container), lease: lease)
            },
            makeTransport: { scope, lease in
                CloudKitTrackerSyncTransport(scope: scope, zoneName: zoneName(for: trackerID), lease: lease)
            }
        )
        let fence = TrackerSyncFence(traceOrdering: invocation.traceOrdering)
        return (store, TrackerSyncSession(store: store, configuration: configuration, sessionLock: lock, fence: fence))
    }

    static func zoneName(for trackerID: UUID) -> String { "ArcTrackerDevelopmentUI-\(trackerID.uuidString)" }
}
