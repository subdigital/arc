import Darwin
import Foundation
import GRDB

/// The Production enrollment permit exists only for stores created by a single fresh smoke run.
package struct TrackerSyncProductionSmokeStores {
    package static let environment = TrackerSyncProductionStore.environment
    package static let markerName = ".arc-production-smoke"
    static let databaseMarker = "tracker_sync_production_smoke"

    package struct ScratchStore: Sendable {
        package let store: ArcStore
        fileprivate let trackerID: UUID

        fileprivate init(store: ArcStore, trackerID: UUID) {
            self.store = store
            self.trackerID = trackerID
        }

        func permits(_ scope: TrackerSyncScope, for store: ArcStore) -> Bool {
            store === self.store && scope.environment == TrackerSyncProductionSmokeStores.environment && scope.trackerID == trackerID
        }
    }

    package let trackerID: UUID
    package let source: ScratchStore
    package let peer: ScratchStore

    package static func directory(for trackerID: UUID) -> URL {
        TrackerSyncScratchDirectory.root.appendingPathComponent("arc-tracker-production-smoke-\(trackerID.uuidString)", isDirectory: true)
    }

    package init(trackerID: UUID) throws {
        let directory = try TrackerSyncScratchDirectory(directory: Self.directory(for: trackerID)).directory
        let marker = directory.appendingPathComponent(Self.markerName)
        var info = stat()
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path) == [Self.markerName],
              lstat(marker.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size == 0 else {
            throw ArcError.invalidArgument("Production smoke requires a fresh disposable directory containing only a private empty \(Self.markerName) marker.")
        }

        self.trackerID = trackerID
        // Exclusive subdirectory creation claims the one-shot marker before either store is opened.
        source = try Self.createStore(in: directory, name: "source", trackerID: trackerID)
        peer = try Self.createStore(in: directory, name: "peer", trackerID: trackerID)
    }

    private static func createStore(in directory: URL, name: String, trackerID: UUID) throws -> ScratchStore {
        let child = directory.appendingPathComponent(name, isDirectory: true)
        guard mkdir(child.path, S_IRWXU) == 0 else {
            throw ArcError.invalidArgument("Could not claim a fresh Production smoke directory (errno \(errno)). Use a new tracker UUID.")
        }
        let store = try TrackerSyncScratchDirectory(directory: child).createFreshStore()
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [databaseMarker, trackerID.uuidString])
        }
        return ScratchStore(store: store, trackerID: trackerID)
    }
}
