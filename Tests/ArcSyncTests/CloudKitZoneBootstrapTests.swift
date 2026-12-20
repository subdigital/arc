import Foundation
import Testing

@testable import ArcSync

@Suite struct CloudKitZoneBootstrapTests {
    @Test func repeatedBootstrapSavesTheSameCustomZone() async {
        let recorder = ZoneRecorder()
        let bootstrap = CloudKitZoneBootstrap(
            saveZone: { zoneName in
                await recorder.save(zoneName)
            },
            recordFailure: { message in
                await recorder.recordFailure(message)
            }
        )

        #expect(await bootstrap.bootstrap() == .ready)
        #expect(await bootstrap.bootstrap() == .ready)
        #expect(await recorder.savedZoneNames == ["ArcSyncZone", "ArcSyncZone"])
        #expect(await recorder.failures.isEmpty)
    }

    @Test func buildWithoutConfiguredContainerDoesNotUseCloudKit() async {
        let bootstrap = CloudKitZoneBootstrap(containerIdentifier: nil)
        #expect(await bootstrap.bootstrap() == .unavailable(CloudKitZoneBootstrap.disabledDiagnostic))
    }

    @Test func missingEntitlementSkipsCloudKitBeforeCreatingAContainer() async {
        let recorder = ZoneRecorder()
        let bootstrap = CloudKitZoneBootstrap(
            canUseContainer: { false },
            saveZone: { zoneName in
                await recorder.save(zoneName)
            },
            recordFailure: { message in
                await recorder.recordFailure(message)
            }
        )

        let result = await bootstrap.bootstrap()
        let diagnostic = CloudKitZoneBootstrap.disabledDiagnostic
        #expect(result == .unavailable(diagnostic))
        #expect(await recorder.savedZoneNames.isEmpty)
        #expect(await recorder.failures == [diagnostic])
    }

    @Test func missingEntitlementUsesTheConfiguredContainerDiagnostic() async {
        let recorder = ZoneRecorder()
        let bootstrap = CloudKitZoneBootstrap(
            canUseContainer: { false },
            missingEntitlementDiagnostic: "CloudKit is disabled for test.container",
            saveZone: { zoneName in
                await recorder.save(zoneName)
            },
            recordFailure: { message in
                await recorder.recordFailure(message)
            }
        )

        #expect(await bootstrap.bootstrap() == .unavailable("CloudKit is disabled for test.container"))
        #expect(await recorder.savedZoneNames.isEmpty)
        #expect(await recorder.failures == ["CloudKit is disabled for test.container"])
    }

    @Test func failureIsReturnedAndReportedWithoutThrowing() async {
        let recorder = ZoneRecorder()
        let bootstrap = CloudKitZoneBootstrap(
            saveZone: { zoneName in
                await recorder.save(zoneName)
                throw TestCloudKitError.offline
            },
            recordFailure: { message in
                await recorder.recordFailure(message)
            }
        )

        let result = await bootstrap.bootstrap()
        guard case .unavailable(let diagnostic) = result else {
            Issue.record("Expected an unavailable result")
            return
        }

        #expect(diagnostic == "CloudKit is offline")
        #expect(await recorder.savedZoneNames == ["ArcSyncZone"])
        #expect(await recorder.failures == ["CloudKit is offline"])
    }
}

private actor ZoneRecorder {
    private(set) var savedZoneNames: [String] = []
    private(set) var failures: [String] = []

    func save(_ zoneName: String) {
        savedZoneNames.append(zoneName)
    }

    func recordFailure(_ message: String) {
        failures.append(message)
    }
}

private enum TestCloudKitError: LocalizedError {
    case offline

    var errorDescription: String? { "CloudKit is offline" }
}
