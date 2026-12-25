import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite(.timeLimit(.minutes(1))) struct TrackerSyncEnrollmentTests {
    @Test func completeFrozenGraphResumesBothRolesAndKeepsConcurrentWritesQueued() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "Imported project", ticketPrefix: "ARC")
        let parent = try await source.task("Original title", in: project)
        let child = try await source.child("Child", of: parent)
        let deleted = try await source.task("Previously issued ARC-3", in: project)
        try await source.deleteTicket(id: deleted.id)
        let milestone = try await source.createMilestone(projectId: project.id, name: "Milestone")
        let comment = try await source.addComment(ticketId: parent.id, body: "Parent comment", author: .user)
        let reply = try await source.addComment(
            ticketId: parent.id, body: "Reply", author: .agent, parentId: comment.id)
        let label = try #require(try await source.addLabel(ticketId: parent.id, name: "Work").first)
        let link = try await source.addLink(ticketId: parent.id, title: "Link", url: "https://example.invalid/")
        _ = try await source.addRelation(from: parent.id, to: child.id, type: .related)
        let bytes = Data([1, 4, 9])
        let file = try await source.addFile(
            ticketId: parent.id, data: bytes, filename: "image.png",
            sourceURL: "https://uploads.linear.app/fixture/image.png?signature=synthetic")
        let removedFile = try await source.addFile(ticketId: parent.id, data: Data([2, 8]), filename: "removed.txt")
        let removedFileURL = try #require(source.fileURL(for: removedFile))
        let imageReference = "![Image](\(try #require(file.referenceURL).absoluteString))"
        _ = try await source.updateTicket(
            id: parent.id, TicketPatch(description: imageReference, milestoneId: .set(milestone.id)))
        try await source.write { db in
            try db.execute(
                sql: "UPDATE ticket SET prefix = 'FIC', number = 37, external_id = 'linear:issue:fixture' WHERE id = ?",
                arguments: [parent.id])
            try db.execute(
                sql: "UPDATE attachment SET external_id = 'linear:file:fixture' WHERE id = ?", arguments: [file.id])
            try db.execute(
                sql: "INSERT INTO import_record VALUES ('linear:issue:fixture', 'ticket', ?, 'local-only', 1)",
                arguments: [parent.id])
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
            let otherWriter = try ArcStore(path: source.path, numberWait: .milliseconds(50))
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
        let local = try await receiver.createProject(name: "Receiver-only while joining", ticketPrefix: "ARC")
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
        #expect(await cloud.storedCounter?.highWater == 53)
        #expect(try await joined.resolveTicket("ARC-4").title == "Queued new ticket")
        let oldSeedRecord = try #require(snapshot.first { $0.key == parentKey })
        await cloud.replayInFeed(oldSeedRecord)
        try await sync(seeded, cloud)
        #expect(try await seeded.ticket(id: parent.id).title == "Queued edit")
        #expect(try await seeded.project(id: local.id).name == local.name)
    }

    @Test func seedUsesBoundedMetadataBatchesAndReportsDurableProgress() async throws {
        let (source, cloud, keys) = try await seedFixture(ticketCount: 60)
        let probe = SeedRunProbe()
        let upload = runSeed(source, cloud, observing: probe)
        await #expect(throws: CancellationError.self) { try await upload.value }

        let calls = await cloud.seedLookupCalls
        #expect(calls.map(\.count) == [25, 25, 11])
        #expect(calls.flatMap { $0 } == keys)
        #expect(await cloud.seedCreateCalls == calls.map(Set.init))
        #expect(await cloud.pointReads == 0)
        #expect(await cloud.pointSaves == 0)
        #expect(try await source.read { try TrackerSyncEnrollmentStorage.seedRecordCounts($0).acknowledged } == 61)
        #expect(await cloud.storedSeed?.isComplete == true)
        let expectedProgress = [0, 25, 50, 61].map { TrackerSyncWorker.Work.uploadingSeed(acknowledged: $0, total: 61) }
        #expect(await probe.work == [.preparingUpload] + expectedProgress + [.finishingUpload])
    }

    @Test func seedCommitsKnownBatchReceiptsDespitePartialFailureAndHonorsLongestRetryAfter() async throws {
        let (source, cloud, keys) = try await seedFixture()
        await cloud.loseReplySaving(keys[1])
        await cloud.failNextSeedCreateRequest(.retryable(retryAfter: 11))
        for (index, delay) in [(2, 3.0), (3, 17.0), (4, Double.infinity)] {
            await cloud.beforeSaving(keys[index]) { throw TrackerSyncTransportError.retryable(retryAfter: delay) }
        }
        let probe = SeedRunProbe()
        let upload = runSeed(source, cloud, observing: probe)
        await #expect(throws: CancellationError.self) { try await upload.value }
        #expect(await probe.delays == [.seconds(17)])
        #expect(await cloud.seedCreateCalls == [Set(keys)])
        #expect(await Set(cloud.saved.map(\.key)) == Set(Array(keys.prefix(2)) + Array(keys.dropFirst(5))))
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(try await source.read { try TrackerSyncEnrollmentStorage.seedRecordCounts($0).acknowledged } == 10)

        let seedID = try #require(await cloud.storedSeed?.id)
        try source.pool.close()
        let reopened = try ArcStore(path: source.path)
        let resumeProbe = SeedRunProbe()
        let resume = runSeed(reopened, cloud, observing: resumeProbe)
        await #expect(throws: CancellationError.self) { try await resume.value }
        #expect(try await phase(reopened) == .seeded)
        #expect(await cloud.storedSeed?.isComplete == true)
        #expect(await cloud.seedLookupCalls == [keys, Array(keys[1...4])])
        #expect(await cloud.seedCreateCalls == [Set(keys), Set(keys[2...4])])
        #expect(await cloud.saved.count == keys.count)
        #expect(await cloud.saved.allSatisfy { $0.body.operationID == seedID })
        let expectedProgress = [10, 11, 14].map { TrackerSyncWorker.Work.uploadingSeed(acknowledged: $0, total: 14) }
        #expect(await resumeProbe.work == [.preparingUpload] + expectedProgress + [.finishingUpload])
    }

    @Test func seedRefetchesAfterWholeLostReplyAndDoesNotCreateOnMissingOrFailedLookup() async throws {
        let (source, cloud, keys) = try await seedFixture()
        await cloud.beforeSaving(keys[3]) { throw TrackerSyncTransportError.retryable() }
        await cloud.loseNextSeedCreateReply(.retryable())
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(source, cloud) }
        #expect(try await source.read { try TrackerSyncEnrollmentStorage.seedRecordCounts($0).acknowledged } == 0)
        #expect(await cloud.saved.count == keys.count - 1)
        try source.pool.close()
        let reopened = try ArcStore(path: source.path)
        await cloud.omitSeedLookup(for: keys[1])
        await cloud.failSeedLookup(for: keys[2], error: .retryable(retryAfter: 8))
        await #expect(throws: TrackerSyncTransportError.retryable(retryAfter: 8)) { try await sync(reopened, cloud) }
        #expect(try await reopened.read { try TrackerSyncEnrollmentStorage.seedRecordCounts($0).acknowledged } == 11)
        #expect(await cloud.seedCreateCalls == [Set(keys)])
        #expect(await cloud.storedSeed?.isComplete == false)

        try await sync(reopened, cloud)
        #expect(await cloud.seedLookupCalls == [keys, keys, Array(keys[1...3])])
        #expect(await cloud.seedCreateCalls == [Set(keys), [keys[3]]])
        #expect(await cloud.saved.count == keys.count)
        #expect(await cloud.storedSeed?.isComplete == true)
    }

    @Test(arguments: [false, true], [false, true])
    func seedRejectsLateBatchReceipts(afterCreate: Bool, invalidateFence: Bool) async throws {
        let (source, cloud, keys) = try await seedFixture()
        let fence = TrackerSyncFence()
        let worker = TrackerSyncWorker(store: source, transport: cloud, lease: fence.lease())
        let invalidate: @Sendable () async -> Void = {
            if invalidateFence { fence.invalidate() } else { await cloud.setAccountMatches(false) }
        }
        if afterCreate {
            await cloud.afterNextSeedCreate(invalidate)
        } else {
            await cloud.afterNextSeedLookup(invalidate)
        }
        if invalidateFence {
            await #expect(throws: CancellationError.self) { try await worker.syncOnce() }
        } else {
            await #expect(throws: FakeTrackerSyncTransport.accountMismatch) { try await worker.syncOnce() }
        }
        #expect(await cloud.seedCreateCalls == (afterCreate ? [Set(keys)] : []))
        #expect(await cloud.saved.count == (afterCreate ? keys.count : 0))
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(try await source.read { try TrackerSyncEnrollmentStorage.seedRecordCounts($0).acknowledged } == 0)
        await cloud.setAccountMatches(true)
        try await sync(source, cloud)
        #expect(await cloud.seedCreateCalls == [Set(keys)])
        #expect(try await phase(source) == .seeded)
    }

    @Test func seedCancellationAfterBatchCommitLeavesLateReceiptsUnacknowledged() async throws {
        let (source, cloud, keys) = try await seedFixture()
        let gate = SeedSaveGate()
        await cloud.afterNextSeedCreate { await gate.wait() }
        let upload = Task { try await sync(source, cloud) }
        defer {
            upload.cancel()
            gate.release()
        }
        try await waitForSeed { await cloud.saved.count == keys.count }
        upload.cancel()
        gate.release()
        await #expect(throws: CancellationError.self) { try await upload.value }
        #expect(try await source.read { try TrackerSyncEnrollmentStorage.seedRecordCounts($0).acknowledged } == 0)
        #expect(await cloud.storedSeed?.isComplete == false)
    }

    @Test func seedReplenishesAtMostTwelveAssetConfirmationsBeforePublishingMetadata() async throws {
        let source = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "With attachments", ticketPrefix: "ARC")
        let ticket = try await source.task("Files", in: project)
        var gates: [TrackerSyncAsset: SeedSaveGate] = [:]
        for byte in 1...14 as ClosedRange<UInt8> {
            let data = Data([byte])
            _ = try await source.addFile(ticketId: ticket.id, data: data, filename: "fixture-\(byte).txt")
            let asset = TrackerSyncAsset(data: data)
            let gate = SeedSaveGate()
            gates[asset] = gate
            await cloud.beforeConfirming(asset) { await gate.wait() }
        }
        try await enrollment(source, cloud).beginSeed()
        await cloud.afterNextSeedLookup {
            let confirmed = try? await source.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracker_sync_seed_snapshot WHERE asset_confirmed = 1")
            }
            #expect(confirmed == 14)
        }

        let upload = Task { try await sync(source, cloud) }
        defer {
            upload.cancel()
            for gate in gates.values {
                gate.release()
            }
        }
        try await waitForSeed { await cloud.attemptedAssets.count >= 12 }
        #expect(await cloud.attemptedAssets.count == 12)
        #expect(await cloud.seedLookupCalls.isEmpty)
        let first = try #require(await cloud.attemptedAssets.first)
        let firstGate = try #require(gates[first])
        firstGate.release()
        try await waitForSeed { await cloud.attemptedAssets.count >= 13 }
        #expect(await cloud.seedCreateCalls.isEmpty)
        for gate in gates.values {
            gate.release()
        }
        try await upload.value
        #expect(await cloud.peakConcurrentAssetConfirmations == 12)
        #expect(await cloud.assetCreates == 14)
        #expect(await cloud.seedCreateCalls.map(\.count) == [16])
        #expect(await cloud.storedSeed?.isComplete == true)
    }

    @Test func deletedNumbersInitializeCounterEvenWhenSeedContainsNoTickets() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "No live tickets", ticketPrefix: "ARC")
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
        let project = try await source.createProject(name: "Missing file", ticketPrefix: "ARC")
        let ticket = try await source.task("Needs attachment", in: project)
        let bytes = Data([7])
        let asset = TrackerSyncAsset(data: bytes)
        let file = try await source.addFile(ticketId: ticket.id, data: bytes, filename: "required.txt")
        let fileKey = TrackerSyncStorage.Key(kind: .attachment, id: file.id)
        let localFile = try #require(source.fileURL(for: file))
        try FileManager.default.removeItem(at: localFile)
        try await enrollment(source, cloud).beginSeed()
        await #expect(
            throws: ArcError.conflict(
                "Cannot seed required.txt: no readable local bytes. Restore the file and resume seeding.")
        ) {
            try await sync(source, cloud)
        }
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(await !cloud.saveAttempts.contains(fileKey))
        await #expect(throws: ArcError.self) { try await enrollment(receiver, cloud).beginJoin() }
        try bytes.write(to: localFile)
        await cloud.failNextAssetUpload(afterCommit: true)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(source, cloud) }
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(await !cloud.saveAttempts.contains(fileKey))
        try source.pool.close()
        let reopened = try ArcStore(path: source.path)
        await cloud.beforeSaving(fileKey) {
            let persisted = try await reopened.read { db in
                try Bool.fetchOne(
                    db, sql: "SELECT asset_confirmed FROM tracker_sync_seed_snapshot WHERE entity_id = ?",
                    arguments: [file.id])
            }
            #expect(persisted == true)
            #expect(try await cloud.downloadAsset(asset) == bytes)
        }
        await cloud.loseReplySaving(fileKey)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(reopened, cloud) }
        #expect(await cloud.storedSeed?.isComplete == false)
        try reopened.pool.close()
        let resumed = try ArcStore(path: source.path)
        try await sync(resumed, cloud)
        #expect(await cloud.storedSeed?.isComplete == true)
        #expect(await cloud.assetCreates == 1)
        #expect(await cloud.assetConfirmations == 2)
        #expect(await cloud.saveAttempts.filter { $0 == fileKey }.count == 1)
        try await enrollment(receiver, cloud).beginJoin()
        try await sync(receiver, cloud)
        #expect(try await receiver.attachments(ticketId: ticket.id).first?.asset == asset)
    }

    @Test func seedRejectsAnInvalidGraphAndCannotPublishAnUnacknowledgedRecord() async throws {
        let source = try makeStore()
        let cloud = makeCloud()
        let first = try await source.createProject(name: "First", ticketPrefix: "ARC")
        let second = try await source.createProject(name: "Second", ticketPrefix: "ARC")
        let parent = try await source.task("Parent", in: first)
        let unrelated = try await source.task("Wrong project", in: second)
        let milestone = try await source.createMilestone(projectId: first.id, name: "First project only")
        try await source.write { db in
            try db.execute(
                sql: "UPDATE ticket SET milestone_id = ? WHERE id = ?", arguments: [milestone.id, unrelated.id])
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
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(source, cloud) }
        await #expect(throws: ArcError.self) { try await sync(source, cloud) }
        #expect(await cloud.storedSeed?.isComplete == false)
        #expect(try await phase(source) == .seeding)
        #expect(await cloud.storedRecord(for: key)?.body.fields == nil)
        #expect(await cloud.seedCreateCalls.count == 1)
    }

    @Test func joinKeepsDeferredRecordsPendingAfterTheMarkerArrives() async throws {
        let source = try makeStore()
        let receiver = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "Dependency", ticketPrefix: "ARC")
        let ticket = try await source.task("Needs project", in: project)
        try await enrollment(source, cloud).beginSeed()
        try await sync(source, cloud)
        let projectRecord = try #require(await cloud.storedRecord(for: .init(kind: .project, id: project.id)))
        await cloud.omitFeedRevisions([projectRecord.revision])
        try await enrollment(receiver, cloud).beginJoin()
        await #expect(throws: ArcError.self) { try await sync(receiver, cloud) }
        #expect(try await phase(receiver) == .joining)
        #expect(
            try await receiver.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracker_sync_inbox WHERE apply_blocked = 0")
            } == 1)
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
        let project = try await unrelated.createProject(name: "Do not overwrite", ticketPrefix: "ARC")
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
            _ = try await otherWriter.createProject(name: "Created while waiting for CloudKit", ticketPrefix: "ARC")
        }
        await #expect(throws: ArcError.self) { try await enrollment(receiver, cloud).beginJoin() }
        #expect(try await receiver.projects().map(\.name) == ["Created while waiting for CloudKit"])
        #expect(try await receiver.trackerSyncScope() == nil)
        #expect(try await phase(receiver) == nil)
    }

    private func seedFixture(ticketCount: Int = 13) async throws -> (
        ArcStore, FakeTrackerSyncTransport, [TrackerSyncStorage.Key]
    ) {
        let source = try makeStore()
        let cloud = makeCloud()
        let project = try await source.createProject(name: "Seed dependencies", ticketPrefix: "ARC")
        for number in 1...ticketCount { try await source.task("Ticket \(number)", in: project) }
        try await enrollment(source, cloud).beginSeed()
        let keys = try await source.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM tracker_sync_seed_snapshot ORDER BY ordinal")
                .map(TrackerSyncEnrollmentStorage.Snapshot.init).map(\.key)
        }
        try #require(keys.count == ticketCount + 1 && keys.first?.kind == .project)
        return (source, cloud, keys)
    }

    private func runSeed(_ store: ArcStore, _ cloud: FakeTrackerSyncTransport, observing probe: SeedRunProbe) -> Task<
        Void, any Error
    > {
        Task {
            try await TrackerSyncWorker(store: store, transport: cloud).run(
                sleep: { try await probe.stop(after: $0) }, onStatus: { await probe.record($0) }
            )
        }
    }

    private func waitForSeed(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for seed uploads")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeCloud(environment: String = "Development") -> FakeTrackerSyncTransport {
        .init(
            scope: .init(
                trackerID: UUID(), container: "test-container", environment: environment, account: "test-account"))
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

private struct SeedSaveGate: Sendable {
    private let events = AsyncStream<Void>.makeStream()

    func wait() async { for await _ in events.stream {} }
    func release() { events.continuation.finish() }
}

private actor SeedRunProbe {
    private(set) var work: [TrackerSyncWorker.Work] = []
    private(set) var delays: [Duration] = []

    func record(_ status: TrackerSyncWorker.Status) {
        if case .working(let phase) = status { work.append(phase) }
    }

    func stop(after delay: Duration) throws {
        delays.append(delay)
        throw CancellationError()
    }
}
