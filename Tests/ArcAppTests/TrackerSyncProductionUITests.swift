import ArcCore
import Foundation
import GRDB
import Testing

@testable import ArcApp
@testable import ArcSync

@Suite struct TrackerSyncProductionUITests {
    private static let container = "test.container"

    @Test func invocationSeparatesProductionFromPreviewDevelopmentAndSmoke() throws {
        let flag = TrackerSyncProductionUI.flag
        let prep = [flag, "--prepare-join"]
        let invocation = try TrackerSyncProductionUI.Invocation(arguments: [flag], environment: [:])
        #expect(!invocation.prepareJoin)
        #expect(invocation.path == ArcDatabase.resolvePath(environment: [:]))
        for arguments in [[], prep, [flag, TrackerSyncDevelopmentUI.flag], [flag, TrackerSyncProductionSmoke.flag]] {
            #expect(throws: ArcError.self) {
                try TrackerSyncProductionUI.Invocation(arguments: arguments, environment: [:])
            }
        }
        #expect(throws: ArcError.self) {
            try TrackerSyncProductionUI.Invocation(arguments: [flag], environment: ["ARC_SYNC_PREVIEW_SESSION": ""])
        }
        let prepared = try TrackerSyncProductionUI.Invocation(
            arguments: prep, environment: [ArcDatabase.pathEnvironmentKey: "/peer/arc.sqlite"])
        #expect(prepared.prepareJoin)
        #expect(prepared.path == "/peer/arc.sqlite")
        let id = UUID()
        #expect(TrackerSyncProductionUI.zoneName(for: id) == "ArcTrackerProduction-\(id.uuidString)")
    }

    @MainActor @Test func adHocHostFailsBeforePreparingOrOpeningDatabase() throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("arc.sqlite").path
        let error = #expect(throws: ArcError.self) {
            try TrackerSyncProductionUI.open(
                arguments: [TrackerSyncProductionUI.flag, "--prepare-join"],
                environment: [ArcDatabase.pathEnvironmentKey: path])
        }
        #expect(error?.message.contains("Developer ID Application") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @MainActor @Test func normalUnsignedLaunchKeepsItsSelectedFixtureLocal() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("arc.sqlite").path
        let (store, session, warning) = try TrackerSyncProductionUI.openNormal(environment: [
            ArcDatabase.pathEnvironmentKey: path
        ])
        #expect(store.path == path)
        #expect(session == nil)
        #expect(warning == nil)
        #expect(try await store.trackerSyncScope() == nil)
    }

    @MainActor @Test(arguments: [false, true])
    func selectedMissingOrUnboundPeerFallsBackWithoutCreatingOrReplacingData(unboundPeer: Bool) async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaultsName = "arc-production-selection-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let root = directory.appendingPathComponent("Peers", isDirectory: true)
        let id: UUID
        if unboundPeer {
            let peer = try TrackerSyncProductionStore.createPeer(container: Self.container, in: root)
            id = try #require(
                UUID(uuidString: URL(filePath: peer.store.path).deletingLastPathComponent().lastPathComponent))
        } else {
            id = UUID()
        }
        let saved = ["source": "iCloud", "peer": id.uuidString]
        defaults.set(saved, forKey: TrackerSyncDataSelection.defaultsKey)
        let path = directory.appendingPathComponent("arc.sqlite").path
        let local = try ArcStore(path: path)
        let project = try await local.createProject(name: "Existing local project", ticketPrefix: "ARC")

        let launch = try TrackerSyncProductionUI.openNormal(
            environment: [:], defaultPath: path, defaults: defaults,
            peerRoot: root, signedContainer: { Self.container })
        #expect(launch.store.path == path)
        #expect(launch.warning?.contains("Nothing was replaced") == true)
        #expect(launch.session?.dataSelection?.current == .local)
        #expect(launch.session?.dataSelection?.hasPeer == false)
        #expect(defaults.dictionary(forKey: TrackerSyncDataSelection.defaultsKey) as? [String: String] == saved)
        #expect(try await launch.store.projects().map(\.id) == [project.id])
        if unboundPeer {
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [id.uuidString])
        } else {
            #expect(!FileManager.default.fileExists(atPath: root.path))
        }
        launch.session?.dataSelection?.select(.local)
        #expect(defaults.object(forKey: TrackerSyncDataSelection.defaultsKey) == nil)
        #expect(launch.session?.dataSelection?.warning == nil)
    }

    @Test func guidedPeerCreationRejectsAnAliasedRootWithoutTouchingItsContents() throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("Existing", isDirectory: true)
        try FileManager.default.createDirectory(
            at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let unrelated = target.appendingPathComponent("arc.sqlite")
        try Data([7]).write(to: unrelated)
        let alias = directory.appendingPathComponent("Peers", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        #expect(throws: ArcError.self) {
            try TrackerSyncProductionStore.createPeer(container: Self.container, in: alias)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["arc.sqlite"])
        #expect(try Data(contentsOf: unrelated) == Data([7]))
    }

    @Test func joinPreparationRequiresFreshPrivatePersistentDirectoryAndIsOneShot() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("arc.sqlite").path
        #expect(throws: ArcError.self) { try TrackerSyncProductionStore(path: path, container: Self.container) }
        #expect(!FileManager.default.fileExists(atPath: path))
        let attachments = directory.appendingPathComponent("attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: false)
        #expect(throws: ArcError.self) {
            try TrackerSyncProductionStore(path: path, container: Self.container, prepareJoin: true)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        try FileManager.default.removeItem(at: attachments)
        let store = try TrackerSyncProductionStore(path: path, container: Self.container, prepareJoin: true)
        #expect(try await !store.store.isTrackerSyncEnrolled())
        #expect(throws: ArcError.self) {
            try TrackerSyncProductionStore(path: path, container: Self.container, prepareJoin: true)
        }
        let reopened = try TrackerSyncProductionStore(path: path, container: Self.container)
        guard case .preparedJoin = try await reopened.state() else {
            Issue.record("Reopening a prepared empty peer must preserve its role.")
            return
        }
        let otherContainer = try TrackerSyncProductionStore(path: path, container: "wrong.container")
        await #expect(throws: ArcError.self) { try await otherContainer.state() }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("arc-rejected-\(UUID())")
        try FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let scratchPath = scratch.appendingPathComponent("arc.sqlite").path
        #expect(throws: ArcError.self) {
            try TrackerSyncProductionStore(path: scratchPath, container: Self.container, prepareJoin: true)
        }
        #expect(!FileManager.default.fileExists(atPath: scratchPath))
    }

    @Test(arguments: [
        "ticket_sync_preview_scope", "tracker_sync_development_ui", "tracker_sync_development_binding",
        "tracker_sync_production_smoke",
    ])
    func refusesVerificationAndPreviewBindingsEvenAtPersistentPaths(marker: String) async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("arc.sqlite").path
        let local = try ArcStore(path: path)
        try await local.pool.write { db in
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, 'test')", arguments: [marker])
        }
        let store = try TrackerSyncProductionStore(path: path, container: Self.container)
        await #expect(throws: ArcError.self) { try await store.state() }
        #expect(try await local.trackerSyncScope() == nil)
    }

    private func privateDirectory() throws -> URL {
        let directory = URL.cachesDirectory.appendingPathComponent(
            "arc-production-ui-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
}
