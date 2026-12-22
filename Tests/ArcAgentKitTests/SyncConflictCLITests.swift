import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct SyncConflictCLITests {
    @Test func listAndDetailRecoverDisplacedFieldsAndDeletedDraftWithoutWriting() async throws {
        let path = temporaryDatabasePath()
        defer { removeDatabaseDirectory(path) }
        let store = try ArcStore(path: path)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [UUID().uuidString])
        }
        let project = try await store.createProject(name: "Tracker", ticketPrefix: "ARC")
        let first = try await store.createTicket(NewTicket(title: "Still here", projectId: project.id))
        let second = try await store.createTicket(NewTicket(title: "Going away", projectId: project.id))
        let edited = try await store.promoteTicket(id: first.id, toArcNumber: 1)
        let deleted = try await store.promoteTicket(id: second.id, toArcNumber: 2)
        let editedKey = TrackerSyncStorage.Key(kind: .ticket, id: edited.id)
        let deletedKey = TrackerSyncStorage.Key(kind: .ticket, id: deleted.id)
        try await store.write { db in
            for pending in try TrackerSyncStorage.pendingChanges(db) {
                try TrackerSyncStorage.saveBaseline(
                    db, .init(revision: "base", fields: pending.fields), for: pending.key)
                try TrackerSyncStorage.clear(db, matching: pending)
            }
        }

        let localDescription = "## Local draft\nA \"quoted\" line and a link: https://example.com/"
        _ = try await store.updateTicket(id: edited.id, TicketPatch(description: localDescription, priority: .high))
        _ = try await store.updateTicket(
            id: deleted.id, TicketPatch(title: "Displaced title", description: "Draft after deletion"))
        try await store.write { db in
            let baseline = try #require(try TrackerSyncStorage.baseline(db, for: editedKey)?.fields)
            let accepted = try #require(
                try String.fetchOne(
                    db, sql: "SELECT json_set(?, '$.description', 'Cloud winner')", arguments: [baseline]))
            try TrackerSyncExchangeStorage.saveIncoming(
                db,
                .init(
                    key: editedKey, revision: "edit", body: .init(operationID: UUID(), fields: accepted)
                ))
            try TrackerSyncExchangeStorage.saveIncoming(
                db,
                .init(
                    key: deletedKey, revision: "delete", body: .init(operationID: UUID(), fields: nil)
                ))
            try TrackerSyncMaterialization.apply(db)
        }
        // Check on the same SQLite connection before and after the CLI subprocesses so any
        // intervening committed write (tracker rows, outbox, baselines, or conflicts) is detected.
        let version = try await store.pool.writeWithoutTransaction {
            try #require(try Int.fetchOne($0, sql: "PRAGMA data_version"))
        }

        let list = try runArc(["sync", "conflicts", "--json"], db: path)
        #expect(list.status == 0)
        let rows = try list.jsonArray()
        #expect(rows.map { $0["entityId"] as? String } == [edited.id, deleted.id])
        #expect(rows.map { $0["entityKind"] as? String } == ["ticket", "ticket"])
        #expect(rows.map { $0["reason"] as? String } == ["concurrent_edit", "remote_delete"])
        #expect(rows.allSatisfy { $0["localFields"] == nil })
        let editedID = String(try #require(rows.first?["id"] as? Int))
        let deletedID = String(try #require(rows.last?["id"] as? Int))
        let human = try runArc(["sync", "conflicts"], db: path)
        #expect(human.status == 0)
        #expect(human.stdout.contains("\(editedID)  ticket ARC-1  concurrent_edit (description)"))
        #expect(human.stdout.contains("\(deletedID)  ticket ARC-2  remote_delete"))

        let editedDetail = try runArc(["sync", "conflicts", "show", editedID, "--json"], db: path)
        #expect(editedDetail.status == 0)
        let conflict = try editedDetail.json()
        #expect(conflict["entityReference"] as? String == edited.identifier)
        #expect(conflict["remoteRevision"] as? String == "edit")
        #expect(conflict["fieldGroup"] as? String == "description")
        let fields = try #require(conflict["localFields"] as? [String: String])
        #expect(fields == ["description": localDescription])

        let deletedDetail = try runArc(["sync", "conflicts", "show", deletedID, "--json"], db: path)
        #expect(deletedDetail.status == 0)
        let draft = try deletedDetail.json()
        let draftFields = try #require(draft["localFields"] as? [String: Any])
        #expect(draft["entityReference"] as? String == deleted.identifier)
        #expect(draftFields["title"] as? String == "Displaced title")
        #expect(draftFields["description"] as? String == "Draft after deletion")
        #expect(draftFields["parentId"] is NSNull)
        #expect((draftFields["reference"] as? [String: Any])?["number"] as? Int == deleted.number)
        let humanDraft = try runArc(["sync", "conflicts", "show", deletedID], db: path)
        #expect(humanDraft.status == 0)
        #expect(humanDraft.stdout.contains("Displaced local fields:"))
        #expect(humanDraft.stdout.contains("Draft after deletion"))

        #expect(
            try await store.pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA data_version") } == version
        )
        let acceptedTicket = try await store.ticket(id: edited.id)
        #expect(acceptedTicket.description == "Cloud winner")
        #expect(acceptedTicket.priority == .high)
        await #expect(throws: ArcError.notFound("Ticket not found.")) { try await store.ticket(id: deleted.id) }

        let reapplied = try runArc(
            ["update", edited.identifier, "--description", "-", "--json"], db: path, stdin: fields["description"])
        #expect(reapplied.status == 0)
        #expect(try reapplied.json()["description"] as? String == localDescription)
        #expect(
            try await store.pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA data_version") } != version
        )
    }

    @Test func showRecoversAnOfflineReplyDisplacedByATicketCascade() async throws {
        let path = temporaryDatabasePath()
        defer { removeDatabaseDirectory(path) }
        let store = try ArcStore(path: path)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [UUID().uuidString])
        }
        let project = try await store.createProject(name: "Fixture", ticketPrefix: "ARC")
        let ticket = try await store.createTicket(NewTicket(title: "Fixture", projectId: project.id))
        let parent = try await store.addComment(ticketId: ticket.id, body: "Parent", author: .agent)
        let reply = try await store.addComment(ticketId: ticket.id, body: "Reply", author: .user, parentId: parent.id)
        try await store.write { db in
            for change in try TrackerSyncStorage.pendingChanges(db) {
                try TrackerSyncStorage.clear(db, matching: change)
            }
        }
        _ = try await store.updateComment(id: reply.id, body: "Offline reply text")
        try await store.write { db in
            try TrackerSyncExchangeStorage.saveIncoming(
                db,
                .init(
                    key: .init(kind: .ticket, id: ticket.id), revision: "delete",
                    body: .init(operationID: UUID(), fields: nil)))
            try TrackerSyncMaterialization.apply(db)
        }
        try store.pool.close()
        let list = try runArc(["sync", "conflicts", "--json"], db: path)
        #expect(list.status == 0)
        let rows = try list.jsonArray()
        let match = try #require(rows.first { $0["entityId"] as? String == reply.id })
        #expect(match["entityKind"] as? String == "comment")
        let id = try #require(match["id"] as? Int)
        let result = try runArc(["sync", "conflicts", "show", String(id), "--json"], db: path)
        #expect(result.status == 0)
        let recovered = try result.json()
        let fields = try #require(recovered["localFields"] as? [String: Any])
        #expect(fields["body"] as? String == "Offline reply text")
        #expect(fields["parentId"] as? String == parent.id)
        #expect(fields["ticketId"] as? String == ticket.id)
    }

    @Test func emptyAndMissingConflictsUseCLIConventions() throws {
        let path = temporaryDatabasePath()
        defer { removeDatabaseDirectory(path) }
        _ = try ArcStore(path: path)

        let list = try runArc(["sync", "conflicts"], db: path)
        #expect(list.status == 0)
        #expect(list.stdout == "No sync conflicts.\n")
        #expect(try runArc(["sync", "conflicts", "--json"], db: path).jsonArray().isEmpty)

        let missing = try runArc(["sync", "conflicts", "show", "1", "--json"], db: path)
        #expect(missing.status == 1)
        #expect((try missing.json()["error"] as? [String: Any])?["code"] as? String == "not_found")
        let human = try runArc(["sync", "conflicts", "show", "1"], db: path)
        #expect(human.status == 1)
        #expect(human.stdout.isEmpty)
        #expect(human.stderr.contains("Sync conflict 1 not found."))
    }

    @Test func conflictReadsDoNotCreateOrMigrateADatabase() throws {
        let path = temporaryDatabasePath()
        defer { removeDatabaseDirectory(path) }
        for command in [["sync", "conflicts"], ["sync", "conflicts", "show", "1"]] {
            let result = try runArc(command + ["--json"], db: path)
            #expect(result.status == 1)
            #expect((try result.json()["error"] as? [String: Any])?["code"] as? String == "not_found")
        }
        let directory = (path as NSString).deletingLastPathComponent
        #expect(!FileManager.default.fileExists(atPath: directory))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let legacy = try DatabaseQueue(path: path)
        let migrator = ArcDatabase.makeMigrator()
        try migrator.migrate(legacy, upTo: "v9")
        let list = try runArc(["sync", "conflicts", "--json"], db: path)
        #expect(list.status == 0)
        #expect(try list.jsonArray().isEmpty)
        #expect(
            try legacy.read { try !migrator.hasCompletedMigrations($0) && !$0.tableExists("tracker_sync_conflict") })

        try legacy.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')") }
        let newer = try runArc(["sync", "conflicts", "--json"], db: path)
        #expect(newer.status == 1)
        #expect((try newer.json()["error"] as? [String: Any])?["code"] as? String == "schema_too_new")
    }

    private func removeDatabaseDirectory(_ path: String) {
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }
}
