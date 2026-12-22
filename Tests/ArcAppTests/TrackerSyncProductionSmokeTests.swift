import ArcCore
import CloudKit
import Foundation
import GRDB
import Testing

@testable import ArcApp
@testable import ArcSync

@Suite struct TrackerSyncProductionSmokeTests {
    private typealias FakeTransport = TrackerSyncDevelopmentTests.CounterTestTransport

    @Test func invocationRejectsDatabaseOverridesAndOtherModes() throws {
        let id = UUID()
        let args = [TrackerSyncProductionSmoke.flag, id.uuidString]
        let invocation = try TrackerSyncProductionSmoke.Invocation(arguments: args, environment: [:])
        #expect(invocation.zoneName == "ArcTrackerProductionSmoke-\(id)")
        for rejected in [
            [], [args[0]], [args[0], "not-a-uuid"], args + [TrackerSyncDevelopmentUI.flag],
            [TrackerSyncDevelopment.flag, id.uuidString],
        ] {
            #expect(throws: ArcError.self) {
                try TrackerSyncProductionSmoke.Invocation(arguments: rejected, environment: [:])
            }
        }
        for rejected in [
            [ArcDatabase.pathEnvironmentKey: ArcDatabase.resolvePath(environment: [:])],
            [ArcDatabase.pathEnvironmentKey: ""], ["ARC_SYNC_PREVIEW_SESSION": ""],
        ] {
            #expect(throws: ArcError.self) {
                try TrackerSyncProductionSmoke.Invocation(arguments: args, environment: rejected)
            }
        }
    }

    @Test func unsignedHostFailsBeforeOpeningScratchStores() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let args = [TrackerSyncProductionSmoke.flag, scratch.id.uuidString]
        let error = await #expect(throws: ArcError.self) {
            try await TrackerSyncProductionSmoke.run(arguments: args, environment: [:])
        }
        #expect(error?.message.contains("Developer ID Application") == true)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: scratch.directory.path) == [
                TrackerSyncProductionSmokeStores.markerName
            ])
    }

    @Test func scratchRejectsMissingMarkerAndExistingDatabaseWithoutOpeningIt() async throws {
        let scratch = try Scratch(marked: false)
        defer { scratch.remove() }
        #expect(throws: ArcError.self) { try scratch.open() }
        try scratch.mark()
        let path = scratch.directory.appendingPathComponent("tracker.sqlite").path
        let unrelated = try ArcStore(path: path)
        #expect(throws: ArcError.self) { try scratch.open() }
        try await unrelated.bindTicketSyncPreview(to: "unrelated-preview")
        let project = try await unrelated.createProject(name: "Unrelated synthetic data", ticketPrefix: "ARC")
        #expect(throws: ArcError.self) { try scratch.open() }
        #expect(try await unrelated.project(id: project.id).name == project.name)
        #expect(try await unrelated.trackerSyncScope() == nil)
    }

    @Test func scratchRejectsSymlinkedMarkerAndDirectory() throws {
        let scratch = try Scratch(marked: false)
        defer { scratch.remove() }
        let target = try Scratch()
        defer { target.remove() }
        try FileManager.default.createSymbolicLink(at: scratch.marker, withDestinationURL: target.marker)
        #expect(throws: ArcError.self) { try scratch.open() }
        scratch.remove()
        try FileManager.default.createSymbolicLink(at: scratch.directory, withDestinationURL: target.directory)
        defer { try? FileManager.default.removeItem(at: scratch.directory) }
        #expect(throws: ArcError.self) { try scratch.open() }
    }

    @Test func productionSmokeSeedsThenJoinsIndependentFreshStoreAndFetchesUncachedBytes() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stores = try scratch.open()
        #expect(stores.source.store.path != stores.peer.store.path)
        for store in [stores.source.store, stores.peer.store] {
            let marker = try await store.pool.read { db in
                try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'tracker_sync_production_smoke'")
            }
            #expect(marker == scratch.id.uuidString)
        }
        #expect(throws: ArcError.self) { try scratch.open() }
        let scope = scratch.scope()
        let transport = FakeTransport(scope: scope)
        let lease = TrackerSyncFence().lease()
        let result = try await TrackerSyncProductionSmoke.runFixture(stores: stores, transport: transport, lease: lease)
        #expect(result == TrackerSyncAsset(data: Data("Arc Production smoke fixture \(scratch.id)\n".utf8)))
        #expect(await transport.downloads == 1)
        #expect(try await phase(of: stores.source.store) == "seeded")
        #expect(try await phase(of: stores.peer.store) == "joined")
        #expect(try await stores.source.store.trackerSyncScope() == scope)
        #expect(try await stores.peer.store.trackerSyncScope() == scope)
    }

    @Test func ordinaryProductionEnrollmentAndWorkerRejectEvenAProductionScratchStore() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stores = try scratch.open()
        let store = stores.source.store
        let transport = FakeTransport(scope: scratch.scope())
        let worker = TrackerSyncWorker(store: store, transport: transport)
        await #expect(throws: ArcError.self) {
            try await TrackerSyncEnrollment(store: store, transport: transport).beginSeed()
        }
        await #expect(throws: ArcError.self) {
            try await TrackerSyncEnrollment(store: store, transport: transport).beginJoin()
        }
        await #expect(throws: ArcError.self) { try await worker.syncOnce() }
        await #expect(throws: ArcError.self) { try await worker.syncProductionSmokeOnce(for: stores.peer) }
        #expect(try await store.trackerSyncScope() == nil)
        #expect(await transport.seed() == nil)
    }

    @Test func productionSmokeRefusesExistingZoneAndInvalidAccount() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stores = try scratch.open()
        let lease = TrackerSyncFence().lease()
        let alias = FakeTransport(scope: scratch.scope(account: CKCurrentUserDefaultName))
        await #expect(throws: ArcError.self) {
            try await TrackerSyncProductionSmoke.runFixture(stores: stores, transport: alias, lease: lease)
        }
        #expect(try await stores.source.store.projects().isEmpty)
        let existing = FakeTransport(scope: scratch.scope(), zoneExists: true)
        await #expect(throws: ArcError.self) {
            try await TrackerSyncProductionSmoke.runFixture(stores: stores, transport: existing, lease: lease)
        }
        #expect(await existing.seed() == nil)
        #expect(try await phase(of: stores.peer.store) == nil)
    }

    @Test func productionSmokeRefusesReplacementAccountAndCorruptAsset() async throws {
        let replaced = try Scratch()
        defer { replaced.remove() }
        let stores = try replaced.open()
        let transport = FakeTransport(scope: replaced.scope())
        let lease = TrackerSyncFence().lease()
        await transport.replaceAccount()
        await #expect(throws: CloudKitTrackerSyncTransport.AccountError.mismatch) {
            try await TrackerSyncProductionSmoke.runFixture(stores: stores, transport: transport, lease: lease)
        }
        #expect(await transport.seed() == nil)
        #expect(await transport.zoneExists == false)
        #expect(try await stores.source.store.trackerSyncScope() == nil)

        let corrupt = try Scratch()
        defer { corrupt.remove() }
        let corruptStores = try corrupt.open()
        let corruptTransport = FakeTransport(scope: corrupt.scope(), corruptDownloads: true)
        await #expect(throws: ArcError.self) {
            try await TrackerSyncProductionSmoke.runFixture(
                stores: corruptStores, transport: corruptTransport, lease: lease)
        }
        #expect(await corruptTransport.downloads == 1)
        #expect(try await phase(of: corruptStores.peer.store) == "joined")
        #expect(!FileManager.default.fileExists(atPath: corruptStores.peer.store.attachmentsDirectory.path))
    }

    private func phase(of store: ArcStore) async throws -> String? {
        try await store.pool.read { try String.fetchOne($0, sql: "SELECT phase FROM tracker_sync_enrollment") }
    }

    private struct Scratch {
        let id = UUID()
        var directory: URL { TrackerSyncProductionSmokeStores.directory(for: id) }
        var marker: URL { directory.appendingPathComponent(TrackerSyncProductionSmokeStores.markerName) }

        init(marked: Bool = true) throws {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            if marked { try mark() }
        }

        func mark() throws {
            try #require(
                FileManager.default.createFile(
                    atPath: marker.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        }

        func open() throws -> TrackerSyncProductionSmokeStores { try TrackerSyncProductionSmokeStores(trackerID: id) }

        func scope(account: String = "fixture-account") -> TrackerSyncScope {
            .init(
                trackerID: id, container: "test.container", environment: TrackerSyncProductionSmokeStores.environment,
                account: account)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }
}
