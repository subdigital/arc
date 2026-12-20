import ArcCore
import Foundation
import Observation

/// App-only routing for ordinary signed launches. A selection is not an enrollment or account credential.
@MainActor @Observable
package final class TrackerSyncDataSelection {
    package enum Source: String {
        case local, iCloud

        package var title: String {
            switch self {
            case .local: "This Mac’s Arc Data"
            case .iCloud: "iCloud Arc Data"
            }
        }
    }

    package static let defaultsKey = "trackerSync.dataSelection"

    private let defaults: UserDefaults
    package private(set) var current: Source = .local
    package private(set) var next: Source = .local
    package private(set) var warning: String?
    private var peerID: UUID?

    package var hasPeer: Bool { peerID != nil }
    package var needsReopen: Bool { current != next }

    package init(defaults: UserDefaults) {
        self.defaults = defaults
        guard defaults.object(forKey: Self.defaultsKey) != nil else { return }
        guard let entry = defaults.dictionary(forKey: Self.defaultsKey),
            let source = (entry["source"] as? String).flatMap(Source.init(rawValue:)),
            let id = (entry["peer"] as? String).flatMap(UUID.init(uuidString:))
        else {
            useLocalFallback()
            return
        }
        next = source
        peerID = id
    }

    package func reopenSelectedPeer(container: String, in root: URL) -> TrackerSyncProductionStore? {
        guard next == .iCloud, let peerID else { return nil }
        do {
            let peer = try TrackerSyncProductionStore.openPeer(peerID, container: container, in: root)
            current = .iCloud
            return peer
        } catch {
            useLocalFallback()
            return nil
        }
    }

    package func select(_ source: Source) {
        if let peerID {
            defaults.set(["source": source.rawValue, "peer": peerID.uuidString], forKey: Self.defaultsKey)
        } else {
            guard source == .local, warning != nil else { return }
            defaults.removeObject(forKey: Self.defaultsKey)
        }
        next = source
        warning = nil
    }

    package func selectDownloadedPeer(_ peer: TrackerSyncProductionStore, lease: TrackerSyncFence.Lease) throws {
        guard let id = UUID(uuidString: URL(filePath: peer.store.path).deletingLastPathComponent().lastPathComponent)
        else {
            throw ArcError.conflict("Arc couldn’t save the choice to open your iCloud data.")
        }
        try lease.check()
        try lease.withValidLease {
            peerID = id
            select(.iCloud)
        }
    }

    private func useLocalFallback() {
        // Do not silently rewrite the user's selection or create a replacement peer.
        next = .local
        peerID = nil
        warning =
            "Arc couldn’t reopen your saved iCloud data. You’re using this Mac’s Arc data instead. Nothing was replaced."
    }
}
