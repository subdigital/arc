import Foundation
import GRDB

/// Explicit entry points for a Development tracker. Neither call starts a worker.
package struct TrackerSyncEnrollment: Sendable {
    private typealias Storage = TrackerSyncEnrollmentStorage
    private let store: ArcStore
    private let transport: any TrackerSyncEnrollmentTransport
    private let lease: TrackerSyncFence.Lease

    package init(store: ArcStore, transport: any TrackerSyncEnrollmentTransport, lease: TrackerSyncFence.Lease? = nil) {
        self.store = store
        self.transport = transport
        self.lease = lease ?? .independent()
    }

    package func beginSeed() async throws {
        let scope = try developmentScope()
        try await checkAccount()
        try await lease.write(to: store) { db in
            guard try Storage.canBegin(db, scope: scope, joining: false) else { return }
            let seedID = UUID()
            try Storage.begin(db, scope: scope, seedID: seedID, highWater: ArcDatabase.arcTicketNumberHighWater(db), phase: .seeding)
            try Storage.freezeSnapshot(db, seedID: seedID)
        }
    }

    package func beginJoin() async throws {
        let scope = try developmentScope()
        guard try await store.read({ try Storage.canBegin($0, scope: scope, joining: true) }) else { return }
        try await checkAccount()
        guard let seed = try await transport.seed(), seed.isComplete else {
            throw ArcError.conflict("This tracker has not finished seeding. Wait for the source to complete before joining.")
        }
        try await checkAccount()
        try await lease.write(to: store) { db in
            // Another process could have populated the database while the marker was fetched.
            guard try Storage.canBegin(db, scope: scope, joining: true) else { return }
            try Storage.begin(db, scope: scope, seedID: seed.id, highWater: seed.counter.highWater, phase: .joining)
            try TrackerSyncExchangeStorage.markCounterSeen(db)
            try TrackerSyncExchangeStorage.rememberArcNumber(db, number: seed.counter.highWater)
        }
    }

    // Called under the worker's database lock. Local writers continue to capture into the separate outbox.
    func resumeSeed(_ state: TrackerSyncEnrollmentStorage.State) async throws {
        _ = try developmentScope()
        let counterWasSeen = try await store.read { try TrackerSyncExchangeStorage.counterWasSeen($0) }
        if !counterWasSeen {
            try await checkAccount()
            try await transport.provisionSeedZone()
        }
        let current = try await transport.seed()
        try await checkAccount()
        let reservation: TrackerSyncRemoteSeed
        if let current {
            reservation = current
        } else {
            guard !counterWasSeen else {
                throw ArcError.conflict("The tracker seed reservation is missing. Refusing to recreate the counter.")
            }
            // A counterless zone must still be fresh, not an old preview or a partially used engine zone.
            try await requireUnusedZone()
            reservation = try await transport.reserveSeed(id: state.seedID, highWater: state.highWater)
            try await checkAccount()
        }
        guard reservation.id == state.seedID, reservation.counter.highWater >= state.highWater,
              reservation.isComplete || reservation.counter.highWater == state.highWater else {
            throw ArcError.conflict("The cloud zone does not match this database's seed reservation.")
        }
        try await write { try TrackerSyncExchangeStorage.markCounterSeen($0) }
        if reservation.isComplete {
            guard try await store.read({ try Storage.nextSnapshot($0) == nil }) else {
                throw ArcError.conflict("The cloud seed is complete but the local snapshot has unresolved records.")
            }
        } else {
            while let snapshot = try await store.read({ try Storage.nextSnapshot($0) }) {
                try lease.check()
                if let title = snapshot.fileTitle, !snapshot.assetConfirmed {
                    try await confirmFile(snapshot, title: title)
                    continue
                }
                try await upload(snapshot, seedID: state.seedID)
            }
            try await checkAccount()
            let receipt = try await transport.completeSeed(reservation)
            try await checkAccount()
            guard receipt.id == reservation.id, receipt.counter.highWater == reservation.counter.highWater, receipt.isComplete else {
                throw ArcError(.internal, "Unexpected acknowledgement for the tracker seed completion.")
            }
        }
        try await checkAccount()
        try await write { try Storage.finish($0, phase: .seeded) }
    }

    private func requireUnusedZone() async throws {
        var token: Data?
        repeat {
            let page = try await transport.changes(since: token)
            try await checkAccount()
            guard page.records.isEmpty, !page.containsCounter else {
                throw ArcError.conflict("The cloud zone already contains tracker data. Seed into a fresh tracker zone.")
            }
            guard page.moreComing else { return }
            token = page.token
        } while true
    }

    private func upload(_ snapshot: TrackerSyncEnrollmentStorage.Snapshot, seedID: UUID) async throws {
        let body = snapshot.body(seedID: seedID)
        let record: TrackerSyncRecord
        if let existing = try await transport.record(for: snapshot.key) {
            record = existing
        } else {
            try await checkAccount()
            record = try await transport.save(body, for: snapshot.key, expectedRevision: nil, advancing: nil)
        }
        try await checkAccount()
        guard record.key == snapshot.key, record.body == body else {
            throw ArcError.conflict("The remote \(snapshot.key.kind.rawValue) \(snapshot.key.id) does not match the frozen seed snapshot.")
        }
        try await write { try Storage.acknowledge($0, record: record) }
    }

    private func confirmFile(_ snapshot: TrackerSyncEnrollmentStorage.Snapshot, title: String) async throws {
        guard let assetTransport = transport as? any TrackerSyncAssetTransport else {
            throw ArcError.conflict("Cannot seed \(title): attachment upload is not available for this transport.")
        }
        guard let path = snapshot.sourcePath, let data = try? AttachmentFiles.read(path, in: store.attachmentsDirectory) else {
            throw ArcError.conflict("Cannot seed \(title): no readable local bytes. Restore the file and resume seeding.")
        }
        let asset = TrackerSyncAsset(data: data)
        let fields = try TrackerSyncFields(snapshot.fields, kind: .attachment)
        if let expectedDigest = try fields.text("assetDigest"),
           try expectedDigest != asset.digest || fields.attachmentSize() != asset.size {
            throw ArcError.conflict("Cannot seed \(title): the local bytes do not match the recorded asset.")
        }
        try await checkAccount()
        try await assetTransport.confirmAsset(asset, data: data)
        try await checkAccount()
        try await write { try Storage.confirmAsset($0, for: snapshot, asset: asset) }
    }

    private func developmentScope() throws -> TrackerSyncScope {
        let scope = transport.scope
        guard scope.environment == "Development" else {
            throw ArcError.invalidArgument("Production tracker enrollment is not enabled.")
        }
        guard !scope.container.isEmpty, !scope.account.isEmpty else {
            throw ArcError.invalidArgument("Tracker enrollment requires a configured cloud container and account.")
        }
        return scope
    }

    private func checkAccount() async throws {
        try await lease.checkAccount(using: transport)
    }

    private func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let scope = transport.scope
        return try await lease.write(to: store) { db in
            guard try TrackerSyncExchangeStorage.boundScope(db) == scope else {
                throw ArcError.invalidArgument("The database no longer matches the tracker enrollment scope.")
            }
            return try body(db)
        }
    }
}
