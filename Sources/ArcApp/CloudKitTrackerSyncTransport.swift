import ArcCore
import CloudKit
import Foundation

/// Tracker transport for a provisioned, tracker-specific private custom zone. It does not enroll or start sync.
struct CloudKitTrackerSyncTransport: TrackerSyncAssetTransport, TrackerSyncEnrollmentTransport {
    private static let assetType = "ArcTrackerAssetV1"
    private static let assetMetadataKeys = ["digest", "size"]
    private static let counterType = "ArcTrackerCounterV1"
    private static let projectType = "ArcTrackerProjectV1"
    private static let ticketType = "ArcTrackerTicketV1"
    private let container: CKContainer
    private let zoneID: CKRecordZone.ID

    let scope: TrackerSyncScope
    private let lease: TrackerSyncFence.Lease

    init(scope: TrackerSyncScope, zoneName: String, lease: TrackerSyncFence.Lease) {
        self.scope = scope
        self.lease = lease
        container = CKContainer(identifier: scope.container)
        zoneID = Self.boundZoneID(name: zoneName, scope: scope)
    }

    static func boundZoneID(name: String, scope: TrackerSyncScope) -> CKRecordZone.ID {
        // Do not use CKCurrentUserDefaultName: it could resolve to a replacement account at dispatch.
        .init(zoneName: name, ownerName: scope.account)
    }

    // Only for receipts of explicitly addressed, account-fenced private database reads.
    static func matchesPrivateReadZone(_ received: CKRecordZone.ID, requested: CKRecordZone.ID) -> Bool {
        !requested.ownerName.isEmpty && requested.ownerName != CKCurrentUserDefaultName
            && received.zoneName == requested.zoneName
            && (received.ownerName == requested.ownerName || received.ownerName == CKCurrentUserDefaultName)
    }

    enum RecordIdentity {
        case explicit
        case privateReadReceipt

        func matches(_ received: CKRecord.ID, requested: CKRecord.ID) -> Bool {
            switch self {
            case .explicit:
                return received == requested
            case .privateReadReceipt:
                return received.recordName == requested.recordName
                    && CloudKitTrackerSyncTransport.matchesPrivateReadZone(received.zoneID, requested: requested.zoneID)
            }
        }

        func matches(_ received: CKRecord, requested: CKRecord.ID, type: String) -> Bool {
            received.recordType == type && matches(received.recordID, requested: requested)
        }
    }

    enum AccountError: Error {
        case unavailable
        case mismatch
    }

    static func account(in container: CKContainer, lease: TrackerSyncFence.Lease? = nil) async throws -> String {
        try Task.checkCancellation()
        let lease = lease ?? TrackerSyncFence().lease()
        do {
            let status = try await lease.traceRequest("account-status") { try await container.accountStatus() }
            guard status == .available else { throw AccountError.unavailable }
            let account = try await lease.traceRequest("account-record") { try await container.userRecordID() }.recordName
            try Task.checkCancellation()
            guard !account.isEmpty, account != CKCurrentUserDefaultName else { throw AccountError.unavailable }
            return account
        } catch let error as CKError where error.code == .notAuthenticated || error.code == .accountTemporarilyUnavailable {
            throw AccountError.unavailable
        }
    }

    func validateAccount() async throws {
        try lease.check()
        do {
            let account = try await translateCloudErrors { try await Self.account(in: container, lease: lease) }
            try lease.check()
            guard account == scope.account else { throw AccountError.mismatch }
        } catch let error as AccountError {
            lease.traceAccountRejection(error == .mismatch ? "mismatch" : "unavailable")
            throw error
        }
    }

    func provisionSeedZone() async throws {
        try await prepareZone(createIfMissing: true)
    }

    func prepareZone(createIfMissing: Bool, requireFresh: Bool = false) async throws {
        try await cloudRequest {
            let database = container.privateCloudDatabase
            do {
                let existing = try await lease.traceRequest("zone-read") { try await database.recordZone(for: zoneID) }
                guard Self.matchesPrivateReadZone(existing.zoneID, requested: zoneID) else { throw AccountError.mismatch }
                if requireFresh { throw ArcError.invalidArgument("The disposable zone already exists. Generate a fresh tracker UUID.") }
            } catch let error as CKError where createIfMissing && (error.code == .zoneNotFound || error.code == .unknownItem) {
                try await validateAccount()
                let saved = try await lease.traceRequest("zone-write") { try await database.save(CKRecordZone(zoneID: zoneID)) }
                guard saved.zoneID == zoneID else { throw AccountError.mismatch }
            }
        }
    }

    func changes(since token: Data?) async throws -> TrackerSyncPage {
        try await cloudRequest {
            let cursor = try token.map { data in
                guard let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data) else {
                    throw ArcError.invalidArgument("Invalid tracker sync change token.")
                }
                return decoded
            }
            // Asset records share the zone but zone changes never request the CKAsset field.
            let page = try await lease.traceRequest("record-feed") {
                try await container.privateCloudDatabase.recordZoneChanges(
                    inZoneWith: zoneID, since: cursor, desiredKeys: ["payload", "highWater", "seedID", "seedComplete"], resultsLimit: 200
                )
            }
            guard !page.deletions.contains(where: { Self.kind(for: $0.recordType) != nil || $0.recordType == Self.counterType }) else {
                throw ArcError.conflict("A tracker record was removed without a tombstone. Tracker sync is paused.")
            }
            var records: [TrackerSyncRecord] = []
            var containsCounter = false
            var completedSeedID: UUID?
            for (receiptID, result) in page.modificationResultsByID {
                let record = try result.get().record
                if record.recordType == Self.counterType {
                    try checkChangeID(receiptID, requested: counterID)
                    let seed = try decodeSeed(record, identity: .privateReadReceipt)
                    if seed?.isComplete == true { completedSeedID = seed?.id }
                    containsCounter = true
                } else if let kind = Self.kind(for: record.recordType) {
                    let key = try key(for: record, kind: kind)
                    try checkChangeID(receiptID, requested: id(for: key))
                    records.append(try decode(record, for: key, identity: .privateReadReceipt))
                }
            }
            let next = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
            return TrackerSyncPage(records: records, token: next, moreComing: page.moreComing,
                                   containsCounter: containsCounter, completedSeedID: completedSeedID)
        }
    }

    private func checkChangeID(_ receiptID: CKRecord.ID, requested: CKRecord.ID) throws {
        guard RecordIdentity.privateReadReceipt.matches(receiptID, requested: requested) else {
            throw ArcError.invalidArgument("Invalid CloudKit tracker change receipt identity.")
        }
    }

    func record(for key: TrackerSyncStorage.Key) async throws -> TrackerSyncRecord? {
        try await fetch(id(for: key)).map { try decode($0, for: key, identity: .privateReadReceipt) }
    }

    func counter() async throws -> TrackerSyncCounter? {
        try await fetch(counterID).map { try decodeCounter($0, identity: .privateReadReceipt) }
    }

    func seed() async throws -> TrackerSyncRemoteSeed? {
        try await fetch(counterID).flatMap { try decodeSeed($0, identity: .privateReadReceipt) }
    }

    func reserveSeed(id: UUID, highWater: Int) async throws -> TrackerSyncRemoteSeed {
        try await saveSeed(id: id, highWater: highWater, completing: false, expectedRevision: nil)
    }

    func completeSeed(_ seed: TrackerSyncRemoteSeed) async throws -> TrackerSyncRemoteSeed {
        try await saveSeed(id: seed.id, highWater: seed.counter.highWater, completing: true, expectedRevision: seed.counter.revision)
    }

    private func saveSeed(id: UUID, highWater: Int, completing: Bool, expectedRevision: String?) async throws -> TrackerSyncRemoteSeed {
        try await cloudRequest {
            let record = try await writableRecord(id: counterID, type: Self.counterType, expectedRevision: expectedRevision)
            if completing {
                guard let current = try decodeSeed(record), current.id == id, !current.isComplete,
                      current.counter.highWater == highWater else { throw TrackerSyncTransportError.conditionalConflict }
            }
            record["highWater"] = NSNumber(value: highWater)
            record["seedID"] = id.uuidString as NSString
            record["seedComplete"] = NSNumber(value: completing ? 1 : 0)
            try await validateAccount()
            let result = try await lease.traceRequest("seed-write") {
                try await container.privateCloudDatabase.modifyRecords(
                    saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
                )
            }
            guard let saved = try result.saveResults[counterID]?.get(), let receipt = try decodeSeed(saved) else {
                throw TrackerSyncTransportError.retryable()
            }
            return receipt
        }
    }

    func save(
        _ body: TrackerSyncRecordBody,
        for key: TrackerSyncStorage.Key,
        expectedRevision: String?,
        advancing counter: TrackerSyncCounterAdvance?
    ) async throws -> TrackerSyncRecord {
        try await cloudRequest {
            let recordID = id(for: key)
            let record = try await writableRecord(id: recordID, type: Self.type(for: key.kind), expectedRevision: expectedRevision)
            record["payload"] = try JSONEncoder().encode(body) as NSData
            var records = [record]
            if let counter {
                let counterRecord = try await writableRecord(id: counterID, type: Self.counterType, expectedRevision: counter.expectedRevision)
                counterRecord["highWater"] = NSNumber(value: counter.highWater)
                records.append(counterRecord)
            }
            try await validateAccount()
            let result = try await lease.traceRequest("record-write") {
                try await container.privateCloudDatabase.modifyRecords(
                    saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
                )
            }
            let errors = result.saveResults.values.compactMap { saved -> (any Error)? in
                if case .failure(let error) = saved { return error }
                return nil
            }
            if let error = Self.primaryError(errors) { throw error }
            guard let receipt = try result.saveResults[recordID]?.get(), result.saveResults.count == records.count else {
                throw TrackerSyncTransportError.retryable()
            }
            return try decode(receipt, for: key)
        }
    }

    func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async throws {
        guard asset.verifies(data) else { throw ArcError.conflict("Staged attachment failed its integrity check.") }
        try await cloudRequest {
            let recordID = id(for: asset)
            if let existing = try await fetch(recordID, desiredKeys: Self.assetMetadataKeys) {
                try verifyAssetRecord(existing, as: asset, identity: .privateReadReceipt)
                return
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arc-asset-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("upload")
            try data.write(to: file, options: .atomic)
            let record = CKRecord(recordType: Self.assetType, recordID: recordID)
            record["digest"] = asset.digest as NSString
            record["size"] = NSNumber(value: asset.size)
            record["bytes"] = CKAsset(fileURL: file)
            try await validateAccount()
            do {
                let result = try await lease.traceRequest("asset-write") {
                    try await container.privateCloudDatabase.modifyRecords(
                        saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
                    )
                }
                guard let saved = try result.saveResults[recordID]?.get() else { throw TrackerSyncTransportError.retryable() }
                try verifyAssetRecord(saved, as: asset)
            } catch let error as CKError where error.code == .serverRecordChanged
                || (error.partialErrorsByItemID?[recordID] as? CKError)?.code == .serverRecordChanged {
                // Another attachment or Mac may have committed these identical bytes first.
                guard let existing = try await fetch(recordID, desiredKeys: Self.assetMetadataKeys) else { throw error }
                try verifyAssetRecord(existing, as: asset, identity: .privateReadReceipt)
            }
        }
    }

    func downloadAsset(_ asset: TrackerSyncAsset) async throws -> Data? {
        try await cloudRequest {
            guard let record = try await fetch(id(for: asset), desiredKeys: Self.assetMetadataKeys + ["bytes"]) else { return nil }
            try verifyAssetRecord(record, as: asset, identity: .privateReadReceipt)
            guard let file = (record["bytes"] as? CKAsset)?.fileURL else { return nil }
            return try Data(contentsOf: file)
        }
    }

    private func id(for asset: TrackerSyncAsset) -> CKRecord.ID {
        .init(recordName: "sha256-\(asset.digest)", zoneID: zoneID)
    }

    private func verifyAssetRecord(_ record: CKRecord, as asset: TrackerSyncAsset, identity: RecordIdentity = .explicit) throws {
        guard identity.matches(record, requested: id(for: asset), type: Self.assetType), record.recordChangeTag != nil,
              record["digest"] as? String == asset.digest, record["size"] as? Int == asset.size else {
            throw ArcError.conflict("Invalid CloudKit attachment receipt.")
        }
    }

    private var counterID: CKRecord.ID { .init(recordName: "arc-number-counter", zoneID: zoneID) }

    private func id(for key: TrackerSyncStorage.Key) -> CKRecord.ID {
        .init(recordName: "\(key.kind.rawValue)-\(key.id)", zoneID: zoneID)
    }

    private func key(for record: CKRecord, kind: TrackerSyncStorage.Kind) throws -> TrackerSyncStorage.Key {
        let recordName = record.recordID.recordName
        let prefix = kind.rawValue + "-"
        let entityID = String(recordName.dropFirst(prefix.count))
        guard recordName.hasPrefix(prefix), kind.accepts(id: entityID) else {
            throw ArcError.invalidArgument("Invalid tracker record identity.")
        }
        return .init(kind: kind, id: entityID)
    }

    private func decode(_ record: CKRecord, for key: TrackerSyncStorage.Key, identity: RecordIdentity = .explicit) throws -> TrackerSyncRecord {
        guard identity.matches(record, requested: id(for: key), type: Self.type(for: key.kind)),
              let revision = record.recordChangeTag, let payload = record["payload"] as? Data else {
            throw ArcError.invalidArgument("Invalid tracker record revision or payload.")
        }
        let body = try JSONDecoder().decode(TrackerSyncRecordBody.self, from: payload)
        if let number = body.assignedArcNumber, key.kind != .ticket || number <= 0 {
            throw ArcError.invalidArgument("Invalid tracker ticket assignment.")
        }
        return TrackerSyncRecord(key: key, revision: revision, body: body)
    }

    private func decodeCounter(_ record: CKRecord, identity: RecordIdentity) throws -> TrackerSyncCounter {
        guard identity.matches(record, requested: counterID, type: Self.counterType),
              let highWater = record["highWater"] as? Int64, highWater >= 0, let revision = record.recordChangeTag else {
            throw ArcError.invalidArgument("Invalid tracker number counter.")
        }
        return TrackerSyncCounter(highWater: Int(highWater), revision: revision)
    }

    private func decodeSeed(_ record: CKRecord, identity: RecordIdentity = .explicit) throws -> TrackerSyncRemoteSeed? {
        let counter = try decodeCounter(record, identity: identity)
        if record["seedID"] == nil && record["seedComplete"] == nil { return nil }
        guard let rawID = record["seedID"] as? String, let id = UUID(uuidString: rawID),
              let state = record["seedComplete"] as? Int, state == 0 || state == 1 else {
            throw ArcError.invalidArgument("Invalid tracker seed marker.")
        }
        return TrackerSyncRemoteSeed(id: id, counter: counter, isComplete: state == 1)
    }

    private func fetch(_ id: CKRecord.ID, desiredKeys: [String]? = nil) async throws -> CKRecord? {
        try await cloudRequest {
            let database = container.privateCloudDatabase
            do {
                guard let desiredKeys else {
                    return try await lease.traceRequest("record-read") { try await database.record(for: id) }
                }
                let results = try await lease.traceRequest(desiredKeys.contains("bytes") ? "asset-read" : "asset-lookup") {
                    try await database.records(for: [id], desiredKeys: desiredKeys)
                }
                guard let (receiptID, result) = results.first else { throw TrackerSyncTransportError.retryable() }
                guard results.count == 1, RecordIdentity.privateReadReceipt.matches(receiptID, requested: id) else {
                    throw ArcError.invalidArgument("Invalid CloudKit tracker read receipt identity.")
                }
                return try result.get()
            } catch let error as CKError where error.code == .unknownItem
                || (error.partialErrorsByItemID?[id] as? CKError)?.code == .unknownItem {
                return nil
            }
        }
    }

    private func writableRecord(id: CKRecord.ID, type: String, expectedRevision: String?) async throws -> CKRecord {
        guard let expectedRevision else { return CKRecord(recordType: type, recordID: id) }
        guard let record = try await fetch(id) else { throw TrackerSyncTransportError.conditionalConflict }
        // The SDK cannot readdress a fetched record while preserving its change tag.
        guard RecordIdentity.explicit.matches(record, requested: id, type: type) else {
            throw ArcError.conflict("CloudKit did not return the explicit tracker record identity required for a safe write.")
        }
        guard record.recordChangeTag == expectedRevision else { throw TrackerSyncTransportError.conditionalConflict }
        return record
    }

    private func cloudRequest<T>(_ operation: () async throws -> T) async throws -> T {
        try await validateAccount()
        let result = try await translateCloudErrors(operation)
        try await validateAccount()
        return result
    }

    private func translateCloudErrors<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as CKError {
            let cause = Self.primaryError(error.partialErrorsByItemID.map { Array($0.values) } ?? []) ?? error
            guard let cloudError = cause as? CKError else { throw cause }
            switch cloudError.code {
            case .notAuthenticated, .accountTemporarilyUnavailable:
                throw AccountError.unavailable
            case .zoneNotFound, .userDeletedZone:
                throw ArcError.notFound("The tracker zone is unavailable. Check the tracker UUID and use the source’s iCloud account; do not reset the local database.")
            case .changeTokenExpired:
                throw TrackerSyncTransportError.tokenExpired
            case .serverRecordChanged, .unknownItem:
                throw TrackerSyncTransportError.conditionalConflict
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
                 .serverResponseLost, .batchRequestFailed, .operationCancelled:
                try Task.checkCancellation()
                throw TrackerSyncTransportError.retryable(retryAfter: cloudError.retryAfterSeconds ?? error.retryAfterSeconds)
            default:
                throw cause
            }
        }
    }

    private static func primaryError(_ errors: [any Error]) -> (any Error)? {
        // An aborted atomic batch reports batchRequestFailed for its otherwise valid members.
        errors.first { ($0 as? CKError)?.code != .batchRequestFailed } ?? errors.first
    }

    private static func type(for kind: TrackerSyncStorage.Kind) -> String {
        switch kind {
        case .project: projectType
        case .ticket: ticketType
        case .comment: "ArcTrackerCommentV1"
        case .milestone: "ArcTrackerMilestoneV1"
        case .label: "ArcTrackerLabelV1"
        case .ticketLabel: "ArcTrackerTicketLabelV1"
        case .relation: "ArcTrackerRelationV1"
        // Keep the deployed attachment metadata namespace; file content is a separate record type.
        case .attachment: "ArcTrackerLinkAttachmentV1"
        }
    }

    private static func kind(for recordType: String) -> TrackerSyncStorage.Kind? {
        TrackerSyncStorage.Kind.allCases.first { type(for: $0) == recordType }
    }
}
