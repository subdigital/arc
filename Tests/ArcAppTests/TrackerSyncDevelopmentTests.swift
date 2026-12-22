import ArcCore
import CloudKit
import Foundation
import GRDB
import Testing

@testable import ArcApp
@testable import ArcSync
@testable import ArcUI

@Suite struct TrackerSyncDevelopmentTests {
    @Test func invocationRequiresExplicitDisposablePathWithoutPreview() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let arguments = [TrackerSyncDevelopment.flag, "create", scratch.id.uuidString]
        let pathKey = ArcDatabase.pathEnvironmentKey
        for environment in [
            [:], [pathKey: ""], [pathKey: "tracker.sqlite"],
            [pathKey: ArcDatabase.resolvePath(environment: [:])],
            [pathKey: scratch.path, "ARC_SYNC_PREVIEW_SESSION": ""],
        ] {
            #expect(throws: ArcError.self) {
                try TrackerSyncDevelopment.Invocation(arguments: arguments, environment: environment)
            }
        }
        #expect(throws: ArcError.self) {
            try TrackerSyncDevelopment.Invocation(
                arguments: [TrackerSyncDevelopment.flag, "sync", "not-a-uuid"],
                environment: [pathKey: scratch.path])
        }
        let invocation = try TrackerSyncDevelopment.Invocation(
            arguments: arguments, environment: [pathKey: scratch.path])
        #expect(invocation.zoneName == "ArcTrackerDevelopmentTest-\(scratch.id)")
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    @Test @MainActor func developmentUIRequiresExplicitScratchPathAndRejectsTestHostSigningBeforeCreatingStore() throws
    {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let args = [TrackerSyncDevelopmentUI.flag, scratch.id.uuidString]
        let environment = [ArcDatabase.pathEnvironmentKey: scratch.path]
        for rejected in [
            [:], [ArcDatabase.pathEnvironmentKey: ArcDatabase.resolvePath(environment: [:])],
            environment.merging(["ARC_SYNC_PREVIEW_SESSION": ""]) { _, new in new },
        ] {
            #expect(throws: ArcError.self) {
                try TrackerSyncDevelopmentUI.Invocation(arguments: args, environment: rejected)
            }
        }
        #expect(
            try TrackerSyncDevelopmentUI.Invocation(arguments: args, environment: environment).trackerID == scratch.id)
        #expect(throws: ArcError.self) { try TrackerSyncDevelopmentUI.open(arguments: args, environment: environment) }
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    @Test @MainActor func developmentOrderingTraceRequiresOptInWithoutBypassingSigning() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let args = [TrackerSyncDevelopmentUI.flag, scratch.id.uuidString]
        var environment = [ArcDatabase.pathEnvironmentKey: scratch.path]
        #expect(
            try TrackerSyncDevelopmentUI.Invocation(arguments: args, environment: environment).traceOrdering == false)
        environment["ARC_TRACKER_SYNC_TRACE_ORDERING"] = "0"
        #expect(
            try TrackerSyncDevelopmentUI.Invocation(arguments: args, environment: environment).traceOrdering == false)
        environment["ARC_TRACKER_SYNC_TRACE_ORDERING"] = "1"
        #if DEBUG
            #expect(try TrackerSyncDevelopmentUI.Invocation(arguments: args, environment: environment).traceOrdering)
        #else
            #expect(
                try TrackerSyncDevelopmentUI.Invocation(arguments: args, environment: environment).traceOrdering
                    == false)
        #endif
        #expect(throws: ArcError.self) { try TrackerSyncDevelopmentUI.open(arguments: args, environment: environment) }
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    @Test @MainActor func fullDevelopmentVerificationRejectsUnsignedHostBeforeCreatingStore() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let action = TrackerSyncFullDevelopment.Action.prepare
        let args = [TrackerSyncDevelopment.flag, action.rawValue, scratch.id.uuidString]
        await #expect(throws: ArcError.self) {
            try await TrackerSyncFullDevelopment.run(
                action, arguments: args, environment: [ArcDatabase.pathEnvironmentKey: scratch.path])
        }
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    @Test func developmentUIRefusesCopiedPreviewOrHeadlessStoreAndReopensOnlyItsOwnMarker() async throws {
        let scratch = try Scratch()
        let preview = try Scratch()
        let headless = try Scratch()
        defer {
            for store in [scratch, preview, headless] {
                store.remove()
            }
        }
        let scope = scratch.scope()
        let database = try scratch.database()
        let store = try database.openUIStore(container: scope.container)
        #expect(try database.openUIStore(container: scope.container).path == store.path)
        #expect(throws: ArcError.self) { try database.openUIStore(container: "wrong.container") }
        #expect(throws: ArcError.self) { try database.boundConfiguration(container: scope.container) }
        let lock = try database.lockUISession()
        #expect(throws: ArcError.self) { try database.lockUISession() }
        try lock.close()

        let legacyPreview = try ArcStore(path: preview.path)
        #expect(throws: ArcError.self) { try preview.database().openUIStore(container: scope.container) }
        try await legacyPreview.bindTicketSyncPreview(to: "preview")
        #expect(throws: ArcError.self) { try preview.database().openUIStore(container: scope.container) }
        try await headless.database().bindFreshStore(to: headless.scope(), role: .seed)
        #expect(throws: ArcError.self) { try headless.database().openUIStore(container: headless.scope().container) }
    }

    @Test func cloudKitZoneIDsArePinnedToTheBoundOwnerWithoutDefaultUserFallback() throws {
        let id = UUID()
        let scope = TrackerSyncScope(
            trackerID: id, container: "test.container", environment: "Development", account: "bound-account")
        let replacement = TrackerSyncScope(
            trackerID: id, container: scope.container, environment: scope.environment, account: "other-account")
        let zoneName = TrackerSyncDevelopmentUI.zoneName(for: id)
        let original = CloudKitTrackerSyncTransport.boundZoneID(name: zoneName, scope: scope)
        #expect(original.zoneName == "ArcTrackerDevelopmentUI-\(id)")
        #expect(original.ownerName == scope.account && original.ownerName != CKCurrentUserDefaultName)
        #expect(original != CloudKitTrackerSyncTransport.boundZoneID(name: zoneName, scope: replacement))
    }

    @Test func cloudKitPrivateReadZoneReceiptsOnlyAcceptTheBoundOwnerOrCurrentUserAlias() {
        let zone = CKRecordZone.ID(zoneName: "ArcTrackerDevelopmentUI-fixture", ownerName: "bound-account")
        let alias = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName)
        #expect(CloudKitTrackerSyncTransport.matchesPrivateReadZone(zone, requested: zone))
        #expect(CloudKitTrackerSyncTransport.matchesPrivateReadZone(alias, requested: zone))
        #expect(!CloudKitTrackerSyncTransport.matchesPrivateReadZone(alias, requested: alias))
        for wrongZone in [
            CKRecordZone.ID(zoneName: "other-zone", ownerName: CKCurrentUserDefaultName),
            CKRecordZone.ID(zoneName: zone.zoneName, ownerName: "other-account"),
        ] {
            #expect(!CloudKitTrackerSyncTransport.matchesPrivateReadZone(wrongZone, requested: zone))
        }
    }

    @Test(arguments: [
        ("arc-number-counter", "ArcTrackerCounterV1"),
        ("ticket-fixture", "ArcTrackerTicketV1"), ("sha256-fixture", "ArcTrackerAssetV1"),
    ])
    func cloudKitPrivateReadRecordReceiptsRequireExactIdentityAndDoNotQualifyForWrites(name: String, type: String) {
        let zone = CKRecordZone.ID(zoneName: "ArcTrackerDevelopmentUI-fixture", ownerName: "bound-account")
        let aliasZone = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName)
        let requested = CKRecord.ID(recordName: name, zoneID: zone)
        let aliasID = CKRecord.ID(recordName: name, zoneID: aliasZone)
        let explicitRecord = CKRecord(recordType: type, recordID: requested)
        let aliasRecord = CKRecord(recordType: type, recordID: aliasID)
        let read = CloudKitTrackerSyncTransport.RecordIdentity.privateReadReceipt
        let write = CloudKitTrackerSyncTransport.RecordIdentity.explicit
        #expect(read.matches(aliasID, requested: requested))
        #expect(read.matches(explicitRecord, requested: requested, type: type))
        #expect(read.matches(aliasRecord, requested: requested, type: type))
        #expect(write.matches(explicitRecord, requested: requested, type: type))
        #expect(!write.matches(aliasRecord, requested: requested, type: type))
        #expect(!read.matches(aliasRecord, requested: aliasID, type: type))
        #expect(!read.matches(aliasRecord, requested: requested, type: "OtherType"))
        for wrongID in [
            CKRecord.ID(recordName: "other-record", zoneID: aliasZone),
            CKRecord.ID(recordName: name, zoneID: .init(zoneName: "other-zone", ownerName: CKCurrentUserDefaultName)),
            CKRecord.ID(recordName: name, zoneID: .init(zoneName: zone.zoneName, ownerName: "other-account")),
        ] {
            #expect(!read.matches(wrongID, requested: requested))
            #expect(!read.matches(CKRecord(recordType: type, recordID: wrongID), requested: requested, type: type))
        }
    }

    @Test func setupBindsFreshStoreAndEnablesOfflineCaptureAcrossStoreOpenings() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let database = try scratch.database()
        let scope = scratch.scope()
        try await database.bindFreshStore(to: scope, role: .seed)
        let store = try ArcStore(path: scratch.path)
        let project = try await store.createProject(name: "Synthetic project", ticketPrefix: "ARC")
        let ticket = try await store.createTicket(NewTicket(title: "Offline fixture", projectId: project.id))
        #expect(ticket.identifier == "TEMP-1")
        let pending = try await store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT entity_id FROM tracker_sync_outbox ORDER BY generation")
        }
        #expect(pending == [project.id, ticket.id])
        #expect(try database.boundConfiguration(container: scope.container).scope == scope)
        #expect(throws: ArcError.self) { try database.boundConfiguration(container: "other.container") }
        await #expect(throws: ArcError.self) { try await database.bindFreshStore(to: scope, role: .seed) }
    }

    @Test(arguments: [TrackerSyncDevelopmentDatabase.Role.seed, .joiner])
    func reopenedHarnessOnlyLetsSeedCreateMissingCounter(role: TrackerSyncDevelopmentDatabase.Role) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let scope = scratch.scope()
        let ticket: Ticket
        do {
            try await scratch.database().bindFreshStore(to: scope, role: role)
            let store = try ArcStore(path: scratch.path)
            let project = try await store.createProject(name: "Synthetic project", ticketPrefix: "ARC")
            ticket = try await store.createTicket(NewTicket(title: "Local ticket", projectId: project.id))
        }
        #expect(ticket.identifier == "TEMP-1")

        let zone = CounterTestTransport(scope: scope)
        let resumedDatabase = try scratch.database()
        try await TrackerSyncDevelopment.syncOnce(database: resumedDatabase, containerIdentifier: scope.container) {
            boundScope in
            #expect(boundScope == scope)
            return zone
        }
        let reopened = try ArcStore(path: scratch.path)
        if role == .joiner {
            #expect(await zone.counter() == nil)
            #expect(await zone.record(for: .init(kind: .ticket, id: ticket.id)) == nil)
            #expect(try await reopened.ticket(id: ticket.id).identifier == "TEMP-1")
            await zone.publishSeedCounter()
            try await TrackerSyncDevelopment.syncOnce(database: resumedDatabase, containerIdentifier: scope.container) {
                _ in zone
            }
        }
        let expectedNumber = role == .seed ? 1 : 2
        #expect(await zone.counter()?.highWater == expectedNumber)
        #expect(try await reopened.ticket(id: ticket.id).identifier == "ARC-\(expectedNumber)")
    }

    @Test func setupRefusesExistingStoreAndSyncRefusesPreviewOrUnmarkedStore() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let database = try scratch.database()
        let scope = scratch.scope()
        let store = try ArcStore(path: scratch.path)
        await #expect(throws: ArcError.self) { try await database.bindFreshStore(to: scope, role: .seed) }
        #expect(throws: ArcError.self) { try database.boundConfiguration(container: scope.container) }
        try await store.bindTicketSyncPreview(to: "preview-fixture")
        #expect(throws: ArcError.self) { try database.boundConfiguration(container: scope.container) }
    }

    @Test func syncRejectsLegacyDevelopmentBindingWithoutRole() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let scope = scratch.scope()
        let store = try ArcStore(path: scratch.path)
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meta (key, value) VALUES
                        ('sync_tracker_id', ?),
                        ('tracker_sync_development_binding', json_object('container', ?, 'environment', ?, 'account', ?))
                    """, arguments: [scope.trackerID.uuidString, scope.container, scope.environment, scope.account])
        }
        #expect(throws: ArcError.self) { try scratch.database().boundConfiguration(container: scope.container) }
    }

    @Test func syncRejectsPreviewMarkerEvenWithMatchingDevelopmentBinding() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let database = try scratch.database()
        let scope = scratch.scope()
        try await database.bindFreshStore(to: scope, role: .seed)
        let store = try ArcStore(path: scratch.path)
        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('ticket_sync_preview_scope', 'preview-fixture')")
        }
        #expect(throws: ArcError.self) { try database.boundConfiguration(container: scope.container) }
    }

    @Test func symlinkedDatabaseAndDirectoryAreRejected() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let target = try Scratch()
        defer { target.remove() }
        let database = try scratch.database()
        try FileManager.default.createSymbolicLink(atPath: scratch.path, withDestinationPath: target.path)
        #expect(throws: ArcError.self) { try database.requireFreshDirectory() }
        #expect(throws: ArcError.self) { try database.boundConfiguration(container: scratch.scope().container) }
        scratch.remove()
        try FileManager.default.createSymbolicLink(at: scratch.directory, withDestinationURL: target.directory)
        #expect(throws: ArcError.self) { try scratch.database() }
    }

    @Test @MainActor func enrollmentKeepsEachDevicesLayoutAndUnsubmittedDraft() async throws {
        let sourceScratch = try Scratch()
        defer { sourceScratch.remove() }
        let receiverScratch = try Scratch()
        defer { receiverScratch.remove() }
        let source = try ArcStore(path: sourceScratch.path)
        let receiver = try ArcStore(path: receiverScratch.path)
        let sourceDefaults = try #require(UserDefaults(suiteName: sourceScratch.id.uuidString))
        let receiverDefaults = try #require(UserDefaults(suiteName: receiverScratch.id.uuidString))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceScratch.id.uuidString)
            receiverDefaults.removePersistentDomain(forName: receiverScratch.id.uuidString)
        }
        let project = try await source.createProject(name: "Synthetic project", ticketPrefix: "ARC")
        let ticket = try await source.createTicket(NewTicket(title: "Published ticket", projectId: project.id))
        let sourceSettings = ViewSettings(layout: .board, showCanceled: true)
        let receiverSettings = ViewSettings(layout: .list, showSubtasks: false)
        ViewSettingsStore(defaults: sourceDefaults).save(sourceSettings, for: .project(project.id))
        ViewSettingsStore(defaults: receiverDefaults).save(receiverSettings, for: .project(project.id))
        let sourceDraft = TicketDraft(
            title: "Unsubmitted source draft", details: "Keep source draft local",
            pendingPastedImages: [.init(image: .init(data: Data([3, 1, 4]), filename: "draft.png"))],
            projectID: project.id, parentID: ticket.id, status: .todo, priority: .none, createMore: true)
        var receiverDraft = sourceDraft
        receiverDraft.title = "Unsubmitted receiver draft"
        receiverDraft.pendingPastedImages = []
        TicketDraftStore(defaults: sourceDefaults).save(sourceDraft)
        TicketDraftStore(defaults: receiverDefaults).save(receiverDraft)
        let transport = CounterTestTransport(scope: sourceScratch.scope())
        try await TrackerSyncEnrollment(store: source, transport: transport).beginSeed()
        try await TrackerSyncWorker(store: source, transport: transport).syncOnce()
        try await TrackerSyncEnrollment(store: receiver, transport: transport).beginJoin()
        try await TrackerSyncWorker(store: receiver, transport: transport).syncOnce()

        #expect(try await receiver.ticket(id: ticket.id).title == ticket.title)
        #expect(try await receiver.tickets(matching: TicketQuery()).count == 1)
        #expect(ViewSettingsStore(defaults: sourceDefaults).settings(for: .project(project.id)) == sourceSettings)
        #expect(ViewSettingsStore(defaults: receiverDefaults).settings(for: .project(project.id)) == receiverSettings)
        #expect(TicketDraftStore(defaults: sourceDefaults).load() == sourceDraft)
        #expect(TicketDraftStore(defaults: receiverDefaults).load() == receiverDraft)
        #expect(
            await transport.changes(since: nil).records.allSatisfy {
                $0.body.fields?.contains("Unsubmitted") == false && $0.body.fields?.contains("showCanceled") == false
            })
    }

    actor CounterTestTransport: TrackerSyncProductionSmoke.Transport {
        nonisolated let scope: TrackerSyncScope
        private var currentCounter: TrackerSyncCounter?
        private var currentSeedID: UUID?
        private var seedComplete = false
        private var records: [TrackerSyncStorage.Key: TrackerSyncRecord] = [:]
        private var assets: [TrackerSyncAsset: Data] = [:]
        private let corruptDownloads: Bool
        private(set) var zoneExists: Bool
        private(set) var downloads = 0
        private var accountMatches = true

        init(scope: TrackerSyncScope, zoneExists: Bool = false, corruptDownloads: Bool = false) {
            self.scope = scope
            self.zoneExists = zoneExists
            self.corruptDownloads = corruptDownloads
        }

        func validateAccount() throws {
            guard accountMatches else { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
        }

        func replaceAccount() { accountMatches = false }

        func prepareZone(createIfMissing: Bool, requireFresh: Bool) throws {
            try validateAccount()
            guard !(zoneExists && requireFresh), zoneExists || createIfMissing else {
                throw ArcError.conflict("The fake zone is not in the expected state.")
            }
            zoneExists = true
        }

        func confirmAsset(_ asset: TrackerSyncAsset, data: Data) throws {
            guard asset.verifies(data) else { throw ArcError.conflict("Invalid fake asset.") }
            assets[asset] = data
        }

        func downloadAsset(_ asset: TrackerSyncAsset) -> Data? {
            downloads += 1
            return corruptDownloads ? Data([0]) : assets[asset]
        }

        func changes(since token: Data?) -> TrackerSyncPage {
            .init(
                records: seedComplete && token == nil ? Array(records.values) : [], token: Data(), moreComing: false,
                containsCounter: currentCounter != nil, completedSeedID: seedComplete ? currentSeedID : nil)
        }

        func record(for key: TrackerSyncStorage.Key) -> TrackerSyncRecord? { records[key] }
        func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key]) -> TrackerSyncSeedBatch {
            .init(
                outcomes: Dictionary(
                    uniqueKeysWithValues: keys.map { key in
                        (key, .success(records[key].map(TrackerSyncSeedBatch.Receipt.record) ?? .absent))
                    }))
        }

        func createSeedRecords(_ bodies: [TrackerSyncStorage.Key: TrackerSyncRecordBody]) -> TrackerSyncSeedBatch {
            .init(
                outcomes: Dictionary(
                    uniqueKeysWithValues: bodies.map { key, body in
                        (key, Result { .record(try save(body, for: key, expectedRevision: nil, advancing: nil)) })
                    }))
        }

        func counter() -> TrackerSyncCounter? { currentCounter }

        func seed() -> TrackerSyncRemoteSeed? {
            guard let currentSeedID, let currentCounter else { return nil }
            return .init(id: currentSeedID, counter: currentCounter, isComplete: seedComplete)
        }

        func reserveSeed(id: UUID, highWater: Int) throws -> TrackerSyncRemoteSeed {
            guard currentCounter == nil else { throw TrackerSyncTransportError.conditionalConflict }
            let counter = TrackerSyncCounter(highWater: highWater, revision: UUID().uuidString)
            currentSeedID = id
            currentCounter = counter
            return .init(id: id, counter: counter, isComplete: false)
        }

        func completeSeed(_ seed: TrackerSyncRemoteSeed) throws -> TrackerSyncRemoteSeed {
            guard !seedComplete, self.seed() == seed else { throw TrackerSyncTransportError.conditionalConflict }
            seedComplete = true
            return .init(id: seed.id, counter: seed.counter, isComplete: true)
        }

        func publishSeedCounter() {
            currentCounter = .init(highWater: 1, revision: UUID().uuidString)
        }

        func save(
            _ body: TrackerSyncRecordBody,
            for key: TrackerSyncStorage.Key,
            expectedRevision: String?,
            advancing counter: TrackerSyncCounterAdvance?
        ) throws -> TrackerSyncRecord {
            guard records[key]?.revision == expectedRevision else {
                throw TrackerSyncTransportError.conditionalConflict
            }
            if let counter {
                guard currentCounter?.revision == counter.expectedRevision else {
                    throw TrackerSyncTransportError.conditionalConflict
                }
                currentCounter = .init(highWater: counter.highWater, revision: UUID().uuidString)
            }
            let record = TrackerSyncRecord(key: key, revision: UUID().uuidString, body: body)
            records[key] = record
            return record
        }
    }

    private struct Scratch {
        let id = UUID()
        let directory: URL
        var path: String { directory.appendingPathComponent("tracker.sqlite").path }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("arc-tracker-development-\(id)")
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        func database() throws -> TrackerSyncDevelopmentDatabase {
            try TrackerSyncDevelopmentDatabase(trackerID: id, path: path)
        }

        func scope() -> TrackerSyncScope {
            .init(trackerID: id, container: "test.container", environment: "Development", account: "fixture-account")
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }
}
