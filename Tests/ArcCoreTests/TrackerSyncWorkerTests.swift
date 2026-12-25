import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite(.timeLimit(.minutes(1))) struct TrackerSyncWorkerTests {
    private let scope = TrackerSyncScope(
        trackerID: UUID(), container: "example.container", environment: "Development", account: "fixture")

    @Test func firstAssignmentUsesDeletedHighWaterAndKeepsLocalAliasAndExistingKeys() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "Seed project", ticketPrefix: "ARC")
        let existing = try await store.task("Issued", in: project)
        let deleted = try await store.task("Deleted", in: project)
        try await store.deleteTicket(id: deleted.id)
        try await store.setSyncTrackerIDForTesting(scope.trackerID)
        _ = try await store.updateTicket(id: existing.id, TicketPatch(title: "Still issued"))
        let ticket = try await store.task("Unnumbered", in: project)
        let importedID = UUID().uuidString
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at, external_id)
                    VALUES (?, 'TEMP', 29, ?, 'Imported', 'todo', 0, 0, 1, 1, 'linear-id');
                    """, arguments: [importedID, project.id])
        }
        let cloud = FakeTrackerSyncTransport(scope: scope)
        let worker = TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true)
        try await worker.syncOnce()

        #expect(try await store.resolveTicket(ticket.identifier).id == ticket.id)
        #expect(try await store.ticket(id: ticket.id).identifier == "ARC-3")
        #expect(try await store.ticket(id: existing.id).identifier == "ARC-1")
        #expect(await cloud.storedCounter?.highWater == 3)
        let saved = await cloud.storedRecord(for: ticketKey(ticket.id))
        #expect(saved?.body.fields?.contains("\"reference\":{\"prefix\":\"ARC\",\"number\":3}") == true)
        #expect(saved?.body.fields?.contains("TEMP") == false)
        let imported = await cloud.storedRecord(for: ticketKey(importedID))
        #expect(imported?.body.fields?.contains("\"reference\":{\"prefix\":\"TEMP\",\"number\":29}") == true)
        #expect(imported?.body.assignedArcNumber == nil)
        #expect(try await pending(in: store).isEmpty)

        try await store.deleteTicket(id: existing.id)
        try await worker.syncOnce()
        let legacyTombstone = try #require(await cloud.storedRecord(for: ticketKey(existing.id)))
        #expect(legacyTombstone.body.fields == nil && legacyTombstone.body.assignedArcNumber == 1)
        #expect(await cloud.storedCounter?.highWater == 53)
    }

    @Test func concurrentInitialCounterCreatesRetryWithoutDuplicateNumbers() async throws {
        let first = try await enrolledStore()
        let second = try await enrolledStore()
        let firstTicket = try await makeTicket(in: first)
        let secondTicket = try await makeTicket(in: second, projectName: "Other project")
        let cloud = FakeTrackerSyncTransport(scope: scope)
        let gate = WorkerGate()
        await cloud.beforeSaving(ticketKey(firstTicket.id)) { await gate.pause() }
        await cloud.beforeSaving(ticketKey(secondTicket.id)) { await gate.pause() }

        // Two attempts against a missing counter model a race on the seed-only conditional create.
        async let firstRun: Void = TrackerSyncWorker(store: first, transport: cloud, allowInitialCounterCreation: true)
            .syncOnce()
        async let secondRun: Void = TrackerSyncWorker(
            store: second, transport: cloud, allowInitialCounterCreation: true
        ).syncOnce()
        await gate.waitForArrivals(2)
        await gate.release()
        _ = try await (firstRun, secondRun)

        #expect(await cloud.counterConflicts == 1)
        let firstRecord = await cloud.storedRecord(for: ticketKey(firstTicket.id))
        let secondRecord = await cloud.storedRecord(for: ticketKey(secondTicket.id))
        #expect(Set([firstRecord?.body.assignedArcNumber, secondRecord?.body.assignedArcNumber]) == [1, 2])
        #expect(await cloud.storedCounter?.highWater == 2)
        #expect(try await pending(in: first).isEmpty)
        #expect(try await pending(in: second).isEmpty)
    }

    @Test func joinWaitsForCounterAndSeedNeverRecreatesAnObservedCounter() async throws {
        let seed = try await enrolledStore()
        let join = try await enrolledStore()
        let seedTicket = try await makeTicket(in: seed)
        let joinTicket = try await makeTicket(in: join, projectName: "Join project")
        let cloud = FakeTrackerSyncTransport(scope: scope)
        let joinWorker = TrackerSyncWorker(store: join, transport: cloud)
        let seedWorker = TrackerSyncWorker(store: seed, transport: cloud, allowInitialCounterCreation: true)
        try await joinWorker.syncOnce()
        #expect(await cloud.storedCounter == nil)
        #expect(try await pending(in: join).map(\.key) == [ticketKey(joinTicket.id)])
        try await seedWorker.syncOnce()
        try await joinWorker.syncOnce()
        #expect(try await seed.ticket(id: seedTicket.id).identifier == "ARC-1")
        #expect(try await join.ticket(id: joinTicket.id).identifier == "ARC-2")

        await cloud.removeCounter()
        let queued = try await seed.createTicket(NewTicket(title: "Queued", projectId: seedTicket.projectId))
        try seed.pool.close()
        let reopened = try ArcStore(path: seed.path)
        try await TrackerSyncWorker(store: reopened, transport: cloud, allowInitialCounterCreation: true).syncOnce()
        #expect(await cloud.storedCounter == nil)
        #expect(await cloud.storedRecord(for: ticketKey(queued.id)) == nil)
        #expect(try await pending(in: reopened).map(\.key) == [ticketKey(queued.id)])
    }

    @Test func lostAssignmentReplyAfterRestartUsesUUIDLookupAndKeepsNewerEdit() async throws {
        let store = try await enrolledStore()
        let ticket = try await makeTicket(in: store)
        let key = ticketKey(ticket.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.beforeSaving(key) {
            let writer = try ArcStore(path: store.path)
            _ = try await writer.updateTicket(id: ticket.id, TicketPatch(title: "Newer while uploading"))
        }
        await cloud.loseReplySaving(key)
        let worker = TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await worker.syncOnce() }
        let pendingBeforeRestart = try #require(try await pending(in: store).first)
        #expect(try await store.ticket(id: ticket.id).identifier == ticket.identifier)
        #expect(try await baseline(in: store, for: key) == nil)

        try store.pool.close()
        let reopened = try ArcStore(path: store.path)
        // The change feed may lag behind a successful write; the record lookup must still recover it.
        await cloud.setFeedHidden(true)
        let restarted = TrackerSyncWorker(store: reopened, transport: cloud)
        try await restarted.syncOnce()
        #expect(try await reopened.ticket(id: ticket.id).identifier == "ARC-1")
        let afterAck = try #require(try await pending(in: reopened).first)
        #expect(afterAck.generation == pendingBeforeRestart.generation)
        #expect(afterAck.fields?.contains("Newer while uploading") == true)
        #expect(afterAck.fields?.contains("\"prefix\":\"ARC\",\"number\":1") == true)
        #expect(await cloud.saved.filter { $0.key == key }.count == 1)

        try await restarted.syncOnce()
        #expect(await cloud.storedRecord(for: key)?.body.fields?.contains("Newer while uploading") == true)
        #expect(await cloud.storedCounter?.highWater == 51)
        #expect(try await pending(in: reopened).isEmpty)
        // Both own revisions may arrive late, after the local baseline has moved ahead.
        await cloud.setFeedHidden(false)
        try await restarted.syncOnce()
        #expect(try await inboxRevisions(in: reopened).isEmpty)
    }

    @Test func successfulReplyClearsOnlyTheGenerationSent() async throws {
        let store = try await enrolledStore()
        let project = try await store.createProject(name: "Original", ticketPrefix: "ARC")
        let key = projectKey(project.id)
        let first = try #require(try await pending(in: store).first)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.beforeSaving(key) {
            let writer = try ArcStore(path: store.path)
            _ = try await writer.updateProject(id: project.id, description: "Newer while uploading")
        }
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        try await worker.syncOnce()
        #expect(try await baseline(in: store, for: key)?.fields == first.fields)
        let newer = try #require(try await pending(in: store).first)
        #expect(newer.key == key && newer.generation > first.generation)
        #expect(newer.fields?.contains("Newer while uploading") == true)
        try await worker.syncOnce()
        #expect(try await pending(in: store).isEmpty)
        #expect(await cloud.storedRecord(for: key)?.body.fields == newer.fields)
    }

    @Test func assignmentLostOnTheWireAndSupersededRemainsRecoverableFromInbox() async throws {
        let store = try await enrolledStore()
        let ticket = try await makeTicket(in: store)
        let key = ticketKey(ticket.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.loseReplySaving(key)
        let worker = TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await worker.syncOnce() }
        let accepted = try #require(await cloud.storedRecord(for: key))
        _ = try await store.updateTicket(id: ticket.id, TicketPatch(title: "Newer draft"))
        let competingFields = try replacingField(try #require(accepted.body.fields), "title", with: "Other side")
        let competing = await cloud.publish(key, fields: competingFields, assignedArcNumber: 1)
        try await worker.syncOnce()
        #expect(try await store.ticket(id: ticket.id).identifier == "ARC-1")
        #expect(try await store.ticket(id: ticket.id).title == "Other side")
        #expect(try await inboxRevisions(in: store).isEmpty)
        #expect(try await baseline(in: store, for: key)?.revision == competing.revision)
        #expect(try await pending(in: store).isEmpty)
        #expect(try await conflicts(in: store, for: key) == [#"{"title":"Newer draft"}"#])
        #expect(await cloud.saved.filter { $0.key == key }.count == 1)
    }

    @Test func coalescedLostAssignmentAppliesNewerTombstoneAndRetainsIssuedNumber() async throws {
        let store = try await enrolledStore()
        let ticket = try await makeTicket(in: store)
        let key = ticketKey(ticket.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.loseReplySaving(key)
        let worker = TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await worker.syncOnce() }
        _ = try await store.updateTicket(id: ticket.id, TicketPatch(title: "Still pending"))
        let tombstone = await cloud.publish(key, fields: nil, assignedArcNumber: 1)
        await cloud.setFeedHidden(true)
        try store.pool.close()

        let reopened = try ArcStore(path: store.path)
        let restarted = TrackerSyncWorker(store: reopened, transport: cloud)
        try await restarted.syncOnce()
        await #expect(throws: ArcError.notFound("Ticket TEMP-1 not found.")) {
            try await reopened.resolveTicket(ticket.identifier)
        }
        #expect(try await reopened.pool.read { try ArcDatabase.arcTicketNumberHighWater($0) } == 1)
        #expect(try await baseline(in: reopened, for: key) == .init(revision: tombstone.revision, fields: nil))
        #expect(try await pending(in: reopened).isEmpty)
        #expect(try await conflicts(in: reopened, for: key).first?.contains("Still pending") == true)
        #expect(await cloud.saved.filter { $0.key == key }.count == 1)
        #expect(await cloud.storedCounter?.highWater == 51)
        await cloud.setFeedHidden(false)
        try await restarted.syncOnce()
        #expect(try await inboxRevisions(in: reopened).isEmpty)
    }

    @Test func deletionDuringAssignmentDoesNotRecreateTicketOrLoseTombstoneNumber() async throws {
        let store = try await enrolledStore()
        let ticket = try await makeTicket(in: store)
        let key = ticketKey(ticket.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.beforeSaving(key) { try await store.deleteTicket(id: ticket.id) }
        let worker = TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true)
        try await worker.syncOnce()
        await #expect(throws: ArcError.self) { _ = try await store.ticket(id: ticket.id) }
        let deletion = try #require(try await pending(in: store).first)
        #expect(deletion.key == key && deletion.fields == nil)
        try await worker.syncOnce()
        let remote = try #require(await cloud.storedRecord(for: key))
        #expect(remote.body.fields == nil && remote.body.assignedArcNumber == 1)
        #expect(try await pending(in: store).isEmpty)
        #expect(await cloud.storedCounter?.highWater == 51)
    }

    @Test func deletingNeverUploadedTempTicketDoesNotConsumeNumber() async throws {
        let store = try await enrolledStore()
        let ticket = try await makeTicket(in: store)
        try await store.deleteTicket(id: ticket.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        try await TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true).syncOnce()
        let tombstone = try #require(await cloud.storedRecord(for: ticketKey(ticket.id)))
        #expect(tombstone.body.fields == nil && tombstone.body.assignedArcNumber == nil)
        #expect(await cloud.storedCounter == nil)
    }

    @Test func pagesCommitWithTheirTokenAndRestartAfterFailedPageWithoutSkippingRecords() async throws {
        let store = try await enrolledStore()
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.setPageSize(2)
        var revisions: [String] = []
        for index in 1...5 {
            let fields = index == 4 ? "[]" : cloudProjectFields(name: "Project \(index)")
            let record = await cloud.publish(projectKey(UUID().uuidString), fields: fields)
            revisions.append(record.revision)
        }
        await #expect(throws: ArcError.self) {
            try await TrackerSyncWorker(store: store, transport: cloud).syncOnce()
        }
        #expect(try await storedToken(in: store) == FakeTrackerSyncTransport.token(2))
        #expect(try await inboxRevisions(in: store) == Array(revisions.prefix(2)))
        try store.pool.close()
        let reopened = try ArcStore(path: store.path)
        await cloud.replaceHistoryFields(at: 3, with: cloudProjectFields(name: "Project 4"))
        try await TrackerSyncWorker(store: reopened, transport: cloud).syncOnce()
        #expect(try await storedToken(in: reopened) == FakeTrackerSyncTransport.token(5))
        #expect(try await inboxRevisions(in: reopened).isEmpty)
        #expect(
            await cloud.requestedTokens == [
                nil, FakeTrackerSyncTransport.token(2), FakeTrackerSyncTransport.token(2),
                FakeTrackerSyncTransport.token(4),
            ])
        #expect(try await reopened.projects().map(\.name) == (1...5).map { "Project \($0)" })
        #expect(try await pending(in: reopened).isEmpty)
        #expect(await cloud.saved.isEmpty)
    }

    @Test func expiredTokenReplaysWithoutDuplicatingInboxOrClearingBlockedOutbox() async throws {
        let store = try await enrolledStore()
        let project = try await store.createProject(name: "Local", ticketPrefix: "ARC")
        let key = projectKey(project.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.setPageSize(1)
        let incoming = await cloud.publish(key, fields: #"{"name":"Cloud"}"#)
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        await #expect(throws: ArcError.self) { try await worker.syncOnce() }
        let queued = try await pending(in: store)
        #expect(queued.count == 1)

        await cloud.expire(FakeTrackerSyncTransport.token(1))
        let unrelated = UUID().uuidString
        _ = await cloud.publish(projectKey(unrelated), fields: cloudProjectFields(name: "Unrelated"))
        await #expect(throws: ArcError.self) { try await worker.syncOnce() }
        #expect(
            await cloud.requestedTokens == [
                nil, FakeTrackerSyncTransport.token(1), nil, FakeTrackerSyncTransport.token(1),
            ])
        #expect(try await inboxRevisions(in: store) == [incoming.revision])
        #expect(try await pending(in: store) == queued)
        #expect(try await baseline(in: store, for: key) == nil)
        #expect(try await store.project(id: project.id).name == project.name)
        #expect(try await store.project(id: unrelated).name == "Unrelated")
        #expect(await cloud.saved.isEmpty)
    }

    @Test func remoteTombstoneArrivingAfterPullWinsConditionalRace() async throws {
        let store = try await enrolledStore()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let key = projectKey(project.id)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        try await worker.syncOnce()
        _ = try await store.updateProject(id: project.id, description: "Stale local edit")
        await cloud.beforeSaving(key) { await cloud.publish(key, fields: nil) }
        try await worker.syncOnce()
        let tombstone = try #require(await cloud.storedRecord(for: key))
        #expect(tombstone.body.fields == nil)
        #expect(await cloud.saved.count == 1)
        await #expect(throws: ArcError.notFound("Project not found.")) { try await store.project(id: project.id) }
        try await worker.syncOnce()
        #expect(try await inboxRevisions(in: store).isEmpty)
        #expect(try await baseline(in: store, for: key) == .init(revision: tombstone.revision, fields: nil))
        #expect(try await pending(in: store).isEmpty)
        #expect(try await conflicts(in: store, for: key).first?.contains("Stale local edit") == true)
    }

    @Test func runnerHonorsRetryAfterAndResetsBackoffAfterSuccessfulPass() async throws {
        let store = try await enrolledStore()
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.failPageRequest(1, with: .retryable(retryAfter: 5))
        await cloud.failPageRequest(2, with: .retryable())
        await cloud.failPageRequest(4, with: .retryable())
        let delays = RecordedDelays()
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        await #expect(throws: CancellationError.self) {
            try await worker.run(pollInterval: .seconds(15)) { try await delays.record($0) }
        }
        #expect(await delays.values == [.seconds(5), .seconds(2), .seconds(15), .seconds(1)])
    }

    @Test func runnerBacksOffWhenAnotherProcessHoldsTheDatabase() async throws {
        let store = try await enrolledStore()
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.failPageRequest(1, throwing: ArcError.databaseBusy())
        await cloud.failPageRequest(2, throwing: ArcError.databaseBusy())
        await cloud.failPageRequest(4, throwing: ArcError.databaseBusy())
        let delays = RecordedDelays()
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        await #expect(throws: CancellationError.self) {
            try await worker.run(pollInterval: .seconds(15)) { try await delays.record($0) }
        }
        #expect(await delays.values == [.seconds(1), .seconds(2), .seconds(15), .seconds(1)])
    }

    @Test func runnerStopsOnErrorsThatNeedAPerson() async throws {
        let store = try await enrolledStore()
        let cloud = FakeTrackerSyncTransport(scope: scope)
        await cloud.failPageRequest(1, throwing: ArcError.conflict("Needs a person."))
        let delays = RecordedDelays()
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        await #expect(throws: ArcError.conflict("Needs a person.")) {
            try await worker.run(pollInterval: .seconds(15)) { try await delays.record($0) }
        }
        #expect(await delays.values.isEmpty)
    }

    @Test func databaseLockRejectsOverlappingWorkersAcrossStoreHandles() async throws {
        let store = try await enrolledStore()
        let second = try ArcStore(path: store.path)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        let gate = WorkerGate()
        await cloud.beforeNextPage { await gate.pause() }
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        let rival = TrackerSyncWorker(store: second, transport: cloud)
        async let pass: Void = worker.syncOnce()
        await gate.waitForArrivals(1)
        await #expect(throws: ArcError.conflict("A sync worker is already running for this database.")) {
            try await rival.syncOnce()
        }
        await gate.release()
        try await pass
        try await rival.syncOnce()
        #expect(await cloud.requestedTokens.count == 2)
    }

    @Test func refusesUnenrolledAndWrongScopeWithoutContactingTransport() async throws {
        let store = try makeStore()
        let cloud = FakeTrackerSyncTransport(scope: scope)
        let worker = TrackerSyncWorker(store: store, transport: cloud)
        await #expect(throws: ArcError.self) { try await worker.syncOnce() }
        #expect(await cloud.requestedTokens.isEmpty)
        try await store.setSyncTrackerIDForTesting(scope.trackerID)
        try await worker.syncOnce()

        let wrong = FakeTrackerSyncTransport(
            scope: .init(
                trackerID: scope.trackerID, container: scope.container, environment: scope.environment, account: "other"
            ))
        await #expect(throws: ArcError.self) { try await TrackerSyncWorker(store: store, transport: wrong).syncOnce() }
        #expect(await wrong.requestedTokens.isEmpty)
        #expect(try await storedToken(in: store) == FakeTrackerSyncTransport.token(0))
    }

    private func enrolledStore() async throws -> ArcStore {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting(scope.trackerID)
        return store
    }

    private func makeTicket(in store: ArcStore, projectName: String = "Project") async throws -> Ticket {
        let project = try await store.createProject(name: projectName, ticketPrefix: "ARC")
        return try await store.task("Unnumbered", in: project)
    }

    private func ticketKey(_ id: String) -> TrackerSyncStorage.Key { .init(kind: .ticket, id: id) }
    private func projectKey(_ id: String) -> TrackerSyncStorage.Key { .init(kind: .project, id: id) }

    private func pending(in store: ArcStore) async throws -> [TrackerSyncStorage.PendingChange] {
        try await store.read { try TrackerSyncStorage.pendingChanges($0) }
    }

    private func conflicts(in store: ArcStore, for key: TrackerSyncStorage.Key) async throws -> [String] {
        try await store.pool.read { db in
            try String.fetchAll(
                db, sql: "SELECT local_fields FROM tracker_sync_conflict WHERE entity_id = ? ORDER BY id",
                arguments: [key.id])
        }
    }

    private func storedToken(in store: ArcStore) async throws -> Data? {
        try await store.read { try Data.fetchOne($0, sql: "SELECT token FROM tracker_sync_exchange") }
    }

    private func inboxRevisions(in store: ArcStore) async throws -> [String] {
        try await store.read {
            try String.fetchAll($0, sql: "SELECT revision FROM tracker_sync_inbox ORDER BY sequence")
        }
    }

    private func baseline(in store: ArcStore, for key: TrackerSyncStorage.Key) async throws -> TrackerSyncStorage
        .Baseline?
    {
        try await store.read { try TrackerSyncStorage.baseline($0, for: key) }
    }
}

private actor WorkerGate {
    private var paused: [CheckedContinuation<Void, Never>] = []
    private var observer: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    func pause() async {
        await withCheckedContinuation { continuation in
            paused.append(continuation)
            if let observer, paused.count >= observer.count {
                self.observer = nil
                observer.continuation.resume()
            }
        }
    }

    func waitForArrivals(_ count: Int) async {
        guard paused.count < count else { return }
        await withCheckedContinuation { observer = (count, $0) }
    }

    func release() {
        for continuation in paused {
            continuation.resume()
        }
        paused.removeAll()
    }
}

private actor RecordedDelays {
    private(set) var values: [Duration] = []

    func record(_ duration: Duration) throws {
        values.append(duration)
        if values.count == 4 { throw CancellationError() }
    }
}

func cloudProjectFields(name: String) -> String {
    """
    {"name":"\(name)","nameKey":"\(name.lowercased())","description":"","color":"#000000","icon":null,
     "externalId":null,"archivedAt":null,"createdAt":1,"updatedAt":1}
    """
}

func replacingField(_ fields: String, _ key: String, with value: any Sendable) throws -> String {
    var object = try #require(JSONSerialization.jsonObject(with: Data(fields.utf8)) as? [String: Any])
    object[key] = value
    return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
