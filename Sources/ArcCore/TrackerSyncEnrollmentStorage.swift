import Foundation
import GRDB

/// Enrollment shares the exchange's singleton scope; the frozen seed is separate from the live outbox.
enum TrackerSyncEnrollmentStorage {
    enum Phase: String, DatabaseValueConvertible, Sendable {
        case seeding, joining, seeded, joined
    }

    struct State: Sendable {
        let phase: Phase
        let seedID: UUID
        let highWater: Int
        let joinMarkerSeen: Bool
    }

    struct Snapshot: Sendable {
        let ordinal: Int64
        let key: TrackerSyncStorage.Key
        let fields: String
        let assignedNumber: Int?
        let fileTitle: String?
        let sourcePath: String?
        let assetConfirmed: Bool

        init(_ row: Row) {
            ordinal = row["ordinal"]
            key = .init(kind: row["entity_kind"], id: row["entity_id"])
            fields = row["fields"]
            assignedNumber = row["assigned_number"]
            fileTitle = row["file_title"]
            sourcePath = row["source_path"]
            assetConfirmed = row["asset_confirmed"]
        }

        func body(seedID: UUID) -> TrackerSyncRecordBody {
            .init(operationID: seedID, fields: fields, assignedArcNumber: assignedNumber)
        }
    }

    static func install(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE tracker_sync_enrollment (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1) REFERENCES tracker_sync_exchange (singleton),
                    phase TEXT NOT NULL CHECK (phase IN ('seeding', 'joining', 'seeded', 'joined')),
                    seed_id TEXT NOT NULL,
                    high_water INTEGER NOT NULL CHECK (high_water >= 0),
                    join_marker_seen INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE tracker_sync_seed_snapshot (
                    ordinal INTEGER PRIMARY KEY,
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    fields TEXT NOT NULL CHECK (json_type(fields) = 'object'),
                    assigned_number INTEGER,
                    file_title TEXT,
                    source_path TEXT,
                    asset_confirmed INTEGER NOT NULL DEFAULT 0,
                    UNIQUE (entity_kind, entity_id)
                );
                CREATE INDEX tracker_sync_seed_source ON tracker_sync_seed_snapshot (source_path) WHERE source_path IS NOT NULL;
                """)
    }

    static func state(_ db: Database) throws -> State? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM tracker_sync_enrollment WHERE singleton = 1") else {
            return nil
        }
        // Read the stored types without SQLite coercion: a damaged enrollment must fail reopening, not trap.
        guard case .string(let phaseValue) = try row.decode(DatabaseValue.self, forColumn: "phase").storage,
            let phase = Phase(rawValue: phaseValue),
            case .string(let seedValue) = try row.decode(DatabaseValue.self, forColumn: "seed_id").storage,
            let seedID = UUID(uuidString: seedValue),
            case .int64(let highWaterValue) = try row.decode(DatabaseValue.self, forColumn: "high_water").storage,
            let highWater = Int(exactly: highWaterValue), highWater >= 0,
            case .int64(let marker) = try row.decode(DatabaseValue.self, forColumn: "join_marker_seen").storage,
            marker == 0 || marker == 1
        else {
            throw ArcError(.internal, "Invalid tracker sync enrollment state.")
        }
        return State(phase: phase, seedID: seedID, highWater: highWater, joinMarkerSeen: marker == 1)
    }

    /// Returns false only for an idempotent request to resume the same scoped operation.
    static func canBegin(_ db: Database, scope: TrackerSyncScope, joining: Bool) throws -> Bool {
        guard
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (SELECT 1 FROM meta WHERE key IN ('ticket_sync_preview_scope', 'tracker_sync_development_binding'))
                        OR EXISTS (SELECT 1 FROM sync_preview_receipt)
                    """) == false
        else {
            throw ArcError.invalidArgument(
                "A preview or verification database cannot enroll. Back it up and use a fresh database to join.")
        }
        if let state = try state(db) {
            let sameRole =
                joining ? [.joining, .joined].contains(state.phase) : [.seeding, .seeded].contains(state.phase)
            guard sameRole, try TrackerSyncExchangeStorage.boundScope(db) == scope else {
                throw ArcError.invalidArgument(
                    "This database is already bound to a different tracker, cloud scope, or enrollment role.")
            }
            return false
        }
        guard try ArcDatabase.syncTrackerID(db) == nil,
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM tracker_sync_exchange)") == false
        else {
            throw ArcError.invalidArgument(
                "This database is already bound. Back it up and use a fresh database to join.")
        }
        if joining {
            let tables = TrackerSyncStorage.Kind.allCases.map(\.rawValue) + ["import_record", "ticket_temp_alias"]
            let populated = tables.map { "EXISTS (SELECT 1 FROM \($0))" }.joined(separator: " OR ")
            guard try Bool.fetchOne(db, sql: "SELECT \(populated)") == false,
                try ArcDatabase.arcTicketNumberHighWater(db) == 0
            else {
                throw ArcError.invalidArgument(
                    "Joining requires an empty database with no issued ticket numbers. Back up this database and join from a fresh one."
                )
            }
        }
        return true
    }

    static func begin(_ db: Database, scope: TrackerSyncScope, seedID: UUID, highWater: Int, phase: Phase) throws {
        try db.execute(
            sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [scope.trackerID.uuidString])
        _ = try TrackerSyncExchangeStorage.open(db, scope: scope)
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_enrollment (singleton, phase, seed_id, high_water) VALUES (1, ?, ?, ?)
                """, arguments: [phase, seedID.uuidString, highWater])
    }

    static func freezeSnapshot(_ db: Database, seedID: UUID, verifiedAssets: [String: TrackerSyncAsset]? = nil) throws {
        for kind in TrackerSyncStorage.Kind.allCases {
            let paths = kind == .attachment ? "CASE WHEN NEW.kind = 'file' THEN NEW.title END, NEW.path" : "NULL, NULL"
            let assignedNumber = kind == .ticket ? "CASE WHEN NEW.prefix = 'ARC' THEN NEW.number END" : "NULL"
            try db.execute(
                sql: """
                    INSERT INTO tracker_sync_seed_snapshot (entity_kind, entity_id, fields, assigned_number, file_title, source_path)
                    SELECT ?, \(kind.identitySQL("NEW.")), \(TrackerSyncStorage.snapshotFields(for: kind)), \(assignedNumber), \(paths)
                    FROM \(kind.rawValue) AS NEW
                    """, arguments: [kind])
        }
        if let verifiedAssets {
            let paths = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT source_path FROM tracker_sync_seed_snapshot WHERE file_title IS NOT NULL AND source_path IS NOT NULL
                    """)
            for path in paths {
                guard let asset = verifiedAssets[path] else {
                    throw ArcError.conflict("The verified backup is missing a file in the seed snapshot.")
                }
                // Pin the bytes from the verified backup, but don't mark them uploaded.
                try db.execute(
                    sql: """
                        UPDATE tracker_sync_seed_snapshot SET fields = json_set(fields, '$.assetDigest', ?, '$.size', ?)
                        WHERE source_path = ? AND file_title IS NOT NULL
                        """, arguments: [asset.digest, asset.size, path])
            }
        }
        // Validate the frozen graph with the same rules a joiner uses, before publishing any of it.
        let scratch = try DatabaseQueue(configuration: ArcDatabase.configuration())
        try ArcDatabase.makeMigrator().migrate(scratch)
        let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM tracker_sync_seed_snapshot ORDER BY ordinal")
        try scratch.write { replica in
            while let row = try cursor.next() {
                let snapshot = Snapshot(row)
                if let title = snapshot.fileTitle, snapshot.sourcePath.flatMap(AttachmentFiles.components) == nil {
                    throw ArcError.conflict(
                        "Cannot seed \(title): repair its missing or invalid local attachment path before enrolling.")
                }
                try TrackerSyncExchangeStorage.saveIncoming(
                    replica,
                    .init(
                        key: snapshot.key, revision: seedID.uuidString,
                        body: snapshot.body(seedID: seedID)))
            }
            try TrackerSyncMaterialization.apply(replica)
            if let reason = try unresolvedReason(replica) {
                throw ArcError.conflict("Cannot seed the tracker: \(reason)")
            }
        }
    }

    static func seedRecordCounts(_ db: Database) throws -> (acknowledged: Int, total: Int) {
        // While seeding, only snapshot acknowledgements write applied revisions, and each removes one snapshot row.
        let acknowledged = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracker_sync_applied_revision") ?? 0
        let remaining = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracker_sync_seed_snapshot") ?? 0
        return (acknowledged, acknowledged + remaining)
    }

    static func hasPendingSnapshots(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM tracker_sync_seed_snapshot)") == true
    }

    static func nextSnapshots(_ db: Database) throws -> [Snapshot] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT * FROM tracker_sync_seed_snapshot ORDER BY ordinal LIMIT ?
                """, arguments: [TrackerSyncSeedBatch.maximumRecords]
        ).map(Snapshot.init)
    }

    static func confirmAsset(_ db: Database, for snapshot: Snapshot, asset: TrackerSyncAsset) throws -> Snapshot {
        guard
            let confirmed = try Row.fetchOne(
                db,
                sql: """
                    UPDATE tracker_sync_seed_snapshot SET fields = json_set(fields, '$.assetDigest', ?, '$.size', ?), asset_confirmed = 1
                    WHERE entity_kind = ? AND entity_id = ? RETURNING *
                    """, arguments: [asset.digest, asset.size, snapshot.key.kind, snapshot.key.id]
            ).map(Snapshot.init)
        else {
            throw ArcError(.internal, "The attachment disappeared from the frozen seed snapshot.")
        }
        let update = { (db: Database) in
            try db.execute(
                sql: """
                    UPDATE attachment SET asset_digest = ?, size = ?
                    WHERE id = ? AND kind = 'file' AND path = ? AND asset_digest IS NULL
                    """, arguments: [asset.digest, asset.size, snapshot.key.id, snapshot.sourcePath])
        }
        if try TrackerSyncStorage.pendingChange(db, for: snapshot.key) == nil {
            try TrackerSyncStorage.withoutCapture(db, update)
        } else {
            try update(db)
        }
        return confirmed
    }

    static func acknowledge(_ db: Database, record: TrackerSyncRecord) throws {
        try TrackerSyncStorage.saveBaseline(
            db, .init(revision: record.revision, fields: record.body.fields), for: record.key)
        // The feed may deliver this receipt after a newer outbox revision is already acknowledged.
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_applied_revision VALUES (:kind, :id, :revision);
                DELETE FROM tracker_sync_seed_snapshot WHERE entity_kind = :kind AND entity_id = :id;
                """, arguments: ["kind": record.key.kind, "id": record.key.id, "revision": record.revision])
    }

    static func recordJoinMarker(_ db: Database, seedID: UUID) throws {
        guard let state = try state(db) else { return }
        guard state.seedID == seedID else {
            throw ArcError.conflict("The change feed contains a different tracker seed marker.")
        }
        if state.phase == .joining && !state.joinMarkerSeen {
            try db.execute(sql: "UPDATE tracker_sync_enrollment SET join_marker_seen = 1 WHERE singleton = 1")
        }
    }

    static func resetJoinMarker(_ db: Database) throws {
        try db.execute(sql: "UPDATE tracker_sync_enrollment SET join_marker_seen = 0 WHERE phase = 'joining'")
    }

    static func finish(_ db: Database, phase: Phase) throws {
        try db.execute(sql: "UPDATE tracker_sync_enrollment SET phase = ? WHERE singleton = 1", arguments: [phase])
    }

    static func unresolvedReason(_ db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: """
                SELECT entity_kind || ' ' || entity_id || ': ' || COALESCE(apply_issue, 'Not yet applied.')
                FROM tracker_sync_inbox ORDER BY apply_blocked DESC, sequence LIMIT 1
                """)
    }
}
