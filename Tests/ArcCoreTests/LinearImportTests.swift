import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct LinearImportTests {
    /// A small export: two projects (one completed, one with a milestone), a parent/child pair, labels,
    /// relations, a threaded comment, a link attachment, and an issue without a project.
    private func makeExport(moveMilestone: Bool = false, tweak: (inout [[String: Any]]) -> Void = { _ in }) throws
        -> URL
    {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "linear-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var projects: [[String: Any]] = [
            [
                "id": "P-FIC-1", "name": "Alpha", "summary": "First", "icon": "Boombox", "color": "#112233",
                "status": ["type": "started"], "createdAt": "2024-01-01T00:00:00.000Z",
                "updatedAt": "2024-02-01T00:00:00.000Z",
                "milestones": [
                    ["id": "m1", "name": "Beta", "description": "", "sortOrder": 1.0, "targetDate": "2024-06-01"]
                ],
            ],
            [
                "id": "P-FIC-2", "name": "Old", "summary": "", "status": ["type": "completed"],
                "completedAt": "2024-03-01T00:00:00.000Z", "createdAt": "2023-01-01T00:00:00.000Z",
                "updatedAt": "2024-03-01T00:00:00.000Z",
                "milestones": [],
            ],
        ]
        func issue(
            _ n: Int, title: String, status: String, type: String, project: String?, parent: String? = nil,
            labels: [String] = [], relations: [String: Any] = [:], comments: [[String: Any]] = [],
            completed: String? = nil, milestone: [String: Any]? = nil
        ) -> [String: Any] {
            var value: [String: Any] = [
                "id": "FIC-\(n)", "uuid": "uuid-\(n)", "title": title, "description": "Body of \(n) mentions FIC-1",
                "priority": ["value": 2, "name": "High"], "url": "https://linear.app/x/issue/FIC-\(n)",
                "createdAt": "2024-01-0\(n)T10:00:00.000Z", "updatedAt": "2024-01-1\(n)T10:00:00.000Z",
                "status": status, "statusType": type, "labels": labels,
                "attachments": [["id": "a\(n)", "title": "PR \(n)", "url": "https://github.com/x/pull/\(n)"]],
                "relations": relations, "comments": comments,
            ]
            if let project { value["project"] = project }
            if let parent { value["parentId"] = parent }
            if let completed { value["completedAt"] = completed }
            if let milestone { value["projectMilestone"] = milestone }
            return value
        }
        var issues: [[String: Any]] = [
            issue(
                1, title: "Parent", status: "In Progress", type: "started", project: "Alpha",
                labels: ["Bug", "mobile"],
                relations: ["blocks": [["id": "FIC-2"]]], milestone: ["id": "m1", "name": "Beta"]),
            issue(
                2, title: "Child", status: "Done", type: "completed", project: "Alpha", parent: "FIC-1",
                labels: ["bug"],
                relations: ["blockedBy": [["id": "FIC-1"]], "relatedTo": [["id": "FIC-3"]]],
                comments: [
                    [
                        "id": "c1", "body": "First", "createdAt": "2024-01-05T10:00:00.000Z",
                        "updatedAt": "2024-01-05T10:00:00.000Z", "parentId": NSNull(),
                        "author": ["name": "ben@example.com"],
                    ],
                    [
                        "id": "c2", "body": "Reply", "createdAt": "2024-01-06T10:00:00.000Z",
                        "updatedAt": "2024-01-06T10:00:00.000Z", "parentId": "c1", "author": ["name": "sam"],
                    ],
                ], completed: "2024-01-20T10:00:00.000Z"),
            issue(
                3, title: "Orphan", status: "Duplicate", type: "canceled", project: "Old",
                relations: ["relatedTo": [["id": "FIC-2"]], "duplicateOf": ["id": "FIC-1"]]),
            issue(4, title: "No project", status: "Backlog", type: "backlog", project: nil),
        ]
        if moveMilestone {
            projects[1]["milestones"] = projects[0]["milestones"]
            projects[0]["milestones"] = [] as [[String: Any]]
            for index in [0, 1] {
                issues[index]["project"] = "Old"
                issues[index]["projectMilestone"] = ["id": "m1", "name": "Beta"]
            }
        } else {
            issues[1]["projectMilestone"] = issues[0]["projectMilestone"]
        }
        tweak(&issues)
        try JSONSerialization.data(withJSONObject: projects).write(
            to: directory.appendingPathComponent("projects.json"))
        try JSONSerialization.data(withJSONObject: issues).write(
            to: directory.appendingPathComponent("issues-0001-0010.json"))
        try JSONSerialization.data(withJSONObject: [["id": "t", "key": "FIC", "name": "Fickle bits"]]).write(
            to: directory.appendingPathComponent("teams.json"))
        return directory
    }

    private func options(_ directory: URL, dryRun: Bool = false, force: Bool = false) -> LinearImportOptions {
        LinearImportOptions(directory: directory, dryRun: dryRun, force: force, downloadFiles: false)
    }

    @Test func importsTheWholeModel() async throws {
        let store = try makeStore()
        let report = try await LinearImporter.run(store: store, options: options(try makeExport()))
        #expect(report.succeeded, "\(report.errors)")
        #expect(report.tickets.created == 4 && report.projects.created == 3 && report.milestones.created == 1)
        #expect(report.verifiedTickets == 4)

        let parent = try await store.resolveTicket("FIC-1")
        let child = try await store.resolveTicket("fic-2")
        #expect(child.parentId == parent.id)
        #expect(child.status == .done && child.completedAt != nil)
        #expect(child.createdAt == ISO8601DateFormatter().date(from: "2024-01-02T10:00:00Z"))
        #expect(try await store.resolveTicket("FIC-3").status == .canceled)

        let detail = try await store.ticketDetail(id: parent.id)
        #expect(detail.labels.map(\.name) == ["Bug", "mobile"])
        #expect(detail.milestone?.name == "Beta")
        #expect(detail.relations.blocks.map(\.identifier) == ["FIC-2"])
        #expect(detail.relations.duplicatedBy.map(\.identifier) == ["FIC-3"])
        #expect(detail.attachments.map(\.title).contains("PR 1"))
        #expect(detail.attachments.contains { $0.title == "Open FIC-1 in Linear" })

        let childDetail = try await store.ticketDetail(id: child.id)
        #expect(childDetail.relations.blockedBy.map(\.identifier) == ["FIC-1"])
        #expect(childDetail.relations.related.map(\.identifier) == ["FIC-3"])
        #expect(childDetail.comments.count == 2)
        #expect(childDetail.comments[1].parentId == childDetail.comments[0].id)
        #expect(childDetail.comments[1].authorName == "sam")

        // Projects stay active (even completed ones); the ticket without a project goes to the team's project.
        let projects = try await store.projects(includeArchived: true)
        #expect(Set(projects.map(\.name)) == ["Alpha", "Old", "Fickle bits"])
        #expect(projects.allSatisfy { !$0.isArchived })
        #expect(projects.first { $0.name == "Alpha" }?.icon == "hifispeaker")
        #expect(try await store.resolveTicket("FIC-4").projectId == projects.first { $0.name == "Fickle bits" }?.id)

        // New ARC tickets still count from 1 and do not collide.
        let alpha = try await store.resolveProject("Alpha")
        try await store.setTicketPrefix(projectId: alpha.id, prefix: "ARC")
        #expect(try await store.task("Native", in: alpha).identifier == "ARC-1")
    }

    @Test func capturePreservesImportedTempKeysButOmitsDeviceLocalAliases() async throws {
        let trackerID = UUID()
        let source = try makeStore()
        let otherDevice = try makeStore()
        try await otherDevice.setSyncTrackerIDForTesting(trackerID)
        let directory = try makeExport { issues in
            issues = [issues[0]]
            issues[0]["id"] = "TEMP-1"
        }
        let report = try await LinearImporter.run(store: source, options: options(directory))
        #expect(report.succeeded, "\(report.errors)")
        let imported = try await source.resolveTicket("TEMP-1")
        try await enqueueSeedSnapshot(source, trackerID: trackerID)
        let project = try await otherDevice.createProject(name: "Local", ticketPrefix: "ARC")
        let local = try await otherDevice.task("Local ticket", in: project)
        #expect(imported.identifier == local.identifier)

        let importChanges = try await source.read { try TrackerSyncStorage.pendingChanges($0) }
        #expect(importChanges.contains { $0.key == .init(kind: .project, id: imported.projectId) })
        let importedFields = try #require(
            importChanges.first { $0.key == .init(kind: .ticket, id: imported.id) }?.fields)
        let localFields = try #require(
            try await otherDevice.read { db in
                try TrackerSyncStorage.pendingChanges(db).first { $0.key == .init(kind: .ticket, id: local.id) }?.fields
            })
        #expect(importedFields.contains(#""reference":{"prefix":"TEMP","number":1}"#))
        #expect(importedFields.contains(#""externalId":"linear:issue:uuid-1""#))
        #expect(localFields.contains(#""reference":null"#))
        #expect(!localFields.contains("TEMP") && !localFields.contains(#""number""#))

        try await otherDevice.promoteTicket(id: local.id, toArcNumber: 42)
        let promotedFields = try #require(
            try await otherDevice.read { db in
                try TrackerSyncStorage.pendingChanges(db).first { $0.key == .init(kind: .ticket, id: local.id) }?.fields
            })
        #expect(promotedFields.contains(#""reference":{"prefix":"ARC","number":42}"#))
        #expect(!promotedFields.contains("TEMP"))
        #expect(try await otherDevice.resolveTicket("TEMP-1").id == local.id)
    }

    @Test func runningAgainChangesNothing() async throws {
        let store = try makeStore()
        let directory = try makeExport()
        _ = try await LinearImporter.run(store: store, options: options(directory))
        let again = try await LinearImporter.run(store: store, options: options(directory))
        #expect(again.succeeded)
        #expect(again.tickets == ImportCounts(created: 0, updated: 0, unchanged: 4, editedLocally: 0, removed: 0))
        #expect(
            again.projects.created == 0 && again.comments.created == 0 && again.relations.created == 0
                && again.attachments.created == 0)
        #expect(again.labels.created == 0)
        #expect(
            try await store.tickets(matching: TicketQuery(includeClosed: true, includeArchivedProjects: true)).count
                == 4)
    }

    @Test func dryRunWritesNothing() async throws {
        let store = try makeStore()
        let report = try await LinearImporter.run(store: store, options: options(try makeExport(), dryRun: true))
        #expect(report.dryRun && report.tickets.created == 4 && report.verifiedTickets == 4)
        #expect(try await store.projects(includeArchived: true).isEmpty)
        #expect(try await store.ticketIdentifiers().isEmpty)
        #expect(try await store.labels().isEmpty)
    }

    @Test func changesInTheExportAreAppliedOnTheNextRun() async throws {
        let store = try makeStore()
        _ = try await LinearImporter.run(store: store, options: options(try makeExport()))
        let changed = try makeExport { issues in
            issues[0]["title"] = "Parent (renamed)"
            issues[0]["labels"] = ["Bug"]
            issues[1]["comments"] = [issues[1]["comments"] as! [[String: Any]]][0].dropLast().map { $0 }
            issues[0]["relations"] = [String: Any]()
            issues[1]["relations"] = [String: Any]()
            issues.append([
                "id": "FIC-5", "uuid": "uuid-5", "title": "New one", "description": "", "priority": 0,
                "project": "Alpha",
                "status": "Todo", "statusType": "unstarted", "labels": [], "attachments": [],
                "relations": [String: Any](), "comments": [],
                "createdAt": "2024-02-01T00:00:00.000Z", "updatedAt": "2024-02-01T00:00:00.000Z",
            ])
        }
        let report = try await LinearImporter.run(store: store, options: options(changed))
        #expect(report.succeeded, "\(report.errors)")
        #expect(report.tickets.created == 1 && report.tickets.updated == 2)
        let parent = try await store.resolveTicket("FIC-1")
        #expect(parent.title == "Parent (renamed)")
        let detail = try await store.ticketDetail(id: parent.id)
        #expect(detail.labels.map(\.name) == ["Bug"])
        #expect(detail.relations.blocks.isEmpty)
        let child = try await store.resolveTicket("FIC-2")
        #expect(try await store.comments(ticketId: child.id).count == 1)
        #expect(report.relations.removed >= 1)
    }

    @Test func ticketsEditedInArcAreLeftAloneUnlessForced() async throws {
        let clock = TestClock()
        let store = try makeStore(now: clock.callback)
        let directory = try makeExport()
        _ = try await LinearImporter.run(store: store, options: options(directory))
        let ticket = try await store.resolveTicket("FIC-1")
        clock.advance()
        try await store.updateTicket(id: ticket.id, TicketPatch(title: "My own title"))
        // Add something of mine too: a comment and a relation the export knows nothing about.
        try await store.addComment(ticketId: ticket.id, body: "mine", author: .user)

        let changed = try makeExport { $0[0]["description"] = "New description from Linear" }
        let report = try await LinearImporter.run(store: store, options: options(changed))
        #expect(report.tickets.editedLocally == 1)
        #expect(report.warnings.contains { $0.contains("FIC-1 was edited in Arc") })
        #expect(try await store.ticket(id: ticket.id).title == "My own title")
        #expect(try await store.ticket(id: ticket.id).description != "New description from Linear")

        let forced = try await LinearImporter.run(store: store, options: options(changed, force: true))
        #expect(forced.succeeded)
        #expect(try await store.ticket(id: ticket.id).title == "Parent")
        #expect(try await store.comments(ticketId: ticket.id).map(\.body) == ["mine"], "comments made in Arc survive")
    }

    @Test func keysTakenByOtherTicketsAreReportedNotOverwritten() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "Mine", ticketPrefix: "ARC")
        let now = Date()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at)
                    VALUES ('x', 'FIC', 2, ?, 'Squatter', 'todo', 0, 0, ?, ?)
                    """, arguments: [project.id, now, now])
        }
        let report = try await LinearImporter.run(store: store, options: options(try makeExport()))
        #expect(!report.succeeded)
        #expect(report.errors.contains { $0.contains("FIC-2 already exists") })
        #expect(try await store.ticket(id: "x").title == "Squatter")
    }

    @Test func aProjectWithTheSameNameIsAdoptedNotDuplicated() async throws {
        let store = try makeStore()
        let existing = try await store.createProject(name: "alpha", ticketPrefix: "ARC")
        let mine = try await store.task("Mine", in: existing)
        let report = try await LinearImporter.run(store: store, options: options(try makeExport()))
        #expect(report.succeeded, "\(report.errors)")
        #expect(report.warnings.contains { $0.contains("already existed") })
        let names = try await store.projects(includeArchived: true).map(\.name)
        #expect(!names.contains { $0.contains("Linear") })
        #expect(try await store.resolveTicket("FIC-1").projectId == existing.id)
        #expect(try await store.ticket(id: mine.id).projectId == existing.id)
        let again = try await LinearImporter.run(store: store, options: options(try makeExport()))
        #expect(again.projects.unchanged == 3 && again.projects.created == 0)
    }

    @Test func embeddedUploadsBecomeMarkdownLinksAndImages() async throws {
        let store = try makeStore()
        let embed =
            #"<linear-embed node-type="file">{"uploadState":"finished","href":"https:\/\/uploads.linear.app\/w\/f\/3cb0","name":"Party [2026].st4p","size":2063}</linear-embed>"#
        let image =
            #"<linear-embed node-type="image">{"src":"https://uploads.linear.app/w/f/pic.png","alt":"x","title":"Screenshot.png"}</linear-embed>"#
        let directory = try makeExport { $0[0]["description"] = "Before\n\n\(embed)\n\nMiddle \(image) after" }
        let report = try await LinearImporter.run(store: store, options: options(directory))
        #expect(report.succeeded, "\(report.errors)")
        let description = try await store.resolveTicket("FIC-1").description
        #expect(
            description
                == "Before\n\n[Party \\[2026\\].st4p](https://uploads.linear.app/w/f/3cb0)\n\nMiddle ![Screenshot.png](https://uploads.linear.app/w/f/pic.png) after"
        )
        #expect(!description.contains("linear-embed"))
    }

    @Test func seedAfterImportPreservesTheGraphAndSyncsOrdinaryEditsAndDeletes() async throws {
        let source = try makeStore(now: TestClock().callback)
        let first = try await LinearImporter.run(store: source, options: options(try makeExport()))
        #expect(first.succeeded && first.verifiedTickets == 4)
        let (receiver, cloud) = try await seedAndJoin(source)

        let parent = try await source.resolveTicket("FIC-1")
        let child = try await source.resolveTicket("FIC-2")
        let parentDetail = try await receiver.ticketDetail(reference: "fic-1")
        let childDetail = try await receiver.ticketDetail(reference: "FIC-2")
        #expect(parentDetail.ticket == parent && childDetail.ticket == child)
        #expect(parentDetail.ticket.externalId == "linear:issue:uuid-1")
        #expect(parentDetail.children.map(\.id) == [child.id] && childDetail.parent?.id == parent.id)
        let sourceParent = try await source.ticketDetail(id: parent.id)
        let sourceChild = try await source.ticketDetail(id: child.id)
        #expect(parentDetail.project == sourceParent.project && parentDetail.project.externalId != nil)
        #expect(parentDetail.milestone == sourceParent.milestone && parentDetail.milestone?.externalId != nil)
        #expect(parentDetail.labels == sourceParent.labels && parentDetail.labels.map(\.name) == ["Bug", "mobile"])
        #expect(parentDetail.relations.blocks.map(\.identifier) == ["FIC-2"])
        #expect(parentDetail.relations.duplicatedBy.map(\.identifier) == ["FIC-3"])
        #expect(childDetail.relations.related.map(\.identifier) == ["FIC-3"])
        #expect(childDetail.comments == sourceChild.comments && childDetail.comments.count == 2)
        #expect(childDetail.comments.last?.parentId == childDetail.comments.first?.id)
        #expect(Set(childDetail.attachments) == Set(sourceChild.attachments))
        #expect(
            childDetail.attachments.count == 2
                && childDetail.attachments.allSatisfy { $0.kind == .link && $0.externalId != nil })
        #expect(try await receiver.ticketIdentifiers() == source.ticketIdentifiers())

        #expect(try await source.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM import_record") } ?? 0 > 0)
        #expect(try await receiver.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM import_record") } == 0)
        let seeded = await cloud.saved
        #expect(Set(seeded.map(\.key.kind)) == Set(TrackerSyncStorage.Kind.allCases))
        #expect(
            seeded.allSatisfy { record in
                ["sourceHash", "importedAt", "targetId", "attachments/linear"].allSatisfy {
                    record.body.fields?.contains($0) == false
                }
            })

        _ = try await receiver.updateTicket(id: parent.id, TicketPatch(title: "Peer edit"))
        try await sync(receiver, cloud)
        try await sync(source, cloud)
        #expect(try await source.resolveTicket("FIC-1").title == "Peer edit")

        _ = try await receiver.updateTicket(id: child.id, TicketPatch(title: "Stale edit"))
        try await source.deleteTicket(id: child.id)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let childKey = TrackerSyncStorage.Key(kind: .ticket, id: child.id)
        let tombstone = try #require(await cloud.storedRecord(for: childKey))
        #expect(tombstone.body.fields == nil)
        let stale = try #require(seeded.first { $0.key == childKey })
        await cloud.replayInFeed(stale)
        for store in [source, receiver] {
            try await sync(store, cloud)
            await #expect(throws: ArcError.self) { try await store.resolveTicket("FIC-2") }
            let detail = try await store.ticketDetail(id: parent.id)
            #expect(detail.children.isEmpty && detail.relations.blocks.isEmpty)
            #expect(try await store.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        }
        #expect(await cloud.storedRecord(for: childKey)?.revision == tombstone.revision)
        #expect(try TrackerSyncConflict.list(path: receiver.path).contains { $0.entityId == child.id })
    }

    @Test(arguments: [false, true])
    func syncAppliesImportedMilestoneAndAllAssignedTicketsAtomically(_ deliverMilestoneFirst: Bool) async throws {
        let source = try makeStore()
        _ = try await LinearImporter.run(store: source, options: options(try makeExport()))
        let (receiver, cloud) = try await seedAndJoin(source)
        let first = try await receiver.resolveTicket("FIC-1")
        let second = try await receiver.resolveTicket("FIC-2")
        let milestoneID = try #require(first.milestoneId)
        #expect(second.milestoneId == milestoneID)
        let destination = try await receiver.resolveProject("Old")

        // Reproduce the coordinated revisions without invoking a Linear import after enrollment.
        try await source.write { db in
            try db.execute(
                sql: """
                    UPDATE milestone SET project_id = ? WHERE id = ?;
                    UPDATE ticket SET project_id = ? WHERE id IN (?, ?);
                    """, arguments: [destination.id, milestoneID, destination.id, first.id, second.id])
        }
        try await sync(source, cloud)
        let keys = [
            TrackerSyncStorage.Key(kind: .milestone, id: milestoneID), .init(kind: .ticket, id: first.id),
            .init(kind: .ticket, id: second.id),
        ]
        let revisions = try #require(await cloud.storedRecord(for: keys[0])).revision
        let firstRevision = try #require(await cloud.storedRecord(for: keys[1])).revision
        let secondRevision = try #require(await cloud.storedRecord(for: keys[2])).revision
        let held = deliverMilestoneFirst ? [firstRevision, secondRevision] : [revisions, secondRevision]
        await cloud.omitFeedRevisions(Set(held))
        await cloud.setPageSize(1)
        try await sync(receiver, cloud)
        #expect(try await receiver.milestone(id: milestoneID).projectId == first.projectId)
        #expect(try await receiver.ticket(id: first.id).projectId == first.projectId)
        #expect(try await receiver.ticket(id: second.id).projectId == second.projectId)
        #expect(try await receiver.ticket(id: second.id).milestoneId == milestoneID)
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)
        await cloud.omitFeedRevisions([])
        await cloud.replayInFeed(try #require(await cloud.storedRecord(for: keys[deliverMilestoneFirst ? 1 : 0])))
        try await sync(reopened, cloud)
        #expect(try await reopened.milestone(id: milestoneID).projectId == first.projectId)
        #expect(try await reopened.ticket(id: first.id).projectId == first.projectId)
        #expect(try await reopened.ticket(id: second.id).projectId == second.projectId)
        _ = try await reopened.updateTicket(id: second.id, TicketPatch(title: "Peer edit"))
        await cloud.replayInFeed(try #require(await cloud.storedRecord(for: keys[2])))
        try await sync(reopened, cloud)
        #expect(try await reopened.milestone(id: milestoneID).projectId == destination.id)
        for id in [first.id, second.id] {
            let ticket = try await reopened.ticket(id: id)
            #expect(ticket.projectId == destination.id && ticket.milestoneId == milestoneID)
        }
        #expect(try await reopened.ticket(id: second.id).title == "Peer edit")
        #expect(try await reopened.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox") } == 0)
    }

    @Test func importMovesMilestoneOnlyWithAllAssignedTickets() async throws {
        let store = try makeStore()
        _ = try await LinearImporter.run(store: store, options: options(try makeExport()))
        let ticket = try await store.resolveTicket("FIC-1")
        let milestoneID = try #require(ticket.milestoneId)
        let incomplete = try makeExport(moveMilestone: true) { $0.remove(at: 1) }
        await #expect(throws: ArcError.self) {
            try await LinearImporter.run(store: store, options: options(incomplete))
        }
        #expect(try await store.milestone(id: milestoneID).projectId == ticket.projectId)
        #expect(try await store.ticket(id: ticket.id) == ticket)

        let complete = try makeExport(moveMilestone: true)
        let report = try await LinearImporter.run(store: store, options: options(complete))
        #expect(report.succeeded && report.milestones.updated == 1)
        let destination = try await store.resolveProject("Old")
        #expect(try await store.milestone(id: milestoneID).projectId == destination.id)
        for reference in ["FIC-1", "FIC-2"] {
            let moved = try await store.resolveTicket(reference)
            #expect(moved.projectId == destination.id && moved.milestoneId == milestoneID)
        }
    }

    private func seedAndJoin(_ source: ArcStore) async throws -> (ArcStore, FakeTrackerSyncTransport) {
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: "fixture", environment: "Development", account: "fixture")
        let cloud = FakeTrackerSyncTransport(scope: scope)
        try await enqueueSeedSnapshot(source, trackerID: scope.trackerID)
        try await TrackerSyncWorker(store: source, transport: cloud, allowInitialCounterCreation: true).syncOnce()
        let receiver = try makeStore()
        try await receiver.setSyncTrackerIDForTesting(scope.trackerID)
        try await sync(receiver, cloud)
        return (receiver, cloud)
    }

    private func enqueueSeedSnapshot(_ store: ArcStore, trackerID: UUID) async throws {
        // Task 4.1 owns seed enrollment. Use the real capture triggers to snapshot the preexisting rows in this fixture.
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [trackerID.uuidString])
            for kind in TrackerSyncStorage.Kind.allCases {
                let column = kind.identityColumns[0]
                try db.execute(sql: "UPDATE \(kind.rawValue) SET \(column) = \(column)")
            }
        }
    }

    private func sync(_ store: ArcStore, _ cloud: FakeTrackerSyncTransport) async throws {
        try await TrackerSyncWorker(store: store, transport: cloud).syncOnce()
    }

    @Test(arguments: [false, true])
    func enrolledStoreRejectsImportAndResetWithoutChangingDatabaseOrCache(_ dryRun: Bool) async throws {
        let source = try makeStore()
        let directory = try exportWithPrefetchedUpload()
        let imported = try await LinearImporter.run(store: source, options: .init(directory: directory))
        #expect(imported.succeeded && imported.filesAlreadyPresent == 1)
        let ticket = try await source.resolveTicket("FIC-1")
        let file = try await source.addFile(ticketId: ticket.id, data: Data([8]), filename: "note.txt")
        let localFile = try #require(source.fileURL(for: file))
        let importedFile = try #require(
            try await source.attachments(ticketId: ticket.id).first { $0.kind == .file && $0.externalId != nil })
        let cachedFile = try #require(source.fileURL(for: importedFile))
        let (joining, cloud) = try await seedAndJoin(source)
        // Also test a join before the worker has run or recorded any exchange state.
        let pendingJoin = try makeStore()
        try await pendingJoin.setSyncTrackerIDForTesting(cloud.scope.trackerID)
        let missingExport = directory.appendingPathComponent("nonexistent")
        let rejection = ArcError.invalidArgument("Linear import and reset are only available before sync enrollment.")
        for store in [source, joining, pendingJoin] {
            let before = try await databaseSnapshot(store)
            await #expect(throws: rejection) {
                try await LinearImporter.run(
                    store: store, options: .init(directory: missingExport, dryRun: dryRun, force: true))
            }
            await #expect(throws: rejection) {
                try await LinearImporter.reset(store: store, dryRun: dryRun)
            }
            #expect(try await databaseSnapshot(store) == before)
        }
        #expect(try Data(contentsOf: localFile) == Data([8]))
        #expect(try Data(contentsOf: cachedFile) == Data([3]))
    }

    @Test func importLosingAnEnrollmentRaceDoesNotPublishStagedUploads() async throws {
        let initial = try makeStore()
        let before = try await databaseSnapshot(initial, ignoringEnrollment: true)
        let enroller = try DatabaseQueue(path: initial.path, configuration: ArcDatabase.configuration())
        let trackerID = UUID()
        // The import reads its timestamp after staging downloads, just before it queues its write transaction.
        let importing = try ArcStore(
            path: initial.path,
            now: {
                do {
                    try enroller.write { db in
                        try db.execute(
                            sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)",
                            arguments: [trackerID.uuidString])
                    }
                } catch {
                    Issue.record("Could not enroll from the second connection: \(error)")
                }
                return Date()
            })
        let directory = try exportWithPrefetchedUpload()
        let rejection = ArcError.invalidArgument("Linear import and reset are only available before sync enrollment.")
        await #expect(throws: rejection) {
            try await LinearImporter.run(store: importing, options: .init(directory: directory))
        }
        #expect(try await initial.read { try ArcDatabase.syncTrackerID($0) } == trackerID)
        #expect(try await databaseSnapshot(initial, ignoringEnrollment: true) == before)
        #expect(!FileManager.default.fileExists(atPath: importing.attachmentsDirectory.path))
    }

    @Test func seededLinearUploadsKeepStableEmbedsAndSharedBytesWithoutSyncingSignedProvenance() async throws {
        let source = try makeStore()
        let unsignedURL = "https://uploads.linear.app/fixture/upload.png"
        let signedURL = unsignedURL + "?signature=SYNTHETIC-TOKEN#private-fragment"
        let directory = try makeExport { issues in
            issues[0]["description"] = "![Upload](\(signedURL)) and [other](https://example.invalid/public)"
            issues[1]["description"] = "[Download](\(signedURL))"
        }
        let prefetched = directory.appendingPathComponent("files").appendingPathComponent(
            FileDownloader.key(for: signedURL))
        try FileManager.default.createDirectory(at: prefetched, withIntermediateDirectories: true)
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        try bytes.write(to: prefetched.appendingPathComponent("upload.png"))
        let report = try await LinearImporter.run(store: source, options: .init(directory: directory))
        #expect(report.succeeded && report.filesAlreadyPresent == 1)
        let repeated = try await LinearImporter.run(store: source, options: .init(directory: directory))
        #expect(repeated.tickets.unchanged == 4)
        let first = try await source.resolveTicket("FIC-1")
        let second = try await source.resolveTicket("FIC-2")
        let firstFile = try #require(try await source.attachments(ticketId: first.id).first { $0.kind == .file })
        let secondFile = try #require(try await source.attachments(ticketId: second.id).first { $0.kind == .file })
        let firstReference = try #require(firstFile.referenceURL?.absoluteString)
        let secondReference = try #require(secondFile.referenceURL?.absoluteString)
        #expect(firstFile.id != secondFile.id && firstFile.path == secondFile.path && firstFile.url == signedURL)
        #expect(first.description == "![Upload](\(firstReference)) and [other](https://example.invalid/public)")
        #expect(second.description == "[Download](\(secondReference))")
        let (receiver, cloud) = try await seedAndJoin(source)
        #expect(await cloud.assetCreates == 1)
        #expect(await cloud.assetDownloads == 0)
        #expect(try await receiver.resolveTicket("FIC-1").description == first.description)
        #expect(try await receiver.resolveTicket("FIC-2").description == second.description)
        var wire = await cloud.saved.compactMap(\.body.fields).joined(separator: "\n")
        #expect(!wire.contains("SYNTHETIC-TOKEN") && !wire.contains("private-fragment") && !wire.contains("file://"))
        let received = try #require(try await receiver.attachments(ticketId: first.id).first { $0.kind == .file })
        #expect(received.externalId == firstFile.externalId && received.url == unsignedURL && received.path == nil)
        let receiverFile = try await TrackerSyncAttachments(store: receiver).file(id: received.id, transport: cloud)
        #expect(try Data(contentsOf: receiverFile) == bytes)
        try await source.removeAttachment(id: firstFile.id)
        let sharedSource = try #require(source.fileURL(for: secondFile))
        #expect(try Data(contentsOf: sharedSource) == bytes)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(try await receiver.attachments(ticketId: first.id).allSatisfy { $0.id != received.id })
        let remaining = try await TrackerSyncAttachments(store: receiver).file(id: secondFile.id, transport: cloud)
        #expect(try Data(contentsOf: remaining) == bytes)
        wire = await cloud.saved.compactMap(\.body.fields).joined(separator: "\n")
        #expect(!wire.contains("SYNTHETIC-TOKEN"))
    }

    private func exportWithPrefetchedUpload() throws -> URL {
        let url = "https://uploads.linear.app/fixture/upload.txt"
        let directory = try makeExport { issues in
            issues[0]["attachments"] = [["id": "upload", "title": "Upload", "url": url]]
        }
        let prefetched = directory.appendingPathComponent("files").appendingPathComponent(FileDownloader.key(for: url))
        try FileManager.default.createDirectory(at: prefetched, withIntermediateDirectories: true)
        try Data([3]).write(to: prefetched.appendingPathComponent("upload.txt"))
        return directory
    }

    private func databaseSnapshot(_ store: ArcStore, ignoringEnrollment: Bool = false) async throws -> [String:
        [String]]
    {
        try await store.read { db in
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_schema WHERE type = 'table'")
            return try Dictionary(
                uniqueKeysWithValues: tables.map { name in
                    let filter = ignoringEnrollment && name == "meta" ? " WHERE key <> 'sync_tracker_id'" : ""
                    let rows = try Row.fetchAll(db, sql: "SELECT * FROM \(name.quotedDatabaseIdentifier)\(filter)")
                    return (name, rows.map(\.description).sorted())
                })
        }
    }

    @Test func resetRemovesOnlyWhatTheImportCreated() async throws {
        let store = try makeStore()
        _ = try await LinearImporter.run(store: store, options: options(try makeExport()))
        let alpha = try await store.resolveProject("Alpha")
        let mine = try await store.task("Mine", in: alpha)
        try await store.addLabel(ticketId: mine.id, name: "bug")  // a label the import also uses

        let report = try await LinearImporter.reset(store: store)
        #expect(report.tickets.removed == 4)
        #expect(try await store.ticketIdentifiers() == [mine.identifier])
        let names = try await store.projects(includeArchived: true).map(\.name)
        #expect(names == ["Alpha"], "a project holding my ticket is kept")
        let remainingLabels = try await store.labels().map { $0.name.lowercased() }
        #expect(remainingLabels == ["bug"], "labels in use survive")
        #expect(report.warnings.contains { $0.contains("Alpha") })

        // And it can be imported again afterwards.
        let again = try await LinearImporter.run(store: store, options: options(try makeExport()))
        #expect(again.succeeded, "\(again.errors)")
        #expect(again.tickets.created == 4)
    }
}
