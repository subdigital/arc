import Foundation
import GRDB

/// SQLite state for the transport loop. Inbox rows are not applied baselines.
enum TrackerSyncExchangeStorage {
    static func install(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE tracker_sync_exchange (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    tracker_id TEXT NOT NULL,
                    container TEXT NOT NULL,
                    environment TEXT NOT NULL,
                    account TEXT NOT NULL,
                    token BLOB,
                    counter_seen INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE tracker_sync_inbox (
                    sequence INTEGER PRIMARY KEY,
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    operation_id TEXT NOT NULL,
                    fields TEXT CHECK (fields IS NULL OR json_type(fields) = 'object'),
                    assigned_arc_number INTEGER CHECK (assigned_arc_number IS NULL OR assigned_arc_number > 0),
                    UNIQUE (entity_kind, entity_id, revision)
                );
                CREATE TABLE tracker_sync_upload (
                    operation_id TEXT PRIMARY KEY NOT NULL,
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    generation INTEGER NOT NULL,
                    expected_revision TEXT,
                    assigning_number INTEGER NOT NULL,
                    accepted_revision TEXT
                );
                CREATE INDEX tracker_sync_upload_entity ON tracker_sync_upload (entity_kind, entity_id, accepted_revision);
                """)
    }

    static func boundScope(_ db: Database) throws -> TrackerSyncScope? {
        guard let trackerID = try ArcDatabase.syncTrackerID(db),
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM meta WHERE key = 'ticket_sync_preview_scope')")
                == false,
            let row = try Row.fetchOne(db, sql: "SELECT * FROM tracker_sync_exchange WHERE singleton = 1")
        else { return nil }
        guard case .string(let boundTrackerID) = try row.decode(DatabaseValue.self, forColumn: "tracker_id").storage,
            case .string(let container) = try row.decode(DatabaseValue.self, forColumn: "container").storage,
            case .string(let environment) = try row.decode(DatabaseValue.self, forColumn: "environment").storage,
            case .string(let account) = try row.decode(DatabaseValue.self, forColumn: "account").storage
        else {
            throw ArcError(.internal, "Invalid tracker sync scope.")
        }
        guard boundTrackerID == trackerID.uuidString else { return nil }
        return TrackerSyncScope(trackerID: trackerID, container: container, environment: environment, account: account)
    }

    static func open(_ db: Database, scope: TrackerSyncScope) throws -> Data? {
        guard try ArcDatabase.syncTrackerID(db) == scope.trackerID,
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM meta WHERE key = 'ticket_sync_preview_scope')")
                == false
        else {
            throw ArcError.invalidArgument("Tracker sync requires a matching enrolled, non-preview database.")
        }
        if let row = try Row.fetchOne(db, sql: "SELECT * FROM tracker_sync_exchange WHERE singleton = 1") {
            guard row["tracker_id"] == scope.trackerID.uuidString, row["container"] == scope.container,
                row["environment"] == scope.environment, row["account"] == scope.account
            else {
                throw ArcError.invalidArgument(
                    "Tracker sync is paused: this database belongs to a different cloud scope.")
            }
            return row["token"]
        }
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_exchange (singleton, tracker_id, container, environment, account) VALUES (1, ?, ?, ?, ?)
                """, arguments: [scope.trackerID.uuidString, scope.container, scope.environment, scope.account])
        return nil
    }

    static func savePage(_ db: Database, _ page: TrackerSyncPage) throws {
        for record in page.records { try saveIncoming(db, record) }
        if page.containsCounter { try markCounterSeen(db) }
        if let seedID = page.completedSeedID { try TrackerSyncEnrollmentStorage.recordJoinMarker(db, seedID: seedID) }
        try saveToken(db, page.token)
    }

    static func saveIncoming(_ db: Database, _ record: TrackerSyncRecord) throws {
        let key = record.key
        if try TrackerSyncStorage.baseline(db, for: key)?.revision == record.revision { return }
        // Sequence is ingestion order, not server revision order (the UUID lookup can beat the feed).
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_inbox (entity_kind, entity_id, revision, operation_id, fields, assigned_arc_number, replaces_tombstone)
                SELECT :kind, :id, :revision, :operation, :fields, :number, :replacement
                WHERE NOT EXISTS (
                    SELECT 1 FROM tracker_sync_applied_revision
                    WHERE entity_kind = :kind AND entity_id = :id AND revision = :revision
                ) AND NOT EXISTS (
                    SELECT 1 FROM tracker_sync_upload
                    WHERE entity_kind = :kind AND entity_id = :id AND accepted_revision = :revision
                )
                ON CONFLICT (entity_kind, entity_id, revision) DO NOTHING
                """,
            arguments: [
                "kind": key.kind, "id": key.id, "revision": record.revision,
                "operation": record.body.operationID.uuidString, "fields": record.body.fields,
                "number": record.body.assignedArcNumber, "replacement": record.body.replacesTombstone,
            ])
    }

    static func saveLookup(_ db: Database, _ record: TrackerSyncRecord) throws {
        try saveIncoming(db, record)
        if db.changesCount != 0 {
            try db.execute(
                sql: "INSERT OR IGNORE INTO tracker_sync_lookup_ahead VALUES (?, ?)",
                arguments: [record.key.kind, record.key.id])
        }
    }

    static func lookupAheadKeys(_ db: Database) throws -> [TrackerSyncStorage.Key] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT entity_kind, entity_id FROM tracker_sync_lookup_ahead AS lookup
                WHERE EXISTS (SELECT 1 FROM tracker_sync_inbox WHERE entity_kind = lookup.entity_kind AND entity_id = lookup.entity_id)
                """
        ).map { .init(kind: $0["entity_kind"], id: $0["entity_id"]) }
    }

    /// Zone changes may coalesce the actual deletion a live edge supersedes. If the visible
    /// tombstone disagrees, only a direct read of the current edge can disambiguate stale replay.
    static func edgeReaddLookupKeys(_ db: Database) throws -> [TrackerSyncStorage.Key] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT DISTINCT live.entity_kind, live.entity_id FROM tracker_sync_inbox AS live
                WHERE live.replaces_tombstone IS NOT NULL AND live.fields IS NOT NULL
                    AND live.entity_kind IN ('ticket_label', 'relation') AND live.replaces_tombstone <> COALESCE(
                        (SELECT revision FROM tracker_sync_inbox WHERE entity_kind = live.entity_kind AND entity_id = live.entity_id
                            AND fields IS NULL ORDER BY sequence DESC LIMIT 1),
                        (SELECT revision FROM tracker_sync_baseline WHERE entity_kind = live.entity_kind AND entity_id = live.entity_id
                            AND fields IS NULL)
                    )
                UNION SELECT dead.entity_kind, dead.entity_id FROM tracker_sync_inbox AS dead
                    JOIN tracker_sync_baseline AS baseline USING (entity_kind, entity_id)
                    WHERE dead.entity_kind IN ('ticket_label', 'relation') AND dead.fields IS NULL AND baseline.fields IS NOT NULL
                """
        ).map { .init(kind: $0["entity_kind"], id: $0["entity_id"]) }
    }

    /// A direct lookup can beat an opaque cursor. Do not let delayed feed revisions roll the entity back.
    static func refreshLookup(_ db: Database, _ current: TrackerSyncRecord) throws {
        let key = current.key
        // Keep upload receipts (they establish the correct merge base) and tombstones (delete wins).
        try db.execute(
            sql: """
                DELETE FROM tracker_sync_inbox WHERE entity_kind = ?1 AND entity_id = ?2 AND revision <> ?3 AND fields IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM tracker_sync_upload WHERE operation_id = tracker_sync_inbox.operation_id);
                """, arguments: [key.kind, key.id, current.revision])
        if try TrackerSyncStorage.baseline(db, for: key)?.revision != current.revision {
            try saveLookup(db, current)
        }
    }

    static func discardSupersededEdgeTombstones(_ db: Database, current: TrackerSyncRecord) throws {
        let key = current.key
        guard key.kind.isEdge, current.body.fields != nil, current.body.replacesTombstone != nil,
            try TrackerSyncStorage.baseline(db, for: key)?.revision == current.revision
        else { return }
        // The current re-add was already applied via lookup before these older removals reached the cursor.
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO tracker_sync_applied_revision
                    SELECT entity_kind, entity_id, revision FROM tracker_sync_inbox WHERE entity_kind  = :kind AND entity_id  = :id AND fields IS NULL;
                DELETE FROM tracker_sync_inbox WHERE entity_kind  = :kind AND entity_id  = :id AND fields IS NULL;
                """, arguments: ["kind": key.kind, "id": key.id])
    }

    static func saveToken(_ db: Database, _ token: Data?) throws {
        try db.execute(sql: "UPDATE tracker_sync_exchange SET token = ? WHERE singleton = 1", arguments: [token])
    }

    static func counterWasSeen(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT counter_seen FROM tracker_sync_exchange WHERE singleton = 1") == true
    }

    static func markCounterSeen(_ db: Database) throws {
        try db.execute(
            sql: "UPDATE tracker_sync_exchange SET counter_seen = 1 WHERE singleton = 1 AND counter_seen = 0")
    }

    static func hasInbox(_ db: Database, for key: TrackerSyncStorage.Key) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM tracker_sync_inbox WHERE entity_kind = ? AND entity_id = ?)
                """, arguments: [key.kind, key.id]) == true
    }

    static func prepareUpload(
        _ db: Database, key: TrackerSyncStorage.Key, generation: Int64, expectedRevision: String?, assigningNumber: Bool
    ) throws -> UUID? {
        guard try TrackerSyncStorage.baseline(db, for: key)?.revision == expectedRevision,
            try !hasInbox(db, for: key),
            try Int64.fetchOne(
                db,
                sql: """
                    SELECT generation FROM tracker_sync_outbox WHERE entity_kind = ? AND entity_id = ?
                    """, arguments: [key.kind, key.id]) == generation
        else { return nil }
        if let operationID = try UUID.fetchOne(
            db,
            sql: """
                SELECT operation_id FROM tracker_sync_upload
                WHERE entity_kind = ? AND entity_id = ? AND accepted_revision IS NULL AND generation = ? AND expected_revision IS ?
                """, arguments: [key.kind, key.id, generation, expectedRevision])
        {
            return operationID
        }
        let operationID = UUID()
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_upload (operation_id, entity_kind, entity_id, generation, expected_revision, assigning_number)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: [operationID.uuidString, key.kind, key.id, generation, expectedRevision, assigningNumber])
        return operationID
    }

    /// Only our exact previously prepared upload can advance the baseline without inbound materialization.
    static func acknowledge(_ db: Database, _ record: TrackerSyncRecord) throws -> Bool {
        let key = record.key
        let operation = record.body.operationID.uuidString
        guard
            let upload = try Row.fetchOne(
                db,
                sql: """
                    SELECT generation, expected_revision, assigning_number FROM tracker_sync_upload
                    WHERE operation_id = ? AND entity_kind = ? AND entity_id = ? AND accepted_revision IS NULL
                    """, arguments: [operation, key.kind, key.id]),
            try TrackerSyncStorage.baseline(db, for: key)?.revision == upload["expected_revision"]
        else { return false }

        let generation: Int64 = upload["generation"]
        // A newer live edge did not observe the in-flight delete. Materialize the receipt so
        // delete wins and the displaced add remains recoverable instead of being stranded locally.
        if key.kind.isEdge, record.body.fields == nil,
            let pending = try TrackerSyncStorage.pendingChange(db, for: key), pending.generation != generation,
            pending.fields != nil
        {
            return false
        }
        try rememberSupersededDeletion(db, record: record)
        try TrackerSyncStorage.saveBaseline(db, .init(revision: record.revision, fields: record.body.fields), for: key)
        try TrackerSyncStorage.clear(db, matching: .init(key: key, generation: generation, fields: nil))
        try db.execute(
            sql: "UPDATE tracker_sync_upload SET accepted_revision = ? WHERE operation_id = ?",
            arguments: [record.revision, operation])
        try db.execute(
            sql: """
                DELETE FROM tracker_sync_upload WHERE entity_kind = ? AND entity_id = ? AND accepted_revision IS NULL AND expected_revision IS ?;
                DELETE FROM tracker_sync_inbox WHERE entity_kind = ? AND entity_id = ? AND revision = ?;
                """,
            arguments: [key.kind, key.id, upload["expected_revision"] as String?, key.kind, key.id, record.revision])

        if upload["assigning_number"] as Bool {
            guard let number = record.body.assignedArcNumber, number > 0 else {
                throw ArcError(.internal, "Missing permanent ticket number in assignment acknowledgement.")
            }
            try markCounterSeen(db)
            try acknowledgeAssignment(db, ticketID: key.id, number: number)
        }
        return true
    }

    static func rememberSupersededDeletion(_ db: Database, record: TrackerSyncRecord) throws {
        guard let replaced = record.body.replacesTombstone else { return }
        try db.execute(
            sql: "INSERT OR IGNORE INTO tracker_sync_applied_revision VALUES (?, ?, ?)",
            arguments: [record.key.kind, record.key.id, replaced])
    }

    static func numberingFields(_ db: Database, _ fields: String, with number: Int) throws -> String {
        guard
            let numbered = try String.fetchOne(
                db,
                sql: """
                    SELECT json_set(?, '$.reference', json_object('prefix', 'ARC', 'number', ?))
                    """, arguments: [fields, number])
        else { throw ArcError(.internal, "Could not encode the permanent ticket reference.") }
        return numbered
    }

    private static func acknowledgeAssignment(_ db: Database, ticketID: String, number: Int) throws {
        // A deletion in flight must not be undone, but its assigned number is still issued.
        if let ticket = try Ticket.fetchOne(db, key: ticketID) {
            try TrackerSyncStorage.withoutCapture(db) { db in
                _ = try TicketTempAlias.promote(db, ticket: ticket, toArcNumber: number)
            }
        } else {
            try rememberArcNumber(db, number: number)
        }
        // Promotion is metadata, not a new user edit. Keep the pending generation and its other fields intact.
        try db.execute(
            sql: """
                UPDATE tracker_sync_outbox SET fields = json_set(fields, '$.reference', json_object('prefix', 'ARC', 'number', ?))
                WHERE entity_kind = 'ticket' AND entity_id = ? AND json_type(fields, '$.reference') = 'null'
                """, arguments: [number, ticketID])
    }

    static func rememberArcNumber(_ db: Database, number: Int) throws {
        try db.execute(
            sql: """
                UPDATE meta SET value = CAST(? AS TEXT)
                WHERE key = 'arc_ticket_number_high_water' AND CAST(value AS INTEGER) < ?;
                UPDATE meta SET value = CAST(? AS TEXT)
                WHERE key = 'next_ticket_number' AND CAST(value AS INTEGER) <= ?;
                """, arguments: [number, number, number < Int.max ? number + 1 : number, number])
    }
}
