import Foundation
import GRDB
import Testing
@testable import ArcCore

@Suite(.timeLimit(.minutes(1))) struct TrackerSyncEnrollmentTests {
    @Test func completeFrozenGraphResumesBothRolesAndKeepsConcurrentWritesQueued() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "Imported project")
        let parent = try await source.task("Original title", in: project)
        let child = try await source.child("Child", of: parent)
        let deleted = try await source.task("Previously issued ARC-3", in: project)
        try await source.deleteTicket(id: deleted.id)
        let milestone = try await source.createMilestone(projectId: project.id, name: "Milestone")
        let comment = try await source.addComment(ticketId: parent.id, body: "Parent comment", author: .user)
        let reply = try await source.addComment(ticketId: parent.id, body: "Reply", author: .agent, parentId: comment.id)
        let label = try #require(try await source.addLabel(ticketId: parent.id, name: "Work").first)
        let link = try await source.addLink(ticketId: parent.id, title: "Link", url: "https://example.invalid/")
        _ = try await source.addRelation(from: parent.id, to: child.id, type: .related)
        let bytes = Data([1, 4, 9])
        let file = try await source.addFile(ticketId: parent.id, data: bytes, filename: "image.png",
                                            sourceURL: "https://uploads.linear.app/fixture/image.png?signature=synthetic")
        let removedFile = try await source.addFile(ticketId: parent.id, data: Data([2, 8]), filename: "removed.txt")
        let removedFileURL = try #require(source.fileURL(for: removedFile))
        let imageReference = "![Image](\(try #require(file.referenceURL).absoluteString))"
        _ = try await source.updateTicket(id: parent.id, TicketPatch(description: imageReference, milestoneId: .set(milestone.id)))
        try await source.write { db in
            try db.execute(sql: "UPDATE ticket SET prefix = 'FIC', number = 37, external_id = 'linear:issue:fixture' WHERE id = ?", arguments: [parent.id])
            try db.execute(sql: "UPDATE attachment SET external_id = 'linear:file:fixture' WHERE id = ?", arguments: [file.id])
            try db.execute(sql: "INSERT INTO import_record VALUES ('linear:issue:fixture', 'ticket', ?, 'local-only', 1)", arguments: [parent.id])
        }
        await #expect(throws: ArcError.self) { try await enrollment(receiver, cloud).beginJoin() }
        #expect(try await receiver.trackerSyncScope() == nil)
        try await enrollment(source, cloud).beginSeed()
        #expect(try await source.trackerSyncScope() == cloud.scope)
        #expect(try await source.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })

        await cloud.loseReplyReservingSeed()
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(source, cloud) }
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(await cloud.storedCounter?.highWater == 3)
        #expect(await cloud.saved.isEmpty)
        await #expect(throws: ArcError.self) { try await enrollment(receiver, cloud).beginJoin() }
        #expect(try await receiver.trackerSyncScope() == nil)
        try source.pool.close()
        let resumedSource = try ArcStore(path: source.path)
        try await enrollment(resumedSource, cloud).beginSeed()

        let parentKey = TrackerSyncStorage.Key(kind: .ticket, id: parent.id)
        await cloud.beforeSaving(parentKey) {
            let otherWriter = try ArcStore(path: source.path)
            _ = try await otherWriter.updateTicket(id: parent.id, TicketPatch(title: "Queued edit"))
            let queued = try await otherWriter.task("Queued new ticket", in: project)
            #expect(queued.identifier == "TEMP-1")
            try await otherWriter.removeAttachment(id: removedFile.id)
            #expect(FileManager.default.fileExists(atPath: removedFileURL.path))
        }
        await cloud.loseReplySaving(parentKey)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(resumedSource, cloud) }
        #expect(await cloud.storedRecord(for: parentKey)?.body.fields?.contains("Original title") == true)
        #expect(await cloud.storedSeed?.isComplete == false)
        try resumedSource.pool.close()
        let seeded = try ArcStore(path: source.path)
        await cloud.loseReplyCompletingSeed()
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(seeded, cloud) }
        #expect(try await phase(seeded) == .seeding)
        #expect(await cloud.storedSeed?.isComplete == true)
        #expect(await cloud.storedCounter?.highWater == 3)
        #expect(await cloud.saved.filter { $0.key == parentKey }.count == 1)
        let snapshot = await cloud.saved
        #expect(Set(snapshot.map(\.key.kind)) == Set(TrackerSyncStorage.Kind.allCases))
        #expect(snapshot.count == 12)
        #expect(snapshot.allSatisfy { $0.body.fields?.contains("local-only") == false })
        try await sync(seeded, cloud)
        #expect(try await phase(seeded) == .seeded)
        #expect(await cloud.saved == snapshot)
        #expect(try await seeded.ticket(id: parent.id).title == "Queued edit")
        #expect(try await seeded.read { try TrackerSyncStorage.pendingChanges($0).count } == 3)

        try await enrollment(receiver, cloud).beginJoin()
        #expect(try await phase(receiver) == .joining)
        #expect(try await receiver.trackerSyncScope() == cloud.scope)
        // Exercise both a lagging feed and a transport interruption after the first page commits.
        await cloud.setFeedHidden(true)
        await #expect(throws: ArcError.self) { try await sync(receiver, cloud) }
        #expect(try await receiver.projects().isEmpty)
        await cloud.setFeedHidden(false)
        await cloud.setPageSize(1)
        let failedPage = await cloud.requestedTokens.count + 2
        await cloud.failPageRequest(failedPage, with: .retryable())
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(receiver, cloud) }
        #expect(try await phase(receiver) == .joining)
        #expect(try await receiver.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox") } == 1)
        let local = try await receiver.createProject(name: "Receiver-only while joining")
        try receiver.pool.close()
        let joined = try ArcStore(path: receiver.path)
        try await enrollment(joined, cloud).beginJoin()
        try await sync(joined, cloud)
        #expect(try await phase(joined) == .joined)
        #expect(await cloud.requestedTokens[failedPage] == FakeTrackerSyncTransport.token(1))
        #expect(await cloud.saved == snapshot)
        #expect(await cloud.assetDownloads == 0)
        #expect(try await joined.project(id: local.id).name == local.name)
        let joinedParent = try await joined.ticket(id: parent.id)
        #expect(joinedParent.identifier == "FIC-37" && joinedParent.title == "Original title")
        #expect(joinedParent.description == imageReference && joinedParent.milestoneId == milestone.id)
        #expect(try await joined.ticket(id: child.id).parentId == parent.id)
        #expect(try await joined.comments(ticketId: parent.id).first { $0.id == reply.id }?.parentId == comment.id)
        #expect(try await joined.labels(ticketId: parent.id).map(\.id) == [label.id])
        #expect(try await joined.relations(ticketId: parent.id).related.map(\.id) == [child.id])
        let attachments = try await joined.attachments(ticketId: parent.id)
        #expect(Set(attachments.map(\.id)) == Set([file.id, link.id, removedFile.id]))
        let joinedFile = try #require(attachments.first { $0.id == file.id })
        #expect(joinedFile.asset == TrackerSyncAsset(data: bytes) && joinedFile.path == nil)
        #expect(joinedFile.url == "https://uploads.linear.app/fixture/image.png")
        #expect(try await joined.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM import_record") } == 0)
        let downloaded = try await TrackerSyncAttachments(store: joined).file(id: file.id, transport: cloud)
        #expect(try Data(contentsOf: downloaded) == bytes)

        try await sync(seeded, cloud)
        try await sync(joined, cloud)
        #expect(try await joined.ticket(id: parent.id).title == "Queued edit")
        #expect(try await joined.attachments(ticketId: parent.id).allSatisfy { $0.id != removedFile.id })
        #expect(await cloud.storedCounter?.highWater == 4)
        #expect(try await joined.resolveTicket("ARC-4").title == "Queued new ticket")
        let oldSeedRecord = try #require(snapshot.first { $0.key == parentKey })
        await cloud.replayInFeed(oldSeedRecord)
        try await sync(seeded, cloud)
        #expect(try await seeded.ticket(id: parent.id).title == "Queued edit")
        #expect(try await seeded.project(id: local.id).name == local.name)
    }

    @Test func deletedNumbersInitializeCounterEvenWhenSeedContainsNoTickets() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "No live tickets")
        try await source.deleteTicket(id: source.task("Deleted ARC-1", in: project).id)
        try await enrollment(source, cloud).beginSeed()
        try await sync(source, cloud)
        #expect(await cloud.storedSeed?.isComplete == true)
        #expect(await cloud.storedCounter?.highWater == 1)
        #expect(await cloud.saved.map(\.key.kind) == [.project])
        try await enrollment(receiver, cloud).beginJoin()
        try await sync(receiver, cloud)
        let ticket = try await receiver.task("First joiner ticket", in: project)
        try await sync(receiver, cloud)
        #expect(try await receiver.ticket(id: ticket.id).identifier == "ARC-2")
    }

    @Test func incompleteAssetStaysPendingUntilRestoredAndConfirmed() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "Missing file")
        let ticket = try await source.task("Needs attachment", in: project)
        let file = try await source.addFile(ticketId: ticket.id, data: Data([7]), filename: "required.txt")
        let localFile = try #require(source.fileURL(for: file))
        try FileManager.default.removeItem(at: localFile)
        try await enrollment(source, cloud).beginSeed()
        await #expect(throws: ArcError.conflict("Cannot seed required.txt: no readable local bytes. Restore the file and resume seeding.")) {
            try await sync(source, cloud)
        }
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(await cloud.storedRecord(for: .init(kind: .attachment, id: file.id)) == nil)
        await #expect(throws: ArcError.self) { try await enrollment(receiver, cloud).beginJoin() }
        try Data([7]).write(to: localFile)
        await cloud.failNextAssetUpload(afterCommit: true)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(source, cloud) }
        #expect(await cloud.storedSeed?.isComplete == false)
        try source.pool.close()
        let reopened = try ArcStore(path: source.path)
        try await sync(reopened, cloud)
        #expect(await cloud.storedSeed?.isComplete == true)
        #expect(await cloud.assetCreates == 1)
        #expect(await cloud.assetConfirmations == 2)
        try await enrollment(receiver, cloud).beginJoin()
        try await sync(receiver, cloud)
        #expect(try await receiver.attachments(ticketId: ticket.id).first?.asset == TrackerSyncAsset(data: Data([7])))
    }

    @Test func seedRejectsAnInvalidGraphAndCannotPublishAnUnacknowledgedRecord() async throws {
        let source = try makeStore()
        let cloud = makeCloud()
        let first = try await source.createProject(name: "First")
        let second = try await source.createProject(name: "Second")
        let parent = try await source.task("Parent", in: first)
        let unrelated = try await source.task("Wrong project", in: second)
        let milestone = try await source.createMilestone(projectId: first.id, name: "First project only")
        try await source.write { db in
            try db.execute(sql: "UPDATE ticket SET milestone_id = ? WHERE id = ?", arguments: [milestone.id, unrelated.id])
        }
        await #expect(throws: ArcError.self) { try await enrollment(source, cloud).beginSeed() }
        #expect(try await source.trackerSyncScope() == nil)
        #expect(await cloud.storedSeed == nil)
        try await source.write { db in
            try db.execute(sql: "UPDATE ticket SET milestone_id = NULL WHERE id = ?", arguments: [unrelated.id])
        }
        try await enrollment(source, cloud).beginSeed()
        let key = TrackerSyncStorage.Key(kind: .ticket, id: parent.id)
        await cloud.beforeSaving(key) { _ = await cloud.publish(key, fields: nil) }
        await #expect(throws: TrackerSyncTransportError.conditionalConflict) { try await sync(source, cloud) }
        await #expect(throws: ArcError.self) { try await sync(source, cloud) }
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(try await phase(source) == .seeding)
    }

    @Test func joinKeepsDeferredRecordsPendingAfterTheMarkerArrives() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "Dependency")
        let ticket = try await source.task("Needs project", in: project)
        try await enrollment(source, cloud).beginSeed()
        try await sync(source, cloud)
        let projectRecord = try #require(await cloud.storedRecord(for: .init(kind: .project, id: project.id)))
        await cloud.omitFeedRevisions([projectRecord.revision])
        try await enrollment(receiver, cloud).beginJoin()
        await #expect(throws: ArcError.self) { try await sync(receiver, cloud) }
        #expect(try await phase(receiver) == .joining)
        #expect(try await receiver.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox WHERE apply_blocked = 0") } == 1)
        await cloud.omitFeedRevisions([])
        await cloud.replayInFeed(projectRecord)
        try await sync(receiver, cloud)
        #expect(try await phase(receiver) == .joined)
        #expect(try await receiver.ticket(id: ticket.id).title == ticket.title)
    }

    @Test func enrollmentRefusesPreviewUnrelatedAndProductionDatabases() async throws {
        let cloud = makeCloud()
        let seed = try makeStore()
        try await enrollment(seed, cloud).beginSeed()
        try await sync(seed, cloud)
        let unrelated = try makeStore()
        let project = try await unrelated.createProject(name: "Do not overwrite")
        await #expect(throws: ArcError.self) { try await enrollment(unrelated, cloud).beginJoin() }
        #expect(try await unrelated.project(id: project.id).name == project.name)
        #expect(try await unrelated.trackerSyncScope() == nil)
        let preview = try makeStore()
        try await preview.bindTicketSyncPreview(to: "preview fixture")
        await #expect(throws: ArcError.self) { try await enrollment(preview, cloud).beginJoin() }
        await #expect(throws: ArcError.self) { try await enrollment(preview, cloud).beginSeed() }
        #expect(try await preview.trackerSyncScope() == nil)
        let joined = try makeStore()
        try await enrollment(joined, cloud).beginJoin()
        let otherCloud = makeCloud()
        await #expect(throws: ArcError.self) { try await enrollment(joined, otherCloud).beginJoin() }
        await #expect(throws: ArcError.self) { try await sync(joined, otherCloud) }
        #expect(try await joined.trackerSyncScope() == cloud.scope)
        let production = makeCloud(environment: "Production")
        await #expect(throws: ArcError.self) { try await enrollment(unrelated, production).beginSeed() }
        #expect(try await unrelated.trackerSyncScope() == nil)
        #expect(await production.storedSeed == nil)
    }

    @Test func joinChecksEmptinessAgainAfterTheRemoteMarkerRead() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        try await enrollment(source, cloud).beginSeed()
        try await sync(source, cloud)
        await cloud.beforeReadingSeed {
            let otherWriter = try ArcStore(path: receiver.path)
            _ = try await otherWriter.createProject(name: "Created while waiting for CloudKit")
        }
        await #expect(throws: ArcError.self) { try await enrollment(receiver, cloud).beginJoin() }
        #expect(try await receiver.projects().map(\.name) == ["Created while waiting for CloudKit"])
        #expect(try await receiver.trackerSyncScope() == nil)
        #expect(try await phase(receiver) == nil)
    }

    private func makeCloud(environment: String = "Development") -> FakeTrackerSyncTransport {
        .init(scope: .init(trackerID: UUID(), container: "test-container", environment: environment, account: "test-account"))
    }

    private func enrollment(_ store: ArcStore, _ cloud: FakeTrackerSyncTransport) -> TrackerSyncEnrollment {
        .init(store: store, transport: cloud)
    }

    private func sync(_ store: ArcStore, _ cloud: FakeTrackerSyncTransport) async throws {
        try await TrackerSyncWorker(store: store, transport: cloud).syncOnce()
    }

    private func phase(_ store: ArcStore) async throws -> TrackerSyncEnrollmentStorage.Phase? {
        try await store.read { try TrackerSyncEnrollmentStorage.state($0)?.phase }
    }
}
