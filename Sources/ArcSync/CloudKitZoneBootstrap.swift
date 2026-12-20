import CloudKit
import Foundation
import OSLog
import Security

/// Creates the private CloudKit zone required by Arc sync without making app startup depend on iCloud.
package struct CloudKitZoneBootstrap: Sendable {
    package static let disabledDiagnostic = "CloudKit is disabled because this build has no configured container"
    package static let zoneName = "ArcSyncZone"

    private let canUseContainer: @Sendable () -> Bool
    private let missingEntitlementDiagnostic: String
    private let saveZone: @Sendable (String) async throws -> Void
    private let recordFailure: @Sendable (String) async -> Void

    package init(
        canUseContainer: @escaping @Sendable () -> Bool = { true },
        missingEntitlementDiagnostic: String = disabledDiagnostic,
        saveZone: @escaping @Sendable (String) async throws -> Void,
        recordFailure: @escaping @Sendable (String) async -> Void
    ) {
        self.canUseContainer = canUseContainer
        self.missingEntitlementDiagnostic = missingEntitlementDiagnostic
        self.saveZone = saveZone
        self.recordFailure = recordFailure
    }

    package init(
        containerIdentifier: String? = Bundle.main.object(forInfoDictionaryKey: "ArcCloudKitContainerIdentifier")
            as? String
    ) {
        let logger = Logger(subsystem: "com.ficklebits.arc", category: "CloudKit")
        guard let containerIdentifier, !containerIdentifier.isEmpty else {
            self.init(
                canUseContainer: { false },
                saveZone: { _ in },
                recordFailure: { message in logger.debug("\(message, privacy: .public)") }
            )
            return
        }

        self.init(
            canUseContainer: {
                Self.hasCloudKitEntitlement(for: containerIdentifier)
            },
            missingEntitlementDiagnostic:
                "CloudKit is disabled because this build is not signed for \(containerIdentifier)",
            saveZone: { zoneName in
                let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
                _ = try await database.save(CKRecordZone(zoneName: zoneName))
                logger.info("Private zone \(zoneName, privacy: .public) is ready")
            },
            recordFailure: { message in
                logger.error("Private zone bootstrap failed: \(message, privacy: .public)")
            }
        )
    }

    /// Saving the same custom zone again is safe, so every launch can use the same bootstrap path.
    @discardableResult
    package func bootstrap() async -> CloudKitZoneBootstrapResult {
        guard canUseContainer() else {
            await recordFailure(missingEntitlementDiagnostic)
            return .unavailable(missingEntitlementDiagnostic)
        }

        do {
            try await saveZone(Self.zoneName)
            return .ready
        } catch {
            let diagnostic = Self.diagnostic(for: error)
            await recordFailure(diagnostic)
            return .unavailable(diagnostic)
        }
    }

    private static func hasCloudKitEntitlement(for containerIdentifier: String) -> Bool {
        #if os(macOS)
            guard let task = SecTaskCreateFromSelf(nil),
                let containers = SecTaskCopyValueForEntitlement(
                    task,
                    "com.apple.developer.icloud-container-identifiers" as CFString,
                    nil
                ) as? [String]
            else {
                return false
            }
            return containers.contains(containerIdentifier)
        #else
            // iOS cannot read its own entitlements. An installed iOS app always runs with the provisioned
            // entitlements, and the build writes the container key and the entitlement from one config, so
            // a configured container identifier means the entitlement is present.
            return true
        #endif
    }

    private static func diagnostic(for error: Error) -> String {
        guard let cloudKitError = error as? CKError else {
            return error.localizedDescription
        }
        return "CKError \(cloudKitError.code.rawValue) (\(cloudKitError.code)): \(cloudKitError.localizedDescription)"
    }
}

package enum CloudKitZoneBootstrapResult: Equatable, Sendable {
    case ready
    case unavailable(String)
}
