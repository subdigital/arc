import Foundation
import GRDB

/// Durable capture and acknowledged remote state for tracker sync.
package enum TrackerSyncStorage {
    package enum Kind: String, DatabaseValueConvertible, CaseIterable, Sendable {
        case project, ticket, comment, milestone, label, relation, attachment
        case ticketLabel = "ticket_label"

        package var isEdge: Bool { self == .ticketLabel || self == .relation }

        package func accepts(id: String) -> Bool {
            if !isEdge { return UUID(uuidString: id) != nil }
            let parts = id.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == (self == .relation ? 3 : 2),
                UUID(uuidString: parts[0]) != nil, UUID(uuidString: parts[1]) != nil
            else { return false }
            if self == .ticketLabel { return true }
            guard let type = RelationType(rawValue: parts[2]), parts[0] != parts[1] else { return false }
            return type != .related || parts[0] < parts[1]
        }

        // Edge identity uses the same columns as the SQLite unique key. Row UUIDs stay local to relations.
        var identityColumns: [String] {
            switch self {
            case .ticketLabel: ["ticket_id", "label_id"]
            case .relation: ["from_id", "to_id", "type"]
            default: ["id"]
            }
        }

        func identitySQL(_ prefix: String = "") -> String {
            identityColumns.map { prefix + $0 }.joined(separator: " || ':' || ")
        }

    }

    package struct Key: Hashable, Sendable {
        package let kind: Kind
        package let id: String

        package init(kind: Kind, id: String) {
            self.kind = kind
            self.id = id
        }
    }

    struct PendingChange: Equatable, Sendable {
        let key: Key
        let generation: Int64
        /// A snapshot of the synced fields as JSON, or nil for a deletion.
        let fields: String?
    }

    struct Baseline: Equatable, Sendable {
        let revision: String
        let fields: String?
    }

    static func pendingChanges(_ db: Database) throws -> [PendingChange] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT entity_kind, entity_id, generation, fields FROM tracker_sync_outbox ORDER BY generation
                """
        ).map { row in
            PendingChange(
                key: Key(kind: row["entity_kind"], id: row["entity_id"]),
                generation: row["generation"], fields: row["fields"])
        }
    }

    static func pendingChange(_ db: Database, for key: Key) throws -> PendingChange? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT generation, fields FROM tracker_sync_outbox WHERE entity_kind = ? AND entity_id = ?
                """, arguments: [key.kind, key.id]
        ).map { PendingChange(key: key, generation: $0["generation"], fields: $0["fields"]) }
    }

    /// A rebased payload is a new snapshot; a late receipt for the old payload cannot acknowledge it.
    static func rebase(_ db: Database, matching change: PendingChange, fields: String) throws {
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_outbox (entity_kind, entity_id, fields)
                SELECT entity_kind, entity_id, ? FROM tracker_sync_outbox WHERE generation = ?
                ON CONFLICT (entity_kind, entity_id) DO UPDATE SET generation = excluded.generation, fields = excluded.fields
                """, arguments: [fields, change.generation])
    }

    /// An acknowledgement of an older snapshot must not remove newer local work.
    static func clear(_ db: Database, matching change: PendingChange) throws {
        try db.execute(
            sql: """
                DELETE FROM tracker_sync_outbox WHERE entity_kind = ? AND entity_id = ? AND generation = ?
                """, arguments: [change.key.kind, change.key.id, change.generation])
    }

    static func baseline(_ db: Database, for key: Key) throws -> Baseline? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT revision, fields FROM tracker_sync_baseline WHERE entity_kind = ? AND entity_id = ?
                """, arguments: [key.kind, key.id]
        ).map { Baseline(revision: $0["revision"], fields: $0["fields"]) }
    }

    static func saveBaseline(_ db: Database, _ baseline: Baseline, for key: Key) throws {
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_baseline (entity_kind, entity_id, revision, fields) VALUES (?, ?, ?, ?)
                ON CONFLICT (entity_kind, entity_id) DO UPDATE SET revision = excluded.revision, fields = excluded.fields
                """, arguments: [key.kind, key.id, baseline.revision, baseline.fields])
    }

    static func withoutCapture<T>(_ db: Database, _ write: (Database) throws -> T) throws -> T {
        try db.execute(sql: "INSERT INTO tracker_sync_inbound_apply (active) VALUES (1)")
        let result = try write(db)
        try db.execute(sql: "DELETE FROM tracker_sync_inbound_apply WHERE active = 1")
        return result
    }

    static func installCapture(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE tracker_sync_outbox (
                    generation INTEGER PRIMARY KEY AUTOINCREMENT,
                    entity_kind TEXT NOT NULL CHECK (entity_kind IN ('project', 'ticket')),
                    entity_id TEXT NOT NULL,
                    fields TEXT CHECK (fields IS NULL OR json_type(fields) = 'object'),
                    UNIQUE (entity_kind, entity_id)
                );
                CREATE TABLE tracker_sync_baseline (
                    entity_kind TEXT NOT NULL CHECK (entity_kind IN ('project', 'ticket')),
                    entity_id TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    fields TEXT CHECK (fields IS NULL OR json_type(fields) = 'object'),
                    PRIMARY KEY (entity_kind, entity_id)
                ) WITHOUT ROWID;
                CREATE TABLE tracker_sync_inbound_apply (
                    active INTEGER PRIMARY KEY CHECK (active = 1)
                );
                """)

        try installProjectCaptureTriggers(db)
        try installTicketCaptureTriggers(db)
    }

    private static let v11Kinds: [Kind] = [
        .project, .ticket, .comment, .milestone, .label, .ticketLabel, .relation, .attachment,
    ]

    static func installAdditionalCapture(_ db: Database) throws {
        try rebuildEntityStorage(db, previousKinds: [.project, .ticket], hasEdgeIntent: false)
        try db.execute(
            sql: """
                ALTER TABLE tracker_sync_inbox ADD COLUMN replaces_tombstone TEXT;
                CREATE TABLE tracker_sync_dependent_cascade (
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    PRIMARY KEY (entity_kind, entity_id)
                ) WITHOUT ROWID;
                """)
        try db.create(index: "comment_parent", on: "comment", columns: ["parent_id"])
        try installDomainCaptureTriggers(db)
    }

    static func retirePreliminaryImportCapture(_ db: Database) throws {
        guard try db.columns(in: "import_record").contains(where: { $0.name == "sync_target_id" }) else { return }
        for action in ["insert", "update", "delete"] {
            try db.execute(sql: "DROP TRIGGER tracker_sync_import_record_\(action)")
        }
        try rebuildEntityStorage(db, previousKinds: v11Kinds, hasEdgeIntent: true)
        try installDomainCaptureTriggers(db)
        for table in ["inbox", "upload", "applied_revision", "lookup_ahead", "conflict"] {
            try db.execute(sql: "DELETE FROM tracker_sync_\(table) WHERE entity_kind = 'import_record'")
        }
        try db.execute(sql: "ALTER TABLE import_record DROP COLUMN sync_target_id")
    }

    private static func rebuildEntityStorage(_ db: Database, previousKinds: [Kind], hasEdgeIntent: Bool) throws {
        let kinds = v11Kinds.map { "'\($0.rawValue)'" }.joined(separator: ", ")
        let generation =
            try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'tracker_sync_outbox'") ?? 0
        for kind in previousKinds {
            for action in ["insert", "update", "delete"] {
                try db.execute(sql: "DROP TRIGGER tracker_sync_\(kind.rawValue)_\(action)")
            }
        }
        // Outstanding upload receipts can refer to generations no longer in the outbox.
        try db.execute(
            sql: """
                ALTER TABLE tracker_sync_outbox RENAME TO tracker_sync_previous_outbox;
                ALTER TABLE tracker_sync_baseline RENAME TO tracker_sync_previous_baseline;
                CREATE TABLE tracker_sync_outbox (
                    generation INTEGER PRIMARY KEY AUTOINCREMENT,
                    entity_kind TEXT NOT NULL CHECK (entity_kind IN (\(kinds))),
                    entity_id TEXT NOT NULL,
                    fields TEXT CHECK (fields IS NULL OR json_type(fields) = 'object'),
                    replaces_tombstone TEXT,
                    UNIQUE (entity_kind, entity_id)
                );
                CREATE TABLE tracker_sync_baseline (
                    entity_kind TEXT NOT NULL CHECK (entity_kind IN (\(kinds))),
                    entity_id TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    fields TEXT CHECK (fields IS NULL OR json_type(fields) = 'object'),
                    PRIMARY KEY (entity_kind, entity_id)
                ) WITHOUT ROWID;
                INSERT INTO tracker_sync_outbox SELECT generation, entity_kind, entity_id, fields,
                    \(hasEdgeIntent ? "replaces_tombstone" : "NULL") FROM tracker_sync_previous_outbox WHERE entity_kind IN (\(kinds));
                INSERT INTO tracker_sync_baseline SELECT * FROM tracker_sync_previous_baseline WHERE entity_kind IN (\(kinds));
                DROP TABLE tracker_sync_previous_outbox;
                DROP TABLE tracker_sync_previous_baseline;
                INSERT INTO sqlite_sequence (name, seq) SELECT 'tracker_sync_outbox', 0
                    WHERE NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'tracker_sync_outbox');
                UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = 'tracker_sync_outbox';
                CREATE INDEX tracker_sync_ticket_baseline_project ON tracker_sync_baseline (json_extract(fields, '$.projectId'))
                    WHERE entity_kind = 'ticket' AND fields IS NOT NULL;
                """, arguments: [generation])
        for field in ["projectId", "ticketId", "parentId", "labelId", "fromId", "toId"] {
            let expression = "json_extract(fields, '$.\(field)')"
            try db.execute(
                sql: """
                    CREATE INDEX tracker_sync_baseline_\(field) ON tracker_sync_baseline (entity_kind, \(expression))
                    WHERE fields IS NOT NULL AND \(expression) IS NOT NULL
                    """)
        }
    }

    static func installFileCapture(_ db: Database) throws {
        try db.execute(
            sql: "ALTER TABLE attachment ADD COLUMN filename TEXT; ALTER TABLE attachment ADD COLUMN asset_digest TEXT;"
        )
        for action in ["insert", "update", "delete"] {
            try db.execute(sql: "DROP TRIGGER tracker_sync_attachment_\(action)")
        }
        try installCaptureTriggers(db, kind: .attachment, fields: fileAttachmentFields, includesFileAttachments: true)
    }

    private static var fileAttachmentFields: String {
        // Accept only the known upload origin and an unambiguous URL path; signed query/fragment data stays local.
        let unsignedURL = "substr(NEW.url, 1, min(instr(NEW.url || '?', '?'), instr(NEW.url || '#', '#')) - 1)"
        let provenance = """
            CASE WHEN NEW.external_id LIKE 'linear:file:%' THEN
                CASE WHEN \(unsignedURL) GLOB 'https://uploads.linear.app/?*'
                       AND \(unsignedURL) NOT GLOB '*[^a-zA-Z0-9._~/:!$&''()*+,;=@%-]*'
                       AND \(unsignedURL) NOT GLOB '*%[^0-9a-fA-F]*'
                       AND \(unsignedURL) NOT GLOB '*%[0-9a-fA-F][^0-9a-fA-F]*'
                       AND \(unsignedURL) NOT GLOB '*%' AND \(unsignedURL) NOT GLOB '*%?'
                     THEN \(unsignedURL) END
                ELSE NEW.url END
            """
        return """
            CASE WHEN NEW.kind = 'file' THEN json_object(
                'kind', 'file', 'ticketId', NEW.ticket_id, 'title', NEW.title, 'url', \(provenance),
                'externalId', NEW.external_id, 'createdAt', NEW.created_at,
                'filename', NEW.filename, 'mimeType', NEW.mime_type, 'size', NEW.size, 'assetDigest', NEW.asset_digest
            ) ELSE json_object(\(linkAttachmentFields)) END
            """
    }

    private static let linkAttachmentFields =
        "'ticketId', NEW.ticket_id, 'title', NEW.title, 'url', NEW.url, 'externalId', NEW.external_id, 'createdAt', NEW.created_at"

    private static func installDomainCaptureTriggers(_ db: Database) throws {
        try installProjectCaptureTriggers(db)
        try installTicketCaptureTriggers(db)
        for kind in v11Kinds where kind != .project && kind != .ticket {
            try installCaptureTriggers(
                db, kind: kind, fields: snapshotFields(for: kind, includesFileAttachments: false))
        }
    }

    private static let projectFields = """
        json_object('name', NEW.name, 'nameKey', NEW.name_key, 'description', NEW.description,
                    'color', NEW.color, 'icon', NEW.icon, 'externalId', NEW.external_id,
                    'archivedAt', NEW.archived_at, 'createdAt', NEW.created_at, 'updatedAt', NEW.updated_at)
        """

    /// The project's key prefix lives in a table that exists from schema v16, so only current-schema triggers read it.
    private static let projectFieldsWithPrefix = """
        json_insert(\(projectFields), '$.prefix', (SELECT prefix FROM project_ticket_prefix WHERE project_id = NEW.id))
        """

    // Alias ownership, not the TEMP prefix alone, distinguishes unassigned Arc tickets from imports.
    private static let ticketFields = """
        json_object('reference', CASE WHEN NEW.prefix = '\(TicketTempAlias.prefix)' AND EXISTS (
                        SELECT 1 FROM ticket_temp_alias WHERE ticket_id = NEW.id AND number = NEW.number
                    ) THEN NULL ELSE json_object('prefix', NEW.prefix, 'number', NEW.number) END,
                    'projectId', NEW.project_id, 'parentId', NEW.parent_id, 'title', NEW.title,
                    'description', NEW.description, 'status', NEW.status, 'priority', NEW.priority,
                    'sortKey', NEW.sort_key, 'createdAt', NEW.created_at, 'updatedAt', NEW.updated_at,
                    'startedAt', NEW.started_at, 'completedAt', NEW.completed_at, 'canceledAt', NEW.canceled_at,
                    'archivedAt', NEW.archived_at, 'milestoneId', NEW.milestone_id, 'waitingOn', NEW.waiting_on,
                    'externalId', NEW.external_id)
        """

    /// Keys a ticket used to have travel with it, so every device resolves them. Only current-schema triggers read
    /// `ticket_key_alias`, which exists from schema v17.
    private static let ticketFieldsWithAliases = """
        json_insert(\(ticketFields), '$.keyAliases', (
            SELECT group_concat(prefix || '-' || number, ',') FROM (
                SELECT prefix, number FROM ticket_key_alias WHERE ticket_id = NEW.id ORDER BY prefix, number)))
        """

    /// Replaces the ticket capture triggers so they include the key aliases.
    static func reinstallTicketCapture(_ db: Database) throws {
        for action in ["insert", "update", "delete"] {
            try db.execute(sql: "DROP TRIGGER IF EXISTS tracker_sync_ticket_\(action)")
        }
        try installCaptureTriggers(db, kind: .ticket, fields: ticketFieldsWithAliases)
    }

    /// Replaces the project capture triggers so they include the ticket prefix.
    static func reinstallProjectCapture(_ db: Database) throws {
        for action in ["insert", "update", "delete"] {
            try db.execute(sql: "DROP TRIGGER IF EXISTS tracker_sync_project_\(action)")
        }
        try installCaptureTriggers(db, kind: .project, fields: projectFieldsWithPrefix)
    }

    private static func installProjectCaptureTriggers(_ db: Database) throws {
        try installCaptureTriggers(db, kind: .project, fields: projectFields)
    }

    static func installTicketCaptureTriggers(_ db: Database) throws {
        try installCaptureTriggers(db, kind: .ticket, fields: ticketFields)
    }

    static func snapshotFields(for kind: Kind, includesFileAttachments: Bool = true) -> String {
        switch kind {
        case .project: projectFieldsWithPrefix
        case .ticket: ticketFieldsWithAliases
        case .attachment: includesFileAttachments ? fileAttachmentFields : "json_object(\(linkAttachmentFields))"
        case .comment:
            """
            json_object('ticketId', NEW.ticket_id, 'parentId', NEW.parent_id, 'body', NEW.body, 'author', NEW.author,
                        'authorName', NEW.author_name, 'createdAt', NEW.created_at, 'updatedAt', NEW.updated_at, 'externalId', NEW.external_id)
            """
        case .milestone:
            """
            json_object('projectId', NEW.project_id, 'name', NEW.name, 'description', NEW.description, 'targetDate', NEW.target_date,
                        'sortOrder', NEW.sort_order, 'createdAt', NEW.created_at, 'updatedAt', NEW.updated_at, 'externalId', NEW.external_id)
            """
        case .label:
            """
            json_object('name', NEW.name, 'nameKey', NEW.name_key, 'color', NEW.color, 'description', NEW.description,
                        'createdAt', NEW.created_at, 'externalId', NEW.external_id)
            """
        case .ticketLabel: "json_object('ticketId', NEW.ticket_id, 'labelId', NEW.label_id)"
        case .relation:
            "json_object('fromId', NEW.from_id, 'toId', NEW.to_id, 'type', NEW.type, 'createdAt', NEW.created_at)"
        }
    }

    private static func installCaptureTriggers(
        _ db: Database, kind: Kind, fields: String, includesFileAttachments: Bool = false
    ) throws {
        let captureEnabled = """
            EXISTS (SELECT 1 FROM meta WHERE key = 'sync_tracker_id')
            AND NOT EXISTS (SELECT 1 FROM meta WHERE key = 'ticket_sync_preview_scope')
            AND NOT EXISTS (SELECT 1 FROM tracker_sync_inbound_apply)
            """

        let entity = kind.rawValue
        let oldID = kind.identitySQL("OLD.")
        let newID = kind.identitySQL("NEW.")
        let linksOnly = kind == .attachment && !includesFileAttachments
        let oldSynced = linksOnly ? "OLD.kind = 'link'" : "1"
        let newSynced = linksOnly ? "NEW.kind = 'link'" : "1"
        let replacesColumn = kind.isEdge ? ", replaces_tombstone" : ""
        let advanceGeneration = """
            ON CONFLICT (entity_kind, entity_id) DO UPDATE SET generation = excluded.generation, fields = excluded.fields
            \(kind.isEdge ? ", replaces_tombstone = excluded.replaces_tombstone" : "")
            """
        let enqueue = "INSERT INTO tracker_sync_outbox (entity_kind, entity_id, fields\(replacesColumn))"
        let nullReplacement = kind.isEdge ? ", NULL" : ""
        // A live edge may cross a delete only if this insertion already knew its accepted tombstone.
        let observedTombstone = """
            SELECT revision FROM tracker_sync_baseline WHERE entity_kind = '\(entity)' AND entity_id = \(newID) AND fields IS NULL
            """
        let previousIntent = """
            SELECT replaces_tombstone FROM tracker_sync_outbox WHERE entity_kind = '\(entity)' AND entity_id = \(oldID)
            """
        let insertIntent = kind.isEdge ? ", (\(observedTombstone))" : ""
        let updateIntent =
            kind.isEdge
            ? ", CASE WHEN (\(oldID)) = (\(newID)) THEN (\(previousIntent)) ELSE (\(observedTombstone)) END" : ""
        try db.execute(
            sql: """
                CREATE TRIGGER tracker_sync_\(entity)_insert AFTER INSERT ON \(entity)
                WHEN \(captureEnabled) AND (\(newSynced))
                BEGIN
                    \(enqueue) VALUES ('\(entity)', \(newID), \(fields)\(insertIntent)) \(advanceGeneration);
                END;
                CREATE TRIGGER tracker_sync_\(entity)_update AFTER UPDATE ON \(entity)
                WHEN \(captureEnabled)
                BEGIN
                    \(enqueue) SELECT '\(entity)', \(oldID), NULL\(nullReplacement)
                        WHERE (\(oldSynced)) AND (NOT (\(newSynced)) OR (\(oldID)) <> (\(newID))) \(advanceGeneration);
                    \(enqueue) SELECT '\(entity)', \(newID), \(fields)\(updateIntent) WHERE \(newSynced) \(advanceGeneration);
                END;
                CREATE TRIGGER tracker_sync_\(entity)_delete AFTER DELETE ON \(entity)
                WHEN \(captureEnabled) AND (\(oldSynced))
                BEGIN
                    \(enqueue) VALUES ('\(entity)', \(oldID), NULL\(nullReplacement)) \(advanceGeneration);
                END;
                """)
    }
}

extension ArcStore {
    /// Apply inbound mutations and their baselines in one write transaction without capture.
    /// SQLite's writer lock keeps the uncommitted guard private to this transaction, including cascades.
    func applyInboundTrackerSync<T: Sendable>(_ apply: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await write { db in
            guard try ArcDatabase.syncTrackerID(db) != nil,
                try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM meta WHERE key = 'ticket_sync_preview_scope')")
                    == false
            else {
                throw ArcError.invalidArgument("Inbound tracker sync requires an enrolled, non-preview database.")
            }
            return try TrackerSyncStorage.withoutCapture(db, apply)
        }
    }
}
