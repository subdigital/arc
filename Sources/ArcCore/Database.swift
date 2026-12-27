import Foundation
import GRDB

public enum ArcDatabase {
    public static let pathEnvironmentKey = "ARC_DB_PATH"

    /// `ARC_DB_PATH` if set (and non-empty), otherwise `~/Library/Application Support/Arc/arc.sqlite`.
    public static func resolvePath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = environment[pathEnvironmentKey], !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Arc/arc.sqlite").path
    }

    static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { db in
            // SQLite only fires delete triggers for rows displaced by REPLACE with this enabled.
            try db.execute(sql: "PRAGMA recursive_triggers = ON")
        }
        return configuration
    }

    /// Opens (creating if needed) the database at `path`, then migrates it forward.
    /// Refuses databases that contain migrations this build does not know about.
    static func open(path: String) throws -> DatabasePool {
        let directory = (path as NSString).deletingLastPathComponent
        if !directory.isEmpty {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }

        let pool: DatabasePool
        do {
            pool = try DatabasePool(path: path, configuration: configuration())
            let migrator = makeMigrator()
            // Keep pool readers unopened until migration finishes so they see the current columns.
            if try pool.writeWithoutTransaction({ try migrator.hasBeenSuperseded($0) }) {
                throw ArcError.schemaTooNew()
            }
            try migrator.migrate(pool)
        } catch {
            throw ArcError.wrapping(error)
        }
        return pool
    }

    static func metaText(_ db: Database, key: String) throws -> String? {
        guard let row = try Row.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]) else {
            return nil
        }
        guard case .string(let text) = try row.decode(DatabaseValue.self, forColumn: "value").storage else {
            throw ArcError(.internal, "Invalid text metadata for \(key).")
        }
        return text
    }

    /// The persisted tracker identity, independent of whether sync is running or available.
    static func syncTrackerID(_ db: Database) throws -> UUID? {
        guard let value = try metaText(db, key: "sync_tracker_id") else { return nil }
        guard let id = UUID(uuidString: value) else {
            throw ArcError(.internal, "Invalid sync tracker ID.")
        }
        return id
    }

    /// The last permanent ARC number known locally, including numbers whose tickets were deleted.
    static func arcTicketNumberHighWater(_ db: Database) throws -> Int {
        let value = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'arc_ticket_number_high_water'")
        guard let value, let number = Int(value), number >= 0 else {
            throw ArcError(.internal, "Invalid ARC ticket number high-water mark.")
        }
        return number
    }

    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('next_ticket_number', '1')")

            try db.create(table: "project") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("name_key", .text).notNull().unique()
                t.column("description", .text).notNull().defaults(to: "")
                t.column("color", .text).notNull()
                t.column("archived_at", .double)
                t.column("created_at", .double).notNull()
                t.column("updated_at", .double).notNull()
            }

            try db.create(table: "ticket") { t in
                t.primaryKey("id", .text)
                t.column("number", .integer).notNull().unique()
                t.column("kind", .text).notNull().check(sql: "kind IN ('epic','task','subtask')")
                t.column("project_id", .text).notNull().references("project", onDelete: .cascade)
                t.column("epic_id", .text).references("ticket", onDelete: .setNull)
                t.column("parent_id", .text).references("ticket", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("description", .text).notNull().defaults(to: "")
                t.column("status", .text).notNull()
                t.column("priority", .integer).notNull()
                t.column("sort_key", .double).notNull()
                t.column("created_at", .double).notNull()
                t.column("updated_at", .double).notNull()
                t.column("completed_at", .double)
            }
            try db.create(
                index: "ticket_project_status_sort", on: "ticket", columns: ["project_id", "status", "sort_key"])
            try db.create(index: "ticket_epic", on: "ticket", columns: ["epic_id"])
            try db.create(index: "ticket_parent", on: "ticket", columns: ["parent_id"])

            try db.create(table: "comment") { t in
                t.primaryKey("id", .text)
                t.column("ticket_id", .text).notNull().references("ticket", onDelete: .cascade)
                t.column("body", .text).notNull()
                t.column("author", .text).notNull().check(sql: "author IN ('user','agent')")
                t.column("created_at", .double).notNull()
            }
            try db.create(index: "comment_ticket", on: "comment", columns: ["ticket_id", "created_at"])
        }

        // Tickets get a key prefix (imported tickets keep their source's key, new ones are ARC-n) and the
        // hierarchy becomes a single `parent_id` of any depth: epics turn into plain parent tickets.
        migrator.registerMigration("v2") { db in
            try db.execute(
                sql: """
                    CREATE TABLE ticket_new (
                        id TEXT NOT NULL PRIMARY KEY,
                        prefix TEXT NOT NULL,
                        number INTEGER NOT NULL,
                        project_id TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
                        parent_id TEXT REFERENCES ticket(id) ON DELETE SET NULL,
                        title TEXT NOT NULL,
                        description TEXT NOT NULL DEFAULT '',
                        status TEXT NOT NULL,
                        priority INTEGER NOT NULL,
                        sort_key DOUBLE NOT NULL,
                        created_at DOUBLE NOT NULL,
                        updated_at DOUBLE NOT NULL,
                        completed_at DOUBLE,
                        UNIQUE (prefix, number)
                    )
                    """)
            try db.execute(
                sql: """
                    INSERT INTO ticket_new
                        (id, prefix, number, project_id, parent_id, title, description, status, priority,
                         sort_key, created_at, updated_at, completed_at)
                    SELECT id, 'ARC', number, project_id, COALESCE(parent_id, epic_id), title, description, status, priority,
                           sort_key, created_at, updated_at, completed_at
                    FROM ticket
                    """)
            try db.execute(sql: "DROP TABLE ticket")
            try db.execute(sql: "ALTER TABLE ticket_new RENAME TO ticket")
            try db.create(
                index: "ticket_project_status_sort", on: "ticket", columns: ["project_id", "status", "sort_key"])
            try db.create(index: "ticket_parent", on: "ticket", columns: ["parent_id"])
        }

        // Timestamps like Linear's, labels, relations, milestones, attachments, comment threads, project icons,
        // and external ids so an import can be re-run without duplicating anything.
        migrator.registerMigration("v3") { db in
            try db.execute(
                sql: """
                    ALTER TABLE ticket ADD COLUMN started_at DOUBLE;
                    ALTER TABLE ticket ADD COLUMN canceled_at DOUBLE;
                    ALTER TABLE ticket ADD COLUMN archived_at DOUBLE;
                    ALTER TABLE ticket ADD COLUMN milestone_id TEXT REFERENCES milestone(id) ON DELETE SET NULL;
                    ALTER TABLE ticket ADD COLUMN external_id TEXT;
                    ALTER TABLE project ADD COLUMN icon TEXT;
                    ALTER TABLE project ADD COLUMN external_id TEXT;
                    ALTER TABLE comment ADD COLUMN parent_id TEXT REFERENCES comment(id) ON DELETE CASCADE;
                    ALTER TABLE comment ADD COLUMN author_name TEXT;
                    ALTER TABLE comment ADD COLUMN updated_at DOUBLE;
                    ALTER TABLE comment ADD COLUMN external_id TEXT;
                    """)
            // Linear cancels carry their own date; older rows used completed_at for both closed states.
            try db.execute(
                sql: """
                    UPDATE ticket SET canceled_at = completed_at, completed_at = NULL WHERE status = 'canceled'
                    """)

            try db.create(table: "milestone") { t in
                t.primaryKey("id", .text)
                t.column("project_id", .text).notNull().references("project", onDelete: .cascade)
                t.column("name", .text).notNull()
                t.column("description", .text).notNull().defaults(to: "")
                t.column("target_date", .double)
                t.column("sort_order", .double).notNull().defaults(to: 0)
                t.column("external_id", .text)
                t.column("created_at", .double).notNull()
                t.column("updated_at", .double).notNull()
            }
            try db.create(index: "milestone_project", on: "milestone", columns: ["project_id", "sort_order"])

            try db.create(table: "label") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("name_key", .text).notNull().unique()
                t.column("color", .text).notNull()
                t.column("description", .text).notNull().defaults(to: "")
                t.column("external_id", .text)
                t.column("created_at", .double).notNull()
            }
            try db.create(table: "ticket_label") { t in
                t.column("ticket_id", .text).notNull().references("ticket", onDelete: .cascade)
                t.column("label_id", .text).notNull().references("label", onDelete: .cascade)
                t.primaryKey(["ticket_id", "label_id"])
            }
            try db.create(index: "ticket_label_label", on: "ticket_label", columns: ["label_id"])

            // `blocks` and `duplicate` are directed (from → to); `related` is stored once, smaller id first.
            try db.create(table: "relation") { t in
                t.primaryKey("id", .text)
                t.column("from_id", .text).notNull().references("ticket", onDelete: .cascade)
                t.column("to_id", .text).notNull().references("ticket", onDelete: .cascade)
                t.column("type", .text).notNull().check(sql: "type IN ('blocks','related','duplicate')")
                t.column("created_at", .double).notNull()
                t.uniqueKey(["from_id", "to_id", "type"])
                t.check(sql: "from_id <> to_id")
            }
            try db.create(index: "relation_to", on: "relation", columns: ["to_id"])

            try db.create(table: "attachment") { t in
                t.primaryKey("id", .text)
                t.column("ticket_id", .text).notNull().references("ticket", onDelete: .cascade)
                t.column("kind", .text).notNull().check(sql: "kind IN ('link','file')")
                t.column("title", .text).notNull()
                t.column("url", .text)
                t.column("path", .text)
                t.column("mime_type", .text)
                t.column("size", .integer)
                t.column("external_id", .text)
                t.column("created_at", .double).notNull()
            }
            try db.create(index: "attachment_ticket", on: "attachment", columns: ["ticket_id", "created_at"])

            // What an import created or last wrote, so a re-run can tell new / unchanged / edited-since.
            try db.create(table: "import_record") { t in
                t.column("external_id", .text).notNull().primaryKey()
                t.column("kind", .text).notNull()
                t.column("local_id", .text).notNull()
                t.column("source_hash", .text).notNull()
                t.column("imported_at", .double).notNull()
            }
            try db.create(index: "import_record_local", on: "import_record", columns: ["kind", "local_id"])

            try db.execute(
                sql: "CREATE UNIQUE INDEX ticket_external ON ticket(external_id) WHERE external_id IS NOT NULL")
            try db.execute(
                sql: "CREATE UNIQUE INDEX project_external ON project(external_id) WHERE external_id IS NOT NULL")
            try db.execute(
                sql: "CREATE UNIQUE INDEX comment_external ON comment(external_id) WHERE external_id IS NOT NULL")
            try db.execute(
                sql: "CREATE UNIQUE INDEX milestone_external ON milestone(external_id) WHERE external_id IS NOT NULL")
            try db.execute(
                sql: "CREATE UNIQUE INDEX label_external ON label(external_id) WHERE external_id IS NOT NULL")
            try db.execute(
                sql: "CREATE UNIQUE INDEX attachment_external ON attachment(external_id) WHERE external_id IS NOT NULL")
            try db.create(index: "ticket_milestone", on: "ticket", columns: ["milestone_id"])
        }

        // Who a ticket is waiting on (today only the user), so "needs my attention" is a field and not a convention.
        migrator.registerMigration("v4") { db in
            try db.execute(
                sql:
                    "ALTER TABLE ticket ADD COLUMN waiting_on TEXT CHECK (waiting_on IS NULL OR waiting_on IN ('user'))"
            )
            try db.execute(sql: "CREATE INDEX ticket_waiting_on ON ticket(waiting_on) WHERE waiting_on IS NOT NULL")
        }

        migrator.registerMigration("v5") { db in
            try db.create(table: "sync_preview_receipt") { t in
                t.primaryKey("ticket_id", .text)
            }
        }

        migrator.registerMigration("v6") { db in
            // This preliminary shortcode schema never issued references; v7 removes it.
            try db.alter(table: "ticket") { t in
                t.add(column: "reference_code", .text)
            }
            // Claims are append-only and deliberately have no FK to ticket: a deleted claimant
            // must not make a previously ambiguous reference point at a different ticket.
            try db.create(table: "ticket_reference_claim") { t in
                t.column("reference", .text).notNull().collate(.nocase)
                t.column("ticket_id", .text).notNull()
                t.primaryKey(["reference", "ticket_id"])
            }
            try db.create(index: "ticket_reference_claim_ticket", on: "ticket_reference_claim", columns: ["ticket_id"])
        }

        migrator.registerMigration("v7", foreignKeyChecks: .immediate) { db in
            try db.execute(
                sql: """
                    DROP TABLE ticket_reference_claim;
                    ALTER TABLE ticket DROP COLUMN reference_code;
                    INSERT INTO meta (key, value) VALUES ('next_temp_ticket_number', '1');
                    """)
            try db.create(table: "ticket_temp_alias", options: .withoutRowID) { t in
                t.primaryKey("number", .integer).check(sql: "typeof(number) = 'integer' AND number > 0")
                // No foreign key: a device must remember the alias even after the ticket is deleted.
                t.column("ticket_id", .text).notNull().unique()
            }

            // next_ticket_number is high-water + 1, saturating at Int64.max. At that bound,
            // high-water distinguishes a still-available last number from exhaustion.
            let largestIncrementableNumber = Int64.max - 1
            try db.execute(
                sql: """
                    INSERT INTO meta (key, value)
                    SELECT 'arc_ticket_number_high_water', CAST(MAX(
                        COALESCE((SELECT MAX(1, CAST(value AS INTEGER)) - 1 FROM meta WHERE key = 'next_ticket_number'), 0),
                        COALESCE((SELECT MAX(number) FROM ticket WHERE prefix = 'ARC' AND typeof(number) = 'integer'), 0)
                    ) AS TEXT);
                    UPDATE meta SET value = CAST(MIN(
                        (SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'arc_ticket_number_high_water'),
                        \(largestIncrementableNumber)
                    ) + 1 AS TEXT)
                    WHERE key = 'next_ticket_number';
                    """)

            // Imports write directly to SQLite, bypassing the allocator. Both counters must
            // remember those ARC numbers too, including after a raw update or delete.
            try installArcNumberTriggers(db)
        }

        migrator.registerMigration("v8") { db in
            try TrackerSyncStorage.installCapture(db)
        }

        migrator.registerMigration("v9") { db in
            try TrackerSyncExchangeStorage.install(db)
        }

        migrator.registerMigration("v10") { db in
            try TicketTempAlias.installReferenceNamespaces(db)
            try installArcNumberTriggers(db)
            try TrackerSyncStorage.installTicketCaptureTriggers(db)
            try TrackerSyncMaterialization.install(db)
        }

        migrator.registerMigration("v11") { db in
            try TrackerSyncStorage.installAdditionalCapture(db)
        }

        // Reserve the preliminary import-capture version without installing it on new databases.
        migrator.registerMigration("v12") { _ in }

        migrator.registerMigration("v13") { db in
            try TrackerSyncStorage.retirePreliminaryImportCapture(db)
        }

        migrator.registerMigration("v14") { db in
            try TrackerSyncStorage.installFileCapture(db)
            for file in try Attachment.fetchAll(db, sql: "SELECT * FROM attachment WHERE kind = 'file'") {
                try db.execute(
                    sql: "UPDATE attachment SET filename = ? WHERE id = ?", arguments: [file.migratedFilename, file.id])
            }
            if let path = try String.fetchOne(db, sql: "SELECT file FROM pragma_database_list WHERE name = 'main'"),
                !path.isEmpty
            {
                let directory = ArcStore.attachmentsDirectory(for: path)
                for id in try String.fetchAll(db, sql: "SELECT DISTINCT ticket_id FROM attachment WHERE kind = 'file'")
                {
                    try AttachmentMarkdownMigration.rewriteLegacyPaths(db, ticketID: id, directory: directory)
                }
            }
        }

        migrator.registerMigration("v15") { db in
            try TrackerSyncEnrollmentStorage.install(db)
        }

        // Each project gets a ticket key prefix; new tickets are numbered per prefix. The table is device-local,
        // so the synced project record and its capture triggers are untouched.
        migrator.registerMigration("v16") { db in
            try db.execute(
                sql: """
                    CREATE TABLE project_ticket_prefix (
                        project_id TEXT NOT NULL PRIMARY KEY REFERENCES project(id) ON DELETE CASCADE,
                        prefix TEXT NOT NULL COLLATE NOCASE,
                        next_number INTEGER NOT NULL CHECK (next_number > 0)
                    );
                    CREATE INDEX project_ticket_prefix_prefix ON project_ticket_prefix (prefix);
                    """)
            var taken = Set<String>()
            let projects = try Row.fetchAll(db, sql: "SELECT id, name FROM project ORDER BY created_at, name_key")
            for row in projects {
                let prefix = ProjectPrefix.suggest(forName: row["name"], avoiding: taken)
                taken.insert(prefix)
                // Existing ARC numbers keep counting; every other prefix starts after its own highest number.
                let next =
                    prefix == "ARC"
                    ? try Int.fetchOne(
                        db, sql: "SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'arc_ticket_number_high_water'")
                        ?? 0
                    : try Int.fetchOne(db, sql: "SELECT MAX(number) FROM ticket WHERE prefix = ?", arguments: [prefix])
                        ?? 0
                try db.execute(
                    sql: "INSERT INTO project_ticket_prefix (project_id, prefix, next_number) VALUES (?, ?, ?)",
                    arguments: [row["id"] as String, prefix, next + 1])
            }
        }

        // A renumbered ticket keeps resolving by its old key. Device-local, and never reused for new tickets.
        migrator.registerMigration("v17") { db in
            try db.execute(
                sql: """
                    CREATE TABLE ticket_key_alias (
                        prefix TEXT NOT NULL COLLATE NOCASE,
                        number INTEGER NOT NULL CHECK (typeof(number) = 'integer' AND number > 0),
                        ticket_id TEXT NOT NULL,
                        PRIMARY KEY (prefix, number)
                    ) WITHOUT ROWID;
                    CREATE INDEX ticket_key_alias_ticket ON ticket_key_alias (ticket_id);
                    """)
        }

        // Sync-enrolled databases number tickets from blocks reserved per prefix, and the project's prefix
        // travels in the synced project record.
        migrator.registerMigration("v18") { db in
            try db.execute(
                sql: """
                    CREATE TABLE ticket_number_block (
                        prefix TEXT NOT NULL COLLATE NOCASE,
                        next INTEGER NOT NULL CHECK (typeof(next) = 'integer' AND next > 0),
                        last INTEGER NOT NULL CHECK (typeof(last) = 'integer'),
                        PRIMARY KEY (prefix, next)
                    ) WITHOUT ROWID;
                    CREATE TABLE ticket_number_request (
                        prefix TEXT NOT NULL PRIMARY KEY COLLATE NOCASE
                    ) WITHOUT ROWID;
                    """)
            try TrackerSyncStorage.reinstallProjectCapture(db)
            try db.execute(
                sql: """
                    CREATE TRIGGER project_ticket_prefix_capture_insert AFTER INSERT ON project_ticket_prefix
                    BEGIN UPDATE project SET updated_at = updated_at WHERE id = NEW.project_id; END;
                    CREATE TRIGGER project_ticket_prefix_capture_update AFTER UPDATE OF prefix ON project_ticket_prefix
                    BEGIN UPDATE project SET updated_at = updated_at WHERE id = NEW.project_id; END;
                    """)
        }

        // Keys a ticket used to have are synced with it, so a losing key from an offline move resolves everywhere.
        migrator.registerMigration("v19") { db in
            try TrackerSyncStorage.reinstallTicketCapture(db)
        }

        return migrator
    }

    private static func installArcNumberTriggers(_ db: Database) throws {
        let largestIncrementableNumber = Int64.max - 1
        let advanceArcCounters = """
            UPDATE meta SET value = CAST(NEW.number AS TEXT)
            WHERE key = 'arc_ticket_number_high_water' AND CAST(value AS INTEGER) < NEW.number;
            UPDATE meta SET value = CAST(MIN(NEW.number, \(largestIncrementableNumber)) + 1 AS TEXT)
            WHERE key = 'next_ticket_number' AND CAST(value AS INTEGER) <= NEW.number;
            """
        try db.execute(
            sql: """
                CREATE TRIGGER ticket_arc_number_insert AFTER INSERT ON ticket
                WHEN NEW.prefix = 'ARC' AND typeof(NEW.number) = 'integer'
                BEGIN
                    \(advanceArcCounters)
                END;
                CREATE TRIGGER ticket_arc_number_update AFTER UPDATE OF prefix, number ON ticket
                WHEN NEW.prefix = 'ARC' AND typeof(NEW.number) = 'integer'
                    AND (NEW.prefix <> OLD.prefix OR NEW.number <> OLD.number)
                BEGIN
                    \(advanceArcCounters)
                END;
                """)
    }
}
