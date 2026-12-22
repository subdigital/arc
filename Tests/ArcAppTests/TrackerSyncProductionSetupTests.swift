import CloudKit
import Foundation
import Testing

@testable import ArcApp
@testable import ArcCore
@testable import ArcSync
@testable import ArcUI

@Suite struct TrackerSyncProductionSetupTests {
    @Test func legacyZonesAreDiscoveredButMissingIncompleteAndAmbiguousMarkersBlock() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.source("local")
        let localProject = try await source.store.createProject(name: "Never merge this", ticketPrefix: "ARC")
        let legacyID = UUID()
        let legacySeed = UUID()
        await fixture.cloud.putZone(legacyID, seedID: legacySeed, complete: false)
        guard case .blocked = try await fixture.discover(source) else {
            Issue.record("Incomplete seed was offered")
            return
        }
        await fixture.cloud.putZone(legacyID, seedID: legacySeed)
        guard case .download(let offer) = try await fixture.discover(source) else {
            Issue.record("Legacy seed was hidden")
            return
        }

        let second = UUID()
        let lease = TrackerSyncFence().lease()
        await fixture.cloud.putZone(second, seedID: nil)
        guard case .blocked = try await fixture.discover(source) else {
            Issue.record("Missing marker was ignored")
            return
        }
        await #expect(throws: ArcError.self) {
            try await fixture.setup.download(offer, separatelyFrom: source, lease: lease)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.setup.peerRoot.path))
        await fixture.cloud.putZone(second, seedID: UUID(), complete: false)
        guard case .blocked = try await fixture.discover(source) else {
            Issue.record("Incomplete competing seed was ignored")
            return
        }
        await fixture.cloud.putZone(second, seedID: UUID())
        guard case .blocked = try await fixture.discover(source) else {
            Issue.record("Selected one of two completed seeds")
            return
        }
        await fixture.cloud.removeZone(second)

        let peer = try await fixture.setup.download(offer, separatelyFrom: source, lease: lease)
        #expect(peer.store.path != source.store.path)
        #expect(peer.store.attachmentsDirectory != source.store.attachmentsDirectory)
        #expect(try await source.store.projects().map(\.id) == [localProject.id])
        #expect(try await source.store.trackerSyncScope() == nil)
        let reopened = try TrackerSyncProductionStore(path: peer.store.path, container: peer.container)
        let scope = try #require(try await reopened.store.trackerSyncScope())
        #expect(scope.trackerID == legacyID)
        #expect(scope.account == Fixture.account)
        await fixture.cloud.setCatalogFailure(true)
        #expect(try await fixture.discover(reopened) == .bound(scope))
    }

    @Test func twoMacsRaceForOneConditionalClaimWithoutBindingTheLoser() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let macA = try fixture.source("Mac A")
        let macB = try fixture.source("Mac B")
        let confirmationA = try await fixture.prepare(macA)
        let confirmationB = try await fixture.prepare(macB)
        await fixture.cloud.forceClaimRace()
        async let a: Bool = fixture.tryConfirm(confirmationA, from: macA)
        async let b: Bool = fixture.tryConfirm(confirmationB, from: macB)
        let (wonA, wonB) = await (a, b)
        #expect(wonA != wonB)
        #expect(await fixture.cloud.claimAttempts == 2)
        #expect(await fixture.cloud.acceptedClaims == 1)
        let winner = wonA ? macA : macB
        let loser = wonA ? macB : macA
        #expect(try await winner.store.trackerSyncScope()?.trackerID == TrackerSyncProductionStore.guidedTrackerID)
        #expect(try await loser.store.trackerSyncScope() == nil)
        #expect(await fixture.cloud.seed(TrackerSyncProductionStore.guidedTrackerID) == nil)
        let local = try await loser.store.createProject(name: "Local work remains available", ticketPrefix: "ARC")
        let ticket = try await loser.store.createTicket(NewTicket(title: "Still local", projectId: local.id))
        #expect(ticket.identifier == "ARC-1")
        guard case .blocked = try await fixture.discover(loser) else {
            Issue.record("Losing Mac was offered an upload or join")
            return
        }
    }

    @Test func lostClaimResponseResumesOnlyForOriginalAccountAndSameClaimAfterFreshBackup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.source("source")
        let confirmation = try await fixture.prepare(original)
        await fixture.cloud.loseNextResponse()
        await #expect(throws: TrackerSyncTransportError.self) {
            try await fixture.setup.confirmUpload(confirmation, from: original, lease: TrackerSyncFence().lease())
        }
        #expect(try await original.store.trackerSyncScope() == nil)
        let claim = try #require(try await original.pendingGuidedClaim())
        #expect(await fixture.cloud.claim == claim.id)
        let project = try await original.store.createProject(
            name: "Issue references after the lost response", ticketPrefix: "ARC")
        let one = try await original.store.createTicket(NewTicket(title: "One", projectId: project.id))
        let two = try await original.store.createTicket(NewTicket(title: "Two", projectId: project.id))
        #expect([one.identifier, two.identifier] == ["ARC-1", "ARC-2"])
        let reopened = try TrackerSyncProductionStore(path: original.store.path, container: original.container)
        await fixture.cloud.switchAccount(to: "replacement")
        await #expect(throws: CloudKitTrackerSyncTransport.AccountError.mismatch) {
            try await fixture.discover(reopened)
        }
        #expect(try await reopened.pendingGuidedClaim() == claim)
        await fixture.cloud.switchAccount(to: Fixture.account)
        await #expect(throws: ArcError.self) {
            try await fixture.setup.confirmUpload(confirmation, from: reopened, lease: TrackerSyncFence().lease())
        }
        let fresh = try await fixture.prepare(reopened)
        let clone = try fixture.restoreCopy(of: fresh.backup, as: "Unbound backup copy")
        let cloneError = await #expect(throws: ArcError.self) { try await fixture.discover(clone) }
        #expect(cloneError?.message.contains("original database file") == true)
        let cloneTicket = try await clone.store.createTicket(
            NewTicket(title: "Still local on the copy", projectId: project.id))
        #expect(cloneTicket.identifier == "ARC-3")
        try await fixture.setup.confirmUpload(fresh, from: reopened, lease: TrackerSyncFence().lease())
        #expect(await fixture.cloud.claimAttempts == 1)
        #expect(try await reopened.pendingGuidedClaim() == nil)
        #expect(try await reopened.store.trackerSyncScope() == claim.scope)
        let enrollment = try await reopened.store.pool.read { try TrackerSyncEnrollmentStorage.state($0) }
        #expect(enrollment?.seedID == claim.id)
        #expect(enrollment?.highWater == 2)
        let inProgressBackup = try await fixture.setup.makeBackup(reopened.store)
        let inProgressClone = try fixture.restoreCopy(of: inProgressBackup, as: "In-progress backup copy")
        await #expect(throws: ArcError.self) { try await fixture.discover(inProgressClone) }
        #expect(try await inProgressClone.store.ticket(id: one.id).title == one.title)
        #expect(try await fixture.discover(reopened) == .bound(claim.scope))
    }

    @Test func inconclusiveCatalogAndDifferentSourceOrChangedFilesInvalidateConfirmation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.source("source")
        let other = try fixture.source("other")
        let project = try await source.store.createProject(name: "Files", ticketPrefix: "ARC")
        let ticket = try await source.store.createTicket(NewTicket(title: "One", projectId: project.id))
        let file = try await source.store.addFile(ticketId: ticket.id, data: Data([1, 2]), filename: "Fixture.bin")
        let original = try #require(source.store.fileURL(for: file))
        let receipt = try await fixture.prepare(source)
        let lease = TrackerSyncFence().lease()
        await #expect(throws: ArcError.self) {
            try await fixture.setup.confirmUpload(receipt, from: other, lease: lease)
        }
        await fixture.cloud.setCatalogFailure(true)
        await #expect(throws: TrackerSyncTransportError.self) {
            try await fixture.setup.confirmUpload(receipt, from: source, lease: lease)
        }
        await fixture.cloud.setCatalogFailure(false)
        try Data([2, 1]).write(to: original)
        await #expect(throws: ArcError.self) {
            try await fixture.setup.confirmUpload(receipt, from: source, lease: lease)
        }
        let refreshed = try await fixture.prepare(source)
        let copy = refreshed.backup.attachments.appendingPathComponent(try #require(file.path))
        try Data([8, 9]).write(to: copy)
        await #expect(throws: ArcError.self) {
            try await fixture.setup.confirmUpload(refreshed, from: source, lease: lease)
        }
        #expect(await fixture.cloud.claimAttempts == 0)
        #expect(try await source.pendingGuidedClaim() == nil)
        #expect(try await other.pendingGuidedClaim() == nil)
    }

    @Test func accountChangeDuringDiscoveryDiscardsLateCatalog() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.source("source")
        let fence = TrackerSyncFence()
        let lease = fence.lease()
        let gate = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let setup = fixture.setup
        await fixture.cloud.holdCatalog(started: started.continuation, until: gate.stream)
        let read = Task { try await setup.discover(for: source, lease: lease) }
        var signal = started.stream.makeAsyncIterator()
        await signal.next()
        await fixture.cloud.switchAccount(to: "replacement")
        fence.invalidate(accountNotification: true)
        await fixture.cloud.switchAccount(to: Fixture.account)
        gate.continuation.finish()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(await fixture.cloud.claimAttempts == 0)
        #expect(try await source.store.trackerSyncScope() == nil)
    }

    @Test func claimRecordIdentityIsNeverClassifiedAsCounterOrSeed() {
        let claim = "arc-guided-upload-claim"
        let counter = "arc-number-counter"
        let type = "ArcTrackerCounterV1"
        let transport = CloudKitTrackerSyncTransport.self
        #expect(transport.seedRecordRole(receiptName: claim, recordName: claim, recordType: type) == .claim)
        #expect(transport.seedRecordRole(receiptName: counter, recordName: claim, recordType: type) == .claim)
        #expect(transport.seedRecordRole(receiptName: claim, recordName: counter, recordType: type) == .claim)
        #expect(transport.seedRecordRole(receiptName: counter, recordName: counter, recordType: type) == .counter)
    }

    @Test func catalogMatchesOnlyCanonicalProductionUUIDZonesInBoundAccount() throws {
        let id = UUID()
        let account = Fixture.account
        let name = TrackerSyncProductionUI.zoneName(for: id)
        let noise = ["ArcTrackerProductionSmoke-\(id)", "ArcTrackerDevelopment-\(id)", "ArcPreview-foo"].map {
            CKRecordZone.ID(zoneName: $0, ownerName: CKCurrentUserDefaultName)
        }
        let legacy = CKRecordZone.ID(zoneName: name, ownerName: CKCurrentUserDefaultName)
        #expect(try CloudKitTrackerSyncTransport.productionTrackerIDs(in: noise + [legacy], account: account) == [id])
        #expect(throws: CloudKitTrackerSyncTransport.AccountError.mismatch) {
            try CloudKitTrackerSyncTransport.productionTrackerIDs(
                in: [.init(zoneName: name, ownerName: "another account")], account: account)
        }
        #expect(throws: ArcError.self) {
            try CloudKitTrackerSyncTransport.productionTrackerIDs(
                in: [.init(zoneName: "ArcTrackerProduction-malformed", ownerName: account)], account: account)
        }
    }

    private struct Fixture {
        static let account = "original"
        static let container = "test.container"
        let directory: URL
        let cloud = FakeProductionCloud()
        var setup: TrackerSyncProductionSetup {
            let backup = directory.appendingPathComponent("Backups", isDirectory: true)
            return .init(
                account: { _ in await cloud.account },
                makeTransport: { scope, _ in FakeTransport(scope: scope, cloud: cloud) },
                makeBackup: { try TrackerSyncLocalBackup.create(for: $0, in: backup) },
                peerRoot: directory.appendingPathComponent("Peers", isDirectory: true))
        }

        init() throws {
            directory = URL.cachesDirectory.appendingPathComponent("arc-guided-tests-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        func source(_ name: String) throws -> TrackerSyncProductionStore {
            let store = try ArcStore(path: directory.appendingPathComponent("\(name)/arc.sqlite").path)
            return try TrackerSyncProductionStore(path: store.path, container: Self.container)
        }

        func restoreCopy(of receipt: TrackerSyncLocalBackup.Receipt, as name: String) throws
            -> TrackerSyncProductionStore
        {
            let root = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let copy = root.appendingPathComponent("arc.sqlite")
            try FileManager.default.copyItem(at: receipt.database, to: copy)
            return try TrackerSyncProductionStore(path: copy.path, container: Self.container)
        }

        func discover(_ source: TrackerSyncProductionStore) async throws -> TrackerSyncProductionSetup.Route {
            try await setup.discover(for: source, lease: TrackerSyncFence().lease())
        }

        func prepare(_ source: TrackerSyncProductionStore) async throws -> TrackerSyncProductionSetup.UploadConfirmation
        {
            guard case .upload(let offer) = try await discover(source) else {
                throw ArcError.conflict("Expected an upload offer in the fixture")
            }
            return try await setup.prepareUpload(offer, from: source, lease: TrackerSyncFence().lease())
        }

        func tryConfirm(
            _ confirmation: TrackerSyncProductionSetup.UploadConfirmation, from source: TrackerSyncProductionStore
        ) async -> Bool {
            do {
                try await setup.confirmUpload(confirmation, from: source, lease: TrackerSyncFence().lease())
                return true
            } catch is ArcError {
                return false
            } catch {
                Issue.record("Unexpected confirmation failure: \(error)")
                return false
            }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private actor FakeProductionCloud {
        private struct Zone { var seed: TrackerSyncRemoteSeed? }
        private var zones: [UUID: Zone] = [:]
        private var catalogFailure = false
        private var loseResponse = false
        private var race = false
        private var heldCatalog: (started: AsyncStream<Void>.Continuation, gate: AsyncStream<Void>)?
        private(set) var account = Fixture.account
        private(set) var claim: UUID?
        private(set) var claimAttempts = 0
        private(set) var acceptedClaims = 0

        func putZone(_ tracker: UUID, seedID: UUID?, complete: Bool = true) {
            zones[tracker] = .init(
                seed: seedID.map { .init(id: $0, counter: .init(highWater: 0, revision: "seed"), isComplete: complete) }
            )
        }
        func removeZone(_ tracker: UUID) { zones[tracker] = nil }
        func seed(_ tracker: UUID) -> TrackerSyncRemoteSeed? { zones[tracker]?.seed }
        func provision(_ tracker: UUID) { if zones[tracker] == nil { putZone(tracker, seedID: nil) } }
        func setCatalogFailure(_ fail: Bool) { catalogFailure = fail }
        func holdCatalog(started: AsyncStream<Void>.Continuation, until gate: AsyncStream<Void>) {
            heldCatalog = (started, gate)
        }
        func catalog() async throws -> [UUID] {
            if catalogFailure { throw TrackerSyncTransportError.retryable() }
            if let heldCatalog {
                self.heldCatalog = nil
                heldCatalog.started.yield()
                for await _ in heldCatalog.gate {}
            }
            return Array(zones.keys)
        }
        func switchAccount(to account: String) { self.account = account }
        func loseNextResponse() { loseResponse = true }
        func forceClaimRace() { race = true }
        func reserve(_ id: UUID) async throws -> UUID {
            claimAttempts += 1
            if race {
                let deadline = ContinuousClock.now + .seconds(5)
                while claimAttempts < 2 {
                    guard ContinuousClock.now < deadline else {
                        throw ArcError.conflict("Timed out waiting for the competing fixture claim")
                    }
                    try await Task.sleep(for: .milliseconds(2))
                }
            }
            guard claim == nil else { throw TrackerSyncTransportError.conditionalConflict }
            claim = id
            acceptedClaims += 1
            if loseResponse {
                loseResponse = false
                throw TrackerSyncTransportError.retryable()
            }
            return id
        }
    }

    private struct FakeTransport: TrackerSyncProductionSetupTransport {
        let scope: TrackerSyncScope
        let cloud: FakeProductionCloud
        func validateAccount() async throws {
            guard await cloud.account == scope.account else { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
        }
        func productionTrackerIDs() async throws -> [UUID] { try await cloud.catalog() }
        func guidedClaim() async -> UUID? { await cloud.claim }
        func createGuidedClaim(_ id: UUID) async throws -> UUID { try await cloud.reserve(id) }
        func checkUnseededGuidedZone() async throws {
            guard await seed() == nil else { throw ArcError.conflict("Already seeded") }
        }
        func provisionSeedZone() async { await cloud.provision(scope.trackerID) }
        func seed() async -> TrackerSyncRemoteSeed? { await cloud.seed(scope.trackerID) }
        func counter() async -> TrackerSyncCounter? { await seed()?.counter }
        func changes(since token: Data?) throws -> TrackerSyncPage { throw unexpected() }
        func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key]) throws -> TrackerSyncSeedBatch { throw unexpected() }
        func createSeedRecords(_ bodies: [TrackerSyncStorage.Key: TrackerSyncRecordBody]) throws -> TrackerSyncSeedBatch
        { throw unexpected() }
        func record(for key: TrackerSyncStorage.Key) throws -> TrackerSyncRecord? { throw unexpected() }
        func save(
            _ body: TrackerSyncRecordBody, for key: TrackerSyncStorage.Key, expectedRevision: String?,
            advancing: TrackerSyncCounterAdvance?
        ) throws -> TrackerSyncRecord { throw unexpected() }
        func reserveSeed(id: UUID, highWater: Int) throws -> TrackerSyncRemoteSeed { throw unexpected() }
        func completeSeed(_ seed: TrackerSyncRemoteSeed) throws -> TrackerSyncRemoteSeed { throw unexpected() }
        func confirmAsset(_ asset: TrackerSyncAsset, data: Data) throws { throw unexpected() }
        func downloadAsset(_ asset: TrackerSyncAsset) throws -> Data? { throw unexpected() }
        private func unexpected() -> ArcError {
            Issue.record("Setup must not exchange tracker data")
            return .conflict("Unexpected setup operation")
        }
    }
}
