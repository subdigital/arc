import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite(.timeLimit(.minutes(1))) struct TrackerSyncDependentRecordsTests {
    private typealias Key = TrackerSyncStorage.Key
    private typealias Kind = TrackerSyncStorage.Kind

    @Test func rollbackAndLocalCascadesCaptureEachDependentKindIncludingFileMetadata() async throws {
        let (source, _, cloud) = try await replicas()
        let graph = try await createGraph(source)
        let file = try await source.addFile(ticketId: graph.first.id, data: Data([1, 2]), filename: "local.png")
        let secondWriter = try ArcStore(path: source.path)
        await #expect(throws: ArcError.self) {
            try await secondWriter.pool.write { db in
                try db.execute(
                    sql: "UPDATE comment SET body = 'Not committed' WHERE id = ?", arguments: [graph.reply.id])
                try db.execute(sql: "DELETE FROM project WHERE id = ?", arguments: [graph.project.id])
                throw ArcError.conflict("Rollback fixture")
            }
        }
        #expect(try await source.comments(ticketId: graph.first.id).contains { $0.body == "Reply" })
        let created = try await source.read { try TrackerSyncStorage.pendingChanges($0) }
        #expect(Set(created.map(\.key.kind)) == Set(Kind.allCases))
        #expect(created.allSatisfy { $0.fields != nil })
        for id in [graph.link.id, file.id] {
            #expect(created.first { $0.key.id == id }?.fields?.contains("path") == false)
        }

        let deleted = try await secondWriter.pool.write { db in
            try db.execute(sql: "DELETE FROM project WHERE id = ?", arguments: [graph.project.id])
            return try TrackerSyncStorage.pendingChanges(db)
        }
        #expect(Set(deleted.filter { $0.fields == nil }.map(\.key.kind)) == Set(Kind.allCases).subtracting([.label]))
        #expect(deleted.contains { $0.key.id == file.id && $0.fields == nil })
        try await sync(source, cloud)
        let removed = try #require(await cloud.storedRecord(for: key(.attachment, file.id)))
        #expect(removed.body.fields == nil)
        #expect(await cloud.assetConfirmations == 0)
    }

    @Test func roundTripMergesDependentFieldsAndRetainsTheLocalRelationRowID() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        try await source.write { db in
            try db.execute(
                sql: "UPDATE comment SET external_id = 'linear:comment:fixture' WHERE id = ?",
                arguments: [graph.reply.id])
            try db.execute(
                sql: "UPDATE attachment SET external_id = 'linear:link:fixture' WHERE id = ?",
                arguments: [graph.link.id])
        }
        let symmetric = key(.relation, [graph.first.id, graph.second.id].sorted().joined(separator: ":") + ":related")
        let original = try #require(try await source.read { try TrackerSyncStorage.pendingChange($0, for: symmetric) })
        // Establish shared endpoints first, leaving the relation itself to race with a peer's creation.
        let oldIDs = try await source.write { db in
            try TrackerSyncStorage.clear(db, matching: original)
            return try String.fetchAll(db, sql: "SELECT id FROM relation WHERE type = 'related'")
        }
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let receiverRelation = try await receiver.addRelation(from: graph.second.id, to: graph.first.id, type: .related)
        try await source.write { db in
            try db.execute(sql: "UPDATE relation SET created_at = 1 WHERE id = ?", arguments: [graph.relation.id])
        }
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(await cloud.saved.filter { $0.key == symmetric }.count == 1)
        #expect(await cloud.saved.first { $0.key == symmetric }?.body.fields?.contains(receiverRelation.id) == false)
        #expect(
            try await receiver.read { try String.fetchAll($0, sql: "SELECT id FROM relation WHERE type = 'related'") }
                == [receiverRelation.id])
        #expect(
            try await source.read { try String.fetchAll($0, sql: "SELECT id FROM relation WHERE type = 'related'") }
                == oldIDs)

        _ = try await source.addRelation(from: graph.first.id, to: graph.second.id, type: .duplicate)
        _ = try await receiver.addRelation(from: graph.second.id, to: graph.first.id, type: .duplicate)
        _ = try await source.updateComment(id: graph.reply.id, body: "Cloud body")
        _ = try await receiver.updateComment(id: graph.reply.id, body: "Local reply draft")
        _ = try await source.updateMilestone(id: graph.milestone.id, name: "Cloud milestone")
        _ = try await receiver.updateMilestone(id: graph.milestone.id, description: "Peer description")
        _ = try await source.updateLabel(id: graph.label.id, name: "Cloud label")
        _ = try await receiver.updateLabel(id: graph.label.id, color: "#654321")
        try await source.write { db in
            try db.execute(sql: "UPDATE attachment SET title = 'Cloud title' WHERE id = ?", arguments: [graph.link.id])
        }
        try await receiver.write { db in
            try db.execute(
                sql: "UPDATE attachment SET url = 'https://example.org/' WHERE id = ?", arguments: [graph.link.id])
        }
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        try await sync(source, cloud)
        for store in [source, receiver] {
            let reply = try #require(
                try await store.comments(ticketId: graph.first.id).first { $0.id == graph.reply.id })
            #expect(
                reply.body == "Cloud body" && reply.parentId == graph.comment.id
                    && reply.externalId == "linear:comment:fixture")
            let link = try #require(try await store.attachments(ticketId: graph.first.id).first)
            #expect(
                link.title == "Cloud title" && link.url == "https://example.org/"
                    && link.externalId == "linear:link:fixture")
            let milestone = try await store.milestone(id: graph.milestone.id)
            #expect(milestone.name == "Cloud milestone" && milestone.description == "Peer description")
            let labels = try await store.labels(ticketId: graph.first.id)
            #expect(labels.map(\.name) == ["Cloud label"] && labels.map(\.color) == ["#654321"])
            let relations = try await store.relations(ticketId: graph.first.id)
            #expect(relations.related.map(\.id) == [graph.second.id])
            #expect(
                relations.duplicateOf.map(\.id) == [graph.second.id]
                    && relations.duplicatedBy.map(\.id) == [graph.second.id])
            #expect(try await store.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        }
        let conflicts = try TrackerSyncConflict.list(path: receiver.path)
        #expect(conflicts.map(\.entityId) == [graph.reply.id])
        let detail = try TrackerSyncConflict.detail(id: try #require(conflicts.first).id, path: receiver.path)
        #expect(try detail.localFieldsJSON().contains("Local reply draft"))
    }

    @Test func reversedPagesKeepDependenciesDurableAcrossRestartAndNeverEcho() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        _ = try await source.promoteTicket(id: graph.first.id, toArcNumber: 1)
        _ = try await source.promoteTicket(id: graph.second.id, toArcNumber: 2)
        let records = try await source.read { try TrackerSyncStorage.pendingChanges($0) }
        let earlier: [Kind] = [.relation, .ticketLabel, .attachment, .comment, .ticket]
        for record in records.reversed() where earlier.contains(record.key.kind) {
            _ = await cloud.publish(record.key, fields: record.fields)
        }
        await cloud.setPageSize(1)
        try await sync(receiver, cloud)
        #expect(try await receiver.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox") } == 7)
        #expect(
            try await receiver.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox WHERE apply_blocked = 1")
            } == 0)
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)
        for record in records.reversed() where !earlier.contains(record.key.kind) {
            _ = await cloud.publish(record.key, fields: record.fields)
        }
        try await sync(reopened, cloud)
        #expect(try await reopened.ticket(id: graph.first.id).milestoneId == graph.milestone.id)
        #expect(
            try await reopened.comments(ticketId: graph.first.id).first { $0.id == graph.reply.id }?.parentId
                == graph.comment.id)
        #expect(try await reopened.labels(ticketId: graph.first.id).map(\.id) == [graph.label.id])
        #expect(try await reopened.attachments(ticketId: graph.first.id).map(\.id) == [graph.link.id])
        #expect(try await reopened.relations(ticketId: graph.first.id).related.map(\.id) == [graph.second.id])
        #expect(try await reopened.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox") } == 0)
        #expect(await cloud.saved.isEmpty)
    }

    @Test func projectTombstonePreservesDependentDraftsAndRejectsDelayedLiveRecords() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await receiver.updateMilestone(id: graph.milestone.id, description: "Offline milestone")
        _ = try await receiver.updateComment(id: graph.reply.id, body: "Offline reply")
        let newReply = try await receiver.addComment(
            ticketId: graph.first.id, body: "New offline reply", author: .agent, parentId: graph.reply.id)
        _ = try await receiver.addRelation(from: graph.second.id, to: graph.first.id, type: .blocks)
        _ = try await receiver.addLink(ticketId: graph.first.id, title: "Offline link", url: "https://example.org/")
        try await receiver.write { db in
            try db.execute(
                sql: "UPDATE attachment SET title = 'Offline title' WHERE id = ?", arguments: [graph.link.id])
        }
        let stale = await cloud.saved.filter {
            [.milestone, .comment, .attachment, .relation, .ticketLabel].contains($0.key.kind)
        }
        _ = await cloud.publish(key(.project, graph.project.id), fields: nil)
        try await sync(receiver, cloud)
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)
        for old in stale { _ = await cloud.publish(old.key, fields: old.body.fields) }
        try await sync(reopened, cloud)
        let conflicts = try TrackerSyncConflict.list(path: reopened.path)
        #expect(Set(conflicts.map(\.entityKind)) == ["milestone", "comment", "attachment", "relation"])
        #expect(conflicts.contains { $0.entityId == newReply.id && $0.reason == "ticket_delete" })
        #expect(conflicts.contains { $0.entityId == graph.reply.id })
        for conflict in conflicts {
            #expect(
                try TrackerSyncConflict.detail(id: conflict.id, path: reopened.path).localFieldsJSON().isEmpty == false)
        }
        #expect(try await reopened.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        #expect(try await reopened.comments(ticketId: graph.first.id).isEmpty)
        #expect(try await reopened.attachments(ticketId: graph.first.id).isEmpty)
        #expect(try await reopened.relations(ticketId: graph.first.id).isEmpty)
        #expect(try await reopened.labels(ticketId: graph.first.id).isEmpty)
        #expect(try await reopened.labels().map(\.id) == [graph.label.id])
        #expect(await cloud.saved.count == 10)
    }

    @Test func milestoneTombstoneNormalizesLateAssignmentsAndRetainsTicketDrafts() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await receiver.updateTicket(id: graph.first.id, TicketPatch(title: "Keep local title"))
        _ = try await receiver.updateTicket(
            id: graph.second.id,
            TicketPatch(description: "Keep local description", milestoneId: .set(graph.milestone.id)))
        let firstKey = key(.ticket, graph.first.id)
        let original = try #require(await cloud.storedRecord(for: firstKey))
        _ = await cloud.publish(key(.milestone, graph.milestone.id), fields: nil)
        _ = await cloud.publish(
            firstKey, fields: original.body.fields, assignedArcNumber: original.body.assignedArcNumber)
        try await sync(receiver, cloud)
        let first = try await receiver.ticket(id: graph.first.id)
        let second = try await receiver.ticket(id: graph.second.id)
        #expect(first.title == "Keep local title" && first.milestoneId == nil)
        #expect(second.description == "Keep local description" && second.milestoneId == nil)
        let conflicts = try TrackerSyncConflict.list(path: receiver.path)
        #expect(conflicts.map(\.entityId) == [graph.second.id])
        #expect(conflicts.map(\.reason) == ["milestone_delete"])
        #expect(await cloud.saved.suffix(2).allSatisfy { $0.body.fields?.contains(#""milestoneId":null"#) == true })
    }

    @Test func coordinatedMilestoneMoveWaitsWithoutDetachingAndAnUnassignThenMoveSucceeds() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        let destination = try await source.createProject(name: "Destination", ticketPrefix: "ARC")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let milestoneKey = key(.milestone, graph.milestone.id)
        let ticketKey = key(.ticket, graph.first.id)
        let acceptedMilestone = try #require(await cloud.storedRecord(for: milestoneKey))
        let acceptedTicket = try #require(await cloud.storedRecord(for: ticketKey))
        let movedMilestone = try patch(acceptedMilestone.body.fields, ["projectId": destination.id])
        let movedTicket = try patch(acceptedTicket.body.fields, ["projectId": destination.id])
        _ = await cloud.publish(
            ticketKey, fields: movedTicket, assignedArcNumber: acceptedTicket.body.assignedArcNumber)
        _ = await cloud.publish(milestoneKey, fields: movedMilestone)
        _ = try await source.createProject(name: "Unrelated", ticketPrefix: "ARC")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(try await receiver.milestone(id: graph.milestone.id).projectId == graph.project.id)
        #expect(try await receiver.ticket(id: graph.first.id).projectId == graph.project.id)
        #expect(try await receiver.ticket(id: graph.first.id).milestoneId == graph.milestone.id)
        #expect(try await receiver.projects().contains { $0.name == "Unrelated" })
        #expect(
            try await receiver.read {
                try Int.fetchOne(
                    $0,
                    sql: "SELECT COUNT(*) FROM tracker_sync_inbox WHERE apply_issue IS NOT NULL AND apply_blocked = 0")
            } == 2)

        let unassigned = try patch(acceptedTicket.body.fields, ["milestoneId": NSNull()])
        _ = await cloud.publish(ticketKey, fields: unassigned, assignedArcNumber: acceptedTicket.body.assignedArcNumber)
        try await sync(receiver, cloud)
        #expect(try await receiver.milestone(id: graph.milestone.id).projectId == destination.id)
        #expect(try await receiver.ticket(id: graph.first.id).milestoneId == nil)
        _ = await cloud.publish(
            ticketKey, fields: movedTicket, assignedArcNumber: acceptedTicket.body.assignedArcNumber)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: graph.first.id).milestoneId == graph.milestone.id)
    }

    @Test func staleEdgeAddsLoseButIntentionalReaddsSurviveTombstoneReplay() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        let membershipKey = key(.ticketLabel, "\(graph.first.id):\(graph.label.id)")
        let relationKey = key(
            .relation, [graph.first.id, graph.second.id].sorted().joined(separator: ":") + ":related")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        for store in [source, receiver] {
            _ = try await store.removeLabel(ticketId: graph.first.id, labelId: graph.label.id)
            try await store.removeRelation(from: graph.first.id, to: graph.second.id, type: .related)
        }
        // The receiver has not seen the other device's delete yet.
        _ = try await receiver.addLabel(ticketId: graph.first.id, name: graph.label.name)
        _ = try await receiver.addRelation(from: graph.first.id, to: graph.second.id, type: .related)
        try await sync(source, cloud)
        await cloud.setFeedHidden(true)
        try await sync(receiver, cloud)
        await cloud.setFeedHidden(false)
        #expect(try await receiver.labels(ticketId: graph.first.id).isEmpty)
        #expect(try await receiver.relations(ticketId: graph.first.id).isEmpty)
        #expect(
            Set(try TrackerSyncConflict.list(path: receiver.path).map(\.entityId)) == [
                membershipKey.id, relationKey.id,
            ])
        let membershipTombstone = try #require(await cloud.storedRecord(for: membershipKey))
        let relationTombstone = try #require(await cloud.storedRecord(for: relationKey))
        #expect(membershipTombstone.body.fields == nil && relationTombstone.body.fields == nil)

        _ = try await receiver.addLabel(ticketId: graph.first.id, name: graph.label.name)
        _ = try await receiver.addRelation(from: graph.second.id, to: graph.first.id, type: .related)
        await cloud.loseReplySaving(membershipKey)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(receiver, cloud) }
        try await sync(receiver, cloud)
        #expect(await cloud.storedRecord(for: membershipKey)?.body.replacesTombstone == membershipTombstone.revision)
        #expect(await cloud.storedRecord(for: relationKey)?.body.replacesTombstone == relationTombstone.revision)
        let joining = try makeStore()
        try await joining.setSyncTrackerIDForTesting(cloud.scope.trackerID)
        await cloud.setPageSize(2)
        try await sync(joining, cloud)
        try await sync(source, cloud)
        for store in [source, receiver, joining] {
            #expect(try await store.labels(ticketId: graph.first.id).map(\.id) == [graph.label.id])
            #expect(try await store.relations(ticketId: graph.second.id).related.map(\.id) == [graph.first.id])
            #expect(try await store.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        }
    }

    @Test func localEdgeReaddDuringDeleteUploadCannotReviveAnUnobservedDeletion() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        try await sync(source, cloud)
        let edge = key(.ticketLabel, "\(graph.first.id):\(graph.label.id)")
        _ = try await source.removeLabel(ticketId: graph.first.id, labelId: graph.label.id)
        await cloud.beforeSaving(edge) {
            _ = try await source.addLabel(ticketId: graph.first.id, name: graph.label.name)
        }
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(try await source.labels(ticketId: graph.first.id).isEmpty)
        #expect(try await receiver.labels(ticketId: graph.first.id).isEmpty)
        #expect(await cloud.storedRecord(for: edge)?.body.fields == nil)
        #expect(try TrackerSyncConflict.list(path: source.path).first?.entityId == edge.id)
        #expect(try await source.read { try TrackerSyncStorage.pendingChange($0, for: edge) == nil })
    }

    @Test func coalescedEdgeFeedAndDelayedOldTombstonesConvergeToTheCurrentReadd() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        let edge = key(.ticketLabel, "\(graph.first.id):\(graph.label.id)")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await source.removeLabel(ticketId: graph.first.id, labelId: graph.label.id)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        var intermediate: [TrackerSyncRecord] = []
        for _ in 0..<2 {
            _ = try await source.addLabel(ticketId: graph.first.id, name: graph.label.name)
            try await sync(source, cloud)
            intermediate.append(try #require(await cloud.storedRecord(for: edge)))
            _ = try await source.removeLabel(ticketId: graph.first.id, labelId: graph.label.id)
            try await sync(source, cloud)
            intermediate.append(try #require(await cloud.storedRecord(for: edge)))
        }
        _ = try await source.addLabel(ticketId: graph.first.id, name: graph.label.name)
        try await sync(source, cloud)
        await cloud.omitFeedRevisions(Set(intermediate.map(\.revision)))
        try await sync(receiver, cloud)
        #expect(try await receiver.labels(ticketId: graph.first.id).map(\.id) == [graph.label.id])
        await cloud.omitFeedRevisions([])
        let oldRemoval = try #require(intermediate.first { $0.body.fields == nil })
        await cloud.replayInFeed(oldRemoval)
        try await sync(receiver, cloud)
        #expect(try await receiver.labels(ticketId: graph.first.id).map(\.id) == [graph.label.id])
    }

    @Test func endpointCascadeDisplacesAnIntentionalReaddInsteadOfUploadingAnOrphan() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        let edge = key(.ticketLabel, "\(graph.first.id):\(graph.label.id)")
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await source.removeLabel(ticketId: graph.first.id, labelId: graph.label.id)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        _ = try await receiver.addLabel(ticketId: graph.first.id, name: graph.label.name)
        try await source.deleteLabel(id: graph.label.id)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        #expect(try await receiver.labels().isEmpty)
        #expect(await cloud.storedRecord(for: edge)?.body.fields == nil)
        #expect(
            try TrackerSyncConflict.list(path: receiver.path).contains {
                $0.entityId == edge.id && $0.reason == "label_delete"
            })
        #expect(try await receiver.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
    }

    @Test func commentTombstoneChecksDirectLookupBeforeCascadingAReparentedReply() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        let nested = try await source.addComment(
            ticketId: graph.first.id, body: "Nested reply", author: .agent, parentId: graph.reply.id)
        let parent = try await source.addComment(ticketId: graph.first.id, body: "Alternate parent", author: .agent)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let replyKey = key(.comment, nested.id)
        let reply = try #require(await cloud.storedRecord(for: replyKey))
        let ref = await cloud.publish(key(.comment, graph.comment.id), fields: nil)
        let feedCount = await cloud.saved.count
        _ = await cloud.publish(replyKey, fields: try patch(reply.body.fields, ["parentId": parent.id]))
        await cloud.limitFeed(to: feedCount + 1)
        try await sync(receiver, cloud)
        let comments = try await receiver.comments(ticketId: graph.first.id)
        #expect(!comments.contains { $0.id == ref.key.id })
        #expect(!comments.contains { $0.id == graph.reply.id })
        #expect(comments.first { $0.id == nested.id }?.parentId == parent.id)
        #expect(await cloud.saved.count == feedCount)
    }

    @Test func invalidLabelsBlockCyclesAndWrongTicketRepliesRemainVisibleWithoutBlockingOtherRecords() async throws {
        let (source, receiver, cloud) = try await replicas()
        let graph = try await createGraph(source)
        _ = try await source.addRelation(from: graph.first.id, to: graph.second.id, type: .blocks)
        try await sync(source, cloud)
        try await sync(receiver, cloud)
        let label = try #require(await cloud.storedRecord(for: key(.label, graph.label.id)))
        let reply = try #require(await cloud.storedRecord(for: key(.comment, graph.reply.id)))
        let link = try #require(await cloud.storedRecord(for: key(.attachment, graph.link.id)))
        let labelClash = key(.label)
        let replyClash = key(.comment)
        let reverse = key(.relation, "\(graph.second.id):\(graph.first.id):blocks")
        _ = await cloud.publish(labelClash, fields: label.body.fields)
        _ = await cloud.publish(replyClash, fields: try patch(reply.body.fields, ["ticketId": graph.second.id]))
        _ = await cloud.publish(
            reverse,
            fields: """
                {"fromId":"\(graph.second.id)","toId":"\(graph.first.id)","type":"blocks","createdAt":1}
                """)
        _ = await cloud.publish(link.key, fields: try patch(link.body.fields, ["title": "Unrelated accepted title"]))
        await #expect(throws: ArcError.self) { try await sync(receiver, cloud) }
        #expect(try await receiver.labels().map(\.id) == [graph.label.id])
        #expect(try await receiver.comments(ticketId: graph.second.id).isEmpty)
        #expect(try await receiver.relations(ticketId: graph.second.id).blocks.isEmpty)
        #expect(try await receiver.attachments(ticketId: graph.first.id).first?.title == "Unrelated accepted title")
        try receiver.pool.close()
        let reopened = try ArcStore(path: receiver.path)
        let blocked = try await reopened.read { db in
            try String.fetchAll(
                db, sql: "SELECT apply_issue FROM tracker_sync_inbox WHERE apply_blocked = 1 ORDER BY sequence")
        }
        #expect(
            blocked == [
                "Label name 'Urgent' is already in use.", "A reply must answer a comment on the same ticket.",
                "The remote blocking relation would create a cycle.",
            ])
    }

    private struct Graph {
        let project: Project
        let first: Ticket
        let second: Ticket
        let milestone: Milestone
        let comment: ArcCore.Comment
        let reply: ArcCore.Comment
        let label: TicketLabel
        let link: ArcCore.Attachment
        let relation: TicketRelation
    }

    private func createGraph(_ store: ArcStore) async throws -> Graph {
        let project = try await store.createProject(name: "Fixture", ticketPrefix: "ARC")
        let first = try await store.task("First", in: project)
        let second = try await store.task("Second", in: project)
        let milestone = try await store.createMilestone(projectId: project.id, name: "Original milestone")
        _ = try await store.updateTicket(id: first.id, TicketPatch(milestoneId: .set(milestone.id)))
        let comment = try await store.addComment(ticketId: first.id, body: "Parent", author: .user)
        let reply = try await store.addComment(
            ticketId: first.id, body: "Reply", author: .agent, parentId: comment.id, authorName: "Fixture agent")
        let label = try #require(try await store.addLabel(ticketId: first.id, name: "Urgent").first)
        let link = try await store.addLink(ticketId: first.id, title: "Original link", url: "https://example.com/")
        let relation = try await store.addRelation(from: first.id, to: second.id, type: .related)
        return Graph(
            project: project, first: first, second: second, milestone: milestone,
            comment: comment, reply: reply, label: label, link: link, relation: relation)
    }

    private func key(_ kind: Kind, _ id: String = UUID().uuidString) -> Key { .init(kind: kind, id: id) }

    private func patch(_ raw: String?, _ changes: [String: Any]) throws -> String {
        let payload = try #require(raw)
        var fields = try #require(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        fields.merge(changes) { _, new in new }
        return String(
            decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
    }

    private func replicas() async throws -> (ArcStore, ArcStore, FakeTrackerSyncTransport) {
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: "fixture", environment: "Development", account: "fixture")
        let source = try makeStore()
        let receiver = try makeStore()
        try await source.setSyncTrackerIDForTesting(scope.trackerID)
        try await receiver.setSyncTrackerIDForTesting(scope.trackerID)
        return (source, receiver, FakeTrackerSyncTransport(scope: scope))
    }

    private func sync(_ store: ArcStore, _ transport: FakeTrackerSyncTransport) async throws {
        try await TrackerSyncWorker(store: store, transport: transport, allowInitialCounterCreation: true).syncOnce()
    }
}
