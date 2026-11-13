import CloudKit
import Foundation
import OSLog
import Security

/// Creates the private CloudKit zone required by Arc sync without making app startup depend on iCloud.
struct CloudKitZoneBootstrap: Sendable {
    static let containerIdentifier = "iCloud.com.ficklebits.arc"
    static let zoneName = "ArcSyncZone"

    private let canUseContainer: @Sendable () -> Bool
    private let missingEntitlementDiagnostic: String
    private let saveZone: @Sendable (String) async throws -> Void
    private let recordFailure: @Sendable (String) async -> Void

    init(
        canUseContainer: @escaping @Sendable () -> Bool = { true },
        missingEntitlementDiagnostic: String = "CloudKit is disabled because this build is not signed for \(containerIdentifier)",
        saveZone: @escaping @Sendable (String) async throws -> Void,
        recordFailure: @escaping @Sendable (String) async -> Void
    ) {
        self.canUseContainer = canUseContainer
        self.missingEntitlementDiagnostic = missingEntitlementDiagnostic
        self.saveZone = saveZone
        self.recordFailure = recordFailure
    }

    init(containerIdentifier: String = containerIdentifier) {
        let logger = Logger(subsystem: "com.ficklebits.arc", category: "CloudKit")
        self.init(
            canUseContainer: {
                Self.hasCloudKitEntitlement(for: containerIdentifier)
            },
            missingEntitlementDiagnostic: "CloudKit is disabled because this build is not signed for \(containerIdentifier)",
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
    func bootstrap() async -> CloudKitZoneBootstrapResult {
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
    }

    private static func diagnostic(for error: Error) -> String {
        guard let cloudKitError = error as? CKError else {
            return error.localizedDescription
        }
        return "CKError \(cloudKitError.code.rawValue) (\(cloudKitError.code)): \(cloudKitError.localizedDescription)"
    }
}

enum CloudKitZoneBootstrapResult: Equatable, Sendable {
    case ready
    case unavailable(String)
}
