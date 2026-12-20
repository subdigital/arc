import Foundation
import GRDB

/// Explicit enrollment; neither call starts a worker.
package struct TrackerSyncEnrollment: Sendable {
    private typealias Storage = TrackerSyncEnrollmentStorage
    private static let maximumSeedAssetsInFlight = 12
    private let store: ArcStore
    private let transport: any TrackerSyncEnrollmentTransport
    private let lease: TrackerSyncFence.Lease
    private let productionSmokeStore: TrackerSyncProductionSmokeStores.ScratchStore?
    private let productionStore: TrackerSyncProductionStore?

    package init(store: ArcStore, transport: any TrackerSyncEnrollmentTransport, lease: TrackerSyncFence.Lease? = nil) {
        self.init(store: store, transport: transport, lease: lease ?? .independent(), productionSmokeStore: nil)
    }

    package init(
        productionSmokeStore: TrackerSyncProductionSmokeStores.ScratchStore,
        transport: any TrackerSyncEnrollmentTransport,
        lease: TrackerSyncFence.Lease
    ) {
        self.init(
            store: productionSmokeStore.store, transport: transport, lease: lease,
            productionSmokeStore: productionSmokeStore)
    }

    package init(
        productionStore: TrackerSyncProductionStore, transport: any TrackerSyncEnrollmentTransport,
        lease: TrackerSyncFence.Lease
    ) {
        self.init(
            store: productionStore.store, transport: transport, lease: lease,
            productionSmokeStore: nil, productionStore: productionStore)
    }

    init(
        store: ArcStore, transport: any TrackerSyncEnrollmentTransport, lease: TrackerSyncFence.Lease,
        productionSmokeStore: TrackerSyncProductionSmokeStores.ScratchStore?,
        productionStore: TrackerSyncProductionStore? = nil
    ) {
        self.store = store
        self.transport = transport
        self.lease = lease
        self.productionSmokeStore = productionSmokeStore
        self.productionStore = productionStore
    }

    package func beginSeed() async throws {
        let scope = try authorizedScope()
        guard productionStore == nil else {
            throw ArcError.invalidArgument("New Production uploads require guided setup and a verified backup.")
        }
        try await checkAccount()
        try await lease.write(to: store) { db in
            guard try canBegin(db, scope: scope, joining: false) else { return }
            let seedID = UUID()
            try Storage.begin(
                db, scope: scope, seedID: seedID, highWater: ArcDatabase.arcTicketNumberHighWater(db), phase: .seeding)
            try Storage.freezeSnapshot(db, seedID: seedID)
        }
    }

    package func beginJoin(expectedSeedID: UUID? = nil) async throws {
        let scope = try authorizedScope()
        guard try await store.read({ try canBegin($0, scope: scope, joining: true) }) else { return }
        try await checkAccount()
        guard let seed = try await transport.seed(), seed.isComplete else {
            throw ArcError.conflict(
                "This tracker has not finished seeding. Wait for the source to complete before joining.")
        }
        guard expectedSeedID == nil || seed.id == expectedSeedID else {
            throw ArcError.conflict("The completed iCloud seed changed. Check for existing Arc data again.")
        }
        if productionStore != nil, scope.trackerID == TrackerSyncProductionStore.guidedTrackerID {
            try await transport.requireGuidedClaim(seed.id)
        }
        try await checkAccount()
        try await lease.write(to: store) { db in
            // Another process could have populated the database while the marker was fetched.
            guard try canBegin(db, scope: scope, joining: true) else { return }
            try Storage.begin(db, scope: scope, seedID: seed.id, highWater: seed.counter.highWater, phase: .joining)
            try TrackerSyncExchangeStorage.markCounterSeen(db)
            try TrackerSyncExchangeStorage.rememberArcNumber(db, number: seed.counter.highWater)
        }
    }

    // Called under the worker's database lock. Local writers continue to capture into the separate outbox.
    func resumeSeed(
        _ state: TrackerSyncEnrollmentStorage.State, onWork: @Sendable (TrackerSyncWorker.Work) async -> Void
    ) async throws {
        let scope = try authorizedScope()
        await onWork(.preparingUpload)
        try await checkAccount()
        let counterWasSeen = try await store.read { try TrackerSyncExchangeStorage.counterWasSeen($0) }
        if productionStore != nil, scope.trackerID == TrackerSyncProductionStore.guidedTrackerID {
            try await checkAccount()
            try await transport.requireGuidedClaim(state.seedID)
            try await checkAccount()
        } else if !counterWasSeen {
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
            reservation.isComplete || reservation.counter.highWater == state.highWater
        else {
            throw ArcError.conflict("The cloud zone does not match this database's seed reservation.")
        }
        try await write { try TrackerSyncExchangeStorage.markCounterSeen($0) }
        if reservation.isComplete {
            guard try await store.read({ try !Storage.hasPendingSnapshots($0) }) else {
                throw ArcError.conflict("The cloud seed is complete but the local snapshot has unresolved records.")
            }
        } else {
            try await uploadSnapshots(seedID: state.seedID, onWork: onWork)
            await onWork(.finishingUpload)
            try await checkAccount()
            let receipt = try await transport.completeSeed(reservation)
            try await checkAccount()
            guard receipt.id == reservation.id, receipt.counter.highWater == reservation.counter.highWater,
                receipt.isComplete
            else {
                throw ArcError(.internal, "Unexpected acknowledgement for the tracker seed completion.")
            }
        }
        try await checkAccount()
        try await write { db in
            try productionStore?.finishSeed(db, scope: scope)
            try Storage.finish(db, phase: .seeded)
        }
    }

    private func uploadSnapshots(seedID: UUID, onWork: @Sendable (TrackerSyncWorker.Work) async -> Void) async throws {
        var (acknowledged, total) = try await store.read { try Storage.seedRecordCounts($0) }
        if total > 0 { await onWork(.uploadingSeed(acknowledged: acknowledged, total: total)) }
        while true {
            try lease.check()
            let snapshots = try await store.read { try Storage.nextSnapshots($0) }
            if snapshots.isEmpty { break }
            let ready = try await confirmFiles(in: snapshots)
            let bodies = Dictionary(uniqueKeysWithValues: ready.map { ($0.key, $0.body(seedID: seedID)) })

            try await checkAccount()
            let lookedUp = try await transport.lookupSeedRecords(ready.map(\.key))
            try await checkAccount()
            let lookup = try await acknowledge(lookedUp, for: bodies, permitsAbsent: true)
            if lookup.count > 0 {
                acknowledged += lookup.count
                await onWork(.uploadingSeed(acknowledged: acknowledged, total: total))
            }
            // Never create from an inconclusive lookup, or dispatch more work during server backoff.
            if let failure = lookup.failure { throw failure }
            if lookup.absent.isEmpty { continue }

            try await checkAccount()
            let created = try await transport.createSeedRecords(lookup.absent)
            try await checkAccount()
            let creation = try await acknowledge(created, for: lookup.absent, permitsAbsent: false)
            if creation.count > 0 {
                acknowledged += creation.count
                await onWork(.uploadingSeed(acknowledged: acknowledged, total: total))
            }
            if let failure = creation.failure { throw failure }
        }
        guard acknowledged == total else {
            throw ArcError(.internal, "The frozen seed snapshot still has unresolved records.")
        }
    }

    private static func combinedSeedUploadFailure(_ first: (any Error)?, _ next: any Error) -> any Error {
        guard let first else { return next }
        guard case TrackerSyncTransportError.retryable(let firstDelay) = first else { return first }
        guard case TrackerSyncTransportError.retryable(let nextDelay) = next else { return next }
        let retryAfter = [firstDelay, nextDelay].compactMap { $0 }.filter(\.isFinite).max()
        return TrackerSyncTransportError.retryable(retryAfter: retryAfter)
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

    private func acknowledge(
        _ batch: TrackerSyncSeedBatch, for expected: [TrackerSyncStorage.Key: TrackerSyncRecordBody],
        permitsAbsent: Bool
    ) async throws -> (count: Int, absent: [TrackerSyncStorage.Key: TrackerSyncRecordBody], failure: (any Error)?) {
        guard batch.outcomes.keys.allSatisfy({ expected[$0] != nil }) else {
            throw ArcError.conflict("CloudKit returned an unrequested seed record receipt.")
        }
        var records: [TrackerSyncRecord] = []
        var absent: [TrackerSyncStorage.Key: TrackerSyncRecordBody] = [:]
        var failure: (any Error)?
        func noteFailure(_ error: any Error) throws {
            if error is CancellationError { throw error }
            // A racing conditional create may be ours (a lost reply) or a mismatch. A fresh lookup decides.
            let retry =
                error as? TrackerSyncTransportError == .conditionalConflict
                ? TrackerSyncTransportError.retryable() : error
            failure = Self.combinedSeedUploadFailure(failure, retry)
        }
        if let requestFailure = batch.requestFailure { try noteFailure(requestFailure) }
        for (key, body) in expected {
            switch batch.outcomes[key] {
            case .success(.absent) where permitsAbsent:
                absent[key] = body
            case .success(.record(let record)):
                if record.key == key, record.body == body, !record.revision.isEmpty {
                    records.append(record)
                } else {
                    try noteFailure(
                        ArcError.conflict(
                            "The remote \(key.kind.rawValue) \(key.id) does not match the frozen seed snapshot."))
                }
            case .success(.absent), nil:
                try noteFailure(TrackerSyncTransportError.retryable())
            case .failure(let error):
                try noteFailure(error)
            }
        }
        if !records.isEmpty {
            let confirmed = records
            try await write { db in
                for record in confirmed { try Storage.acknowledge(db, record: record) }
            }
        }
        return (records.count, absent, failure)
    }

    private func confirmFiles(in snapshots: [Storage.Snapshot]) async throws -> [Storage.Snapshot] {
        let pending = snapshots.compactMap { snapshot in
            snapshot.assetConfirmed ? nil : snapshot.fileTitle.map { (snapshot, $0) }
        }
        guard !pending.isEmpty else { return snapshots }
        return try await withThrowingTaskGroup(of: Storage.Snapshot.self) { group in
            // Only these tasks hold file bytes. Drain admitted work on retry so valid asset confirmations persist.
            var next = 0
            var inFlight = 0
            var confirmed: [Int64: Storage.Snapshot] = [:]
            var failure: (any Error)?
            while true {
                while inFlight < Self.maximumSeedAssetsInFlight, next < pending.count, failure == nil {
                    try lease.check()
                    let (snapshot, title) = pending[next]
                    guard group.addTaskUnlessCancelled(operation: { try await confirmFile(snapshot, title: title) })
                    else {
                        throw CancellationError()
                    }
                    next += 1
                    inFlight += 1
                }
                guard let result = await group.nextResult() else { break }
                inFlight -= 1
                try lease.check()
                switch result {
                case .success(let snapshot):
                    confirmed[snapshot.ordinal] = snapshot
                case .failure(let error as CancellationError):
                    throw error
                case .failure(let error):
                    failure = Self.combinedSeedUploadFailure(failure, error)
                }
            }
            if let failure { throw failure }
            return snapshots.map { confirmed[$0.ordinal] ?? $0 }
        }
    }

    private func confirmFile(_ snapshot: Storage.Snapshot, title: String) async throws -> Storage.Snapshot {
        guard let assetTransport = transport as? any TrackerSyncAssetTransport else {
            throw ArcError.conflict("Cannot seed \(title): attachment upload is not available for this transport.")
        }
        guard let path = snapshot.sourcePath, let data = try? AttachmentFiles.read(path, in: store.attachmentsDirectory)
        else {
            throw ArcError.conflict(
                "Cannot seed \(title): no readable local bytes. Restore the file and resume seeding.")
        }
        let asset = TrackerSyncAsset(data: data)
        let fields = try TrackerSyncFields(snapshot.fields, kind: .attachment)
        if let expectedDigest = try fields.text("assetDigest"),
            try expectedDigest != asset.digest || fields.attachmentSize() != asset.size
        {
            throw ArcError.conflict("Cannot seed \(title): the local bytes do not match the recorded asset.")
        }
        try await checkAccount()
        try await assetTransport.confirmAsset(asset, data: data)
        try await checkAccount()
        return try await write { try Storage.confirmAsset($0, for: snapshot, asset: asset) }
    }

    private func canBegin(_ db: Database, scope: TrackerSyncScope, joining: Bool) throws -> Bool {
        let canBegin = try Storage.canBegin(db, scope: scope, joining: joining)
        if canBegin {
            try productionStore?.validateNewEnrollment(db, joining: joining)
        } else {
            try productionStore?.requireBound(db, scope: scope)
        }
        return canBegin
    }

    private func authorizedScope() throws -> TrackerSyncScope {
        let scope = transport.scope
        let allowed =
            productionSmokeStore.map { $0.permits(scope, for: store) }
            ?? productionStore.map { $0.permits(scope, for: store) }
            ?? (scope.environment == "Development")
        guard allowed else {
            throw ArcError.invalidArgument("Production tracker enrollment requires explicit Production authorization.")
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
