import ArcCore
import CloudKit
import Foundation
import Synchronization

/// Tracker transport for a provisioned, tracker-specific private custom zone. It does not enroll or start sync.
package struct CloudKitTrackerSyncTransport: TrackerSyncProductionSetupTransport {
    private static let assetType = "ArcTrackerAssetV1"
    private static let assetMetadataKeys = ["digest", "size"]
    private static let counterType = "ArcTrackerCounterV1"
    private static let prefixCounterType = "ArcTrackerPrefixCounterV1"
    private static let projectType = "ArcTrackerProjectV1"
    private static let ticketType = "ArcTrackerTicketV1"
    private let container: CKContainer
    private let zoneID: CKRecordZone.ID

    package let scope: TrackerSyncScope
    private let lease: TrackerSyncFence.Lease

    package init(scope: TrackerSyncScope, zoneName: String, lease: TrackerSyncFence.Lease) {
        self.scope = scope
        self.lease = lease
        container = CKContainer(identifier: scope.container)
        zoneID = Self.boundZoneID(name: zoneName, scope: scope)
    }

    package static func boundZoneID(name: String, scope: TrackerSyncScope) -> CKRecordZone.ID {
        // Do not use CKCurrentUserDefaultName: it could resolve to a replacement account at dispatch.
        .init(zoneName: name, ownerName: scope.account)
    }

    // Only for receipts of explicitly addressed, account-fenced private database reads.
    package static func matchesPrivateReadZone(_ received: CKRecordZone.ID, requested: CKRecordZone.ID) -> Bool {
        !requested.ownerName.isEmpty && requested.ownerName != CKCurrentUserDefaultName
            && received.zoneName == requested.zoneName
            && (received.ownerName == requested.ownerName || received.ownerName == CKCurrentUserDefaultName)
    }

    package enum RecordIdentity {
        case explicit
        case privateReadReceipt

        package func matches(_ received: CKRecord.ID, requested: CKRecord.ID) -> Bool {
            switch self {
            case .explicit:
                return received == requested
            case .privateReadReceipt:
                return received.recordName == requested.recordName
                    && CloudKitTrackerSyncTransport.matchesPrivateReadZone(received.zoneID, requested: requested.zoneID)
            }
        }

        package func matches(_ received: CKRecord, requested: CKRecord.ID, type: String) -> Bool {
            received.recordType == type && matches(received.recordID, requested: requested)
        }
    }

    package enum AccountError: Error {
        case unavailable
        case mismatch
    }

    package static func account(in container: CKContainer, lease: TrackerSyncFence.Lease? = nil) async throws -> String
    {
        try Task.checkCancellation()
        let lease = lease ?? TrackerSyncFence().lease()
        do {
            let status = try await lease.traceRequest("account-status") { try await container.accountStatus() }
            guard status == .available else { throw AccountError.unavailable }
            let account = try await lease.traceRequest("account-record") { try await container.userRecordID() }
                .recordName
            try Task.checkCancellation()
            guard !account.isEmpty, account != CKCurrentUserDefaultName else { throw AccountError.unavailable }
            return account
        } catch let error as CKError
            where error.code == .notAuthenticated || error.code == .accountTemporarilyUnavailable
        {
            throw AccountError.unavailable
        }
    }

    package func validateAccount() async throws {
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

    package func productionTrackerIDs() async throws -> [UUID] {
        try requireGuidedScope()
        return try await cloudRequest {
            let zones = try await lease.traceRequest("production-zones") { try await listPrivateZones() }
            return try Self.productionTrackerIDs(in: zones, account: scope.account)
        }
    }

    private func listPrivateZones() async throws -> [CKRecordZone.ID] {
        // The convenience overlay can return zones alongside an error. Discovery needs a complete list.
        let operation = CKFetchRecordZonesOperation.fetchAllRecordZonesOperation()
        let receipts = Mutex([Result<CKRecordZone.ID, any Error>]())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.perRecordZoneResultBlock = { id, result in
                    receipts.withLock { values in
                        values.append(
                            result.flatMap { zone in
                                guard zone.zoneID.zoneName == id.zoneName else {
                                    return .failure(AccountError.mismatch)
                                }
                                if id.zoneName.hasPrefix(TrackerSyncZones.productionPrefix) {
                                    let requested = Self.boundZoneID(name: id.zoneName, scope: scope)
                                    guard Self.matchesPrivateReadZone(zone.zoneID, requested: requested),
                                        Self.matchesPrivateReadZone(id, requested: requested)
                                    else { return .failure(AccountError.mismatch) }
                                }
                                return .success(id)
                            })
                    }
                }
                operation.fetchRecordZonesResultBlock = { result in
                    continuation.resume(
                        with: Result {
                            try result.get()
                            return try receipts.withLock { try $0.map { try $0.get() } }
                        })
                }
                container.privateCloudDatabase.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    package static func productionTrackerIDs(in zones: [CKRecordZone.ID], account: String) throws -> [UUID] {
        var result = Set<UUID>()
        for zone in zones where zone.zoneName.hasPrefix(TrackerSyncZones.productionPrefix) {
            let suffix = zone.zoneName.dropFirst(TrackerSyncZones.productionPrefix.count)
            guard let id = UUID(uuidString: String(suffix)), TrackerSyncZones.production(for: id) == zone.zoneName
            else {
                throw ArcError.conflict(
                    "An Arc Production zone has an unrecognized identity. Cannot finish iCloud setup safely.")
            }
            let requested = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: account)
            guard matchesPrivateReadZone(zone, requested: requested) else { throw AccountError.mismatch }
            guard result.insert(id).inserted else {
                throw ArcError.conflict("CloudKit returned duplicate Arc tracker zones.")
            }
        }
        return result.sorted { $0.uuidString < $1.uuidString }
    }

    package func guidedClaim() async throws -> UUID? {
        try requireGuidedScope()
        return try await fetch(guidedClaimID).map { try decodeGuidedClaim($0, identity: .privateReadReceipt) }
    }

    package func requireGuidedClaim(_ id: UUID) async throws {
        guard try await guidedClaim() == id else {
            throw ArcError.conflict("The guided upload claim no longer matches this database. Tracker sync is paused.")
        }
    }

    package func createGuidedClaim(_ id: UUID) async throws -> UUID {
        try requireGuidedScope()
        return try await cloudRequest {
            let record = CKRecord(recordType: Self.counterType, recordID: guidedClaimID)
            // Reuse the deployed fields, but never write this reservation to the canonical seed counter.
            record["seedID"] = id.uuidString as NSString
            record["highWater"] = NSNumber(value: 0)
            record["seedComplete"] = NSNumber(value: 0)
            let results = try await lease.traceRequest("production-claim-create") {
                try await container.privateCloudDatabase.modifyRecords(
                    saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
                )
            }
            guard let saved = try results.saveResults[guidedClaimID]?.get() else {
                throw TrackerSyncTransportError.retryable()
            }
            return try decodeGuidedClaim(saved, identity: .explicit)
        }
    }

    package func checkUnseededGuidedZone() async throws {
        try requireGuidedScope()
        var cursor: CKServerChangeToken?
        repeat {
            let page = try await cloudRequest {
                try await lease.traceRequest("production-guided-zone-audit") {
                    try await container.privateCloudDatabase.recordZoneChanges(
                        inZoneWith: zoneID, since: cursor, desiredKeys: ["highWater", "seedID", "seedComplete"],
                        resultsLimit: 200
                    )
                }
            }
            guard page.deletions.isEmpty else { throw occupiedGuidedZone() }
            for (receiptID, result) in page.modificationResultsByID {
                guard RecordIdentity.privateReadReceipt.matches(receiptID, requested: guidedClaimID) else {
                    throw occupiedGuidedZone()
                }
                _ = try decodeGuidedClaim(result.get().record, identity: .privateReadReceipt)
            }
            guard page.moreComing else { return }
            cursor = page.changeToken
        } while true
    }

    private func occupiedGuidedZone() -> ArcError {
        .conflict("The guided iCloud zone already contains tracker data or deletions. Cannot start a new upload.")
    }

    private func requireGuidedScope() throws {
        guard scope.environment == TrackerSyncProductionStore.environment,
            scope.trackerID == TrackerSyncProductionStore.guidedTrackerID,
            zoneID.zoneName == TrackerSyncZones.production(for: scope.trackerID)
        else {
            throw ArcError.invalidArgument("This is not the guided Production tracker zone.")
        }
    }

    package func provisionSeedZone() async throws {
        try await prepareZone(createIfMissing: true)
    }

    package func prepareZone(createIfMissing: Bool, requireFresh: Bool = false) async throws {
        try await cloudRequest {
            let database = container.privateCloudDatabase
            do {
                let existing = try await lease.traceRequest("zone-read") { try await database.recordZone(for: zoneID) }
                guard Self.matchesPrivateReadZone(existing.zoneID, requested: zoneID) else {
                    throw AccountError.mismatch
                }
                if requireFresh {
                    throw ArcError.invalidArgument("The disposable zone already exists. Generate a fresh tracker UUID.")
                }
            } catch let error as CKError
                where createIfMissing && (error.code == .zoneNotFound || error.code == .unknownItem)
            {
                try await validateAccount()
                let saved = try await lease.traceRequest("zone-write") {
                    try await database.save(CKRecordZone(zoneID: zoneID))
                }
                guard saved.zoneID == zoneID else { throw AccountError.mismatch }
            }
        }
    }

    package func changes(since token: Data?) async throws -> TrackerSyncPage {
        try await cloudRequest {
            let cursor = try token.map { data in
                guard
                    let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
                else {
                    throw ArcError.invalidArgument("Invalid tracker sync change token.")
                }
                return decoded
            }
            // Asset records share the zone but zone changes never request the CKAsset field.
            let page = try await lease.traceRequest("record-feed") {
                try await container.privateCloudDatabase.recordZoneChanges(
                    inZoneWith: zoneID, since: cursor, desiredKeys: ["payload", "highWater", "seedID", "seedComplete"],
                    resultsLimit: 200
                )
            }
            guard !page.deletions.contains(where: { $0.recordID.recordName == Self.guidedClaimRecordName }) else {
                throw ArcError.conflict("The guided upload claim was removed. Tracker sync is paused.")
            }
            guard
                !page.deletions.contains(where: {
                    Self.kind(for: $0.recordType) != nil || $0.recordType == Self.counterType
                })
            else {
                throw ArcError.conflict("A tracker record was removed without a tombstone. Tracker sync is paused.")
            }
            var records: [TrackerSyncRecord] = []
            var containsCounter = false
            var completedSeedID: UUID?
            for (receiptID, result) in page.modificationResultsByID {
                let record = try result.get().record
                switch Self.seedRecordRole(
                    receiptName: receiptID.recordName, recordName: record.recordID.recordName,
                    recordType: record.recordType)
                {
                case .claim:
                    try checkChangeID(receiptID, requested: guidedClaimID)
                    _ = try decodeGuidedClaim(record, identity: .privateReadReceipt)
                case .counter:
                    try checkChangeID(receiptID, requested: counterID)
                    let seed = try decodeSeed(record, identity: .privateReadReceipt)
                    if seed?.isComplete == true { completedSeedID = seed?.id }
                    containsCounter = true
                case nil:
                    if let kind = Self.kind(for: record.recordType) {
                        let key = try key(for: record, kind: kind)
                        try checkChangeID(receiptID, requested: id(for: key))
                        records.append(try decode(record, for: key, identity: .privateReadReceipt))
                    }
                }
            }
            let next = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
            return TrackerSyncPage(
                records: records, token: next, moreComing: page.moreComing,
                containsCounter: containsCounter, completedSeedID: completedSeedID)
        }
    }

    private func checkChangeID(_ receiptID: CKRecord.ID, requested: CKRecord.ID) throws {
        guard RecordIdentity.privateReadReceipt.matches(receiptID, requested: requested) else {
            throw ArcError.invalidArgument("Invalid CloudKit tracker change receipt identity.")
        }
    }

    package func record(for key: TrackerSyncStorage.Key) async throws -> TrackerSyncRecord? {
        try await fetch(id(for: key)).map { try decode($0, for: key, identity: .privateReadReceipt) }
    }

    package func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key]) async throws -> TrackerSyncSeedBatch {
        let requested = try seedRecordIDs(keys)
        let operation = CKFetchRecordsOperation(recordIDs: Array(requested.keys))
        operation.desiredKeys = ["payload"]
        let (receipts, terminal) = try await cloudRequest {
            try await lease.traceRequest("seed-records-lookup") {
                try await runSeedBatch(operation) { receipt, completion in
                    operation.perRecordResultBlock = receipt
                    operation.fetchRecordsResultBlock = completion
                }
            }
        }
        return try Self.decodeSeedBatch(requested, receipts: receipts, terminal: terminal, isLookup: true)
    }

    package func createSeedRecords(_ bodies: [TrackerSyncStorage.Key: TrackerSyncRecordBody]) async throws
        -> TrackerSyncSeedBatch
    {
        let requested = try seedRecordIDs(Array(bodies.keys))
        let records = try requested.map { id, key in
            guard let body = bodies[key] else { throw ArcError.invalidArgument("Missing seed record body.") }
            let record = CKRecord(recordType: Self.type(for: key.kind), recordID: id)
            record["payload"] = try JSONEncoder().encode(body) as NSData
            return record
        }
        let operation = CKModifyRecordsOperation(recordsToSave: records, recordIDsToDelete: nil)
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = false
        let (receipts, terminal) = try await cloudRequest {
            try await lease.traceRequest("seed-records-create") {
                try await runSeedBatch(operation) { receipt, completion in
                    operation.perRecordSaveBlock = receipt
                    operation.modifyRecordsResultBlock = completion
                }
            }
        }
        return try Self.decodeSeedBatch(requested, receipts: receipts, terminal: terminal, isLookup: false)
    }

    private func seedRecordIDs(_ keys: [TrackerSyncStorage.Key]) throws -> [CKRecord.ID: TrackerSyncStorage.Key] {
        guard !keys.isEmpty, keys.count <= TrackerSyncSeedBatch.maximumRecords, Set(keys).count == keys.count else {
            throw ArcError.invalidArgument("Invalid seed record batch.")
        }
        return Dictionary(uniqueKeysWithValues: keys.map { (id(for: $0), $0) })
    }

    package typealias SeedReceipt = (CKRecord.ID, Result<CKRecord, any Error>)

    private func runSeedBatch(
        _ operation: CKDatabaseOperation,
        configure: (
            @escaping @Sendable (CKRecord.ID, Result<CKRecord, any Error>) -> Void,
            @escaping @Sendable (Result<Void, any Error>) -> Void
        ) -> Void
    ) async throws -> ([SeedReceipt], Result<Void, any Error>) {
        // The convenience APIs throw on operation failure. Keep callbacks so non-atomic successes are not lost.
        let receipts = Mutex([SeedReceipt]())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                configure(
                    { id, result in
                        receipts.withLock { $0.append((id, result)) }
                    },
                    { result in
                        continuation.resume(returning: (receipts.withLock { $0 }, result))
                    })
                do {
                    try Task.checkCancellation()
                    try lease.withValidLease { container.privateCloudDatabase.add(operation) }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            operation.cancel()
        }
    }

    package static func decodeSeedBatch(
        _ requested: [CKRecord.ID: TrackerSyncStorage.Key], receipts: [SeedReceipt],
        terminal: Result<Void, any Error>, isLookup: Bool
    ) throws -> TrackerSyncSeedBatch {
        let identity: RecordIdentity = isLookup ? .privateReadReceipt : .explicit
        let idsByName = Dictionary(uniqueKeysWithValues: requested.keys.map { ($0.recordName, $0) })
        let invalidReceipt = ArcError.invalidArgument("Invalid or duplicate CloudKit seed batch receipt identity.")
        func requestedID(for receiptID: CKRecord.ID) throws -> CKRecord.ID {
            guard let id = idsByName[receiptID.recordName], identity.matches(receiptID, requested: id) else {
                throw invalidReceipt
            }
            return id
        }

        var results: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
        for (receiptID, result) in receipts {
            let id = try requestedID(for: receiptID)
            guard results.updateValue(result, forKey: id) == nil else { throw invalidReceipt }
        }

        var requestError: (any Error)?
        var operationRetryAfter: TimeInterval?
        func noteRetryAfter(_ delay: TimeInterval?) {
            guard let delay, delay.isFinite else { return }
            operationRetryAfter = max(operationRetryAfter ?? 0, delay)
        }
        if case .failure(let error) = terminal {
            let cloudError = error as? CKError
            noteRetryAfter(cloudError?.retryAfterSeconds)
            if cloudError?.code == .partialFailure {
                // A partial-failure envelope describes individual outcomes, not a failed transaction.
                var reportedFailures: Set<CKRecord.ID> = []
                for (receiptID, itemError) in cloudError?.partialErrorsByItemID ?? [:] {
                    guard let receiptID = receiptID as? CKRecord.ID else { throw invalidReceipt }
                    let id = try requestedID(for: receiptID)
                    guard reportedFailures.insert(id).inserted else { throw invalidReceipt }
                    switch results[id] {
                    case .success: throw invalidReceipt
                    case .failure(let callbackError):
                        // An item may appear in both channels. Contradictions are not proof of absence.
                        let callback = callbackError as NSError
                        let terminal = itemError as NSError
                        guard callback.domain == terminal.domain, callback.code == terminal.code else {
                            throw invalidReceipt
                        }
                        noteRetryAfter((itemError as? CKError)?.retryAfterSeconds)
                    case nil: results[id] = .failure(itemError)
                    }
                }
                if reportedFailures.isEmpty { requestError = TrackerSyncTransportError.retryable() }
            } else {
                // A request-level unknownItem alone is not proof that any individual ID is absent.
                let allExplicitlyAbsent =
                    isLookup && cloudError?.code == .unknownItem && results.count == requested.count
                    && results.values.allSatisfy { result in
                        if case .failure(let itemError as CKError) = result { return itemError.code == .unknownItem }
                        return false
                    }
                if !allExplicitlyAbsent { requestError = error }
            }
        }

        var outcomes: [TrackerSyncStorage.Key: Result<TrackerSyncSeedBatch.Receipt, any Error>] = [:]
        for (id, key) in requested {
            switch results[id] {
            case .success(let record):
                outcomes[key] = Result { .record(try decode(record, for: key, requested: id, identity: identity)) }
            case .failure(let error as CKError) where isLookup && error.code == .unknownItem:
                outcomes[key] = .success(.absent)
                noteRetryAfter(error.retryAfterSeconds)
            case .failure(let error):
                outcomes[key] = .failure(try seedBatchError(error, retryAfter: operationRetryAfter))
            case nil:
                break  // The enrollment treats missing receipts as unresolved and re-fetches them.
            }
        }
        let requestFailure =
            try requestError.map { try seedBatchError($0, retryAfter: operationRetryAfter) }
            ?? operationRetryAfter.map { TrackerSyncTransportError.retryable(retryAfter: $0) }
        return .init(outcomes: outcomes, requestFailure: requestFailure)
    }

    private static func seedBatchError(_ error: any Error, retryAfter: TimeInterval?) throws -> any Error {
        if error is CancellationError || error is AccountError { throw error }
        let cloudError = error as? CKError
        let translated = cloudError.map { translateCloudError($0, fallbackRetryAfter: retryAfter) } ?? error
        if translated is AccountError { throw translated }
        let delays = [cloudError?.retryAfterSeconds, retryAfter].compactMap { $0 }.filter(\.isFinite)
        switch translated as? TrackerSyncTransportError {
        case .retryable, .conditionalConflict:
            return TrackerSyncTransportError.retryable(retryAfter: delays.max())
        default:
            return translated
        }
    }

    package func counter() async throws -> TrackerSyncCounter? {
        try await fetch(counterID).map { try decodeCounter($0, identity: .privateReadReceipt) }
    }

    /// `ARC` is the original shared counter; every other prefix has a counter record of its own.
    private func counterTarget(_ prefix: String) throws -> (id: CKRecord.ID, type: String) {
        if prefix == Reference.identifierPrefix { return (counterID, Self.counterType) }
        guard (try? ProjectPrefix.normalize(prefix)) == prefix else {
            throw ArcError.invalidArgument("Invalid ticket prefix for a number counter.")
        }
        return (.init(recordName: "arc-prefix-counter-\(prefix)", zoneID: zoneID), Self.prefixCounterType)
    }

    package func prefixCounter(_ prefix: String) async throws -> TrackerSyncCounter? {
        let target = try counterTarget(prefix)
        return try await fetch(target.id).map { try decodeCounter($0, requested: target.id, type: target.type) }
    }

    package func advancePrefixCounter(_ prefix: String, to highWater: Int, expectedRevision: String?) async throws
        -> TrackerSyncCounter
    {
        let target = try counterTarget(prefix)
        return try await cloudRequest {
            let record = try await writableRecord(id: target.id, type: target.type, expectedRevision: expectedRevision)
            if let current = record["highWater"] as? Int64, Int(current) >= highWater {
                throw TrackerSyncTransportError.conditionalConflict
            }
            record["highWater"] = NSNumber(value: highWater)
            try await validateAccount()
            let result = try await lease.traceRequest("counter-write") {
                try await container.privateCloudDatabase.modifyRecords(
                    saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
            }
            guard let saved = try result.saveResults[target.id]?.get() else { throw TrackerSyncTransportError.retryable() }
            return try decodeCounter(saved, requested: target.id, type: target.type, identity: .privateReadReceipt)
        }
    }

    package func seed() async throws -> TrackerSyncRemoteSeed? {
        try await fetch(counterID).flatMap { try decodeSeed($0, identity: .privateReadReceipt) }
    }

    package func reserveSeed(id: UUID, highWater: Int) async throws -> TrackerSyncRemoteSeed {
        try await saveSeed(id: id, highWater: highWater, completing: false, expectedRevision: nil)
    }

    package func completeSeed(_ seed: TrackerSyncRemoteSeed) async throws -> TrackerSyncRemoteSeed {
        try await saveSeed(
            id: seed.id, highWater: seed.counter.highWater, completing: true, expectedRevision: seed.counter.revision)
    }

    private func saveSeed(id: UUID, highWater: Int, completing: Bool, expectedRevision: String?) async throws
        -> TrackerSyncRemoteSeed
    {
        try await cloudRequest {
            let record = try await writableRecord(
                id: counterID, type: Self.counterType, expectedRevision: expectedRevision)
            if completing {
                guard let current = try decodeSeed(record), current.id == id, !current.isComplete,
                    current.counter.highWater == highWater
                else { throw TrackerSyncTransportError.conditionalConflict }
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

    package func save(
        _ body: TrackerSyncRecordBody,
        for key: TrackerSyncStorage.Key,
        expectedRevision: String?,
        advancing counter: TrackerSyncCounterAdvance?
    ) async throws -> TrackerSyncRecord {
        try await cloudRequest {
            let recordID = id(for: key)
            let record = try await writableRecord(
                id: recordID, type: Self.type(for: key.kind), expectedRevision: expectedRevision)
            record["payload"] = try JSONEncoder().encode(body) as NSData
            var records = [record]
            if let counter {
                let counterRecord = try await writableRecord(
                    id: counterID, type: Self.counterType, expectedRevision: counter.expectedRevision)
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
            guard let receipt = try result.saveResults[recordID]?.get(), result.saveResults.count == records.count
            else {
                throw TrackerSyncTransportError.retryable()
            }
            return try decode(receipt, for: key)
        }
    }

    package func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async throws {
        guard asset.verifies(data) else { throw ArcError.conflict("Staged attachment failed its integrity check.") }
        try await cloudRequest {
            let recordID = id(for: asset)
            if let existing = try await fetch(recordID, desiredKeys: Self.assetMetadataKeys) {
                try verifyAssetRecord(existing, as: asset, identity: .privateReadReceipt)
                return
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "arc-asset-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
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
                guard let saved = try result.saveResults[recordID]?.get() else {
                    throw TrackerSyncTransportError.retryable()
                }
                try verifyAssetRecord(saved, as: asset)
            } catch let error as CKError
                where error.code == .serverRecordChanged
                || (error.partialErrorsByItemID?[recordID] as? CKError)?.code == .serverRecordChanged
            {
                // Another attachment or Mac may have committed these identical bytes first.
                guard let existing = try await fetch(recordID, desiredKeys: Self.assetMetadataKeys) else { throw error }
                try verifyAssetRecord(existing, as: asset, identity: .privateReadReceipt)
            }
        }
    }

    package func downloadAsset(_ asset: TrackerSyncAsset) async throws -> Data? {
        try await cloudRequest {
            guard let record = try await fetch(id(for: asset), desiredKeys: Self.assetMetadataKeys + ["bytes"]) else {
                return nil
            }
            try verifyAssetRecord(record, as: asset, identity: .privateReadReceipt)
            guard let file = (record["bytes"] as? CKAsset)?.fileURL else { return nil }
            return try Data(contentsOf: file)
        }
    }

    private func id(for asset: TrackerSyncAsset) -> CKRecord.ID {
        .init(recordName: "sha256-\(asset.digest)", zoneID: zoneID)
    }

    private func verifyAssetRecord(_ record: CKRecord, as asset: TrackerSyncAsset, identity: RecordIdentity = .explicit)
        throws
    {
        guard identity.matches(record, requested: id(for: asset), type: Self.assetType), record.recordChangeTag != nil,
            record["digest"] as? String == asset.digest, record["size"] as? Int == asset.size
        else {
            throw ArcError.conflict("Invalid CloudKit attachment receipt.")
        }
    }

    private static let counterRecordName = "arc-number-counter"
    private static let guidedClaimRecordName = "arc-guided-upload-claim"
    private var counterID: CKRecord.ID { .init(recordName: Self.counterRecordName, zoneID: zoneID) }
    private var guidedClaimID: CKRecord.ID { .init(recordName: Self.guidedClaimRecordName, zoneID: zoneID) }

    package enum SeedRecordRole: Equatable { case claim, counter }

    package static func seedRecordRole(receiptName: String, recordName: String, recordType: String) -> SeedRecordRole? {
        if receiptName == guidedClaimRecordName || recordName == guidedClaimRecordName { return .claim }
        if receiptName == counterRecordName || recordName == counterRecordName || recordType == counterType {
            return .counter
        }
        return nil
    }

    private func decodeGuidedClaim(_ record: CKRecord, identity: RecordIdentity) throws -> UUID {
        try requireGuidedScope()
        guard identity.matches(record, requested: guidedClaimID, type: Self.counterType), record.recordChangeTag != nil,
            record["highWater"] as? Int64 == 0, record["seedComplete"] as? Int == 0,
            let value = record["seedID"] as? String, let id = UUID(uuidString: value)
        else {
            throw ArcError.invalidArgument("Invalid CloudKit Production upload claim.")
        }
        return id
    }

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

    private func decode(_ record: CKRecord, for key: TrackerSyncStorage.Key, identity: RecordIdentity = .explicit)
        throws -> TrackerSyncRecord
    {
        try Self.decode(record, for: key, requested: id(for: key), identity: identity)
    }

    private static func decode(
        _ record: CKRecord, for key: TrackerSyncStorage.Key, requested: CKRecord.ID, identity: RecordIdentity
    ) throws -> TrackerSyncRecord {
        guard identity.matches(record, requested: requested, type: Self.type(for: key.kind)),
            let revision = record.recordChangeTag, let payload = record["payload"] as? Data
        else {
            throw ArcError.invalidArgument("Invalid tracker record revision or payload.")
        }
        let body = try JSONDecoder().decode(TrackerSyncRecordBody.self, from: payload)
        if let number = body.assignedArcNumber, key.kind != .ticket || number <= 0 {
            throw ArcError.invalidArgument("Invalid tracker ticket assignment.")
        }
        return TrackerSyncRecord(key: key, revision: revision, body: body)
    }

    private func decodeCounter(_ record: CKRecord, identity: RecordIdentity) throws -> TrackerSyncCounter {
        try decodeCounter(record, requested: counterID, type: Self.counterType, identity: identity)
    }

    private func decodeCounter(
        _ record: CKRecord, requested: CKRecord.ID, type: String, identity: RecordIdentity = .privateReadReceipt
    ) throws -> TrackerSyncCounter {
        guard identity.matches(record, requested: requested, type: type),
            let highWater = record["highWater"] as? Int64, highWater >= 0, let revision = record.recordChangeTag
        else {
            throw ArcError.invalidArgument("Invalid tracker number counter.")
        }
        return TrackerSyncCounter(highWater: Int(highWater), revision: revision)
    }

    private func decodeSeed(_ record: CKRecord, identity: RecordIdentity = .explicit) throws -> TrackerSyncRemoteSeed? {
        let counter = try decodeCounter(record, identity: identity)
        if record["seedID"] == nil && record["seedComplete"] == nil { return nil }
        guard let rawID = record["seedID"] as? String, let id = UUID(uuidString: rawID),
            let state = record["seedComplete"] as? Int, state == 0 || state == 1
        else {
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
                let results = try await lease.traceRequest(
                    desiredKeys.contains("bytes") ? "asset-read" : "asset-lookup"
                ) {
                    try await database.records(for: [id], desiredKeys: desiredKeys)
                }
                guard let (receiptID, result) = results.first else { throw TrackerSyncTransportError.retryable() }
                guard results.count == 1, RecordIdentity.privateReadReceipt.matches(receiptID, requested: id) else {
                    throw ArcError.invalidArgument("Invalid CloudKit tracker read receipt identity.")
                }
                return try result.get()
            } catch let error as CKError
                where error.code == .unknownItem
                || (error.partialErrorsByItemID?.count == 1
                    && (error.partialErrorsByItemID?[id] as? CKError)?.code == .unknownItem)
            {
                return nil
            }
        }
    }

    private func writableRecord(id: CKRecord.ID, type: String, expectedRevision: String?) async throws -> CKRecord {
        guard let expectedRevision else { return CKRecord(recordType: type, recordID: id) }
        guard let record = try await fetch(id) else { throw TrackerSyncTransportError.conditionalConflict }
        // The SDK cannot readdress a fetched record while preserving its change tag.
        guard RecordIdentity.explicit.matches(record, requested: id, type: type) else {
            throw ArcError.conflict(
                "CloudKit did not return the explicit tracker record identity required for a safe write.")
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
            let translated = Self.translateCloudError(cloudError, fallbackRetryAfter: error.retryAfterSeconds)
            if case TrackerSyncTransportError.retryable = translated { try Task.checkCancellation() }
            throw translated
        }
    }

    private static func translateCloudError(_ error: CKError, fallbackRetryAfter: TimeInterval?) -> any Error {
        switch error.code {
        case .notAuthenticated, .accountTemporarilyUnavailable:
            return AccountError.unavailable
        case .zoneNotFound, .userDeletedZone:
            return ArcError.notFound(
                "The tracker zone is unavailable. Check the tracker UUID and use the source’s iCloud account; do not reset the local database."
            )
        case .changeTokenExpired:
            return TrackerSyncTransportError.tokenExpired
        case .serverRecordChanged, .unknownItem:
            return TrackerSyncTransportError.conditionalConflict
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
            .serverResponseLost, .batchRequestFailed, .operationCancelled:
            return TrackerSyncTransportError.retryable(retryAfter: error.retryAfterSeconds ?? fallbackRetryAfter)
        default:
            return error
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
