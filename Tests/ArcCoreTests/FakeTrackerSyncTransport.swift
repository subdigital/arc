import Foundation
@testable import ArcCore

/// In-memory zone with a conditional atomic batch and a separately controllable paginated feed.
actor FakeTrackerSyncTransport: TrackerSyncAssetTransport, TrackerSyncEnrollmentTransport {
    nonisolated let scope: TrackerSyncScope
    private var current: [TrackerSyncStorage.Key: TrackerSyncRecord] = [:]
    private var history: [TrackerSyncRecord] = []
    private var currentCounter: TrackerSyncCounter?
    private var seedID: UUID?
    private var completedSeedOffset: Int?
    private var loseSeedReservationReply = false
    private var loseSeedCompletionReply = false
    private var beforeSeedRead: (@Sendable () async throws -> Void)?
    private var revision = 0
    private var pageSize = Int.max
    private var feedHidden = false
    private var omittedFeedRevisions: Set<String> = []
    private var maximumFeedOffset: Int?
    private var expiredTokens: Set<Data> = []
    private var changeFailures: [Int: TrackerSyncTransportError] = [:]
    private var beforePage: (@Sendable () async -> Void)?
    private var beforeSave: [TrackerSyncStorage.Key: @Sendable () async throws -> Void] = [:]
    private var loseResponse: Set<TrackerSyncStorage.Key> = []
    private var assets: [TrackerSyncAsset: Data] = [:]
    private var rejectAssetOnce = false
    private var loseAssetResponseOnce = false
    private(set) var assetConfirmations = 0
    private(set) var assetCreates = 0
    private(set) var assetDownloads = 0
    private(set) var requestedTokens: [Data?] = []
    private(set) var saved: [TrackerSyncRecord] = []
    private(set) var counterConflicts = 0

    init(scope: TrackerSyncScope) {
        self.scope = scope
    }

    func validateAccount() async throws {}

    func changes(since token: Data?) async throws -> TrackerSyncPage {
        requestedTokens.append(token)
        if let failure = changeFailures.removeValue(forKey: requestedTokens.count) { throw failure }
        if let token, expiredTokens.remove(token) != nil { throw TrackerSyncTransportError.tokenExpired }
        if let hook = beforePage {
            beforePage = nil
            await hook()
        }
        let start = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        guard !feedHidden else { return .init(records: [], token: Self.token(start), moreComing: false) }
        let visibleEnd = max(start, min(history.count, maximumFeedOffset ?? history.count))
        let end = start + min(pageSize, visibleEnd - start)
        let seedInFeed = completedSeedOffset.flatMap { $0 <= end ? seedID : nil }
        return .init(records: history[start..<end].filter { !omittedFeedRevisions.contains($0.revision) }, token: Self.token(end),
                     moreComing: end < visibleEnd, containsCounter: currentCounter != nil, completedSeedID: seedInFeed)
    }

    func record(for key: TrackerSyncStorage.Key) async throws -> TrackerSyncRecord? { storedRecord(for: key) }

    func counter() async throws -> TrackerSyncCounter? { storedCounter }

    func seed() async throws -> TrackerSyncRemoteSeed? {
        if let hook = beforeSeedRead {
            beforeSeedRead = nil
            try await hook()
        }
        return storedSeed
    }

    func beforeReadingSeed(_ hook: @escaping @Sendable () async throws -> Void) { beforeSeedRead = hook }

    var storedSeed: TrackerSyncRemoteSeed? {
        guard let seedID, let currentCounter else { return nil }
        return .init(id: seedID, counter: currentCounter, isComplete: completedSeedOffset != nil)
    }

    func reserveSeed(id: UUID, highWater: Int) async throws -> TrackerSyncRemoteSeed {
        guard currentCounter == nil else { throw TrackerSyncTransportError.conditionalConflict }
        seedID = id
        let counter = TrackerSyncCounter(highWater: highWater, revision: nextRevision())
        currentCounter = counter
        if loseSeedReservationReply {
            loseSeedReservationReply = false
            throw TrackerSyncTransportError.retryable()
        }
        return .init(id: id, counter: counter, isComplete: false)
    }

    func completeSeed(_ seed: TrackerSyncRemoteSeed) async throws -> TrackerSyncRemoteSeed {
        guard storedSeed == seed, !seed.isComplete else { throw TrackerSyncTransportError.conditionalConflict }
        completedSeedOffset = history.count
        let counter = TrackerSyncCounter(highWater: seed.counter.highWater, revision: nextRevision())
        currentCounter = counter
        if loseSeedCompletionReply {
            loseSeedCompletionReply = false
            throw TrackerSyncTransportError.retryable()
        }
        return .init(id: seed.id, counter: counter, isComplete: true)
    }

    func loseReplyReservingSeed() { loseSeedReservationReply = true }
    func loseReplyCompletingSeed() { loseSeedCompletionReply = true }

    func storedRecord(for key: TrackerSyncStorage.Key) -> TrackerSyncRecord? { current[key] }

    var storedCounter: TrackerSyncCounter? { currentCounter }

    func save(
        _ body: TrackerSyncRecordBody,
        for key: TrackerSyncStorage.Key,
        expectedRevision: String?,
        advancing counter: TrackerSyncCounterAdvance?
    ) async throws -> TrackerSyncRecord {
        if let hook = beforeSave.removeValue(forKey: key) { try await hook() }
        guard current[key]?.revision == expectedRevision else { throw TrackerSyncTransportError.conditionalConflict }
        if let counter {
            guard currentCounter?.revision == counter.expectedRevision else {
                counterConflicts += 1
                throw TrackerSyncTransportError.conditionalConflict
            }
            currentCounter = TrackerSyncCounter(highWater: counter.highWater, revision: nextRevision())
        }
        let record = append(key, body: body)
        saved.append(record)
        if loseResponse.remove(key) != nil { throw TrackerSyncTransportError.retryable() }
        return record
    }

    @discardableResult
    func publish(_ key: TrackerSyncStorage.Key, fields: String?, assignedArcNumber: Int? = nil) -> TrackerSyncRecord {
        append(key, body: .init(operationID: UUID(), fields: fields, assignedArcNumber: assignedArcNumber))
    }

    func replaceHistoryFields(at index: Int, with fields: String) {
        let record = history[index]
        let replacement = TrackerSyncRecord(key: record.key, revision: record.revision, body: .init(
            operationID: record.body.operationID, fields: fields, assignedArcNumber: record.body.assignedArcNumber))
        history[index] = replacement
        current[record.key] = replacement
    }

    func setPageSize(_ size: Int) { pageSize = size }
    func limitFeed(to offset: Int?) { maximumFeedOffset = offset }
    func omitFeedRevisions(_ revisions: Set<String>) { omittedFeedRevisions = revisions }
    func replayInFeed(_ record: TrackerSyncRecord) { history.append(record) }
    func setFeedHidden(_ hidden: Bool) { feedHidden = hidden }
    func expire(_ token: Data) { expiredTokens.insert(token) }
    func failPageRequest(_ request: Int, with error: TrackerSyncTransportError) { changeFailures[request] = error }
    func beforeNextPage(_ hook: @escaping @Sendable () async -> Void) { beforePage = hook }
    func beforeSaving(_ key: TrackerSyncStorage.Key, _ hook: @escaping @Sendable () async throws -> Void) { beforeSave[key] = hook }
    func loseReplySaving(_ key: TrackerSyncStorage.Key) { loseResponse.insert(key) }
    func removeCounter() { currentCounter = nil }

    func failNextAssetUpload(afterCommit: Bool = false) {
        rejectAssetOnce = !afterCommit
        loseAssetResponseOnce = afterCommit
    }

    func setAssetBytes(_ data: Data?, for asset: TrackerSyncAsset) {
        assets[asset] = data
    }

    func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async throws {
        assetConfirmations += 1
        if rejectAssetOnce {
            rejectAssetOnce = false
            throw TrackerSyncTransportError.retryable()
        }
        guard asset.verifies(data) else { throw ArcError.conflict("Invalid fake asset.") }
        if assets[asset] == nil {
            assets[asset] = data
            assetCreates += 1
        }
        if loseAssetResponseOnce {
            loseAssetResponseOnce = false
            throw TrackerSyncTransportError.retryable()
        }
    }

    func downloadAsset(_ asset: TrackerSyncAsset) async throws -> Data? {
        assetDownloads += 1
        return assets[asset]
    }

    nonisolated static func token(_ offset: Int) -> Data { Data(String(offset).utf8) }

    private func append(_ key: TrackerSyncStorage.Key, body: TrackerSyncRecordBody) -> TrackerSyncRecord {
        let record = TrackerSyncRecord(key: key, revision: nextRevision(), body: body)
        current[key] = record
        history.append(record)
        return record
    }

    private func nextRevision() -> String {
        revision += 1
        return "revision-\(revision)"
    }
}
