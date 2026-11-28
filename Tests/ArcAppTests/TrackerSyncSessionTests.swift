import ArcCore
import CloudKit
import Foundation
import GRDB
import Testing
@testable import ArcApp

@MainActor
@Suite struct TrackerSyncSessionTests {
    @Test func explicitSeedAndJoinUseEnrollmentAndManualPauseSurvivesRelaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.store("source")
        let receiver = try fixture.store("receiver")
        let seed = fixture.session(source)
        seed.start()
        defer { seed.stop() }
        try await until { seed.canEnroll }
        #expect(seed.status == .off)
        #expect(await fixture.cloud.validationCount == 0)
        let project = try await source.createProject(name: "Synthetic source")
        let frozen = try await source.createTicket(NewTicket(title: "Frozen seed", projectId: project.id))
        #expect(frozen.identifier == "ARC-1")
        seed.enroll(as: .seed)
        try await until { seed.status == .active && seed.attachmentAccess != nil }
        #expect(try await source.trackerSyncScope() == fixture.scope)
        #expect(await fixture.cloud.seed?.isComplete == true)
        seed.setPaused(true)
        try await until { seed.isManuallyPaused && !seed.isChangingPause }
        #expect(seed.status == .paused && seed.attachmentAccess == nil)
        let pending = try await source.createTicket(NewTicket(title: "Paused edit", projectId: project.id))
        #expect(pending.identifier == "TEMP-1")
        seed.stop()

        let restarted = fixture.session(try ArcStore(path: source.path))
        restarted.start()
        defer { restarted.stop() }
        try await until { restarted.isBound && restarted.isManuallyPaused }
        #expect(restarted.status == .paused)
        #expect(await fixture.cloud.savedRecord(pending.id, account: fixture.scope.account) == nil)

        let join = fixture.session(receiver)
        join.start()
        defer { join.stop() }
        try await until { join.canEnroll }
        join.enroll(as: .joiner)
        try await until { join.status == .active && join.attachmentAccess != nil }
        #expect(try await receiver.ticket(id: frozen.id).title == frozen.title)
        #expect(try await receiver.trackerSyncScope() == fixture.scope)

        restarted.setPaused(false)
        try await until { restarted.status == .active && restarted.attachmentAccess != nil }
        try await until { try await source.ticket(id: pending.id).identifier == "ARC-2" }
        try await until { (try? await receiver.ticket(id: pending.id))?.identifier == "ARC-2" }
    }

    @Test(arguments: [false, true])
    func accountSwitchDuringUploadDoesNotCrossScopeOrAcknowledgeOldData(afterCommit: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store("origin")
        let session = fixture.session(store)
        session.start()
        defer { session.stop() }
        try await until { session.canEnroll }
        session.enroll(as: .seed)
        try await until { session.status == .active && session.attachmentAccess != nil }

        let project = try await store.createProject(name: "Original account")
        try await until { await fixture.cloud.savedRecord(project.id, account: fixture.scope.account) != nil }
        let upload = Gate()
        defer { upload.release() }
        await fixture.cloud.holdNextTicket(behind: upload, afterCommit: afterCommit)
        let ticket = try await store.createTicket(NewTicket(title: "Queued only for original", projectId: project.id))
        try await until { await fixture.cloud.uploadWaiting }
        await fixture.changeAccount(to: "replacement")
        // Wait for the notification handler's task cancellation before letting the fake network finish.
        try await until { session.attachmentAccess == nil }
        upload.release()
        try await until { session.status == .attention && session.detail.contains("account changed") }
        #expect(await fixture.cloud.uploadWasCancelled)
        #expect(await fixture.cloud.savedRecord(ticket.id, account: "replacement") == nil)
        #expect((await fixture.cloud.savedRecord(ticket.id, account: fixture.scope.account) != nil) == afterCommit)
        #expect(await fixture.cloud.requestedAccounts == [fixture.scope.account])
        #expect(try await queued(ticket.id, in: store))
        #expect(try await store.ticket(id: ticket.id).identifier == "TEMP-1")
        #expect(try await store.trackerSyncScope() == fixture.scope)

        await fixture.changeAccount(to: nil)
        try await until { session.status == .paused && session.detail.contains("Sign in") }
        let separateLocalWriter = try ArcStore(path: store.path)
        let offline = try await separateLocalWriter.createTicket(NewTicket(title: "Writable signed out", projectId: project.id))
        #expect(offline.identifier == "TEMP-2")

        await fixture.changeAccount(to: fixture.scope.account)
        try await until { try await store.ticket(id: offline.id).identifier == "ARC-2" }
        try await until { session.status == .active && session.attachmentAccess != nil }
        #expect(try await !queued(ticket.id, in: store))
        #expect(try await store.ticket(id: ticket.id).identifier == "ARC-1")
        #expect(await fixture.cloud.acceptedSaves(for: ticket.id) == 1)
    }

    @Test func accountNotificationFencesLateAttachmentEvenWhenOriginalAccountReturns() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.store("source")
        let receiver = try fixture.store("receiver")
        let seed = fixture.session(source)
        seed.start()
        defer { seed.stop() }
        try await until { seed.canEnroll }
        let project = try await source.createProject(name: "File fixtures")
        let ticket = try await source.createTicket(NewTicket(title: "Synthetic", projectId: project.id))
        let bytes = Data([1, 2, 3])
        let file = try await source.addFile(ticketId: ticket.id, data: bytes, filename: "fixture.png")
        seed.enroll(as: .seed)
        try await until { seed.status == .active && seed.attachmentAccess != nil }
        seed.stop()

        let join = fixture.session(receiver)
        join.start()
        defer { join.stop() }
        try await until { join.canEnroll }
        join.enroll(as: .joiner)
        try await until { join.status == .active && join.attachmentAccess != nil }
        let access = try #require(join.attachmentAccess)
        let download = Gate()
        defer { download.release() }
        await fixture.cloud.holdNextDownload(behind: download)
        let files = TrackerSyncAttachments(store: receiver)
        let opening = Task { try await files.file(id: file.id, transport: access.transport, lease: access.lease) }
        try await until { await fixture.cloud.downloadWaiting }
        await fixture.changeAccount(to: "replacement")
        try await until { join.status == .attention }
        #expect(join.attachmentAccess == nil)
        await #expect(throws: ArcError.self) { try await files.file(id: file.id) }
        await fixture.changeAccount(to: fixture.scope.account)
        try await until { join.status == .active && join.attachmentAccess != nil }
        download.release()
        await #expect(throws: CancellationError.self) { try await opening.value }
        let metadata = try #require(try await receiver.attachments(ticketId: ticket.id).first)
        #expect(receiver.fileURL(for: metadata) == nil)
        let fresh = try #require(join.attachmentAccess)
        let url = try await files.file(id: file.id, transport: fresh.transport, lease: fresh.lease)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try await files.file(id: file.id) == url)
        #expect(await fixture.cloud.requestedAccounts == [fixture.scope.account])
    }

    @Test func localAppModelKeepsNormalAllocationAndLocalAttachmentsWithoutEnrollment() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store("local")
        let app = AppModel(store: store)
        #expect(app.trackerSync == nil)
        let project = try await store.createProject(name: "Local fixture")
        let ticket = try await store.createTicket(NewTicket(title: "Local task", projectId: project.id))
        #expect(ticket.identifier == "ARC-1")
        #expect(try await store.trackerSyncScope() == nil)
        let bytes = Data([0, 8, 9])
        let file = try await store.addFile(ticketId: ticket.id, data: bytes, filename: "fixture.png")
        let reference = try #require(file.referenceURL)
        if case .loaded(let data) = await app.markdownAttachmentResolver(reference.absoluteString) {
            #expect(data == bytes)
        } else {
            Issue.record("Local Markdown attachment should resolve without a sync session.")
        }
    }

    private func until(_ predicate: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !predicate() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for sync state")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func queued(_ id: String, in store: ArcStore) async throws -> Bool {
        try await store.pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM tracker_sync_outbox WHERE entity_id = ?)", arguments: [id]) == true
        }
    }

    private struct Fixture {
        let directory: URL
        let scope = TrackerSyncScope(trackerID: UUID(), container: "test.container", environment: "Development", account: "original")
        let cloud = FakeCloud()
        let notifications = NotificationCenter()

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        func store(_ name: String) throws -> ArcStore {
            try ArcStore(path: directory.appendingPathComponent("\(name)/tracker.sqlite").path)
        }

        @MainActor func session(_ store: ArcStore) -> TrackerSyncSession {
            let cloud = cloud
            return TrackerSyncSession(store: store, configuration: .init(
                trackerID: scope.trackerID, container: scope.container, account: { try await cloud.currentAccount() },
                makeTransport: { scope, lease in FakeTransport(scope: scope, cloud: cloud, lease: lease) }
            ), notifications: notifications, pollInterval: .milliseconds(25))
        }

        func changeAccount(to account: String?) async {
            await cloud.changeAccount(to: account)
            notifications.post(name: .CKAccountChanged, object: nil)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private struct Gate: Sendable {
        private let channel = AsyncStream<Void>.makeStream()
        func release() { channel.continuation.finish() }
        func wait() async {
            // A continuation models a reply that can arrive even after its caller is cancelled.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                Task.detached {
                    for await _ in channel.stream {}
                    continuation.resume()
                }
            }
        }
    }

    private struct FakeTransport: TrackerSyncEnrollmentTransport, TrackerSyncAssetTransport {
        let scope: TrackerSyncScope
        let cloud: FakeCloud
        let lease: TrackerSyncFence.Lease

        func validateAccount() async throws { try await cloud.validate(scope.account) }
        func changes(since token: Data?) async -> TrackerSyncPage { await cloud.page(account: scope.account) }
        func record(for key: TrackerSyncStorage.Key) async -> TrackerSyncRecord? { await cloud.savedRecord(key.id, account: scope.account) }
        func counter() async -> TrackerSyncCounter? { await cloud.seed?.counter }
        func seed() async -> TrackerSyncRemoteSeed? { await cloud.seed }
        func reserveSeed(id: UUID, highWater: Int) async -> TrackerSyncRemoteSeed { await cloud.setSeed(id: id, highWater: highWater, complete: false) }
        func completeSeed(_ seed: TrackerSyncRemoteSeed) async -> TrackerSyncRemoteSeed {
            await cloud.setSeed(id: seed.id, highWater: seed.counter.highWater, complete: true)
        }
        func save(_ body: TrackerSyncRecordBody, for key: TrackerSyncStorage.Key, expectedRevision: String?, advancing counter: TrackerSyncCounterAdvance?) async throws -> TrackerSyncRecord {
            try await cloud.save(body, key: key, expected: expectedRevision, advance: counter, owner: scope.account, lease: lease)
        }
        func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async { await cloud.setAsset(asset, data: data) }
        func downloadAsset(_ asset: TrackerSyncAsset) async -> Data? { await cloud.download(asset, owner: scope.account) }
    }

    private actor FakeCloud {
        private var account: String? = "original"
        private var records: [String: [String: TrackerSyncRecord]] = [:]
        private var writes: [String: Int] = [:]
        private var assets: [TrackerSyncAsset: Data] = [:]
        private var heldWrite: (gate: Gate, afterCommit: Bool)?
        private var heldDownload: Gate?
        private(set) var seed: TrackerSyncRemoteSeed?
        private(set) var validationCount = 0
        private(set) var uploadWaiting = false
        private(set) var uploadWasCancelled = false
        private(set) var downloadWaiting = false
        private(set) var requestedAccounts: Set<String> = []

        func currentAccount() throws -> String {
            guard let account else { throw CloudKitTrackerSyncTransport.AccountError.unavailable }
            return account
        }
        func changeAccount(to account: String?) { self.account = account }
        func validate(_ owner: String) throws {
            validationCount += 1
            requestedAccounts.insert(owner)
            guard try currentAccount() == owner else { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
        }
        func page(account: String) -> TrackerSyncPage {
            .init(records: (records[account] ?? [:]).values.map { $0 }, token: Data([1]), moreComing: false,
                  containsCounter: seed != nil, completedSeedID: seed?.isComplete == true ? seed?.id : nil)
        }
        func setSeed(id: UUID, highWater: Int, complete: Bool) -> TrackerSyncRemoteSeed {
            let marker = TrackerSyncRemoteSeed(id: id, counter: .init(highWater: highWater, revision: UUID().uuidString), isComplete: complete)
            seed = marker
            return marker
        }
        func holdNextTicket(behind gate: Gate, afterCommit: Bool) { heldWrite = (gate, afterCommit) }
        func savedRecord(_ id: String, account: String) -> TrackerSyncRecord? { records[account]?[id] }
        func acceptedSaves(for id: String) -> Int { writes[id, default: 0] }

        func save(_ body: TrackerSyncRecordBody, key: TrackerSyncStorage.Key, expected: String?, advance: TrackerSyncCounterAdvance?, owner: String, lease: TrackerSyncFence.Lease) async throws -> TrackerSyncRecord {
            let hold = key.kind == .ticket ? heldWrite : nil
            if hold != nil { heldWrite = nil }
            if let hold, !hold.afterCommit {
                uploadWaiting = true
                await hold.gate.wait()
                uploadWasCancelled = Task.isCancelled
            }
            try lease.check()
            try validate(owner)
            guard records[owner]?[key.id]?.revision == expected else { throw TrackerSyncTransportError.conditionalConflict }
            if let advance, let seed {
                _ = setSeed(id: seed.id, highWater: advance.highWater, complete: seed.isComplete)
            }
            let record = TrackerSyncRecord(key: key, revision: UUID().uuidString, body: body)
            records[owner, default: [:]][key.id] = record
            writes[key.id, default: 0] += 1
            if let hold, hold.afterCommit {
                uploadWaiting = true
                await hold.gate.wait()
                uploadWasCancelled = Task.isCancelled
            }
            return record
        }

        func setAsset(_ asset: TrackerSyncAsset, data: Data) { assets[asset] = data }
        func holdNextDownload(behind gate: Gate) { heldDownload = gate }
        func download(_ asset: TrackerSyncAsset, owner: String) async -> Data? {
            requestedAccounts.insert(owner)
            if let gate = heldDownload {
                heldDownload = nil
                downloadWaiting = true
                await gate.wait()
            }
            return assets[asset]
        }
    }
}
