import ArcCore
import ArcSync
import CloudKit
import Foundation
import Security

/// Headless, one-shot projects/tickets verification; does not start SwiftUI or the create-only preview.
enum TrackerSyncDevelopment {
    static let flag = "--tracker-sync-development"
    static let environment = TrackerSyncZones.developmentEnvironment

    enum Action: String {
        case create, join, sync
    }

    struct Invocation {
        let action: Action
        let trackerID: UUID
        let database: TrackerSyncDevelopmentDatabase

        init(arguments: [String], environment: [String: String]) throws {
            guard arguments.count == 3, arguments[0] == TrackerSyncDevelopment.flag,
                let action = Action(rawValue: arguments[1]), let trackerID = UUID(uuidString: arguments[2])
            else {
                throw ArcError.invalidArgument(
                    "Usage: ArcApp \(TrackerSyncDevelopment.flag) {create|join|sync} <tracker UUID>")
            }
            guard environment["ARC_SYNC_PREVIEW_SESSION"] == nil else {
                throw ArcError.invalidArgument("Unset ARC_SYNC_PREVIEW_SESSION before running tracker verification.")
            }
            self.action = action
            self.trackerID = trackerID
            database = try TrackerSyncDevelopmentDatabase(
                trackerID: trackerID, path: environment[ArcDatabase.pathEnvironmentKey])
        }

        var zoneName: String { TrackerSyncDevelopment.zoneName(for: trackerID) }
    }

    static func run(arguments: [String]) async {
        do {
            if arguments.count >= 2, let action = TrackerSyncFullDevelopment.Action(rawValue: arguments[1]) {
                try await TrackerSyncFullDevelopment.run(action, arguments: arguments)
                return
            }
            let invocation = try Invocation(arguments: arguments, environment: ProcessInfo.processInfo.environment)
            let containerIdentifier = try signedDevelopmentContainer()
            let fence = TrackerSyncFence()
            let observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) {
                _ in
                fence.invalidate()
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let lease = fence.lease()
            switch invocation.action {
            case .create, .join:
                let role: TrackerSyncDevelopmentDatabase.Role = invocation.action == .create ? .seed : .joiner
                try await prepare(invocation, containerIdentifier: containerIdentifier, role: role, lease: lease)
                print("Prepared \(invocation.zoneName); no sync worker is running.")
            case .sync:
                try await syncOnce(
                    database: invocation.database, containerIdentifier: containerIdentifier, lease: lease
                ) { scope in
                    CloudKitTrackerSyncTransport(scope: scope, zoneName: invocation.zoneName, lease: lease)
                }
                print("Completed one worker pass for \(invocation.zoneName).")
            }
        } catch {
            let message = (error as? ArcError)?.message ?? String(describing: error)
            FileHandle.standardError.write(Data("Tracker verification stopped: \(message)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func syncOnce(
        database: TrackerSyncDevelopmentDatabase,
        containerIdentifier: String,
        lease: TrackerSyncFence.Lease? = nil,
        makeTransport: (TrackerSyncScope) -> any TrackerSyncTransport
    ) async throws {
        let binding = try database.boundConfiguration(container: containerIdentifier)
        let transport = makeTransport(binding.scope)
        try await transport.validateAccount()
        let store = try ArcStore(path: database.path)
        try await TrackerSyncWorker(
            store: store, transport: transport, allowInitialCounterCreation: binding.role == .seed, lease: lease
        ).syncOnce()
    }

    private static func zoneName(for trackerID: UUID) -> String {
        "ArcTrackerDevelopmentTest-\(trackerID.uuidString)"
    }

    static func signedDevelopmentContainer() throws -> String {
        // Check the running code and its effective entitlements, not Info.plist or shell settings alone.
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
            let container = Bundle.main.object(forInfoDictionaryKey: "ArcCloudKitContainerIdentifier") as? String,
            !container.isEmpty, let task = SecTaskCreateFromSelf(nil),
            SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil)
                as? String == environment,
            let containers = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
            containers.contains(container),
            let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
                as? [String],
            services.contains("CloudKit")
        else {
            throw ArcError.invalidArgument(
                "Tracker verification requires an Apple-signed bundle with Development CloudKit entitlements for its configured container."
            )
        }
        return container
    }

    private static func prepare(
        _ invocation: Invocation, containerIdentifier: String, role: TrackerSyncDevelopmentDatabase.Role,
        lease: TrackerSyncFence.Lease
    ) async throws {
        try invocation.database.requireFreshDirectory()
        try lease.check()
        let container = CKContainer(identifier: containerIdentifier)
        let account = try await CloudKitTrackerSyncTransport.account(in: container)
        let scope = TrackerSyncScope(
            trackerID: invocation.trackerID, container: containerIdentifier,
            environment: environment, account: account)
        let transport = CloudKitTrackerSyncTransport(scope: scope, zoneName: invocation.zoneName, lease: lease)
        try await transport.prepareZone(createIfMissing: role == .seed, requireFresh: role == .seed)
        try await invocation.database.bindFreshStore(to: scope, role: role)
    }
}
