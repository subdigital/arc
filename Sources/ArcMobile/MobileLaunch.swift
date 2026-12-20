#if os(iOS)
    import ArcCore
    import ArcSync
    import ArcUI
    import Foundation
    import Observation

    /// Decides what the iOS app opens: the joined tracker, or the join flow (design.md §7).
    ///
    /// iOS only joins. Discovery runs against an empty on-device database that is never uploaded, and a
    /// join downloads into a separate peer database, as on the Mac. Unlike the Mac, iOS switches to the
    /// peer without a relaunch because nothing else has the empty database open.
    @MainActor
    @Observable
    final class MobileLaunch {
        enum Phase {
            case starting
            case unavailable(String)
            case joining(TrackerSyncSession)
            case ready(AppModel)
        }

        private(set) var phase: Phase = .starting

        @ObservationIgnored private let container: String?
        @ObservationIgnored private let defaults: UserDefaults
        @ObservationIgnored private let peerRoot: URL
        @ObservationIgnored private let localPath: String
        @ObservationIgnored private let makeSession:
            @MainActor (TrackerSyncProductionStore, TrackerSyncDataSelection, URL) -> TrackerSyncSession
        @ObservationIgnored private var selection: TrackerSyncDataSelection?

        init(
            container: String? = Bundle.main.object(forInfoDictionaryKey: "ArcCloudKitContainerIdentifier") as? String,
            defaults: UserDefaults = .standard,
            peerRoot: URL = TrackerSyncProductionSetup.defaultPeerRoot,
            localPath: String = ArcDatabase.resolvePath(environment: [:]),
            makeSession:
                @escaping @MainActor (TrackerSyncProductionStore, TrackerSyncDataSelection, URL) -> TrackerSyncSession =
                {
                    TrackerSyncProductionSessions.session(for: $0, dataSelection: $1, peerRoot: $2)
                }
        ) {
            self.container = container
            self.defaults = defaults
            self.peerRoot = peerRoot
            self.localPath = localPath
            self.makeSession = makeSession
        }

        func start() {
            guard case .starting = phase else { return }
            #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-ArcDemoTracker") {
                    openDemoTracker()
                    return
                }
            #endif
            guard let container, !container.isEmpty else {
                phase = .unavailable("This build of Arc isn’t set up for iCloud.")
                return
            }
            let selection = TrackerSyncDataSelection(defaults: defaults)
            self.selection = selection
            if let peer = selection.reopenSelectedPeer(container: container, in: peerRoot) {
                open(peer, selection: selection)
                return
            }
            do {
                // Opening the empty database also creates Application Support, which the peer folder needs.
                let local = try ArcStore(path: localPath)
                let production = try TrackerSyncProductionStore(store: local, container: container)
                let session = makeSession(production, selection, peerRoot)
                session.start()
                phase = .joining(session)
            } catch {
                phase = .unavailable((error as? ArcError)?.message ?? error.localizedDescription)
            }
        }

        /// Called once the join flow saved the downloaded peer as the data to open.
        func openJoinedTracker() {
            guard case .joining(let session) = phase, let container, let selection, selection.needsReopen else {
                return
            }
            session.stop()
            guard let peer = selection.reopenSelectedPeer(container: container, in: peerRoot) else {
                phase = .unavailable(selection.warning ?? "Arc couldn’t open the tracker it downloaded.")
                return
            }
            open(peer, selection: selection)
        }

        #if DEBUG
            /// UI tests and screenshots: a seeded local tracker with no sync.
            private func openDemoTracker() {
                let path = URL.cachesDirectory.appendingPathComponent("arc-demo-\(UUID().uuidString).db").path
                do {
                    let store = try ArcStore(path: path)
                    let defaults = UserDefaults(suiteName: "arc-demo-\(UUID().uuidString)") ?? .standard
                    let app = AppModel(
                        store: store, settingsStore: ViewSettingsStore(defaults: defaults),
                        ticketDraftStore: TicketDraftStore(defaults: defaults))
                    // Seed before showing the tracker, so a list that loads first doesn't stay empty.
                    Task {
                        await app.perform { try await MobileDemoData.seed(store) }
                        app.start()
                        phase = .ready(app)
                    }
                } catch {
                    phase = .unavailable(error.localizedDescription)
                }
            }
        #endif

        private func open(_ peer: TrackerSyncProductionStore, selection: TrackerSyncDataSelection) {
            let app = AppModel(store: peer.store, trackerSync: makeSession(peer, selection, peerRoot))
            app.start()
            phase = .ready(app)
        }
    }
#endif
