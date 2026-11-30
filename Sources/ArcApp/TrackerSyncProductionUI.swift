import ArcCore
import ArcSync
import CloudKit
import Foundation

enum TrackerSyncProductionUI {
    static let flag = "--tracker-sync-production-ui"
    static let prepareFlag = "--prepare-join"
    static let zonePrefix = TrackerSyncZones.productionPrefix

    struct Invocation {
        let path: String
        let prepareJoin: Bool

        init(arguments: [String], environment: [String: String]) throws {
            guard arguments == [flag] || arguments == [flag, prepareFlag] else {
                throw ArcError.invalidArgument("Usage: ArcApp \(flag) [\(prepareFlag)]")
            }
            guard environment["ARC_SYNC_PREVIEW_SESSION"] == nil else {
                throw ArcError.invalidArgument("Unset ARC_SYNC_PREVIEW_SESSION before opening Production sync.")
            }
            prepareJoin = arguments == [flag, prepareFlag]
            if prepareJoin {
                guard let path = environment[ArcDatabase.pathEnvironmentKey], path.hasPrefix("/") else {
                    throw ArcError.invalidArgument("Set ARC_DB_PATH to a new, absolute peer database path before using \(prepareFlag).")
                }
            }
            path = ArcDatabase.resolvePath(environment: environment)
        }
    }

    @MainActor static func open(
        arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (ArcStore, TrackerSyncSession) {
        let invocation = try Invocation(arguments: arguments, environment: environment)
        let container = try TrackerSyncProductionSigning.container(for: "Production sync")
        let productionStore = try TrackerSyncProductionStore(path: invocation.path, container: container, prepareJoin: invocation.prepareJoin)
        return (productionStore.store, session(for: productionStore))
    }

    @MainActor static func openNormal(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaultPath: String = ArcDatabase.resolvePath(environment: [:]), defaults: UserDefaults = .standard,
        peerRoot: URL = TrackerSyncProductionSetup.defaultPeerRoot,
        signedContainer: () throws -> String = { try TrackerSyncProductionSigning.container(for: "iCloud Sync") },
        makeSession: @MainActor (TrackerSyncProductionStore, TrackerSyncDataSelection?, URL) -> TrackerSyncSession = session
    ) throws -> (store: ArcStore, session: TrackerSyncSession?, warning: String?) {
        let hasOverride = !(environment[ArcDatabase.pathEnvironmentKey] ?? "").isEmpty
        let path = hasOverride ? ArcDatabase.resolvePath(environment: environment) : defaultPath
        guard environment["ARC_SYNC_PREVIEW_SESSION"] == nil, let container = try? signedContainer() else {
            return (try ArcStore(path: path), nil, nil)
        }
        let selection = hasOverride ? nil : TrackerSyncDataSelection(defaults: defaults)
        if let peer = selection?.reopenSelectedPeer(container: container, in: peerRoot) {
            return (peer.store, makeSession(peer, selection, peerRoot), nil)
        }
        let local = try ArcStore(path: path)
        guard let production = try? TrackerSyncProductionStore(store: local, container: container) else {
            return (local, nil, selection?.warning)
        }
        return (production.store, makeSession(production, selection, peerRoot), selection?.warning)
    }

    @MainActor static func session(for production: TrackerSyncProductionStore, dataSelection: TrackerSyncDataSelection? = nil,
                                   peerRoot: URL = TrackerSyncProductionSetup.defaultPeerRoot) -> TrackerSyncSession {
        let container = production.container
        let setup = TrackerSyncProductionSetup(account: { lease in
            try await CloudKitTrackerSyncTransport.account(in: CKContainer(identifier: container), lease: lease)
        }, makeTransport: { scope, lease in
            CloudKitTrackerSyncTransport(scope: scope, zoneName: zoneName(for: scope.trackerID), lease: lease)
        }, peerRoot: peerRoot)
        let configuration = TrackerSyncSession.Configuration(mode: .production(production), container: container,
            account: setup.account, makeTransport: { setup.makeTransport($0, $1) }, productionSetup: setup)
        return TrackerSyncSession(store: production.store, configuration: configuration, dataSelection: dataSelection)
    }

    static func zoneName(for trackerID: UUID) -> String { TrackerSyncZones.production(for: trackerID) }
}
