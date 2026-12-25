import CloudKit
import Foundation
import GRDB
import Testing

@testable import ArcApp
@testable import ArcCore
@testable import ArcSync
@testable import ArcUI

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
        let project = try await source.createProject(name: "Synthetic source", ticketPrefix: "ARC")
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

    @Test func nonFatalFailureRestartsSyncWithoutRetryButAConflictWaits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.store("source")
        let session = fixture.session(source, rearmInterval: .milliseconds(100))
        session.start()
        defer { session.stop() }
        try await until { session.canEnroll }
        session.enroll(as: .seed)
        try await until { session.status == .active && session.attachmentAccess != nil }

        await fixture.cloud.failNextPage(with: ArcError(.internal, "Unexpected sync failure."))
        try await until { session.status == .attention && session.canRetry }
        let project = try await source.createProject(name: "After the failure", ticketPrefix: "ARC")
        let pending = try await source.createTicket(NewTicket(title: "Written while stopped", projectId: project.id))
        #expect(pending.identifier == "TEMP-1")
        try await until { session.status == .active && session.attachmentAccess != nil }
        try await until { try await source.ticket(id: pending.id).identifier == "ARC-1" }

        await fixture.cloud.failNextPage(with: ArcError.conflict("Needs a person."))
        try await until { session.status == .attention && session.canRetry }
        try await Task.sleep(for: .milliseconds(400))
        #expect(session.status == .attention)
        session.retry()
        try await until { session.status == .active && session.attachmentAccess != nil }
    }

    @Test func onlyErrorsThatNeedAPersonStopSyncForGood() {
        #expect(TrackerSyncSession.restartsAfter(ArcError.databaseBusy()))
        #expect(TrackerSyncSession.restartsAfter(ArcError(.internal, "x")))
        #expect(TrackerSyncSession.restartsAfter(CKError(.internalError)))
        #expect(!TrackerSyncSession.restartsAfter(ArcError.conflict("x")))
        #expect(!TrackerSyncSession.restartsAfter(ArcError.schemaTooNew()))
        #expect(!TrackerSyncSession.restartsAfter(ArcError.invalidArgument("x")))
        #expect(!TrackerSyncSession.restartsAfter(CancellationError()))
        #expect(!TrackerSyncSession.restartsAfter(CloudKitTrackerSyncTransport.AccountError.mismatch))
    }

    @Test func guidedProductionSetupSelectsSeparateDataAndResumesOnNormalLaunch() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let defaultsName = "arc-guided-routing-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let source = try fixture.store("source")
        let receiver = try fixture.store("receiver")
        let productionSource = try TrackerSyncProductionStore(path: source.path, container: fixture.scope.container)
        let seed = fixture.productionSession(productionSource)
        let first = try fixture.normalLaunch(local: receiver, defaults: defaults)
        let join = try #require(first.session)
        #expect(first.store.path == receiver.path)
        #expect(join.dataSelection?.current == .local)
        seed.start()
        join.start()
        defer {
            seed.stop()
            join.stop()
        }
        try await until { seed.enrollmentOption == .productionSetup && join.enrollmentOption == .productionSetup }
        #expect(await fixture.cloud.accountLookups == 0)
        seed.confirmProductionUpload()
        join.downloadProductionPeer()
        #expect(defaults.object(forKey: TrackerSyncDataSelection.defaultsKey) == nil)
        try await assertUnenrolled(source)
        let localProject = try await receiver.createProject(name: "Keep this local", ticketPrefix: "ARC")
        let project = try await source.createProject(name: "Production synthetic source", ticketPrefix: "ARC")
        let ticket = try await source.createTicket(
            NewTicket(title: "Production synthetic ticket", projectId: project.id))
        let hold = Gate()
        defer { hold.release() }
        await fixture.cloud.holdNextTicket(behind: hold, afterCommit: false)
        try await prepareGuidedUpload(seed)
        #expect(await fixture.cloud.claim == nil)
        #expect(await fixture.cloud.seed == nil)
        try await assertUnenrolled(source)
        seed.confirmProductionUpload()
        try await until {
            let uploadWaiting = await fixture.cloud.uploadWaiting
            return uploadWaiting && seed.progress == .working(.uploadingSeed(acknowledged: 0, total: 2))
        }
        join.discoverProduction(for: .download)
        try await until { if case .blocked = join.productionRoute { true } else { false } }
        join.downloadProductionPeer()
        #expect(join.dataSelection?.hasPeer == false)
        hold.release()
        try await until { seed.attachmentAccess != nil }
        #expect(await fixture.cloud.seed?.isComplete == true)
        let scope = TrackerSyncScope(
            trackerID: TrackerSyncProductionStore.guidedTrackerID, container: fixture.scope.container,
            environment: "Production", account: fixture.scope.account)
        #expect(try await source.trackerSyncScope() == scope)
        seed.stop()

        join.discoverProduction(for: .download)
        #expect(join.progress == .discovering)
        try await until { if case .download = join.productionRoute { true } else { false } }
        #expect(defaults.object(forKey: TrackerSyncDataSelection.defaultsKey) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.peerRoot.path))
        join.downloadProductionPeer()
        #expect(join.progress == .preparingDownload)
        try await until { join.dataSelection?.needsReopen == true && !join.isSettingUp }
        #expect(join.dataSelection?.current == .local)
        #expect(join.dataSelection?.next == .iCloud)
        let savedSelection = try #require(
            defaults.dictionary(forKey: TrackerSyncDataSelection.defaultsKey) as? [String: String])
        #expect(Set(savedSelection.keys) == ["source", "peer"])
        #expect(savedSelection["source"] == "iCloud")
        #expect(try await receiver.projects().map(\.id) == [localProject.id])
        try await assertUnenrolled(receiver)
        join.stop()

        let override = try fixture.normalLaunch(
            local: receiver, defaults: defaults,
            environment: [ArcDatabase.pathEnvironmentKey: source.path])
        #expect(override.store.path == source.path)
        #expect(override.session?.dataSelection == nil)
        #expect(try await override.store.trackerSyncScope() == scope)
        let preview = try fixture.normalLaunch(
            local: receiver, defaults: defaults, environment: ["ARC_SYNC_PREVIEW_SESSION": "fixture"])
        #expect(preview.store.path == receiver.path)
        #expect(preview.session == nil)
        #expect(
            defaults.dictionary(forKey: TrackerSyncDataSelection.defaultsKey) as? [String: String] == savedSelection)

        // Reopening a bound but incomplete peer doesn't choose or validate against the current account at routing time.
        await fixture.changeAccount(to: "different")
        let second = try fixture.normalLaunch(local: receiver, defaults: defaults)
        let resumed = try #require(second.session)
        let peer = second.store
        #expect(second.warning == nil)
        #expect(peer.path != receiver.path)
        #expect(resumed.dataSelection?.current == .iCloud)
        #expect(try await peer.trackerSyncScope() == scope)
        #expect(try await peer.projects().isEmpty)
        resumed.start()
        defer { resumed.stop() }
        try await until { resumed.status == .attention && resumed.isBound }
        #expect(resumed.progress == nil && resumed.canRetry && resumed.attachmentAccess == nil)
        #expect(try await peer.projects().isEmpty)
        #expect(await fixture.cloud.requestedAccounts == [scope.account])

        let holdFeed = Gate()
        defer { holdFeed.release() }
        await fixture.cloud.holdNextPage(behind: holdFeed)
        await fixture.changeAccount(to: scope.account)
        try await until { resumed.progress == .working(.downloading) }
        #expect(try await peer.projects().isEmpty)
        holdFeed.release()
        try await until { resumed.attachmentAccess != nil }
        #expect(try await peer.ticket(id: ticket.id).identifier == ticket.identifier)

        let duplicate = fixture.productionSession(
            try TrackerSyncProductionStore(store: peer, container: scope.container))
        duplicate.start()
        defer { duplicate.stop() }
        try await until { duplicate.status == .attention }
        #expect(!duplicate.isBound)
        resumed.setPaused(true)
        try await until { resumed.isManuallyPaused }
        #expect(resumed.progress == nil)
        resumed.dataSelection?.select(.local)
        #expect(resumed.dataSelection?.current == .iCloud && resumed.dataSelection?.needsReopen == true)
        resumed.stop()
        let backToLocal = try fixture.normalLaunch(local: receiver, defaults: defaults)
        #expect(backToLocal.store.path == receiver.path)
        #expect(try await backToLocal.store.projects().map(\.id) == [localProject.id])
        #expect(backToLocal.session?.dataSelection?.hasPeer == true)
        backToLocal.session?.dataSelection?.select(.iCloud)
        let backToCloud = try fixture.normalLaunch(local: receiver, defaults: defaults)
        #expect(backToCloud.store.path == peer.path)
        let paused = try #require(backToCloud.session)
        paused.start()
        defer { paused.stop() }
        try await until { paused.isBound && paused.isManuallyPaused }
        #expect(paused.progress == nil && paused.status == .paused)
        let pending = try await peer.createTicket(NewTicket(title: "Local edit without worker", projectId: project.id))
        #expect(pending.identifier == "TEMP-1")
        let holdExchange = Gate()
        defer { holdExchange.release() }
        await fixture.cloud.holdNextPage(behind: holdExchange)
        paused.setPaused(false)
        try await until { paused.progress == .working(.exchanging) }
        holdExchange.release()
        try await until { try await peer.ticket(id: pending.id).identifier == "ARC-2" }
        await fixture.cloud.failNextPage()
        try await until { paused.status == .paused && paused.canRetry }
        #expect(paused.progress == nil && paused.attachmentAccess == nil)
        paused.retry()
        try await until { paused.attachmentAccess != nil }
        try await assertUnenrolled(receiver)
    }

    @Test func selectedJoinedPeerWithCorruptSeedIDFallsBackWithoutReplacingDataOrSelection() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let defaultsName = "arc-corrupt-peer-selection-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let local = try fixture.store("local")
        let project = try await local.createProject(name: "Keep this local", ticketPrefix: "ARC")
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: fixture.scope.container,
            environment: "Production", account: fixture.scope.account)
        let peer = try TrackerSyncProductionStore.createPeer(container: scope.container, in: fixture.peerRoot)
        let peerID = URL(filePath: peer.store.path).deletingLastPathComponent().lastPathComponent
        let seedID = UUID()
        try await peer.store.pool.write { db in
            try TrackerSyncEnrollmentStorage.begin(db, scope: scope, seedID: seedID, highWater: 0, phase: .joining)
            try TrackerSyncEnrollmentStorage.recordJoinMarker(db, seedID: seedID)
            try TrackerSyncEnrollmentStorage.finish(db, phase: .joined)
        }
        let saved = ["source": "iCloud", "peer": peerID]
        defaults.set(saved, forKey: TrackerSyncDataSelection.defaultsKey)
        #expect(try fixture.normalLaunch(local: local, defaults: defaults).store.path == peer.store.path)

        try await peer.store.pool.write { db in
            try db.execute(sql: "UPDATE tracker_sync_enrollment SET seed_id = 'invalid UUID' WHERE singleton = 1")
        }
        let launch = try fixture.normalLaunch(local: local, defaults: defaults)
        #expect(launch.warning?.contains("Nothing was replaced") == true)
        #expect(launch.session?.dataSelection?.current == .local)
        #expect(launch.session?.dataSelection?.next == .local)
        #expect(launch.store.path == local.path)
        #expect(try await launch.store.projects().map(\.id) == [project.id])
        #expect(defaults.dictionary(forKey: TrackerSyncDataSelection.defaultsKey) as? [String: String] == saved)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.peerRoot.path) == [peerID])
        var readerConfig = ArcDatabase.configuration()
        readerConfig.readonly = true
        let reader = try DatabaseQueue(path: peer.store.path, configuration: readerConfig)
        let persistedSeedID = try await reader.read { db in
            try String.fetchOne(db, sql: "SELECT seed_id FROM tracker_sync_enrollment WHERE singleton = 1")
        }
        #expect(persistedSeedID == "invalid UUID")
    }

    @Test(arguments: [false, true])
    func cancellingOrSwitchingAccountsDuringPeerBindingDoesNotSelectOrBindPeer(accountChanges: Bool) async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let defaultsName = "arc-guided-cancellation-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let local = try fixture.store("local")
        let project = try await local.createProject(name: "Keep local", ticketPrefix: "ARC")
        let launch = try fixture.normalLaunch(local: local, defaults: defaults)
        let session = try #require(launch.session)
        session.start()
        defer { session.stop() }
        let seedID = UUID()
        await fixture.cloud.provision()
        _ = try await fixture.cloud.createClaim(seedID)
        _ = await fixture.cloud.setSeed(id: seedID, highWater: 0, complete: true)
        try await until { session.enrollmentOption == .productionSetup }
        session.discoverProduction(for: .download)
        try await until { if case .download = session.productionRoute { true } else { false } }
        let hold = Gate()
        defer { hold.release() }
        // Let rediscovery finish and hold the seed check in the prepared peer's join.
        await fixture.cloud.holdSeedRead(behind: hold, skipping: 1)
        session.downloadProductionPeer()
        try await until { await fixture.cloud.seedReadWaiting }
        #expect(session.progress == .preparingDownload)
        if accountChanges {
            await fixture.changeAccount(to: "different")
        } else {
            session.cancelProductionSetup()
        }
        try await until { !session.isSettingUp }
        #expect(session.progress == nil)
        hold.release()
        try await until { session.enrollmentOption == .productionSetup }
        #expect(session.productionRoute == nil && session.dataSelection?.hasPeer == false)
        #expect(defaults.object(forKey: TrackerSyncDataSelection.defaultsKey) == nil)
        let peers = try FileManager.default.contentsOfDirectory(atPath: fixture.peerRoot.path)
        #expect(peers.count == 1)
        let peerPath = fixture.peerRoot.appendingPathComponent(try #require(peers.first)).appendingPathComponent(
            "arc.sqlite"
        ).path
        try await assertUnenrolled(try ArcStore(path: peerPath))
        try await assertUnenrolled(local)
        #expect(try await local.projects().map(\.id) == [project.id])
    }

    @Test func snapshotProgressCountsAcknowledgedRecordsNotBytesOrNewEditsAcrossResume() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let store = try fixture.store("source")
        let production = try TrackerSyncProductionStore(store: store, container: fixture.scope.container)
        let project = try await store.createProject(name: "Snapshot with attachment", ticketPrefix: "ARC")
        let ticket = try await store.createTicket(NewTicket(title: "Frozen", projectId: project.id))
        for number in 2...24 {
            _ = try await store.createTicket(NewTicket(title: "Frozen \(number)", projectId: project.id))
        }
        _ = try await store.addFile(ticketId: ticket.id, data: Data(repeating: 1, count: 8192), filename: "test.bin")
        let seed = fixture.productionSession(production)
        seed.start()
        defer { seed.stop() }
        try await until { seed.enrollmentOption == .productionSetup }
        try await prepareGuidedUpload(seed)
        let firstAsset = Gate()
        defer { firstAsset.release() }
        await fixture.cloud.holdNextAsset(behind: firstAsset)
        seed.confirmProductionUpload()
        try await until {
            let assetWaiting = await fixture.cloud.assetWaiting
            return assetWaiting && seed.progress == .working(.uploadingSeed(acknowledged: 25, total: 26))
        }
        let later = try await store.createTicket(NewTicket(title: "Not in initial snapshot", projectId: project.id))
        seed.setPaused(true)
        #expect(seed.progress == nil)
        firstAsset.release()
        try await until { seed.isManuallyPaused }
        seed.stop()

        let resumed = fixture.productionSession(production)
        resumed.start()
        defer { resumed.stop() }
        try await until { resumed.isBound && resumed.isManuallyPaused }
        let secondAsset = Gate()
        let finalMarker = Gate()
        defer {
            secondAsset.release()
            finalMarker.release()
        }
        await fixture.cloud.holdNextAsset(behind: secondAsset)
        await fixture.cloud.holdSeedCompletion(behind: finalMarker)
        resumed.setPaused(false)
        try await until { await fixture.cloud.assetWaiting }
        #expect(resumed.progress == .working(.uploadingSeed(acknowledged: 25, total: 26)))
        secondAsset.release()
        try await until { resumed.progress == .working(.finishingUpload) }
        #expect(await fixture.cloud.seed?.isComplete == false)
        #expect(await fixture.cloud.savedRecord(later.id, account: fixture.scope.account) == nil)
        finalMarker.release()
        try await until { resumed.attachmentAccess != nil }
        try await until { try await store.ticket(id: later.id).identifier == "ARC-25" }
    }

    private func prepareGuidedUpload(_ session: TrackerSyncSession) async throws {
        session.discoverProduction(for: .upload)
        try await until { if case .upload = session.productionRoute { true } else { false } }
        session.prepareProductionUpload()
        try await until { session.uploadConfirmation != nil }
    }

    @Test func existingExplicitProductionSeedResumesItsOriginalUUIDWithoutGuidedClaim() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let store = try fixture.store("legacy")
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: fixture.scope.container, environment: "Production",
            account: fixture.scope.account)
        let existing = try TrackerSyncProductionStore(path: store.path, container: scope.container)
        let project = try await store.createProject(name: "Synthetic legacy seed", ticketPrefix: "ARC")
        let ticket = try await store.createTicket(
            NewTicket(title: "Already confirmed on legacy setup", projectId: project.id))
        try await fixture.bindLegacySource(existing, scope: scope)
        let defaultsName = "arc-legacy-reopen-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let reopened = try fixture.normalLaunch(local: store, defaults: defaults)
        let resumed = try #require(reopened.session)
        resumed.start()
        defer { resumed.stop() }
        try await until { resumed.attachmentAccess != nil }
        #expect(try await reopened.store.trackerSyncScope() == scope)
        #expect(defaults.object(forKey: TrackerSyncDataSelection.defaultsKey) == nil)
        #expect(await fixture.cloud.seed?.isComplete == true)
        #expect(await fixture.cloud.savedRecord(ticket.id, account: scope.account) != nil)
        #expect(await fixture.cloud.claim == nil)
        #expect(await fixture.cloud.accountLookups == 0)
    }

    @Test func productionWorkerAndOrdinaryEnrollmentRefuseUnenrolledDatabaseBeforeCloudOrSyncWrites() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let source = try fixture.store("source")
        let authorization = try TrackerSyncProductionStore(path: source.path, container: fixture.scope.container)
        let lease = TrackerSyncFence().lease()
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: fixture.scope.container, environment: "Production",
            account: fixture.scope.account)
        let transport = FakeTransport(scope: scope, cloud: fixture.cloud, lease: lease)
        let worker = TrackerSyncWorker(productionStore: authorization, transport: transport, lease: lease)
        await #expect(throws: ArcError.self) { try await worker.run() }
        await #expect(throws: ArcError.self) { try await worker.syncOnce() }
        await #expect(throws: ArcError.self) {
            try await TrackerSyncEnrollment(store: source, transport: transport).beginSeed()
        }
        #expect(!FileManager.default.fileExists(atPath: source.path + ".tracker-sync.lock"))
        #expect(await fixture.cloud.validationCount == 0)
        try await assertUnenrolled(source)
    }

    @Test func productionWorkerRefusesWrongTrackerContainerEnvironmentAndAccountBeforeCloud() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let source = try fixture.store("source")
        let production = try TrackerSyncProductionStore(path: source.path, container: fixture.scope.container)
        let lease = TrackerSyncFence().lease()
        let id = UUID()
        let scope = TrackerSyncScope(
            trackerID: id, container: fixture.scope.container, environment: "Production", account: fixture.scope.account
        )
        let transport = FakeTransport(scope: scope, cloud: fixture.cloud, lease: lease)
        await #expect(throws: ArcError.self) {
            try await TrackerSyncEnrollment(productionStore: production, transport: transport, lease: lease).beginSeed()
        }
        try await fixture.bindLegacySource(production, scope: scope)
        let validations = await fixture.cloud.validationCount
        for rejected in [
            TrackerSyncScope(
                trackerID: UUID(), container: scope.container, environment: scope.environment, account: scope.account),
            TrackerSyncScope(trackerID: id, container: "wrong", environment: scope.environment, account: scope.account),
            TrackerSyncScope(
                trackerID: id, container: scope.container, environment: "Development", account: scope.account),
            TrackerSyncScope(
                trackerID: id, container: scope.container, environment: scope.environment, account: "other"),
        ] {
            let wrong = FakeTransport(scope: rejected, cloud: fixture.cloud, lease: lease)
            await #expect(throws: ArcError.self) {
                try await TrackerSyncWorker(productionStore: production, transport: wrong, lease: lease).syncOnce()
            }
        }
        // A legacy smoke seed could have a matching generic engine scope but not a real-data marker.
        try await source.pool.write { db in
            try db.execute(sql: "DELETE FROM meta WHERE key = 'tracker_sync_production_seed'")
        }
        await #expect(throws: ArcError.self) {
            try await TrackerSyncWorker(productionStore: production, transport: transport, lease: lease).syncOnce()
        }
        #expect(await fixture.cloud.validationCount == validations)
        #expect(try await source.trackerSyncScope() == scope)
        #expect(await fixture.cloud.seed == nil)
    }

    @Test func productionJoinRefusesExistingDatabasesAndPreparedPeersWithLocalDataOrAttachments() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let lease = TrackerSyncFence().lease()
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: fixture.scope.container, environment: "Production",
            account: fixture.scope.account)
        let transport = FakeTransport(scope: scope, cloud: fixture.cloud, lease: lease)
        let unrelated = try fixture.store("unrelated")
        let existing = try TrackerSyncProductionStore(path: unrelated.path, container: scope.container)
        let populated = try fixture.productionJoinStore("populated")
        let deleted = try fixture.productionJoinStore("deleted")
        let hasAttachments = try fixture.productionJoinStore("attachments")
        let project = try await populated.store.createProject(name: "Independent project", ticketPrefix: "ARC")
        let history = try await deleted.store.createProject(name: "Issued number history", ticketPrefix: "ARC")
        _ = try await deleted.store.createTicket(NewTicket(title: "Issued ticket", projectId: history.id))
        try await deleted.store.deleteProject(id: history.id)
        try FileManager.default.createDirectory(
            at: hasAttachments.store.attachmentsDirectory, withIntermediateDirectories: false)
        for rejected in [existing, populated, deleted, hasAttachments] {
            await #expect(throws: ArcError.self) {
                try await TrackerSyncEnrollment(productionStore: rejected, transport: transport, lease: lease)
                    .beginJoin()
            }
            try await assertUnenrolled(rejected.store)
        }
        #expect(await fixture.cloud.validationCount == 0)
        #expect(try await populated.store.project(id: project.id).name == project.name)
        #expect(FileManager.default.fileExists(atPath: hasAttachments.store.attachmentsDirectory.path))
    }

    @Test func productionJoinRechecksPeerForLocalWritesAfterFetchingRemoteSeed() async throws {
        let fixture = try Fixture(persistent: true)
        defer { fixture.remove() }
        let peer = try fixture.productionJoinStore("peer")
        let lease = TrackerSyncFence().lease()
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: fixture.scope.container, environment: "Production",
            account: fixture.scope.account)
        let transport = FakeTransport(scope: scope, cloud: fixture.cloud, lease: lease)
        _ = await fixture.cloud.setSeed(id: UUID(), highWater: 0, complete: true)
        let remoteRead = Gate()
        defer { remoteRead.release() }
        await fixture.cloud.holdSeedRead(behind: remoteRead)
        let join = Task {
            try await TrackerSyncEnrollment(productionStore: peer, transport: transport, lease: lease).beginJoin()
        }
        defer { join.cancel() }
        try await until { await fixture.cloud.seedReadWaiting }
        let local = try ArcStore(path: peer.store.path)
        let project = try await local.createProject(name: "Changed during join readiness check", ticketPrefix: "ARC")
        remoteRead.release()
        await #expect(throws: ArcError.self) { try await join.value }
        try await assertUnenrolled(peer.store)
        #expect(try await local.project(id: project.id).name == project.name)
    }

    @Test(arguments: [false, true], [false, true])
    func accountSwitchDuringUploadDoesNotCrossScopeOrAcknowledgeOldData(afterCommit: Bool, production: Bool)
        async throws
    {
        let fixture = try Fixture(persistent: production)
        defer { fixture.remove() }
        let store = try fixture.store("origin")
        let session =
            if production {
                fixture.productionSession(
                    try TrackerSyncProductionStore(path: store.path, container: fixture.scope.container))
            } else {
                fixture.session(store)
            }
        session.start()
        defer { session.stop() }
        try await until { session.canEnroll }
        if production {
            try await prepareGuidedUpload(session)
            session.confirmProductionUpload()
        } else {
            session.enroll(as: .seed)
        }
        try await until { session.status == .active && session.attachmentAccess != nil }

        let boundScope = try #require(try await store.trackerSyncScope())
        let project = try await store.createProject(name: "Original account", ticketPrefix: "ARC")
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
        #expect(try await store.trackerSyncScope() == boundScope)

        await fixture.changeAccount(to: nil)
        try await until { session.status == .paused && session.detail.contains("Sign in") }
        let separateLocalWriter = try ArcStore(path: store.path)
        let offline = try await separateLocalWriter.createTicket(
            NewTicket(title: "Writable signed out", projectId: project.id))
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
        let project = try await source.createProject(name: "File fixtures", ticketPrefix: "ARC")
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
        let project = try await store.createProject(name: "Local fixture", ticketPrefix: "ARC")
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

    private func until(_ predicate: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation)
        async throws
    {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !predicate() {
            try #require(
                ContinuousClock.now < deadline, "Timed out waiting for sync state", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func assertUnenrolled(_ store: ArcStore) async throws {
        #expect(try await !store.isTrackerSyncEnrolled())
        let untouched = try await store.pool.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT NOT (EXISTS (SELECT 1 FROM tracker_sync_exchange)
                        OR EXISTS (SELECT 1 FROM tracker_sync_enrollment)
                        OR EXISTS (SELECT 1 FROM tracker_sync_outbox))
                    """) == true
        }
        #expect(untouched)
    }

    private func queued(_ id: String, in store: ArcStore) async throws -> Bool {
        try await store.pool.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM tracker_sync_outbox WHERE entity_id = ?)", arguments: [id])
                == true
        }
    }

    private struct Fixture {
        let directory: URL
        let scope = TrackerSyncScope(
            trackerID: UUID(), container: "test.container", environment: "Development", account: "original")
        let cloud = FakeCloud()
        let notifications = NotificationCenter()

        init(persistent: Bool = false) throws {
            let parent = persistent ? URL.cachesDirectory : FileManager.default.temporaryDirectory
            directory = parent.appendingPathComponent("arc-test-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        func productionJoinStore(_ name: String) throws -> TrackerSyncProductionStore {
            let peer = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: peer, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return try TrackerSyncProductionStore(
                path: peer.appendingPathComponent("tracker.sqlite").path,
                container: scope.container, prepareJoin: true)
        }

        func store(_ name: String) throws -> ArcStore {
            try ArcStore(path: directory.appendingPathComponent("\(name)/tracker.sqlite").path, numberWait: .milliseconds(100))
        }

        @MainActor func session(_ store: ArcStore, rearmInterval: Duration = .seconds(300)) -> TrackerSyncSession {
            let cloud = cloud
            return TrackerSyncSession(
                store: store,
                configuration: .init(
                    mode: .development(scope.trackerID), container: scope.container,
                    account: { _ in try await cloud.currentAccount() },
                    makeTransport: { scope, lease in FakeTransport(scope: scope, cloud: cloud, lease: lease) }
                ), notifications: notifications, pollInterval: .milliseconds(25), rearmInterval: rearmInterval)
        }

        var peerRoot: URL { directory.appendingPathComponent("Peers", isDirectory: true) }

        @MainActor func normalLaunch(local: ArcStore, defaults: UserDefaults, environment: [String: String] = [:])
            throws
            -> (store: ArcStore, session: TrackerSyncSession?, warning: String?)
        {
            try TrackerSyncProductionUI.openNormal(
                environment: environment, defaultPath: local.path, defaults: defaults,
                peerRoot: peerRoot, signedContainer: { scope.container },
                makeSession: { production, selection, _ in
                    productionSession(production, selection: selection)
                })
        }

        @MainActor func productionSession(
            _ production: TrackerSyncProductionStore, selection: TrackerSyncDataSelection? = nil
        ) -> TrackerSyncSession {
            let cloud = cloud
            let backupRoot = directory.appendingPathComponent("Backups", isDirectory: true)
            let setup = TrackerSyncProductionSetup(
                account: { _ in try await cloud.lookupAccount() },
                makeTransport: { scope, lease in
                    FakeTransport(scope: scope, cloud: cloud, lease: lease)
                }, makeBackup: { try TrackerSyncLocalBackup.create(for: $0, in: backupRoot) },
                peerRoot: peerRoot)
            return TrackerSyncSession(
                store: production.store,
                configuration: .init(
                    mode: .production(production), container: scope.container, account: setup.account,
                    makeTransport: { setup.makeTransport($0, $1) }, productionSetup: setup
                ), dataSelection: selection, notifications: notifications, pollInterval: .milliseconds(25))
        }

        func bindLegacySource(_ source: TrackerSyncProductionStore, scope: TrackerSyncScope) async throws {
            try await source.store.pool.write { db in
                let seedID = UUID()
                try TrackerSyncEnrollmentStorage.begin(
                    db, scope: scope, seedID: seedID,
                    highWater: ArcDatabase.arcTicketNumberHighWater(db), phase: .seeding)
                try source.recordSeed(db, trackerID: scope.trackerID)
                try TrackerSyncEnrollmentStorage.freezeSnapshot(db, seedID: seedID)
            }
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

    private struct FakeTransport: TrackerSyncProductionSetupTransport {
        let scope: TrackerSyncScope
        let cloud: FakeCloud
        let lease: TrackerSyncFence.Lease

        func validateAccount() async throws { try await cloud.validate(scope.account) }
        func productionTrackerIDs() async -> [UUID] { await cloud.provisioned ? [scope.trackerID] : [] }
        func provisionSeedZone() async { await cloud.provision() }
        func guidedClaim() async -> UUID? { await cloud.claim }
        func createGuidedClaim(_ id: UUID) async throws -> UUID { try await cloud.createClaim(id) }
        func checkUnseededGuidedZone() async throws {
            guard await cloud.seed == nil else { throw ArcError.conflict("Already seeded") }
        }
        func requireGuidedClaim(_ id: UUID) async throws {
            guard await cloud.claim == id else { throw ArcError.conflict("Wrong claim") }
        }
        func changes(since token: Data?) async throws -> TrackerSyncPage {
            try await cloud.page(account: scope.account)
        }
        func record(for key: TrackerSyncStorage.Key) async -> TrackerSyncRecord? {
            await cloud.savedRecord(key.id, account: scope.account)
        }
        func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key]) async -> TrackerSyncSeedBatch {
            await cloud.lookupSeedRecords(keys, owner: scope.account)
        }
        func createSeedRecords(_ bodies: [TrackerSyncStorage.Key: TrackerSyncRecordBody]) async throws
            -> TrackerSyncSeedBatch
        {
            var outcomes: [TrackerSyncStorage.Key: Result<TrackerSyncSeedBatch.Receipt, any Error>] = [:]
            for (key, body) in bodies {
                do {
                    outcomes[key] = .success(
                        .record(
                            try await cloud.save(
                                body, key: key, expected: nil, advance: nil, owner: scope.account, lease: lease)))
                } catch {
                    outcomes[key] = .failure(error)
                }
            }
            return .init(outcomes: outcomes)
        }
        func counter() async -> TrackerSyncCounter? { await cloud.seed?.counter }
        func seed() async -> TrackerSyncRemoteSeed? { await cloud.seedReceipt() }
        func reserveSeed(id: UUID, highWater: Int) async -> TrackerSyncRemoteSeed {
            await cloud.setSeed(id: id, highWater: highWater, complete: false)
        }
        func completeSeed(_ seed: TrackerSyncRemoteSeed) async -> TrackerSyncRemoteSeed {
            await cloud.finishSeed(seed)
        }
        func save(
            _ body: TrackerSyncRecordBody, for key: TrackerSyncStorage.Key, expectedRevision: String?,
            advancing counter: TrackerSyncCounterAdvance?
        ) async throws -> TrackerSyncRecord {
            try await cloud.save(
                body, key: key, expected: expectedRevision, advance: counter, owner: scope.account, lease: lease)
        }
        func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async throws {
            try await cloud.setAsset(asset, data: data, lease: lease)
        }
        func downloadAsset(_ asset: TrackerSyncAsset) async -> Data? {
            await cloud.download(asset, owner: scope.account)
        }
    }

    private actor FakeCloud {
        private var account: String? = "original"
        private var records: [String: [String: TrackerSyncRecord]] = [:]
        private var writes: [String: Int] = [:]
        private var assets: [TrackerSyncAsset: Data] = [:]
        private var heldWrite: (gate: Gate, afterCommit: Bool)?
        private var heldDownload: Gate?
        private var heldSeedRead: (gate: Gate, skip: Int)?
        private var heldPage: Gate?
        private var failPage = false
        private var pageError: (any Error)?
        private var heldAsset: Gate?
        private var heldSeedCompletion: Gate?
        private(set) var seed: TrackerSyncRemoteSeed?
        private(set) var claim: UUID?
        private(set) var provisioned = false

        func provision() { provisioned = true }
        func createClaim(_ id: UUID) throws -> UUID {
            guard claim == nil else { throw TrackerSyncTransportError.conditionalConflict }
            claim = id
            return id
        }
        private(set) var validationCount = 0
        private(set) var accountLookups = 0
        private(set) var uploadWaiting = false
        private(set) var uploadWasCancelled = false
        private(set) var downloadWaiting = false
        private(set) var seedReadWaiting = false
        private(set) var assetWaiting = false
        private(set) var requestedAccounts: Set<String> = []

        func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key], owner: String) -> TrackerSyncSeedBatch {
            .init(
                outcomes: Dictionary(
                    uniqueKeysWithValues: keys.map { key in
                        (key, .success(records[owner]?[key.id].map(TrackerSyncSeedBatch.Receipt.record) ?? .absent))
                    }))
        }

        func currentAccount() throws -> String {
            guard let account else { throw CloudKitTrackerSyncTransport.AccountError.unavailable }
            return account
        }
        func lookupAccount() throws -> String {
            accountLookups += 1
            return try currentAccount()
        }
        func changeAccount(to account: String?) { self.account = account }
        func validate(_ owner: String) throws {
            validationCount += 1
            requestedAccounts.insert(owner)
            guard try currentAccount() == owner else { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
        }
        func holdNextPage(behind gate: Gate) { heldPage = gate }
        func failNextPage() { failPage = true }
        func failNextPage(with error: any Error) { pageError = error }
        func page(account: String) async throws -> TrackerSyncPage {
            if let error = pageError {
                pageError = nil
                throw error
            }
            if failPage {
                failPage = false
                throw TrackerSyncTransportError.retryable()
            }
            if let gate = heldPage {
                heldPage = nil
                await gate.wait()
            }
            return .init(
                records: (records[account] ?? [:]).values.map { $0 }, token: Data([1]), moreComing: false,
                containsCounter: seed != nil, completedSeedID: seed?.isComplete == true ? seed?.id : nil)
        }
        func holdSeedRead(behind gate: Gate, skipping skip: Int = 0) {
            heldSeedRead = (gate, skip)
            seedReadWaiting = false
        }
        func seedReceipt() async -> TrackerSyncRemoteSeed? {
            if let hold = heldSeedRead {
                if hold.skip > 0 {
                    heldSeedRead = (hold.gate, hold.skip - 1)
                } else {
                    heldSeedRead = nil
                    seedReadWaiting = true
                    await hold.gate.wait()
                }
            }
            return seed
        }
        func setSeed(id: UUID, highWater: Int, complete: Bool) -> TrackerSyncRemoteSeed {
            let marker = TrackerSyncRemoteSeed(
                id: id, counter: .init(highWater: highWater, revision: UUID().uuidString), isComplete: complete)
            seed = marker
            return marker
        }
        func holdSeedCompletion(behind gate: Gate) { heldSeedCompletion = gate }
        func finishSeed(_ seed: TrackerSyncRemoteSeed) async -> TrackerSyncRemoteSeed {
            if let gate = heldSeedCompletion {
                heldSeedCompletion = nil
                await gate.wait()
            }
            return setSeed(id: seed.id, highWater: seed.counter.highWater, complete: true)
        }
        func holdNextTicket(behind gate: Gate, afterCommit: Bool) { heldWrite = (gate, afterCommit) }
        func savedRecord(_ id: String, account: String) -> TrackerSyncRecord? { records[account]?[id] }
        func acceptedSaves(for id: String) -> Int { writes[id, default: 0] }

        func save(
            _ body: TrackerSyncRecordBody, key: TrackerSyncStorage.Key, expected: String?,
            advance: TrackerSyncCounterAdvance?, owner: String, lease: TrackerSyncFence.Lease
        ) async throws -> TrackerSyncRecord {
            let hold = key.kind == .ticket ? heldWrite : nil
            if hold != nil { heldWrite = nil }
            if let hold, !hold.afterCommit {
                uploadWaiting = true
                await hold.gate.wait()
                uploadWasCancelled = Task.isCancelled
            }
            try lease.check()
            try validate(owner)
            guard records[owner]?[key.id]?.revision == expected else {
                throw TrackerSyncTransportError.conditionalConflict
            }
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

        func holdNextAsset(behind gate: Gate) {
            heldAsset = gate
            assetWaiting = false
        }
        func setAsset(_ asset: TrackerSyncAsset, data: Data, lease: TrackerSyncFence.Lease) async throws {
            if let gate = heldAsset {
                heldAsset = nil
                assetWaiting = true
                await gate.wait()
            }
            try lease.check()
            assets[asset] = data
        }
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
