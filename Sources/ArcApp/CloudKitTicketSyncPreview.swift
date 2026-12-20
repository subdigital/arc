import ArcCore
import CloudKit
import Foundation
import OSLog

/// An opt-in, create-only test against a private zone distinct from Arc's normal zone.
struct CloudKitTicketSyncPreview {
    private static let recordType = "ArcTicketPreviewV1"
    private let logger = Logger(subsystem: "com.ficklebits.arc", category: "CloudKit")
    private let store: ArcStore
    private let session: UUID
    private let containerIdentifier: String

    static func startIfConfigured() async {
        let environment = ProcessInfo.processInfo.environment
        guard let requestedSession = environment["ARC_SYNC_PREVIEW_SESSION"] else { return }
        let logger = Logger(subsystem: "com.ficklebits.arc", category: "CloudKit")
        guard let session = UUID(uuidString: requestedSession),
            let databasePath = environment[ArcDatabase.pathEnvironmentKey], !databasePath.isEmpty,
            URL(fileURLWithPath: ArcDatabase.resolvePath()).resolvingSymlinksInPath().standardizedFileURL
                != URL(fileURLWithPath: ArcDatabase.resolvePath(environment: [:])).resolvingSymlinksInPath()
                .standardizedFileURL,
            let containerIdentifier = Bundle.main.object(forInfoDictionaryKey: "ArcCloudKitContainerIdentifier")
                as? String,
            !containerIdentifier.isEmpty
        else {
            logger.error("Sync preview requires a UUID session, a separate ARC_DB_PATH, and a signed CloudKit bundle")
            return
        }

        do {
            let preview = try Self(store: ArcStore(), session: session, containerIdentifier: containerIdentifier)
            try await preview.run()
        } catch is CancellationError {
            return
        } catch {
            logger.error("Sync preview stopped: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func run() async throws {
        let container = CKContainer(identifier: containerIdentifier)
        let account = try await container.userRecordID()
        try await store.bindTicketSyncPreview(to: "\(containerIdentifier):\(session.uuidString):\(account.recordName)")
        let database = container.privateCloudDatabase
        let zone = CKRecordZone(zoneName: "ArcSyncPreview-\(session.uuidString)")
        _ = try await database.save(zone)
        logger.info("Ticket sync preview is ready")

        while !Task.isCancelled {
            do {
                try await exchange(using: database, zoneID: zone.zoneID, container: container, account: account)
            } catch {
                logger.error("Ticket sync preview pass failed: \(error.localizedDescription, privacy: .public)")
            }
            try await Task.sleep(for: .seconds(10))
        }
    }

    private func exchange(
        using database: CKDatabase, zoneID: CKRecordZone.ID, container: CKContainer, account: CKRecord.ID
    ) async throws {
        try await requireAccount(account, in: container)
        // The preview zone is small. Replay from the beginning so no cursor can get ahead of SQLite.
        var token: CKServerChangeToken?
        repeat {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
            try await requireAccount(account, in: container)
            for result in page.modificationResultsByID.values {
                let record = try result.get().record
                guard record.recordType == Self.recordType else { continue }
                guard let data = record["payload"] as? Data else {
                    throw ArcError.invalidArgument("Missing sync preview payload.")
                }
                let payload = try JSONDecoder().decode(TicketSyncPreviewRecord.self, from: data)
                guard record.recordID.recordName == payload.ticket.id else {
                    throw ArcError.invalidArgument("Mismatched sync preview record ID.")
                }
                if try await store.applyTicketSyncPreviewRecord(payload) {
                    ArcChange.post()
                    logger.info("Received sync preview ticket \(payload.ticket.identifier, privacy: .public)")
                }
            }
            token = page.moreComing ? page.changeToken : nil
        } while token != nil

        for payload in try await store.pendingTicketSyncPreviewRecords() {
            let record = CKRecord(
                recordType: Self.recordType, recordID: CKRecord.ID(recordName: payload.ticket.id, zoneID: zoneID))
            record["payload"] = try JSONEncoder().encode(payload) as NSData
            try await requireAccount(account, in: container)
            _ = try await database.save(record)
            try await store.acknowledgeTicketSyncPreviewUpload(ticketID: payload.ticket.id)
            logger.info("Uploaded sync preview ticket \(payload.ticket.identifier, privacy: .public)")
        }
    }

    private func requireAccount(_ account: CKRecord.ID, in container: CKContainer) async throws {
        guard try await container.userRecordID() == account else {
            throw ArcError.invalidArgument("The iCloud account changed. Restart with a new sync preview database.")
        }
    }
}
