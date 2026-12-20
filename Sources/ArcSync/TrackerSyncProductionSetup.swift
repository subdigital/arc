import ArcCore
import CloudKit
import Foundation

package protocol TrackerSyncProductionSetupTransport: TrackerSyncEnrollmentTransport, TrackerSyncAssetTransport {
    func productionTrackerIDs() async throws -> [UUID]
    func guidedClaim() async throws -> UUID?
    func createGuidedClaim(_ id: UUID) async throws -> UUID
    func checkUnseededGuidedZone() async throws
}

/// Read-only discovery is separate from the actions that create a backup, claim an upload, or bind a peer.
package struct TrackerSyncProductionSetup: Sendable {
    package struct UploadOffer: Equatable, Sendable {
        fileprivate let scope: TrackerSyncScope
    }

    package struct DownloadOffer: Equatable, Sendable {
        fileprivate let scope: TrackerSyncScope
        fileprivate let seedID: UUID
    }

    package struct UploadConfirmation: Sendable {
        fileprivate let offer: UploadOffer
        package let backup: TrackerSyncLocalBackup.Receipt
    }

    package enum Route: Equatable, Sendable {
        case bound(TrackerSyncScope)
        case upload(UploadOffer)
        case download(DownloadOffer)
        case blocked(String)
    }

    package let account: @Sendable (TrackerSyncFence.Lease) async throws -> String
    package let makeTransport:
        @Sendable (TrackerSyncScope, TrackerSyncFence.Lease) -> any TrackerSyncProductionSetupTransport
    package var makeBackup: @Sendable (ArcStore) async throws -> TrackerSyncLocalBackup.Receipt = {
        try await TrackerSyncLocalBackup.create(for: $0)
    }
    package static let defaultPeerRoot = URL.applicationSupportDirectory.appendingPathComponent(
        "Arc Synced Trackers", isDirectory: true)
    package var peerRoot = Self.defaultPeerRoot

    package init(
        account: @escaping @Sendable (TrackerSyncFence.Lease) async throws -> String,
        makeTransport:
            @escaping @Sendable (TrackerSyncScope, TrackerSyncFence.Lease) -> any TrackerSyncProductionSetupTransport,
        makeBackup: @escaping @Sendable (ArcStore) async throws -> TrackerSyncLocalBackup.Receipt = {
            try await TrackerSyncLocalBackup.create(for: $0)
        },
        peerRoot: URL = Self.defaultPeerRoot
    ) {
        self.account = account
        self.makeTransport = makeTransport
        self.makeBackup = makeBackup
        self.peerRoot = peerRoot
    }

    package func discover(for local: TrackerSyncProductionStore, lease: TrackerSyncFence.Lease) async throws -> Route {
        let state = try await local.state()
        try lease.check()
        if case .bound(let scope, _) = state { return .bound(scope) }
        let owner = try await account(lease)
        try lease.check()
        guard !owner.isEmpty, owner != CKCurrentUserDefaultName else {
            throw CloudKitTrackerSyncTransport.AccountError.unavailable
        }
        let guided = scope(for: TrackerSyncProductionStore.guidedTrackerID, container: local.container, account: owner)
        let pending = try await local.pendingGuidedClaim()
        if let pending, pending.scope != guided { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
        let catalog = makeTransport(guided, lease)
        try await checkAccount(owner, lease: lease)
        let ids = try await catalog.productionTrackerIDs()
        try await checkAccount(owner, lease: lease)
        guard ids.count == Set(ids).count else {
            throw ArcError.conflict("CloudKit returned duplicate Arc tracker zones.")
        }

        var completed: [DownloadOffer] = []
        var hasIncomplete = false
        for id in ids {
            let candidate = scope(for: id, container: local.container, account: owner)
            let transport = id == guided.trackerID ? catalog : makeTransport(candidate, lease)
            try lease.check()
            let seed = try await transport.seed()
            try await checkAccount(owner, lease: lease)
            if let seed {
                if candidate == guided {
                    try await catalog.requireGuidedClaim(seed.id)
                    try await checkAccount(owner, lease: lease)
                }
                if seed.isComplete {
                    completed.append(.init(scope: candidate, seedID: seed.id))
                } else {
                    hasIncomplete = true
                }
            } else if candidate == guided {
                let claim = try await catalog.guidedClaim()
                try await catalog.checkUnseededGuidedZone()
                try await checkAccount(owner, lease: lease)
                if let claim, claim != pending?.id { hasIncomplete = true }
            } else {
                return .blocked("Arc couldn’t verify an existing copy of Arc data in iCloud. Nothing was uploaded.")
            }
        }

        if completed.count > 1 {
            return .blocked("More than one copy of Arc data was found in iCloud. Arc didn’t choose one.")
        }
        if hasIncomplete {
            return .blocked("An iCloud upload hasn’t finished. Resume it on the Mac that started the upload.")
        }
        if let source = completed.first { return .download(source) }
        guard case .source = state else {
            return .blocked("This copy of Arc can receive data from iCloud but can’t start a new upload.")
        }
        return .upload(.init(scope: guided))
    }

    package func prepareUpload(
        _ offer: UploadOffer, from local: TrackerSyncProductionStore,
        lease: TrackerSyncFence.Lease
    ) async throws -> UploadConfirmation {
        guard try await discover(for: local, lease: lease) == .upload(offer) else { throw changedRoute() }
        let receipt = try await makeBackup(local.store)
        try await checkAccount(offer.scope.account, lease: lease)
        return .init(offer: offer, backup: receipt)
    }

    package func confirmUpload(
        _ confirmation: UploadConfirmation, from local: TrackerSyncProductionStore,
        lease: TrackerSyncFence.Lease
    ) async throws {
        let offer = confirmation.offer
        guard try await discover(for: local, lease: lease) == .upload(offer) else { throw changedRoute() }
        let pending = try await local.prepareGuidedClaim(scope: offer.scope, backup: confirmation.backup, lease: lease)
        let transport = makeTransport(pending.scope, lease)
        try await checkAccount(pending.scope.account, lease: lease)
        try await transport.provisionSeedZone()
        try await checkAccount(pending.scope.account, lease: lease)
        guard try await transport.seed() == nil else { throw changedRoute() }
        try await transport.checkUnseededGuidedZone()
        try await checkAccount(pending.scope.account, lease: lease)
        var owner = try await transport.guidedClaim()
        try await checkAccount(pending.scope.account, lease: lease)
        if owner == nil {
            do {
                owner = try await transport.createGuidedClaim(pending.id)
            } catch TrackerSyncTransportError.conditionalConflict {
                owner = try await transport.guidedClaim()
            }
        }
        try await checkAccount(pending.scope.account, lease: lease)
        guard owner == pending.id else {
            throw ArcError.conflict(
                "A different database reserved the first upload. This database is still local only.")
        }
        // Recheck the whole catalog after acquiring the claim as well. Older signed builds are not claim-aware.
        guard try await discover(for: local, lease: lease) == .upload(offer),
            try await transport.guidedClaim() == pending.id
        else { throw changedRoute() }
        try await checkAccount(pending.scope.account, lease: lease)
        try await local.bindGuidedSeed(claim: pending, backup: confirmation.backup, lease: lease)
    }

    @concurrent package func download(
        _ offer: DownloadOffer, separatelyFrom local: TrackerSyncProductionStore,
        lease: TrackerSyncFence.Lease
    ) async throws -> TrackerSyncProductionStore {
        guard try await discover(for: local, lease: lease) == .download(offer) else { throw changedRoute() }
        let peer = try TrackerSyncProductionStore.createPeer(container: local.container, in: peerRoot)
        let transport = makeTransport(offer.scope, lease)
        try await checkAccount(offer.scope.account, lease: lease)
        try await TrackerSyncEnrollment(productionStore: peer, transport: transport, lease: lease).beginJoin(
            expectedSeedID: offer.seedID)
        return peer
    }

    private func scope(for id: UUID, container: String, account: String) -> TrackerSyncScope {
        .init(
            trackerID: id, container: container, environment: TrackerSyncProductionStore.environment, account: account)
    }

    private func checkAccount(_ expected: String, lease: TrackerSyncFence.Lease) async throws {
        try lease.check()
        let current = try await account(lease)
        try lease.check()
        guard current == expected else { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
    }

    private func changedRoute() -> ArcError {
        .conflict("Available iCloud data changed since setup was checked. Check again before continuing.")
    }
}
