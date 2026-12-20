import Darwin
import Foundation
import GRDB

/// Production UI authorization is tied to a single local store and configured container.
package struct TrackerSyncProductionStore: Sendable {
    package static let environment = "Production"
    // Stable across Macs; each private database has its own zone at this tracker ID.
    package static let guidedTrackerID = UUID(
        uuid: (0x62, 0x75, 0xE4, 0x9C, 0xC5, 0xA0, 0x4C, 0x0F, 0xBA, 0x78, 0x7D, 0x4B, 0x2F, 0x4A, 0xD5, 0x30))
    static let guidedClaimKey = "tracker_sync_production_guided_claim"
    private static let joinKey = "tracker_sync_production_join"
    private static let seedKey = "tracker_sync_production_seed"
    private static let pauseKey = "tracker_sync_production_paused"

    package let store: ArcStore
    package let container: String

    package enum State: Sendable {
        case source, preparedJoin
        case bound(TrackerSyncScope, seedComplete: Bool)
    }

    package struct GuidedClaim: Codable, Equatable, Sendable {
        package let scope: TrackerSyncScope
        package let id: UUID
        fileprivate let source: GuidedSourceIdentity
    }

    fileprivate struct GuidedSourceIdentity: Codable, Equatable {
        let volume: String
        let inode: ino_t
        let createdSeconds: Int
        let createdNanoseconds: Int
    }

    package static func createPeer(container: String, in root: URL) throws -> Self {
        guard !container.isEmpty else { throw ArcError.invalidArgument("A Production container is required.") }
        let root = try peerRoot(root)
        if mkdir(root.path, 0o700) != 0, errno != EEXIST {
            throw ArcError.invalidArgument("Could not create the private Arc iCloud peer folder.")
        }
        guard isPrivateDirectory(root) else {
            throw ArcError.invalidArgument(
                "The Arc iCloud peer folder must be a private directory owned by the current user.")
        }
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw ArcError.invalidArgument("Could not exclusively create a separate tracker directory.")
        }
        return try Self(
            path: directory.appendingPathComponent("arc.sqlite").path, container: container, prepareJoin: true)
    }

    package static func openPeer(_ id: UUID, container: String, in root: URL) throws -> Self {
        let root = try peerRoot(root)
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let file = directory.appendingPathComponent("arc.sqlite")
        let unavailable = ArcError.conflict("Arc couldn’t reopen the saved iCloud data.")
        guard isPrivateDirectory(root), isPrivateDirectory(directory), isOwnedDatabaseFile(file) else {
            throw unavailable
        }
        // Validate the saved join before opening a writable store that could migrate an unrelated file.
        var config = ArcDatabase.configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: file.path, configuration: config)
        let hasJoinedBinding = try reader.read { db in
            let role = try ArcDatabase.metaText(db, key: joinKey)
            let phase = try TrackerSyncEnrollmentStorage.state(db)?.phase
            guard role == container, phase == .joining || phase == .joined,
                let scope = try TrackerSyncExchangeStorage.boundScope(db), scope.container == container,
                scope.environment == environment, !scope.account.isEmpty
            else { return false }
            return try ArcDatabase.syncTrackerID(db) == scope.trackerID
        }
        guard hasJoinedBinding else { throw unavailable }
        let peer = try Self(path: file.path, container: container)
        guard case .bound = try peer.store.pool.read({ try peer.state($0) }) else { throw unavailable }
        return peer
    }

    private static func peerRoot(_ root: URL) throws -> URL {
        guard root.isFileURL else { throw ArcError.invalidArgument("A local Arc iCloud folder is required.") }
        let requested = root.standardizedFileURL
        let resolved = requested.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(requested.lastPathComponent, isDirectory: true)
        try requirePersistentLocation(resolved)
        return resolved
    }

    package init(path: String, container: String, prepareJoin: Bool = false) throws {
        try self.init(path: path, container: container, prepareJoin: prepareJoin, openedStore: nil)
    }

    package init(store: ArcStore, container: String) throws {
        try self.init(path: store.path, container: container, prepareJoin: false, openedStore: store)
    }

    private init(path: String, container: String, prepareJoin: Bool, openedStore: ArcStore?) throws {
        guard path.hasPrefix("/"), !container.isEmpty else {
            throw ArcError.invalidArgument("Use the default database or set ARC_DB_PATH to an absolute path.")
        }
        let requested = URL(filePath: path).standardizedFileURL
        let directory = requested.deletingLastPathComponent().resolvingSymlinksInPath()
        let file = directory.appendingPathComponent(requested.lastPathComponent)
        try Self.requirePersistentLocation(file)
        if prepareJoin {
            guard Self.isPrivateDirectory(directory),
                try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
            else {
                throw ArcError.invalidArgument(
                    "Prepare a join in a new empty private directory (chmod 700) on persistent storage.")
            }
            let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else {
                throw ArcError.invalidArgument(
                    "Could not exclusively create a new join database. Use a new empty directory; do not overwrite any database."
                )
            }
            close(descriptor)
        } else {
            guard Self.isOwnedDatabaseFile(file) else {
                throw ArcError.invalidArgument(
                    "Open an existing regular tracker database, or use --prepare-join in a new private directory.")
            }
        }
        if let openedStore, openedStore.path == file.path {
            store = openedStore
        } else {
            store = try ArcStore(path: file.path)
        }
        self.container = container
        if prepareJoin {
            try store.pool.write { db in
                try db.execute(
                    sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [Self.joinKey, container])
            }
        }
    }

    private static func requirePersistentLocation(_ url: URL) throws {
        let temporaryRoots = [TrackerSyncScratchDirectory.root, URL(filePath: "/tmp"), URL(filePath: "/var/tmp")]
        let components = url.pathComponents.map { $0.lowercased() }
        guard components.last != "attachments",
            !temporaryRoots.contains(where: {
                let root = $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents.map { $0.lowercased() }
                return components.starts(with: root)
            }),
            !components.contains(where: {
                $0.hasPrefix("arc-tracker-production-smoke-") || $0.hasPrefix("arc-tracker-development-")
            })
        else {
            throw ArcError.invalidArgument(
                "Production sync needs a persistent, non-scratch database with its own attachments directory.")
        }
    }

    private static func isOwnedDatabaseFile(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == geteuid() && info.st_nlink == 1
    }

    private static func isPrivateDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700
        else { return false }
        // ACLs can grant access independently of POSIX mode and propagate to newly created peers.
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT || errno == EOPNOTSUPP
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) != 0 && errno == EINVAL
    }

    package func state() async throws -> State { try await store.read { try state($0) } }

    package func pendingGuidedClaim() async throws -> GuidedClaim? {
        try await store.read { db in
            guard case .source = try state(db) else { return nil }
            return try guidedClaim(db)
        }
    }

    package func prepareGuidedClaim(
        scope: TrackerSyncScope, backup: TrackerSyncLocalBackup.Receipt,
        lease: TrackerSyncFence.Lease
    ) async throws -> GuidedClaim {
        guard permits(scope, for: store), scope.trackerID == Self.guidedTrackerID else {
            throw ArcError.invalidArgument("The guided upload does not match this Production tracker scope.")
        }
        return try await lease.write(to: store) { db in
            try validateNewEnrollment(db, joining: false)
            _ = try TrackerSyncLocalBackup.validate(backup, for: store, in: db)
            if let claim = try guidedClaim(db) {
                guard claim.scope == scope else {
                    throw ArcError.conflict("Return to the original iCloud account to finish this upload setup.")
                }
                return claim
            }
            let claim = GuidedClaim(scope: scope, id: UUID(), source: try guidedSourceIdentity())
            let payload = String(decoding: try JSONEncoder().encode(claim), as: UTF8.self)
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [Self.guidedClaimKey, payload])
            return claim
        }
    }

    /// The caller must have verified ownership of the exact remote claim under this lease.
    package func bindGuidedSeed(
        claim: GuidedClaim, backup: TrackerSyncLocalBackup.Receipt,
        lease: TrackerSyncFence.Lease
    ) async throws {
        try await lease.write(to: store) { db in
            try validateNewEnrollment(db, joining: false)
            guard try guidedClaim(db) == claim else {
                throw ArcError.conflict("The pending upload claim no longer matches this tracker.")
            }
            let assets = try TrackerSyncLocalBackup.validate(backup, for: store, in: db)
            try TrackerSyncEnrollmentStorage.begin(
                db, scope: claim.scope, seedID: claim.id,
                highWater: ArcDatabase.arcTicketNumberHighWater(db), phase: .seeding)
            try recordSeed(db, trackerID: claim.scope.trackerID)
            try TrackerSyncEnrollmentStorage.freezeSnapshot(db, seedID: claim.id, verifiedAssets: assets)
        }
    }

    private func guidedClaim(_ db: Database) throws -> GuidedClaim? {
        guard
            let payload = try String.fetchOne(
                db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.guidedClaimKey])
        else { return nil }
        let claim = try JSONDecoder().decode(GuidedClaim.self, from: Data(payload.utf8))
        guard permits(claim.scope, for: store), claim.scope.trackerID == Self.guidedTrackerID else {
            throw ArcError.conflict("This database has a pending upload for another Production scope.")
        }
        guard try guidedSourceIdentity() == claim.source else { throw originalSourceRequired() }
        return claim
    }

    private func guidedSourceIdentity() throws -> GuidedSourceIdentity {
        let url = URL(filePath: store.path)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1,
            let volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString, !volume.isEmpty
        else {
            throw originalSourceRequired()
        }
        return .init(
            volume: volume, inode: info.st_ino, createdSeconds: info.st_birthtimespec.tv_sec,
            createdNanoseconds: info.st_birthtimespec.tv_nsec)
    }

    private func originalSourceRequired() -> ArcError {
        .conflict(
            "The unfinished upload needs the original database file on its original volume, not a copy or restore. Local work is still available."
        )
    }

    func finishSeed(_ db: Database, scope: TrackerSyncScope) throws {
        if scope.trackerID == Self.guidedTrackerID {
            try requireBound(db, scope: scope)
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [Self.guidedClaimKey])
        }
    }

    package func isPaused() async throws -> Bool {
        try await store.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.pauseKey]) == "1"
        }
    }

    package func setPaused(_ paused: Bool) async throws {
        try await store.write { db in
            guard case .bound = try state(db) else { throw ArcError.invalidArgument("This tracker is not enrolled.") }
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                arguments: [Self.pauseKey, paused ? "1" : "0"])
        }
    }

    func permits(_ scope: TrackerSyncScope, for store: ArcStore) -> Bool {
        store === self.store && scope.environment == Self.environment && scope.container == container
            && !scope.account.isEmpty
    }

    func requireBound(_ db: Database, scope: TrackerSyncScope) throws {
        guard case .bound(let boundScope, _) = try state(db), boundScope == scope else {
            throw ArcError.invalidArgument(
                "Production sync requires explicit enrollment in this exact tracker and cloud scope.")
        }
    }

    func validateNewEnrollment(_ db: Database, joining: Bool) throws {
        switch (try state(db), joining) {
        case (.source, false): return
        case (.preparedJoin, true):
            let file = URL(filePath: store.path)
            let directory = file.deletingLastPathComponent()
            let allowed = ["", "-wal", "-shm", "-journal"].map { file.lastPathComponent + $0 }
            guard Self.isPrivateDirectory(directory),
                try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy(allowed.contains)
            else {
                throw ArcError.invalidArgument(
                    "The join directory must remain private and contain only its prepared database and SQLite sidecars, not existing attachments or other files."
                )
            }
        default:
            throw ArcError.invalidArgument(
                "Seed only from the designated source; join only from a newly prepared peer database.")
        }
    }

    func recordSeed(_ db: Database, trackerID: UUID) throws {
        try db.execute(
            sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [Self.seedKey, trackerID.uuidString])
    }

    private func state(_ db: Database) throws -> State {
        guard
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (SELECT 1 FROM meta WHERE key IN (
                        'ticket_sync_preview_scope', 'tracker_sync_development_binding', 'tracker_sync_development_ui', ?))
                        OR EXISTS (SELECT 1 FROM sync_preview_receipt)
                    """, arguments: [TrackerSyncProductionSmokeStores.databaseMarker]) == false
        else {
            throw ArcError.invalidArgument(
                "Preview, Development, and smoke databases cannot use real-data Production sync.")
        }
        let joinContainer = try ArcDatabase.metaText(db, key: Self.joinKey)
        guard joinContainer == nil || joinContainer == container else {
            throw ArcError.invalidArgument("This peer database was prepared for a different Production container.")
        }
        let seedTracker = try ArcDatabase.metaText(db, key: Self.seedKey)
        if let enrollment = try TrackerSyncEnrollmentStorage.state(db),
            let scope = try TrackerSyncExchangeStorage.boundScope(db), permits(scope, for: store)
        {
            let joining = enrollment.phase == .joining || enrollment.phase == .joined
            let hasRoleMarker =
                joining
                ? joinContainer != nil && seedTracker == nil
                : joinContainer == nil && seedTracker == scope.trackerID.uuidString
            if hasRoleMarker {
                if enrollment.phase == .seeding, scope.trackerID == Self.guidedTrackerID {
                    guard let claim = try guidedClaim(db), claim.scope == scope, claim.id == enrollment.seedID else {
                        throw originalSourceRequired()
                    }
                }
                return .bound(scope, seedComplete: enrollment.phase == .seeded)
            }
        }
        guard seedTracker == nil, try ArcDatabase.syncTrackerID(db) == nil,
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM tracker_sync_exchange)") == false
        else {
            throw ArcError.invalidArgument(
                "This database is already bound outside this Production tracker and container.")
        }
        return joinContainer == nil ? .source : .preparedJoin
    }
}
