import ArcCore
import Foundation
import Security

enum TrackerSyncProductionSigning {
    static func container(for feature: String) throws -> String {
        // These Apple certificate extensions identify the Developer ID CA and an Application (not Installer) leaf.
        let developerID =
            "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
            let container = Bundle.main.object(forInfoDictionaryKey: "ArcCloudKitContainerIdentifier") as? String,
            !container.isEmpty, let task = SecTaskCreateFromSelf(nil),
            SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil)
                as? String == TrackerSyncProductionStore.environment,
            let containers = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
            containers.contains(container),
            let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
                as? [String],
            services.contains("CloudKit")
        else {
            throw ArcError.invalidArgument(
                "\(feature) requires a Developer ID Application-signed bundle with Production CloudKit entitlements for its configured container."
            )
        }
        return container
    }
}
