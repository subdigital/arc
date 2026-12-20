import ArcCore
import ArcSync
import CloudKit
import Foundation
import GRDB

/// Explicit, one-shot seed and fresh join; never launches the app or accepts a database path.
enum TrackerSyncProductionSmoke {
    static let flag = "--tracker-sync-production-smoke"
    private static let environment = TrackerSyncProductionSmokeStores.environment

    protocol Transport: TrackerSyncEnrollmentTransport, TrackerSyncAssetTransport {
        func prepareZone(createIfMissing: Bool, requireFresh: Bool) async throws
    }

    struct Invocation {
        let trackerID: UUID

        init(arguments: [String], environment: [String: String]) throws {
            guard arguments.count == 2, arguments[0] == flag, let trackerID = UUID(uuidString: arguments[1]) else {
                throw ArcError.invalidArgument("Usage: ArcApp \(flag) <fresh tracker UUID>")
            }
            guard environment[ArcDatabase.pathEnvironmentKey] == nil, environment["ARC_SYNC_PREVIEW_SESSION"] == nil
            else {
                throw ArcError.invalidArgument(
                    "Unset ARC_DB_PATH and ARC_SYNC_PREVIEW_SESSION before running Production smoke.")
            }
            self.trackerID = trackerID
        }

        var zoneName: String { "ArcTrackerProductionSmoke-\(trackerID.uuidString)" }
    }

    static func run(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment)
        async throws
    {
        let invocation = try Invocation(arguments: arguments, environment: environment)
        let container = try TrackerSyncProductionSigning.container(for: "Production smoke")
        let stores = try TrackerSyncProductionSmokeStores(trackerID: invocation.trackerID)
        let fence = TrackerSyncFence()
        let observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) {
            _ in
            fence.invalidate()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let lease = fence.lease()
        let account = try await CloudKitTrackerSyncTransport.account(
            in: CKContainer(identifier: container), lease: lease)
        let scope = TrackerSyncScope(
            trackerID: invocation.trackerID, container: container, environment: Self.environment, account: account)
        let transport = CloudKitTrackerSyncTransport(scope: scope, zoneName: invocation.zoneName, lease: lease)
        let asset = try await runFixture(stores: stores, transport: transport, lease: lease)
        print(
            "Production smoke passed in \(invocation.zoneName): seeded, fresh join, and fetched \(asset.size) matching bytes (SHA-256 \(asset.digest))."
        )
    }

    static func runFixture(
        stores: TrackerSyncProductionSmokeStores, transport: any Transport, lease: TrackerSyncFence.Lease
    ) async throws -> TrackerSyncAsset {
        let scope = transport.scope
        guard scope.trackerID == stores.trackerID, scope.environment == environment, !scope.container.isEmpty,
            !scope.account.isEmpty, scope.account != CKCurrentUserDefaultName
        else {
            throw ArcError.invalidArgument(
                "Production smoke requires its tracker UUID and an explicit Production cloud account and container.")
        }
        let source = stores.source.store
        let peer = stores.peer.store
        let project = try await source.createProject(name: "Arc Production smoke fixture")
        let ticket = try await source.createTicket(NewTicket(title: "Synthetic smoke ticket", projectId: project.id))
        let bytes = Data("Arc Production smoke fixture \(scope.trackerID.uuidString)\n".utf8)
        let file = try await source.addFile(ticketId: ticket.id, data: bytes, filename: "arc-production-smoke.txt")

        try await transport.prepareZone(createIfMissing: true, requireFresh: true)
        try await TrackerSyncEnrollment(productionSmokeStore: stores.source, transport: transport, lease: lease)
            .beginSeed()
        try await TrackerSyncWorker(store: source, transport: transport, lease: lease).syncProductionSmokeOnce(
            for: stores.source)

        try await TrackerSyncEnrollment(productionSmokeStore: stores.peer, transport: transport, lease: lease)
            .beginJoin()
        try await TrackerSyncWorker(store: peer, transport: transport, lease: lease).syncProductionSmokeOnce(
            for: stores.peer)
        let fixtureMatches = try await peer.pool.read { db in
            try Project.fetchCount(db) == 1 && Ticket.fetchCount(db) == 1 && Attachment.fetchCount(db) == 1
                && Project.fetchOne(db, key: project.id)?.name == project.name
                && Ticket.fetchOne(db, key: ticket.id).map {
                    $0.projectId == project.id && $0.title == ticket.title && $0.identifier == ticket.identifier
                } == true
        }
        let asset = TrackerSyncAsset(data: bytes)
        let files = try await peer.attachments(ticketId: ticket.id)
        guard fixtureMatches, let joinedFile = files.first, joinedFile.id == file.id, joinedFile.kind == .file,
            joinedFile.title == file.title, joinedFile.assetDigest == asset.digest, joinedFile.size == asset.size,
            joinedFile.path == nil, peer.fileURL(for: joinedFile) == nil
        else {
            throw ArcError.conflict("Production smoke peer did not join the expected uncached fixture.")
        }
        let fetched = try await TrackerSyncAttachments(store: peer).file(
            id: file.id, transport: transport, lease: lease)
        guard try Data(contentsOf: fetched) == bytes else {
            throw ArcError.conflict("Production smoke peer attachment bytes do not match the synthetic source.")
        }
        try lease.check()
        return asset
    }
}

extension CloudKitTrackerSyncTransport: TrackerSyncProductionSmoke.Transport {}
