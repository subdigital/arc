import CloudKit
import Foundation
import Testing

@testable import ArcCore
@testable import ArcSync

@Suite struct CloudKitTrackerSyncSeedBatchTests {
    private typealias Transport = CloudKitTrackerSyncTransport
    private let zone = CKRecordZone.ID(zoneName: "private-tracker", ownerName: "bound-owner")

    @Test func pointLookupTreatsOnlyScopedPerItemUnknownItemAsAbsent() throws {
        let ids = (1...5).map { id("ticket-\($0)") }
        let keys = ids.map(key)
        let absent = cloudError(.unknownItem)
        let throttled = cloudError(.requestRateLimited, retryAfter: 17)
        let missingZone = cloudError(.zoneNotFound)
        let batch = try Transport.decodeSeedBatch(
            request(ids), receipts: [(alias(ids[0]), .failure(absent)), (ids[2], .failure(throttled))],
            terminal: .failure(partial([ids[1]: absent, ids[2]: throttled, ids[3]: missingZone], retryAfter: 5)),
            isLookup: true
        )
        for index in 0...1 {
            guard case .success(.absent) = batch.outcomes[keys[index]] else {
                Issue.record("Expected an explicitly absent record for item \(index)")
                continue
            }
        }
        #expect(batch.requestFailure as? TrackerSyncTransportError == .retryable(retryAfter: 17))
        #expect(throws: TrackerSyncTransportError.retryable(retryAfter: 17)) { try batch.outcomes[keys[2]]?.get() }
        #expect(throws: ArcError.self) { try batch.outcomes[keys[3]]?.get() }
        #expect(batch.outcomes[keys[4]] == nil)
    }

    @Test func terminalUnknownItemNeverSubstitutesForMissingPointLookupReceipts() throws {
        let requested = id("ticket-fixture")
        let unknown = cloudError(.unknownItem)
        let batch = try Transport.decodeSeedBatch(
            request([requested]), receipts: [], terminal: .failure(unknown), isLookup: true)
        #expect(batch.outcomes.isEmpty)
        #expect(batch.requestFailure as? TrackerSyncTransportError == .retryable())

        let absent = try Transport.decodeSeedBatch(
            request([requested]), receipts: [(requested, .failure(unknown))], terminal: .failure(unknown),
            isLookup: true
        )
        #expect(absent.requestFailure == nil)
        guard case .success(.absent) = absent.outcomes[key(requested)] else {
            Issue.record("Expected absence only with a matching per-item unknownItem")
            return
        }
    }

    @Test func seedBatchRejectsForeignAndDuplicateCallbackAndPartialErrorIDs() {
        let requested = id("ticket-fixture")
        let error = cloudError(.unknownItem)
        let otherOwner = CKRecord.ID(
            recordName: requested.recordName, zoneID: .init(zoneName: zone.zoneName, ownerName: "other"))
        let otherZone = CKRecord.ID(
            recordName: requested.recordName, zoneID: .init(zoneName: "other", ownerName: zone.ownerName))
        for unexpected in [otherOwner, otherZone, id("ticket-unrequested")] {
            #expect(throws: ArcError.self) {
                try Transport.decodeSeedBatch(
                    request([requested]), receipts: [(unexpected, .failure(error))], terminal: .success(()),
                    isLookup: true)
            }
            #expect(throws: ArcError.self) {
                try Transport.decodeSeedBatch(
                    request([requested]), receipts: [], terminal: .failure(partial([unexpected: error])), isLookup: true
                )
            }
        }
        #expect(throws: ArcError.self) {
            try Transport.decodeSeedBatch(
                request([requested]), receipts: [(requested, .failure(error)), (alias(requested), .failure(error))],
                terminal: .success(()), isLookup: true)
        }
        #expect(throws: ArcError.self) {
            try Transport.decodeSeedBatch(
                request([requested]), receipts: [],
                terminal: .failure(partial([requested: error, alias(requested): error])), isLookup: true)
        }
        #expect(throws: ArcError.self) {
            try Transport.decodeSeedBatch(
                request([requested]), receipts: [(requested, .failure(cloudError(.zoneNotFound)))],
                terminal: .failure(partial([requested: error])), isLookup: true)
        }
    }

    @Test func conditionalCreateNeverTreatsAliasOrUnknownItemAsConfirmation() throws {
        let requested = id("ticket-fixture")
        let error = cloudError(.unknownItem)
        #expect(throws: ArcError.self) {
            try Transport.decodeSeedBatch(
                request([requested]), receipts: [(alias(requested), .failure(error))], terminal: .success(()),
                isLookup: false)
        }
        let batch = try Transport.decodeSeedBatch(
            request([requested]), receipts: [(requested, .failure(error))],
            terminal: .failure(cloudError(.serverResponseLost, retryAfter: 9)), isLookup: false
        )
        #expect(batch.requestFailure as? TrackerSyncTransportError == .retryable(retryAfter: 9))
        #expect(throws: TrackerSyncTransportError.retryable(retryAfter: 9)) {
            try batch.outcomes[key(requested)]?.get()
        }
        let wrongRecord = CKRecord(recordType: "ArcTrackerTicketV1", recordID: alias(requested))
        let badReceipt = try Transport.decodeSeedBatch(
            request([requested]), receipts: [(requested, .success(wrongRecord))],
            terminal: .success(()), isLookup: false)
        #expect(throws: ArcError.self) { try badReceipt.outcomes[key(requested)]?.get() }
    }

    private func id(_ name: String) -> CKRecord.ID { .init(recordName: name, zoneID: zone) }
    private func alias(_ id: CKRecord.ID) -> CKRecord.ID {
        .init(recordName: id.recordName, zoneID: .init(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName))
    }
    private func key(_ id: CKRecord.ID) -> TrackerSyncStorage.Key {
        .init(kind: .ticket, id: String(id.recordName.dropFirst(7)))
    }
    private func request(_ ids: [CKRecord.ID]) -> [CKRecord.ID: TrackerSyncStorage.Key] {
        Dictionary(uniqueKeysWithValues: ids.map { ($0, key($0)) })
    }
    private func cloudError(_ code: CKError.Code, retryAfter: TimeInterval? = nil) -> CKError {
        CKError(code, userInfo: retryAfter.map { [CKErrorRetryAfterKey: $0] } ?? [:])
    }
    private func partial(_ items: [CKRecord.ID: CKError], retryAfter: TimeInterval? = nil) -> CKError {
        var userInfo: [String: Any] = [CKPartialErrorsByItemIDKey: items]
        if let retryAfter { userInfo[CKErrorRetryAfterKey] = retryAfter }
        return CKError(.partialFailure, userInfo: userInfo)
    }
}
