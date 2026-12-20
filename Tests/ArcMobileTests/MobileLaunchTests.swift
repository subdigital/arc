#if os(iOS)
    import ArcSync
    import Foundation
    import Testing
    @testable import ArcMobile

    @MainActor
    @Suite struct MobileLaunchTests {
        // Production stores refuse the temporary directory, so use a per-test folder under Caches.
        private let root = URL.cachesDirectory.appendingPathComponent("arc-mobile-tests-\(UUID().uuidString)")

        private func launch(container: String? = "iCloud.org.example.arc-tests", defaults: UserDefaults? = nil)
            -> MobileLaunch
        {
            MobileLaunch(
                container: container,
                defaults: defaults ?? UserDefaults(suiteName: UUID().uuidString)!,
                peerRoot: root.appendingPathComponent("Arc Synced Trackers"),
                localPath: root.appendingPathComponent("Arc/arc.sqlite").path
            )
        }

        @Test func buildWithoutAContainerIsUnavailable() {
            let launch = launch(container: nil)
            launch.start()
            guard case .unavailable = launch.phase else {
                Issue.record("expected unavailable, got \(launch.phase)")
                return
            }
        }

        @Test func emptyDeviceOffersTheJoinFlow() async {
            let launch = launch()
            launch.start()
            guard case .joining(let session) = launch.phase else {
                Issue.record("expected joining, got \(launch.phase)")
                return
            }
            defer { session.stop() }
            #expect(await waitUntil { session.enrollmentOption == .productionSetup })
            #expect(session.dataSelection?.hasPeer == false)
        }

        @Test func missingSavedTrackerFallsBackToJoiningWithoutReplacingIt() async {
            let defaults = UserDefaults(suiteName: UUID().uuidString)!
            defaults.set(["source": "iCloud", "peer": UUID().uuidString], forKey: TrackerSyncDataSelection.defaultsKey)
            let launch = launch(defaults: defaults)
            launch.start()
            guard case .joining(let session) = launch.phase else {
                Issue.record("expected joining, got \(launch.phase)")
                return
            }
            defer { session.stop() }
            #expect(session.dataSelection?.warning != nil)
            #expect(defaults.dictionary(forKey: TrackerSyncDataSelection.defaultsKey) != nil)
        }
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }
#endif
