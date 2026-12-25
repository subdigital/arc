import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct TrackerSyncStorageTests {
    private enum ApplyFailure: Error { case rejected }

    @Test func v11PreservesSyncRowsAndNeverReusesAReleasedGeneration() async throws {
        let path = temporaryDatabasePath()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = try DatabaseQueue(path: path, configuration: ArcDatabase.configuration())
        try ArcDatabase.makeMigrator().migrate(fixture, upTo: "v10")
        let key = TrackerSyncStorage.Key(kind: .project, id: UUID().uuidString)
        try await fixture.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?);
                    INSERT INTO tracker_sync_outbox (generation, entity_kind, entity_id) VALUES (11, 'project', ?), (42, 'project', 'released');
                    DELETE FROM tracker_sync_outbox WHERE generation = 42;
                    INSERT INTO tracker_sync_baseline VALUES ('project', ?, 'v10-revision', NULL);
                    INSERT INTO tracker_sync_upload VALUES (?, 'project', ?, 42, NULL, 0, NULL);
                    """, arguments: [UUID().uuidString, key.id, key.id, UUID().uuidString, key.id])
        }
        try fixture.close()
        let migrated = try ArcStore(path: path)
        _ = try await migrated.createProject(name: "New write", ticketPrefix: "ARC")
        let (pending, baseline, uploading) = try await migrated.read { db in
            try (
                TrackerSyncStorage.pendingChanges(db).map(\.generation),
                TrackerSyncStorage.baseline(db, for: key)?.revision,
                Int.fetchOne(db, sql: "SELECT generation FROM tracker_sync_upload")
            )
        }
        #expect(pending == [11, 44])
        #expect(baseline == "v10-revision")
        #expect(uploading == 42)
    }

    @Test(arguments: [false, true])
    func v13KeepsLocalImportRecordsAndDomainSyncState(_ hasPreliminaryV12: Bool) async throws {
        let path = temporaryDatabasePath()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = try DatabaseQueue(path: path, configuration: ArcDatabase.configuration())
        try ArcDatabase.makeMigrator().migrate(fixture, upTo: hasPreliminaryV12 ? "v12" : "v11")
        let trackerID = UUID().uuidString
        let from = UUID().uuidString
        let to = UUID().uuidString
        let edge = "\(from):\(to):blocks"
        try await fixture.write { db in
            if hasPreliminaryV12 {
                try db.execute(
                    sql: """
                        ALTER TABLE import_record ADD COLUMN sync_target_id TEXT;
                        CREATE TRIGGER tracker_sync_import_record_insert AFTER INSERT ON import_record BEGIN SELECT 1; END;
                        CREATE TRIGGER tracker_sync_import_record_update AFTER UPDATE ON import_record BEGIN SELECT 1; END;
                        CREATE TRIGGER tracker_sync_import_record_delete AFTER DELETE ON import_record BEGIN SELECT 1; END;
                        """)
                // Model rows admitted by the preliminary v12 kind constraints (the v11 constraints reject them).
                try db.execute(
                    sql: """
                        PRAGMA ignore_check_constraints = ON;
                        INSERT INTO tracker_sync_outbox (generation, entity_kind, entity_id, fields) VALUES (43, 'import_record', 'linear:fixture', '{}');
                        INSERT INTO tracker_sync_baseline VALUES ('import_record', 'linear:fixture', 'obsolete', '{}');
                        PRAGMA ignore_check_constraints = OFF;
                        INSERT INTO tracker_sync_inbox (entity_kind, entity_id, revision, operation_id, fields)
                            VALUES ('import_record', 'linear:fixture', 'obsolete', 'old-upload', '{}');
                        INSERT INTO tracker_sync_upload VALUES ('old-upload', 'import_record', 'linear:fixture', 60, NULL, 0, NULL);
                        INSERT INTO tracker_sync_lookup_ahead VALUES ('import_record', 'linear:fixture');
                        INSERT INTO tracker_sync_applied_revision VALUES ('import_record', 'linear:fixture', 'older');
                        INSERT INTO tracker_sync_conflict VALUES (1, 'import_record', 'linear:fixture', 'linear:fixture', 'obsolete', NULL, 'concurrent_edit', '{}');
                        """)
            }
            try db.execute(
                sql: """
                    INSERT INTO import_record (external_id, kind, local_id, source_hash, imported_at) VALUES ('linear:fixture', 'ticket', ?, 'local', 2);
                    INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?);
                    INSERT INTO tracker_sync_outbox (generation, entity_kind, entity_id, fields, replaces_tombstone)
                        VALUES (42, 'relation', ?, '{}', 'observed-delete');
                    UPDATE sqlite_sequence SET seq = 60 WHERE name = 'tracker_sync_outbox';
                    INSERT INTO tracker_sync_baseline VALUES ('relation', ?, 'observed-delete', NULL);
                    INSERT INTO tracker_sync_exchange VALUES (1, ?, 'container', 'Development', 'account', x'1234', 1);
                    """, arguments: [from, trackerID, edge, edge, trackerID])
        }
        try fixture.close()
        let migrated = try ArcStore(path: path)
        _ = try await migrated.createProject(name: "New write", ticketPrefix: "ARC")
        try await migrated.read { db in
            let pending = try TrackerSyncStorage.pendingChanges(db)
            #expect(pending.map(\.generation) == [42, 62])
            #expect(pending.first?.key == .init(kind: .relation, id: edge))
            #expect(
                try String.fetchOne(db, sql: "SELECT replaces_tombstone FROM tracker_sync_outbox WHERE generation = 42")
                    == "observed-delete")
            #expect(
                try TrackerSyncStorage.baseline(db, for: .init(kind: .relation, id: edge))?.revision
                    == "observed-delete")
            #expect(try Data.fetchOne(db, sql: "SELECT token FROM tracker_sync_exchange") == Data([0x12, 0x34]))
            #expect(
                try String.fetchOne(
                    db, sql: "SELECT source_hash FROM import_record WHERE external_id = 'linear:fixture'") == "local")
            #expect(try !db.columns(in: "import_record").contains(where: { $0.name == "sync_target_id" }))
            #expect(
                try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE name GLOB 'tracker_sync_import_record_*')")
                    == false)
            for table in ["baseline", "inbox", "upload", "lookup_ahead", "applied_revision", "conflict"] {
                #expect(
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM tracker_sync_\(table) WHERE entity_kind = 'import_record'") == 0)
            }
        }
    }

    @Test func failedLocalTransactionRollsBackCaptureAndCascades() async throws {
        let store = try makeStore(now: TestClock().callback)
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let ticket = try await store.task("Ticket", in: project)
        let before = try await pending(in: store)

        await #expect(throws: ApplyFailure.rejected) {
            try await store.pool.write { db throws in
                try db.execute(sql: "DELETE FROM project WHERE id = ?", arguments: [project.id])
                let changes = try TrackerSyncStorage.pendingChanges(db)
                #expect(changes.count == 2 && changes.allSatisfy { $0.fields == nil })
                throw ApplyFailure.rejected
            }
        }
        #expect(try await pending(in: store) == before)
        #expect(try await store.project(id: project.id) == project)
        #expect(try await store.ticket(id: ticket.id) == ticket)
    }

    @Test func capturesRawWritesFromAStoreOpenedBeforeEnrollment() async throws {
        let first = try makeStore()
        let second = try ArcStore(path: first.path)
        let project = try await first.createProject(name: "Existing project", ticketPrefix: "ARC")
        #expect(try await pending(in: first).isEmpty)
        try await first.setSyncTrackerIDForTesting()
        let ticket = try await second.task("First title", in: project)
        try await second.pool.write { db in
            try db.execute(
                sql: "UPDATE project SET description = 'Changed externally' WHERE id = ?", arguments: [project.id])
            try db.execute(sql: "UPDATE ticket SET title = 'Changed externally' WHERE id = ?", arguments: [ticket.id])
        }
        let changes = try await pending(in: first)
        #expect(changes.map(\.key) == [.init(kind: .project, id: project.id), .init(kind: .ticket, id: ticket.id)])
        #expect(changes.allSatisfy { $0.fields?.contains("Changed externally") == true })
        try first.pool.close()
        try second.pool.close()
        let reopened = try ArcStore(path: first.path)
        #expect(try await pending(in: reopened) == changes)
    }

    @Test func captureIsOffForOrdinaryAndPreviewStores() async throws {
        let ordinary = try makeStore()
        let preview = try makeStore()
        try await preview.bindTicketSyncPreview(to: "disposable-preview")
        for store in [ordinary, preview] {
            let project = try await store.createProject(name: "Not enrolled", ticketPrefix: "ARC")
            let ticket = try await store.task("Local only", in: project)
            _ = try await store.updateTicket(id: ticket.id, TicketPatch(title: "Changed"))
            try await store.deleteProject(id: project.id)
            #expect(try await pending(in: store).isEmpty)
        }
        // A preview binding takes precedence even if both markers are present.
        try await preview.setSyncTrackerIDForTesting()
        _ = try await preview.createProject(name: "Still a preview", ticketPrefix: "ARC")
        #expect(try await pending(in: preview).isEmpty)
    }

    @Test func capturesForeignKeySetNullAndCascadeDeletes() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let parent = try await store.task("Parent", in: project)
        let child = try await store.child("Child", of: parent)
        let member = try await store.task("Another ticket", in: project)
        let parentKey = TrackerSyncStorage.Key(kind: .ticket, id: parent.id)
        let childKey = TrackerSyncStorage.Key(kind: .ticket, id: child.id)
        let initial = try await pending(in: store)
        let initialChild = try #require(initial.first { $0.key == childKey })

        try await store.pool.write { db in
            try db.execute(sql: "DELETE FROM ticket WHERE id = ?", arguments: [parent.id])
        }
        let detached = try await pending(in: store)
        let detachedParent = try #require(detached.first { $0.key == parentKey })
        #expect(detachedParent.fields == nil)
        let detachedChild = try #require(detached.first { $0.key == childKey })
        #expect(detachedChild.generation > initialChild.generation)
        #expect(detachedChild.fields?.contains("\"parentId\":null") == true)

        try await store.deleteProject(id: project.id)
        let deleted = try await pending(in: store)
        #expect(
            Set(deleted.map(\.key)) == [
                parentKey, childKey, .init(kind: .ticket, id: member.id), .init(kind: .project, id: project.id),
            ])
        #expect(deleted.allSatisfy { $0.fields == nil })
    }

    @Test func capturesImplicitDeleteWhenRawReplaceDisplacesAnEntity() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let ticket = try await store.task("Original", in: project)
        try await store.promoteTicket(id: ticket.id, toArcNumber: 10)
        let replacementID = UUID().uuidString
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at)
                    SELECT ?, prefix, number, project_id, 'Replacement', status, priority, sort_key, created_at, updated_at
                    FROM ticket WHERE id = ?
                    """, arguments: [replacementID, ticket.id])
        }
        let changes = try await pending(in: store)
        let displaced = try #require(changes.first { $0.key.id == ticket.id })
        #expect(displaced.fields == nil)
        #expect(changes.first { $0.key.id == replacementID }?.fields?.contains("Replacement") == true)
    }

    @Test func staleAcknowledgementKeepsNewerGenerationAndClearDoesNotResetIt() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Original", ticketPrefix: "ARC")
        let original = try #require(try await pending(in: store).first)
        _ = try await store.updateProject(id: project.id, description: "Newer")
        let newer = try #require(try await pending(in: store).first)
        #expect(newer.key == original.key && newer.generation > original.generation)
        let accepted = TrackerSyncStorage.Baseline(revision: "remote-1", fields: original.fields)
        try await store.pool.write { db in
            try TrackerSyncStorage.saveBaseline(db, accepted, for: original.key)
            try TrackerSyncStorage.clear(db, matching: original)
        }
        #expect(try await pending(in: store) == [newer])
        try await store.pool.write { db in
            try TrackerSyncStorage.clear(db, matching: newer)
        }
        #expect(try await pending(in: store).isEmpty)
        try store.pool.close()

        let reopened = try ArcStore(path: store.path)
        try await reopened.deleteProject(id: project.id)
        let deletion = try #require(try await pending(in: reopened).first)
        #expect(deletion.key == original.key && deletion.generation > newer.generation && deletion.fields == nil)
        #expect(try await reopened.read { try TrackerSyncStorage.baseline($0, for: original.key) } == accepted)
    }

    @Test func inboundWritesAndCascadesDoNotEchoOrSuppressLaterLocalWrites() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let localWriter = try ArcStore(path: store.path)
        try await localWriter.pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA busy_timeout = 0")
        }
        let remoteProject = TrackerSyncStorage.Key(kind: .project, id: UUID().uuidString)
        let remoteTicket = TrackerSyncStorage.Key(kind: .ticket, id: UUID().uuidString)
        let remoteFields = TrackerSyncStorage.Baseline(revision: "remote-1", fields: #"{"title":"From Cloud"}"#)
        try await store.applyInboundTrackerSync { db in
            try db.execute(
                sql: """
                    INSERT INTO project (id, name, name_key, color, created_at, updated_at) VALUES (?, 'Remote', 'remote', '#112233', 1, 1);
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at)
                    VALUES (?, 'ARC', 30, ?, 'From Cloud', 'todo', 0, 0, 1, 1);
                    """, arguments: [remoteProject.id, remoteTicket.id, remoteProject.id])
            try TrackerSyncStorage.saveBaseline(db, remoteFields, for: remoteTicket)
            let committedGuardCount = try localWriter.pool.read { reader in
                try Int.fetchOne(reader, sql: "SELECT COUNT(*) FROM tracker_sync_inbound_apply")
            }
            #expect(committedGuardCount == 0)
            // The other writer cannot enter while the inbound transaction holds the guard.
            do {
                try localWriter.pool.write { writer in
                    try writer.execute(sql: "UPDATE project SET description = 'Local write during apply'")
                }
                Issue.record("Expected SQLite to block the other writer during inbound apply")
            } catch let error as DatabaseError {
                #expect(error.resultCode.primaryResultCode == .SQLITE_BUSY)
            }
        }
        #expect(try await pending(in: localWriter).isEmpty)
        #expect(try await localWriter.ticket(id: remoteTicket.id).identifier == "ARC-30")
        #expect(try await localWriter.read { try TrackerSyncStorage.baseline($0, for: remoteTicket) } == remoteFields)
        let deleted = TrackerSyncStorage.Baseline(revision: "remote-2", fields: nil)
        try await store.applyInboundTrackerSync { db in
            try db.execute(sql: "DELETE FROM project WHERE id = ?", arguments: [remoteProject.id])
            try TrackerSyncStorage.saveBaseline(db, deleted, for: remoteProject)
            try TrackerSyncStorage.saveBaseline(db, deleted, for: remoteTicket)
        }
        #expect(try await pending(in: localWriter).isEmpty)
        #expect(try await localWriter.read { try Ticket.fetchOne($0, key: remoteTicket.id) } == nil)
        #expect(try await localWriter.read { try TrackerSyncStorage.baseline($0, for: remoteTicket) } == deleted)
        let local = try await localWriter.createProject(name: "Local edit", ticketPrefix: "ARC")
        #expect(try await pending(in: store).map(\.key) == [.init(kind: .project, id: local.id)])
    }

    @Test func failedInboundApplyRollsBackBaselineAndLeavesPendingLocalSnapshotIntact() async throws {
        let store = try makeStore(now: TestClock().callback)
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let original = try #require(try await pending(in: store).first)
        await #expect(throws: ArcError.self) {
            try await store.applyInboundTrackerSync { db throws in
                try db.execute(
                    sql: "UPDATE project SET description = 'Not committed' WHERE id = ?", arguments: [project.id])
                let baseline = TrackerSyncStorage.Baseline(
                    revision: "remote-1", fields: #"{"description":"Not committed"}"#)
                try TrackerSyncStorage.saveBaseline(db, baseline, for: original.key)
                throw ApplyFailure.rejected
            }
        }
        #expect(try await store.project(id: project.id) == project)
        #expect(try await store.read { try TrackerSyncStorage.baseline($0, for: original.key) } == nil)
        #expect(try await pending(in: store) == [original])
        _ = try await store.updateProject(id: project.id, description: "Local change after rollback")
        let after = try #require(try await pending(in: store).first)
        #expect(after.generation > original.generation)
        #expect(after.fields?.contains("Local change after rollback") == true)
    }

    private func pending(in store: ArcStore) async throws -> [TrackerSyncStorage.PendingChange] {
        try await store.read { try TrackerSyncStorage.pendingChanges($0) }
    }
}
