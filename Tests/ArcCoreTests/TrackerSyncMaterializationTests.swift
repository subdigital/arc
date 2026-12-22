import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite(.timeLimit(.minutes(1))) struct TrackerSyncMaterializationTests {
    private let scope = TrackerSyncScope(
        trackerID: UUID(), container: "fixture", environment: "Development", account: "fixture")

    @Test func threeWayMergeKeepsIndependentEditsAndPersistsDisplacedGroupsWithoutEcho() async throws {
        let clock = TestClock()
        let (source, receiver, cloud) = try await replicas(now: clock.callback)
        let project = try await source.createProject(name: "Original", ticketPrefix: "ARC")
        let ticket = try await source.task("Ticket", in: project)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(await cloud.saved.count == 2)

        clock.advance(-120)
        _ = try await source.updateProject(id: project.id, name: "Cloud name", color: "#123456")
        _ = try await source.updateTicket(id: ticket.id, TicketPatch(description: "Cloud description", status: .done))
        try await sync(source, cloud)
        let winningTicket = try await source.ticket(id: ticket.id)

        clock.advance(1_000)
        _ = try await receiver.updateProject(id: project.id, name: "Local name", description: "Local project draft")
        _ = try await receiver.updateTicket(
            id: ticket.id,
            TicketPatch(
                description: "Local description", status: .inReview, priority: .urgent, waitingOn: .set(.user)
            ))
        let losingTicket = try await receiver.ticket(id: ticket.id)
        try await sync(receiver, cloud)
        try await sync(source, cloud)

        for store in [source, receiver] {
            let mergedProject = try await store.project(id: project.id)
            #expect(mergedProject.name == "Cloud name" && mergedProject.nameKey == "cloud name")
            #expect(mergedProject.description == "Local project draft" && mergedProject.color == "#123456")
            let mergedTicket = try await store.ticket(id: ticket.id)
            #expect(mergedTicket.description == "Cloud description" && mergedTicket.priority == .urgent)
            #expect(mergedTicket.status == .done && mergedTicket.completedAt == winningTicket.completedAt)
            #expect(
                mergedTicket.startedAt == nil && mergedTicket.waitingOn == nil
                    && mergedTicket.sortKey == winningTicket.sortKey)
            #expect(try await store.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        }
        let projectConflicts = try await conflicts(receiver, id: project.id)
        #expect(projectConflicts.map(\.group) == ["name"])
        #expect(projectConflicts.first?.fields == #"{"name":"Local name","nameKey":"local name"}"#)
        let ticketConflicts = try await conflicts(receiver, id: ticket.id)
        #expect(ticketConflicts.map(\.group) == ["description", "workflow"])
        #expect(ticketConflicts[0].fields == #"{"description":"Local description"}"#)
        #expect(ticketConflicts[1].fields.contains(#""status":"in_review""#))
        #expect(ticketConflicts[1].fields.contains(#""waitingOn":"user""#))
        #expect(
            ticketConflicts[1].fields.contains(String(Int(try #require(losingTicket.startedAt).timeIntervalSince1970))))
        #expect(ticketConflicts.allSatisfy { $0.reference == "ARC-1" && $0.reason == "concurrent_edit" })
        #expect(try await conflicts(source, id: ticket.id).isEmpty)
        #expect(await cloud.saved.count == 6)

        await cloud.expire(FakeTrackerSyncTransport.token(4))
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)
        try await sync(reopened, cloud)
        #expect(try await conflicts(reopened, id: ticket.id) == ticketConflicts)
        #expect(try await conflicts(reopened, id: project.id) == projectConflicts)
        #expect(await cloud.saved.count == 6)
    }

    @Test func remoteWinnerAndIdenticalLocalChangeDoNotProduceAnEcho() async throws {
        let (source, receiver, cloud) = try await replicas()
        let project = try await source.createProject(name: "Tracker", ticketPrefix: "ARC")
        let ticket = try await source.task("Original", in: project)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await source.updateTicket(id: ticket.id, TicketPatch(title: "Cloud wins", priority: .high))
        _ = try await receiver.updateTicket(id: ticket.id, TicketPatch(title: "Displaced", priority: .high))
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: ticket.id).title == "Cloud wins")
        #expect(try await receiver.ticket(id: ticket.id).priority == .high)
        #expect(try await receiver.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        #expect(try await conflicts(receiver, id: ticket.id).map(\.group) == ["title"])
        #expect(await cloud.saved.count == 3)
    }

    @Test func conflictPersistenceFailureLeavesLocalDraftAndDurableInbox() async throws {
        let (source, receiver, cloud) = try await replicas()
        let project = try await source.createProject(name: "Tracker", ticketPrefix: "ARC")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let key = projectKey(project.id)
        let base = try await receiver.read { try TrackerSyncStorage.baseline($0, for: key) }
        _ = try await receiver.updateProject(id: project.id, description: "Local draft")
        _ = try await source.updateProject(id: project.id, description: "Cloud winner")
        try await sync(source, cloud)
        try await receiver.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_conflict_write BEFORE INSERT ON tracker_sync_conflict
                    BEGIN SELECT RAISE(ABORT, 'fixture conflict write failure'); END;
                    """)
        }
        await #expect(throws: ArcError.self) { try await sync(receiver, cloud) }
        #expect(try await receiver.project(id: project.id).description == "Local draft")
        #expect(try await receiver.read { try TrackerSyncStorage.baseline($0, for: key) } == base)
        #expect(
            try await receiver.read { try TrackerSyncStorage.pendingChange($0, for: key) }?.fields?.contains(
                "Local draft") == true)
        #expect(try await inboxIssues(receiver).count == 1)
        #expect(try await conflicts(receiver, id: project.id).isEmpty)
        try await receiver.write { try $0.execute(sql: "DROP TRIGGER fail_conflict_write") }
        try await sync(receiver, cloud)
        #expect(try await receiver.project(id: project.id).description == "Cloud winner")
        #expect(try await conflicts(receiver, id: project.id).first?.fields == #"{"description":"Local draft"}"#)
        #expect(try await inboxIssues(receiver).isEmpty)
        #expect(await cloud.saved.count == 2)
    }

    @Test func mergedOutboxRebaseAndUploadDoNotClearANewerGeneration() async throws {
        let (source, receiver, cloud) = try await replicas()
        let project = try await source.createProject(name: "Tracker", ticketPrefix: "ARC")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await source.updateProject(id: project.id, name: "Renamed")
        try await sync(source, cloud)
        _ = try await receiver.updateProject(id: project.id, description: "Original local draft")
        let key = projectKey(project.id)
        let original = try #require(try await receiver.read { try TrackerSyncStorage.pendingChange($0, for: key) })
        await cloud.beforeSaving(key) {
            let writer = try ArcStore(path: receiver.path)
            let rebased = try #require(try await writer.read { try TrackerSyncStorage.pendingChange($0, for: key) })
            #expect(rebased.generation > original.generation)
            #expect(
                rebased.fields?.contains("Renamed") == true && rebased.fields?.contains("Original local draft") == true)
            _ = try await writer.updateProject(id: project.id, description: "Newer local draft")
        }
        try await sync(receiver, cloud)
        let newer = try #require(try await receiver.read { try TrackerSyncStorage.pendingChange($0, for: key) })
        #expect(newer.generation > original.generation && newer.fields?.contains("Newer local draft") == true)
        #expect(await cloud.storedRecord(for: key)?.body.fields?.contains("Original local draft") == true)
        try await sync(receiver, cloud)
        try await sync(source, cloud)
        #expect(try await source.project(id: project.id).description == "Newer local draft")
        #expect(try await conflicts(receiver, id: project.id).isEmpty)
    }

    @Test func deferredProjectAndCrossProjectParentMaterializeAfterRestartAndReordering() async throws {
        let (_, receiver, cloud) = try await replicas()
        let child = ticketKey()
        let parent = ticketKey()
        let childProject = projectKey()
        let parentProject = projectKey()
        await cloud.setPageSize(1)
        _ = await cloud.publish(
            child, fields: cloudTicketFields(number: 2, projectID: childProject.id, parentID: parent.id),
            assignedArcNumber: 2)
        _ = await cloud.publish(childProject, fields: cloudProjectFields(name: "Children"))
        try await sync(receiver, cloud)
        #expect(try await inboxIssues(receiver).contains { $0?.contains("Waiting for parent") == true })
        #expect(try await receiver.projects().map(\.id) == [childProject.id])
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)

        _ = await cloud.publish(
            parent, fields: cloudTicketFields(number: 1, projectID: parentProject.id), assignedArcNumber: 1)
        _ = await cloud.publish(parentProject, fields: cloudProjectFields(name: "Parents"))
        try await sync(reopened, cloud)
        #expect(try await reopened.ticket(id: child.id).parentId == parent.id)
        #expect(try await reopened.ticket(id: child.id).projectId == childProject.id)
        #expect(try await reopened.ticket(id: parent.id).projectId == parentProject.id)
        #expect(try await inboxIssues(reopened).isEmpty)
        #expect(await cloud.saved.isEmpty)
    }

    @Test func missingMilestoneStaysDeferredAndInvalidRelationshipsAndNamesAreSurfaced() async throws {
        let (_, receiver, cloud) = try await replicas()
        let local = try await receiver.createProject(name: "Taken", ticketPrefix: "ARC")
        let colliding = projectKey()
        let other = projectKey()
        let child = ticketKey()
        let milestoneID = UUID().uuidString
        _ = await cloud.publish(colliding, fields: cloudProjectFields(name: "TAKEN"))
        _ = await cloud.publish(other, fields: cloudProjectFields(name: "Other"))
        _ = await cloud.publish(
            child, fields: cloudTicketFields(number: 1, projectID: other.id, milestoneID: milestoneID),
            assignedArcNumber: 1)
        await #expect(
            throws: ArcError.conflict(
                "Tracker sync needs attention: project \(colliding.id): Project name 'TAKEN' is already in use.")
        ) {
            try await sync(receiver, cloud)
        }
        #expect(try await receiver.project(id: local.id).name == "Taken")
        #expect(try await receiver.project(id: other.id).name == "Other")
        #expect(
            try await inboxIssues(receiver).contains { $0?.contains("Waiting for milestone \(milestoneID)") == true })
        _ = try await receiver.updateProject(id: local.id, name: "Local renamed")
        try await receiver.write { db in
            try db.execute(
                sql:
                    "INSERT INTO milestone (id, project_id, name, created_at, updated_at) VALUES (?, ?, 'Wrong project', 1, 1)",
                arguments: [milestoneID, local.id])
        }
        await #expect(
            throws: ArcError.conflict(
                "Tracker sync needs attention: ticket \(child.id): Milestone 'Wrong project' belongs to a different project."
            )
        ) {
            try await sync(receiver, cloud)
        }
        #expect(try await receiver.project(id: colliding.id).name == "TAKEN")
        try await receiver.write { db in
            try db.execute(sql: "UPDATE milestone SET project_id = ? WHERE id = ?", arguments: [other.id, milestoneID])
        }
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: child.id).milestoneId == milestoneID)
        #expect(try await inboxIssues(receiver).isEmpty)
    }

    @Test func cyclicRemoteHierarchyAndChangedIssuedKeyAreBlockedWithoutOverwriting() async throws {
        let (_, receiver, cloud) = try await replicas()
        let project = projectKey()
        let first = ticketKey()
        let second = ticketKey()
        _ = await cloud.publish(project, fields: cloudProjectFields(name: "Project"))
        _ = await cloud.publish(
            first, fields: cloudTicketFields(number: 1, projectID: project.id, parentID: second.id),
            assignedArcNumber: 1)
        _ = await cloud.publish(
            second, fields: cloudTicketFields(number: 2, projectID: project.id, parentID: first.id),
            assignedArcNumber: 2)
        await #expect(throws: ArcError.self) { try await sync(receiver, cloud) }
        #expect(try await inboxIssues(receiver).compactMap { $0 }.allSatisfy { $0.contains("parent cycle") })
        _ = await cloud.publish(
            second, fields: cloudTicketFields(number: 2, projectID: project.id), assignedArcNumber: 2)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: first.id).parentId == second.id)

        _ = await cloud.publish(
            first, fields: cloudTicketFields(number: 99, projectID: project.id), assignedArcNumber: 99)
        await #expect(
            throws: ArcError.conflict(
                "Tracker sync needs attention: ticket \(first.id): Remote record changed its issued ticket reference.")
        ) {
            try await sync(receiver, cloud)
        }
        #expect(try await receiver.ticket(id: first.id).identifier == "ARC-1")
        #expect(await cloud.saved.isEmpty)
    }

    @Test func projectCascadePreservesOriginalDraftsAndCannotBeEscapedByAnUnacceptedMove() async throws {
        let (source, receiver, cloud) = try await replicas()
        let project = try await source.createProject(name: "Delete this", ticketPrefix: "ARC")
        let surviving = try await source.createProject(name: "Keep this", ticketPrefix: "ARC")
        let parent = try await source.task("Parent", in: project)
        let child = try await source.child("Child", of: parent)
        let outsider = try await source.task("Other project child", in: surviving, parent: parent)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let childKey = ticketKey(child.id)
        let staleFields = try #require(await cloud.storedRecord(for: childKey)?.body.fields)

        _ = try await receiver.updateTicket(id: parent.id, TicketPatch(title: "Parent draft"))
        _ = try await receiver.updateTicket(
            id: child.id, TicketPatch(description: "Child draft", projectId: surviving.id))
        _ = try await receiver.updateTicket(id: outsider.id, TicketPatch(title: "Surviving draft"))
        let localOnly = try await receiver.task("Never uploaded draft", in: project)
        let deletedProject = await cloud.publish(projectKey(project.id), fields: nil)
        try await sync(receiver, cloud)

        for id in [parent.id, child.id, localOnly.id] {
            await #expect(throws: ArcError.notFound("Ticket not found.")) { try await receiver.ticket(id: id) }
            #expect(try await conflicts(receiver, id: id).map(\.reason) == ["project_delete"])
        }
        let draft = try #require(try await conflicts(receiver, id: child.id).first)
        #expect(
            draft.fields.contains("Child draft") && draft.fields.contains(surviving.id)
                && draft.fields.contains(parent.id))
        let detached = try await receiver.ticket(id: outsider.id)
        #expect(detached.parentId == nil && detached.title == "Surviving draft")
        #expect(try await receiver.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        #expect(await cloud.saved.count == 6)
        #expect(await cloud.storedRecord(for: projectKey(project.id)) == deletedProject)
        #expect(await cloud.storedRecord(for: childKey)?.body.fields == staleFields)

        let staleMoved = try replacingField(staleFields, "projectId", with: surviving.id)
        _ = await cloud.publish(
            childKey, fields: staleMoved, assignedArcNumber: try await source.ticket(id: child.id).number)
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)
        try await sync(reopened, cloud)
        await #expect(throws: ArcError.notFound("Ticket not found.")) { try await reopened.ticket(id: child.id) }
        #expect(try await conflicts(reopened, id: child.id) == [draft])
        #expect(await cloud.saved.count == 6)
    }

    @Test func projectDeleteProtectsAcceptedMoveEvenWithStaleLocalMembershipAndReorderedArrival() async throws {
        let (source, receiver, cloud) = try await replicas()
        let departing = try await source.createProject(name: "Departing", ticketPrefix: "ARC")
        let receiving = try await source.createProject(name: "Receiving", ticketPrefix: "ARC")
        let moved = try await source.task("Moving ticket", in: departing)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let key = ticketKey(moved.id)
        let record = try #require(await cloud.storedRecord(for: key))
        let movedFields = try replacingField(try #require(record.body.fields), "projectId", with: receiving.id)
        _ = await cloud.publish(projectKey(departing.id), fields: nil)
        _ = await cloud.publish(key, fields: movedFields, assignedArcNumber: record.body.assignedArcNumber)
        // The cloud still has the move, but the feed knows only the project tombstone during this pass.
        await cloud.limitFeed(to: 4)
        _ = try await receiver.updateTicket(id: moved.id, TicketPatch(title: "Local draft"))
        try await sync(receiver, cloud)
        let result = try await receiver.ticket(id: moved.id)
        #expect(result.projectId == receiving.id && result.title == "Local draft")
        #expect((await cloud.storedRecord(for: key))?.body.fields != nil)
        #expect(try await conflicts(receiver, id: moved.id).isEmpty)
        await cloud.limitFeed(to: nil)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: moved.id).projectId == receiving.id)
        #expect(await cloud.saved.filter { $0.key == key }.count == 2)
    }

    @Test func projectDeleteDefersUntilAcceptedRelocationCanMaterialize() async throws {
        let (source, receiver, cloud) = try await replicas()
        let departing = try await source.createProject(name: "Departing", ticketPrefix: "ARC")
        let ticket = try await source.task("Moving", in: departing)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let target = projectKey()
        let key = ticketKey(ticket.id)
        let record = try #require(await cloud.storedRecord(for: key))
        let movedFields = try replacingField(try #require(record.body.fields), "projectId", with: target.id)
        _ = await cloud.publish(projectKey(departing.id), fields: nil)
        _ = await cloud.publish(key, fields: movedFields, assignedArcNumber: record.body.assignedArcNumber)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: ticket.id).projectId == departing.id)
        #expect(
            try await inboxIssues(receiver).contains {
                $0?.contains("Waiting for the accepted state of ticket") == true
            })
        _ = await cloud.publish(target, fields: cloudProjectFields(name: "New home"))
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: ticket.id).projectId == target.id)
        await #expect(throws: ArcError.notFound("Project not found.")) { try await receiver.project(id: departing.id) }
        #expect(try await inboxIssues(receiver).isEmpty)
        #expect(await cloud.saved.count == 2)
    }

    @Test func projectDeleteRestoresAcceptedHierarchyInsteadOfDeletingTicketMovedInOnlyLocally() async throws {
        let (source, receiver, cloud) = try await replicas()
        let deleted = try await source.createProject(name: "Deleted", ticketPrefix: "ARC")
        let kept = try await source.createProject(name: "Kept", ticketPrefix: "ARC")
        let ticket = try await source.task("Protected", in: kept)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await receiver.updateTicket(id: ticket.id, TicketPatch(title: "Draft", projectId: deleted.id))
        _ = await cloud.publish(projectKey(deleted.id), fields: nil)
        try await sync(receiver, cloud)
        let final = try await receiver.ticket(id: ticket.id)
        #expect(final.projectId == kept.id && final.title == "Draft")
        #expect(try await conflicts(receiver, id: ticket.id).map(\.group) == ["hierarchy"])
        #expect(await cloud.saved.filter { $0.key == ticketKey(ticket.id) }.allSatisfy { $0.body.fields != nil })
    }

    @Test func parentTombstoneDetachesExistingAndReorderedChildrenWithoutEcho() async throws {
        let (source, receiver, cloud) = try await replicas()
        let project = try await source.createProject(name: "Project", ticketPrefix: "ARC")
        let parent = try await source.task("Parent", in: project)
        let child = try await source.child("Existing child", of: parent)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let lateChild = ticketKey()
        let numberedParent = try await source.ticket(id: parent.id)
        _ = await cloud.publish(ticketKey(parent.id), fields: nil, assignedArcNumber: numberedParent.number)
        _ = await cloud.publish(
            lateChild, fields: cloudTicketFields(number: 100, projectID: project.id, parentID: parent.id),
            assignedArcNumber: 100)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: child.id).parentId == nil)
        #expect(try await receiver.ticket(id: lateChild.id).parentId == nil)
        #expect(await cloud.saved.count == 3)
        #expect(try await inboxIssues(receiver).isEmpty)
    }

    @Test func importedTempMaterializesBesideLocalAliasAndBareLookupStaysAmbiguousAfterLocalDeletion() async throws {
        let (_, receiver, cloud) = try await replicas()
        let project = try await receiver.createProject(name: "Project", ticketPrefix: "ARC")
        let local = try await receiver.task("Local", in: project)
        let imported = ticketKey()
        _ = await cloud.publish(
            imported,
            fields: cloudTicketFields(
                number: 1, projectID: project.id, prefix: "TEMP", externalID: "linear:issue:fixture"))
        try await TrackerSyncWorker(store: receiver, transport: cloud).syncOnce()
        #expect(try await receiver.resolveTicket("LoCaL:tEmP-1").id == local.id)
        #expect(try await receiver.resolveTicket("LiNeAr:tEmP-1").id == imported.id)
        #expect(try await receiver.ticketDetail(reference: "linear:temp-1").ticket.id == imported.id)
        #expect(try await receiver.tickets(matching: TicketQuery(text: "local:TEMP-1")).map(\.ticket.id) == [local.id])
        #expect(try await receiver.ticketIDsByIdentifier()["TEMP-1"] == nil)
        #expect(try await receiver.ticketReferenceIndex().identifiersByID[local.id] == "TEMP-1")
        let ambiguous = ArcError.conflict(
            "Ticket reference TEMP-1 matches both a local alias and an imported key. Use local:TEMP-1 or linear:TEMP-1."
        )
        await #expect(throws: ambiguous) { try await receiver.resolveTicket("temp-1") }
        try await receiver.deleteTicket(id: local.id)
        await #expect(throws: ambiguous) { try await receiver.resolveTicket("temp-1") }
        await #expect(throws: ArcError.notFound("Ticket local:TEMP-1 not found.")) {
            try await receiver.resolveTicket("local:temp-1")
        }
        #expect(try await receiver.resolveTicket("linear:temp-1").id == imported.id)
        #expect(await cloud.saved.map(\.key) == [.init(kind: .project, id: project.id)])
    }

    private func replicas(now: @escaping @Sendable () -> Date = { Date() }) async throws -> (
        ArcStore, ArcStore, FakeTrackerSyncTransport
    ) {
        let source = try makeStore(now: now)
        let receiver = try makeStore(now: now)
        try await source.setSyncTrackerIDForTesting(scope.trackerID)
        try await receiver.setSyncTrackerIDForTesting(scope.trackerID)
        return (source, receiver, FakeTrackerSyncTransport(scope: scope))
    }

    private func sync(_ store: ArcStore, _ cloud: FakeTrackerSyncTransport) async throws {
        try await TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true).syncOnce()
    }

    private func inboxIssues(_ store: ArcStore) async throws -> [String?] {
        try await store.read {
            try Optional<String>.fetchAll($0, sql: "SELECT apply_issue FROM tracker_sync_inbox ORDER BY sequence")
        }
    }

    private func conflicts(_ store: ArcStore, id: String) async throws -> [Conflict] {
        try await store.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM tracker_sync_conflict WHERE entity_id = ? ORDER BY id", arguments: [id]
            ).map {
                Conflict(
                    group: $0["field_group"], reason: $0["reason"], reference: $0["entity_reference"],
                    fields: $0["local_fields"])
            }
        }
    }

    private func ticketKey(_ id: String = UUID().uuidString) -> TrackerSyncStorage.Key { .init(kind: .ticket, id: id) }
    private func projectKey(_ id: String = UUID().uuidString) -> TrackerSyncStorage.Key {
        .init(kind: .project, id: id)
    }

    private struct Conflict: Equatable {
        let group: String?
        let reason: String
        let reference: String
        let fields: String
    }
}

private func cloudTicketFields(
    number: Int, projectID: String, parentID: String? = nil, milestoneID: String? = nil,
    prefix: String = "ARC", externalID: String? = nil
) -> String {
    func literal(_ id: String?) -> String { id.map { "\"\($0)\"" } ?? "null" }
    return """
        {"reference":{"prefix":"\(prefix)","number":\(number)},"projectId":"\(projectID)","parentId":\(literal(parentID)),
         "title":"Cloud ticket","description":"","status":"todo","priority":0,"sortKey":0,"createdAt":1,"updatedAt":1,
         "startedAt":null,"completedAt":null,"canceledAt":null,"archivedAt":null,"milestoneId":\(literal(milestoneID)),
         "waitingOn":null,"externalId":\(literal(externalID))}
        """
}
