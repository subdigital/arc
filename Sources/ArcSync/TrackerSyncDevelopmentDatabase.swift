import ArcCore
import Darwin
import Foundation
import GRDB

package struct TrackerSyncDevelopmentDatabase {
    private static let bindingKey = "tracker_sync_development_binding"
    private static let uiKey = "tracker_sync_development_ui"
    private static let pauseKey = "tracker_sync_development_ui_paused"

    package enum Role: String, Codable {
        case seed, joiner
    }

    private struct Binding: Codable {
        let container: String
        let environment: String
        let account: String
        let role: Role
    }

    private let scratch: TrackerSyncScratchDirectory
    private let trackerID: UUID
    package var path: String { scratch.path }

    package init(trackerID: UUID, path: String?) throws {
        let directoryName = "arc-tracker-development-\(trackerID.uuidString)"
        guard let path, path.hasPrefix("/"), (path as NSString).lastPathComponent == "tracker.sqlite" else {
            throw Self.pathError(directoryName)
        }
        let requestedDirectory = URL(filePath: path).deletingLastPathComponent()
        let tempRoot = TrackerSyncScratchDirectory.root
        guard requestedDirectory.lastPathComponent == directoryName,
            requestedDirectory.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
                == tempRoot.path
        else {
            throw Self.pathError(directoryName)
        }
        scratch = try TrackerSyncScratchDirectory(
            directory: tempRoot.appendingPathComponent(directoryName, isDirectory: true))
        self.trackerID = trackerID
    }

    package func requireFreshDirectory() throws {
        try scratch.requireFreshDirectory()
    }

    package func bindFreshStore(to scope: TrackerSyncScope, role: Role) async throws {
        guard scope.trackerID == trackerID, scope.environment == TrackerSyncZones.developmentEnvironment else {
            throw ArcError.invalidArgument("Invalid Development tracker scope.")
        }
        let store = try scratch.createFreshStore()
        let binding = Binding(
            container: scope.container, environment: scope.environment, account: scope.account, role: role)
        let encoded = try String(decoding: JSONEncoder().encode(binding), as: UTF8.self)
        try await store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?), (?, ?)",
                arguments: [scope.trackerID.uuidString, Self.bindingKey, encoded])
        }
    }

    package func boundConfiguration(container: String) throws -> (scope: TrackerSyncScope, role: Role) {
        // Check the existing binding before opening or migrating a store for sync.
        let queue = try existingStoreReader()
        return try queue.read { db in
            guard
                try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'sync_tracker_id'")
                    == trackerID.uuidString,
                try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM meta WHERE key = 'ticket_sync_preview_scope')")
                    == false,
                let encoded = try String.fetchOne(
                    db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.bindingKey]),
                let binding = try? JSONDecoder().decode(Binding.self, from: Data(encoded.utf8)),
                binding.container == container, binding.environment == TrackerSyncZones.developmentEnvironment,
                !binding.account.isEmpty
            else {
                throw ArcError.invalidArgument(
                    "Use a disposable non-preview database prepared with create or join by this harness version for this Development tracker and container."
                )
            }
            let scope = TrackerSyncScope(
                trackerID: trackerID, container: container, environment: binding.environment, account: binding.account)
            return (scope, binding.role)
        }
    }

    package func openUIStore(container: String) throws -> ArcStore {
        let marker = "\(TrackerSyncZones.developmentEnvironment):\(trackerID.uuidString):\(container)"
        if try FileManager.default.contentsOfDirectory(atPath: scratch.directory.path).isEmpty {
            let store = try scratch.createFreshStore()
            try store.pool.write { db in
                try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [Self.uiKey, marker])
            }
            return store
        }
        let reader = try existingStoreReader()
        let matches = try reader.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.uiKey]) == marker
                && Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS (SELECT 1 FROM meta WHERE key IN ('ticket_sync_preview_scope', ?))
                            OR EXISTS (SELECT 1 FROM sync_preview_receipt)
                        """, arguments: [Self.bindingKey]) == false
        }
        guard matches else {
            throw ArcError.invalidArgument(
                "Use a fresh disposable directory or reopen a database created by this Development UI for the same tracker and container. Normal, preview, and headless databases cannot opt in."
            )
        }
        return try ArcStore(path: path)
    }

    package static func isPaused(_ store: ArcStore) async throws -> Bool {
        try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [pauseKey]) == "1"
        }
    }

    package static func setPaused(_ paused: Bool, in store: ArcStore) async throws {
        try await store.pool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                arguments: [pauseKey, paused ? "1" : "0"])
        }
    }

    package func lockUISession() throws -> FileHandle {
        try TrackerSyncSession.lockDatabaseSession(at: path)
    }

    private func existingStoreReader() throws -> DatabaseQueue {
        for suffix in ["", "-wal", "-shm", "-journal", ".tracker-sync.lock", ".tracker-sync-ui.lock"] {
            var info = stat()
            if lstat(path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                    throw ArcError.invalidArgument(
                        "A disposable database file or sidecar is not a private regular file.")
                }
            } else if suffix.isEmpty || errno != ENOENT {
                throw ArcError.invalidArgument("Could not open the prepared disposable database.")
            }
        }
        var configuration = Configuration()
        configuration.readonly = true
        return try DatabaseQueue(path: path, configuration: configuration)
    }

    private static func pathError(_ directoryName: String) -> ArcError {
        .invalidArgument("Set ARC_DB_PATH to an absolute path: $TMPDIR/\(directoryName)/tracker.sqlite")
    }
}
