import Foundation

@testable import ArcCore

/// In-memory zone with a conditional atomic batch and a separately controllable paginated feed.
actor FakeTrackerSyncTransport: TrackerSyncAssetTransport, TrackerSyncEnrollmentTransport {
    nonisolated let scope: TrackerSyncScope
    private var accountMatches = true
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
    private var changeFailures: [Int: any Error] = [:]
    private var beforePage: (@Sendable () async -> Void)?
    private var beforeSave: [TrackerSyncStorage.Key: @Sendable () async throws -> Void] = [:]
    private var loseResponse: Set<TrackerSyncStorage.Key> = []
    private var seedLookupFailures: [TrackerSyncStorage.Key: TrackerSyncTransportError] = [:]
    private var seedLookupOmissions: Set<TrackerSyncStorage.Key> = []
    private var lostSeedCreateReply: TrackerSyncTransportError?
    private var seedCreateRequestFailure: TrackerSyncTransportError?
    private var afterSeedLookup: (@Sendable () async -> Void)?
    private var afterSeedCreate: (@Sendable () async -> Void)?
    private var beforeAssetConfirm: [TrackerSyncAsset: @Sendable () async -> Void] = [:]
    private var concurrentAssetConfirmations = 0
    private(set) var peakConcurrentAssetConfirmations = 0
    private(set) var attemptedAssets: [TrackerSyncAsset] = []
    private(set) var seedLookupCalls: [[TrackerSyncStorage.Key]] = []
    private(set) var seedCreateCalls: [Set<TrackerSyncStorage.Key>] = []
    private(set) var pointReads = 0
    private(set) var pointSaves = 0
    private var assets: [TrackerSyncAsset: Data] = [:]
    private var rejectAssetOnce = false
    private var loseAssetResponseOnce = false
    private(set) var assetConfirmations = 0
    private(set) var assetCreates = 0
    private(set) var assetDownloads = 0
    private(set) var requestedTokens: [Data?] = []
    private(set) var saved: [TrackerSyncRecord] = []
    private(set) var saveAttempts: [TrackerSyncStorage.Key] = []
    private(set) var counterConflicts = 0

    init(scope: TrackerSyncScope) {
        self.scope = scope
    }

    static let accountMismatch = ArcError.conflict("The fake account changed.")
    func validateAccount() async throws {
        guard accountMatches else { throw Self.accountMismatch }
    }
    func setAccountMatches(_ matches: Bool) { accountMatches = matches }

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
        return .init(
            records: history[start..<end].filter { !omittedFeedRevisions.contains($0.revision) },
            token: Self.token(end),
            moreComing: end < visibleEnd, containsCounter: currentCounter != nil, completedSeedID: seedInFeed)
    }

    func record(for key: TrackerSyncStorage.Key) async throws -> TrackerSyncRecord? {
        pointReads += 1
        return storedRecord(for: key)
    }

    func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key]) async throws -> TrackerSyncSeedBatch {
        seedLookupCalls.append(keys)
        var outcomes: [TrackerSyncStorage.Key: Result<TrackerSyncSeedBatch.Receipt, any Error>] = [:]
        for key in keys {
            if let error = seedLookupFailures.removeValue(forKey: key) {
                outcomes[key] = .failure(error)
            } else if seedLookupOmissions.remove(key) == nil {
                outcomes[key] = .success(current[key].map(TrackerSyncSeedBatch.Receipt.record) ?? .absent)
            }
        }
        if let hook = afterSeedLookup {
            afterSeedLookup = nil
            await hook()
        }
        return .init(outcomes: outcomes)
    }

    func createSeedRecords(_ bodies: [TrackerSyncStorage.Key: TrackerSyncRecordBody]) async throws
        -> TrackerSyncSeedBatch
    {
        seedCreateCalls.append(Set(bodies.keys))
        saveAttempts.append(contentsOf: bodies.keys)
        var outcomes: [TrackerSyncStorage.Key: Result<TrackerSyncSeedBatch.Receipt, any Error>] = [:]
        for (key, body) in bodies {
            do {
                if let hook = beforeSave.removeValue(forKey: key) { try await hook() }
                guard current[key] == nil else { throw TrackerSyncTransportError.conditionalConflict }
                let record = append(key, body: body)
                saved.append(record)
                if loseResponse.remove(key) == nil { outcomes[key] = .success(.record(record)) }
            } catch {
                outcomes[key] = .failure(error)
            }
        }
        if let hook = afterSeedCreate {
            afterSeedCreate = nil
            await hook()
        }
        if let lost = lostSeedCreateReply {
            lostSeedCreateReply = nil
            return .init(outcomes: [:], requestFailure: lost)
        }
        let failure = seedCreateRequestFailure
        seedCreateRequestFailure = nil
        return .init(outcomes: outcomes, requestFailure: failure)
    }

    func omitSeedLookup(for key: TrackerSyncStorage.Key) { seedLookupOmissions.insert(key) }
    func failSeedLookup(for key: TrackerSyncStorage.Key, error: TrackerSyncTransportError) {
        seedLookupFailures[key] = error
    }
    func afterNextSeedLookup(_ hook: @escaping @Sendable () async -> Void) { afterSeedLookup = hook }
    func afterNextSeedCreate(_ hook: @escaping @Sendable () async -> Void) { afterSeedCreate = hook }
    func loseNextSeedCreateReply(_ error: TrackerSyncTransportError) { lostSeedCreateReply = error }
    func failNextSeedCreateRequest(_ error: TrackerSyncTransportError) { seedCreateRequestFailure = error }

    func counter() async throws -> TrackerSyncCounter? { storedCounter }

    private var prefixCounters: [String: TrackerSyncCounter] = [:]
    private(set) var prefixAdvances: [(prefix: String, highWater: Int)] = []

    func prefixCounter(_ prefix: String) async throws -> TrackerSyncCounter? {
        prefix == "ARC" ? currentCounter : prefixCounters[prefix]
    }

    func advancePrefixCounter(_ prefix: String, to highWater: Int, expectedRevision: String?) async throws
        -> TrackerSyncCounter
    {
        let existing = prefix == "ARC" ? currentCounter : prefixCounters[prefix]
        guard existing?.revision == expectedRevision, (existing?.highWater ?? 0) < highWater else {
            throw TrackerSyncTransportError.conditionalConflict
        }
        let counter = TrackerSyncCounter(highWater: highWater, revision: nextRevision())
        if prefix == "ARC" { currentCounter = counter } else { prefixCounters[prefix] = counter }
        prefixAdvances.append((prefix, highWater))
        return counter
    }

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
        pointSaves += 1
        saveAttempts.append(key)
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
        let replacement = TrackerSyncRecord(
            key: record.key, revision: record.revision,
            body: .init(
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
    func failPageRequest(_ request: Int, throwing error: any Error) { changeFailures[request] = error }
    func beforeNextPage(_ hook: @escaping @Sendable () async -> Void) { beforePage = hook }
    func beforeSaving(_ key: TrackerSyncStorage.Key, _ hook: @escaping @Sendable () async throws -> Void) {
        beforeSave[key] = hook
    }
    func loseReplySaving(_ key: TrackerSyncStorage.Key) { loseResponse.insert(key) }
    func removeCounter() { currentCounter = nil }

    func failNextAssetUpload(afterCommit: Bool = false) {
        rejectAssetOnce = !afterCommit
        loseAssetResponseOnce = afterCommit
    }

    func setAssetBytes(_ data: Data?, for asset: TrackerSyncAsset) {
        assets[asset] = data
    }

    func beforeConfirming(_ asset: TrackerSyncAsset, _ hook: @escaping @Sendable () async -> Void) {
        beforeAssetConfirm[asset] = hook
    }

    func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async throws {
        assetConfirmations += 1
        attemptedAssets.append(asset)
        concurrentAssetConfirmations += 1
        peakConcurrentAssetConfirmations = max(peakConcurrentAssetConfirmations, concurrentAssetConfirmations)
        defer { concurrentAssetConfirmations -= 1 }
        if let hook = beforeAssetConfirm.removeValue(forKey: asset) { await hook() }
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
