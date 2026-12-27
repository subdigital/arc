import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct DatabaseTests {
    @Test func createsFileAtOverridePathInWALMode() async throws {
        let path = temporaryDatabasePath()
        let store = try ArcStore(path: path)
        #expect(FileManager.default.fileExists(atPath: path))
        let mode = try await store.pool.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
        #expect(mode == "wal")
        let foreignKeys = try await store.pool.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") }
        #expect(foreignKeys == 1)
    }

    @Test func resolvesPathFromEnvironment() {
        #expect(ArcDatabase.resolvePath(environment: ["ARC_DB_PATH": "/tmp/x/arc.sqlite"]) == "/tmp/x/arc.sqlite")
        #expect(ArcDatabase.resolvePath(environment: [:]).hasSuffix("Library/Application Support/Arc/arc.sqlite"))
        #expect(ArcDatabase.resolvePath(environment: ["ARC_DB_PATH": ""]).hasSuffix("Arc/arc.sqlite"))
    }

    @Test func migrationsCreateCurrentSchemaOnEmptyDatabase() async throws {
        let store = try makeStore()
        try await store.pool.read { db in
            for table in [
                "meta", "project", "ticket", "comment", "sync_preview_receipt", "ticket_temp_alias",
                "tracker_sync_outbox", "tracker_sync_baseline", "tracker_sync_inbound_apply",
                "tracker_sync_exchange", "tracker_sync_inbox", "tracker_sync_upload", "tracker_sync_conflict",
            ] {
                #expect(try db.tableExists(table), "missing table \(table)")
            }
            for key in ["next_ticket_number", "next_temp_ticket_number"] {
                #expect(try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]) == "1")
            }
            #expect(try ArcDatabase.arcTicketNumberHighWater(db) == 0)
            let indexes = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
            #expect(indexes.isSuperset(of: ["ticket_project_status_sort", "ticket_parent"]))
            #expect(
                try ArcDatabase.makeMigrator().appliedMigrations(db) == [
                    "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15",
                    "v16", "v17", "v18", "v19",
                ])
        }
    }

    @Test(arguments: ["v5", "v6"])
    func ticketReferenceMigrationPreservesKeysLinksAndDeletedNumber(_ version: String) async throws {
        let path = temporaryDatabasePath()
        let legacy = try makeLegacyDatabase(path: path, version: version)
        try await legacy.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at)
                    VALUES ('deleted', 'ARC', 91, 'p', 'Deleted', 'todo', 0, 3, 1, 1);
                    UPDATE meta SET value = '92' WHERE key = 'next_ticket_number';
                    DELETE FROM ticket WHERE id = 'deleted';
                    """)
            if version == "v6" {
                try db.execute(
                    sql: """
                        UPDATE ticket SET reference_code = 'D3JAK7QM' WHERE id = 'local';
                        INSERT INTO ticket_reference_claim VALUES ('ARC-D3JAK7QM', 'local');
                        """)
            }
        }
        try legacy.close()

        let store = try ArcStore(path: path)
        let local = try await store.resolveTicket("ARC-42")
        #expect(local.id == "local")
        #expect(local.description == "See [FIC-700](arc://ticket/FIC-700)")
        #expect(try await store.resolveTicket("FIC-700").id == "imported")
        try await store.pool.read { db throws in
            #expect(
                try String.fetchOne(db, sql: "SELECT url FROM attachment WHERE id = 'link' AND ticket_id = 'local'")
                    == "https://example.com")
            #expect(try String.fetchAll(db, sql: "SELECT ticket_id FROM sync_preview_receipt") == ["local"])
            #expect(try !db.tableExists("ticket_reference_claim"))
            #expect(try !db.columns(in: "ticket").contains { $0.name == "reference_code" })
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ticket_temp_alias") == 0)
            #expect(try ArcDatabase.arcTicketNumberHighWater(db) == 91)
        }
        // Migrated projects get a suggested prefix; pointing it at ARC keeps the old counter going.
        try await store.setTicketPrefix(projectId: "p", prefix: "ARC")
        #expect(try await store.createTicket(NewTicket(title: "Next", projectId: "p")).identifier == "ARC-92")
    }

    @Test func ticketReferenceMigrationIncludesArcNumbersBeyondLegacyCounter() async throws {
        let path = temporaryDatabasePath()
        let legacy = try makeLegacyDatabase(path: path, version: "v5")
        try legacy.close()
        let store = try ArcStore(path: path)

        #expect(try await store.pool.read { try ArcDatabase.arcTicketNumberHighWater($0) } == 42)
        try await store.setTicketPrefix(projectId: "p", prefix: "ARC")
        #expect(try await store.createTicket(NewTicket(title: "Next", projectId: "p")).identifier == "ARC-43")
    }

    @Test func arcTicketNumberHighWaterSurvivesRawWritesAndDeletion() async throws {
        let path = temporaryDatabasePath()
        let store = try ArcStore(path: path)
        let project = try await store.createProject(name: "Fixture", ticketPrefix: "ARC")
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at)
                    VALUES ('raw', 'ARC', 100, ?, 'Raw ARC', 'todo', 0, 1, 1, 1),
                           ('other', 'FIC', 900, ?, 'Raw FIC', 'todo', 0, 2, 1, 1);
                    """, arguments: [project.id, project.id])
            #expect(try ArcDatabase.arcTicketNumberHighWater(db) == 100)
            try db.execute(
                sql: """
                    UPDATE ticket SET number = 150 WHERE id = 'raw';
                    UPDATE ticket SET prefix = 'TEMP', number = 999 WHERE id = 'other';
                    DELETE FROM ticket WHERE id = 'raw';
                    """)
        }
        try store.pool.close()

        let reopened = try ArcStore(path: path)
        #expect(try await reopened.pool.read { try ArcDatabase.arcTicketNumberHighWater($0) } == 150)
        #expect(try await reopened.task("Next", in: project).identifier == "ARC-151")
    }

    @Test func tempAliasSchemaRetainsMappingAfterTicketDeletion() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "Fixture", ticketPrefix: "ARC")
        let ticket = try await store.task("Local", in: project)
        try await store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO ticket_temp_alias (number, ticket_id) VALUES (1, ?)", arguments: [ticket.id])
        }
        try await store.deleteTicket(id: ticket.id)
        try await store.pool.read { db throws in
            #expect(
                try String.fetchOne(db, sql: "SELECT ticket_id FROM ticket_temp_alias WHERE number = 1") == ticket.id)
        }
        await #expect(throws: DatabaseError.self) {
            try await store.pool.write { db in
                try db.execute(sql: "INSERT INTO ticket_temp_alias (number, ticket_id) VALUES (1, 'another-ticket')")
            }
        }
    }

    @Test func arcTicketNumberExhaustionDoesNotTrapOrReuseLastNumber() async throws {
        let path = temporaryDatabasePath()
        let legacy = try makeLegacyDatabase(path: path, version: "v6")
        try await legacy.write { db in
            try db.execute(sql: "UPDATE ticket SET number = ? WHERE id = 'local'", arguments: [Int64.max - 1])
        }
        try legacy.close()
        let store = try ArcStore(path: path)

        try await store.setTicketPrefix(projectId: "p", prefix: "ARC")
        let last = try await store.createTicket(NewTicket(title: "Last", projectId: "p"))
        #expect(last.number == Int.max)
        try await store.deleteTicket(id: last.id)
        try store.pool.close()

        let reopened = try ArcStore(path: path)
        #expect(try await reopened.pool.read { try ArcDatabase.arcTicketNumberHighWater($0) } == Int.max)
        await #expect(throws: ArcError.conflict("No ARC ticket numbers remain.")) {
            try await reopened.createTicket(NewTicket(title: "Exhausted", projectId: "p"))
        }
    }

    @Test func reopeningKeepsDataAndDoesNotRemigrate() async throws {
        let path = temporaryDatabasePath()
        let first = try ArcStore(path: path)
        _ = try await first.createProject(name: "Website", ticketPrefix: "ARC")
        let second = try ArcStore(path: path)
        #expect(try await second.projects().map(\.name) == ["Website"])
    }

    @Test func refusesDatabaseFromNewerVersion() async throws {
        let path = temporaryDatabasePath()
        let store = try ArcStore(path: path)
        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999-from-the-future')")
        }
        do {
            _ = try ArcStore(path: path)
            Issue.record("expected schema_too_new")
        } catch let error as ArcError {
            #expect(error.code == .schemaTooNew)
            #expect(error.message.contains("newer version of Arc"))
        }
    }

    private func makeLegacyDatabase(path: String, version: String) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let legacy = try DatabaseQueue(path: path, configuration: ArcDatabase.configuration())
        try ArcDatabase.makeMigrator().migrate(legacy, upTo: version)
        try legacy.write { db in
            try db.execute(
                sql: """
                    INSERT INTO project (id, name, name_key, color, created_at, updated_at)
                    VALUES ('p', 'Fixture', 'fixture', '#112233', 1, 1);
                    INSERT INTO ticket (id, prefix, number, project_id, title, description, status, priority, sort_key, created_at, updated_at)
                    VALUES ('local', 'ARC', 42, 'p', 'Local', 'See [FIC-700](arc://ticket/FIC-700)', 'todo', 0, 1, 1, 1),
                           ('imported', 'FIC', 700, 'p', 'Imported', '', 'todo', 0, 2, 1, 1);
                    INSERT INTO attachment (id, ticket_id, kind, title, url, created_at)
                    VALUES ('link', 'local', 'link', 'Existing link', 'https://example.com', 1);
                    INSERT INTO sync_preview_receipt (ticket_id) VALUES ('local');
                    """)
        }
        return legacy
    }
}
