import ArcCore
import CloudKit
import Foundation

/// Builds the Production sync session the same way on macOS and iOS.
package enum TrackerSyncProductionSessions {
    @MainActor package static func session(
        for production: TrackerSyncProductionStore, dataSelection: TrackerSyncDataSelection? = nil,
        peerRoot: URL = TrackerSyncProductionSetup.defaultPeerRoot
    ) -> TrackerSyncSession {
        let container = production.container
        let setup = TrackerSyncProductionSetup(
            account: { lease in
                try await CloudKitTrackerSyncTransport.account(in: CKContainer(identifier: container), lease: lease)
            },
            makeTransport: { scope, lease in
                CloudKitTrackerSyncTransport(
                    scope: scope, zoneName: TrackerSyncZones.production(for: scope.trackerID), lease: lease)
            }, peerRoot: peerRoot)
        let configuration = TrackerSyncSession.Configuration(
            mode: .production(production), container: container,
            account: setup.account, makeTransport: { setup.makeTransport($0, $1) }, productionSetup: setup)
        return TrackerSyncSession(store: production.store, configuration: configuration, dataSelection: dataSelection)
    }
}
