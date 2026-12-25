import Foundation

/// The account and private zone that own a database's cursor and pending writes.
package struct TrackerSyncScope: Codable, Equatable, Sendable {
    package let trackerID: UUID
    package let container: String
    package let environment: String
    package let account: String

    package init(trackerID: UUID, container: String, environment: String, account: String) {
        self.trackerID = trackerID
        self.container = container
        self.environment = environment
        self.account = account
    }
}

/// CloudKit record contents. The operation ID distinguishes a lost acknowledgement from an unrelated edit.
package struct TrackerSyncRecordBody: Codable, Equatable, Sendable {
    package let operationID: UUID
    package let fields: String?
    package let assignedArcNumber: Int?

    /// The observed deletion a conditional live edge write supersedes. Never set on ordinary records.
    package let replacesTombstone: String?

    package init(operationID: UUID, fields: String?, assignedArcNumber: Int? = nil, replacesTombstone: String? = nil) {
        self.operationID = operationID
        self.fields = fields
        self.assignedArcNumber = assignedArcNumber
        self.replacesTombstone = replacesTombstone
    }
}

package struct TrackerSyncRecord: Equatable, Sendable {
    package let key: TrackerSyncStorage.Key
    package let revision: String
    package let body: TrackerSyncRecordBody

    package init(key: TrackerSyncStorage.Key, revision: String, body: TrackerSyncRecordBody) {
        self.key = key
        self.revision = revision
        self.body = body
    }
}

package struct TrackerSyncPage: Sendable {
    package let records: [TrackerSyncRecord]
    package let token: Data
    package let moreComing: Bool
    package let containsCounter: Bool
    package let completedSeedID: UUID?

    package init(
        records: [TrackerSyncRecord], token: Data, moreComing: Bool, containsCounter: Bool = false,
        completedSeedID: UUID? = nil
    ) {
        self.records = records
        self.token = token
        self.moreComing = moreComing
        self.containsCounter = containsCounter
        self.completedSeedID = completedSeedID
    }
}

package struct TrackerSyncCounter: Equatable, Sendable {
    package let highWater: Int
    package let revision: String

    package init(highWater: Int, revision: String) {
        self.highWater = highWater
        self.revision = revision
    }
}

package struct TrackerSyncCounterAdvance: Sendable {
    package let highWater: Int
    package let expectedRevision: String?
}

package enum TrackerSyncTransportError: Error, Equatable {
    case tokenExpired
    case conditionalConflict
    case retryable(retryAfter: TimeInterval? = nil)
}

/// An explicitly scoped private-zone transport. Nil expected revisions are conditional creates.
package protocol TrackerSyncTransport: Sendable {
    var scope: TrackerSyncScope { get }
    func validateAccount() async throws
    func changes(since token: Data?) async throws -> TrackerSyncPage
    func record(for key: TrackerSyncStorage.Key) async throws -> TrackerSyncRecord?
    func counter() async throws -> TrackerSyncCounter?
    func prefixCounter(_ prefix: String) async throws -> TrackerSyncCounter?
    func advancePrefixCounter(_ prefix: String, to highWater: Int, expectedRevision: String?) async throws
        -> TrackerSyncCounter

    /// A counter advance and its numbered ticket must commit as one conditional write.
    func save(
        _ body: TrackerSyncRecordBody,
        for key: TrackerSyncStorage.Key,
        expectedRevision: String?,
        advancing counter: TrackerSyncCounterAdvance?
    ) async throws -> TrackerSyncRecord
}

/// A transport that cannot reserve per-prefix ticket numbers. Tickets then wait for a transport that can.
package struct TrackerSyncBlocksUnsupported: Error {}

extension TrackerSyncTransport {
    /// Per-prefix number counters. The `ARC` prefix continues the original shared counter.
    package func prefixCounter(_ prefix: String) async throws -> TrackerSyncCounter? {
        throw TrackerSyncBlocksUnsupported()
    }

    /// Conditionally moves a prefix's counter forward, creating it when `expectedRevision` is nil.
    package func advancePrefixCounter(_ prefix: String, to highWater: Int, expectedRevision: String?) async throws
        -> TrackerSyncCounter
    {
        throw TrackerSyncBlocksUnsupported()
    }
}

/// The seed reservation and completion marker travel with the numbered-ticket counter in the zone feed.
package struct TrackerSyncRemoteSeed: Equatable, Sendable {
    package let id: UUID
    package let counter: TrackerSyncCounter
    package let isComplete: Bool

    package init(id: UUID, counter: TrackerSyncCounter, isComplete: Bool) {
        self.id = id
        self.counter = counter
        self.isComplete = isComplete
    }
}

/// Results from one seed metadata request. An omitted key is an unknown outcome, not an absent record.
package struct TrackerSyncSeedBatch: Sendable {
    package enum Receipt: Sendable {
        case absent
        case record(TrackerSyncRecord)
    }

    // Small enough to limit aggregate payload/receipt size and the work retried after a lost reply.
    // File bytes are deliberately excluded and confirmed separately.
    package static let maximumRecords = 25
    package let outcomes: [TrackerSyncStorage.Key: Result<Receipt, any Error>]
    package let requestFailure: (any Error)?

    package init(outcomes: [TrackerSyncStorage.Key: Result<Receipt, any Error>], requestFailure: (any Error)? = nil) {
        self.outcomes = outcomes
        self.requestFailure = requestFailure
    }
}

package protocol TrackerSyncEnrollmentTransport: TrackerSyncTransport {
    /// Multi-ID point lookup. Only an explicit not-found result for a requested key is `.absent`.
    func lookupSeedRecords(_ keys: [TrackerSyncStorage.Key]) async throws -> TrackerSyncSeedBatch
    /// Non-atomic conditional creates, never updates. Return known outcomes even if other items failed.
    func createSeedRecords(_ bodies: [TrackerSyncStorage.Key: TrackerSyncRecordBody]) async throws
        -> TrackerSyncSeedBatch
    /// Provision a custom zone for a locally bound seed that has not yet observed a remote reservation.
    func provisionSeedZone() async throws
    func requireGuidedClaim(_ id: UUID) async throws
    func seed() async throws -> TrackerSyncRemoteSeed?
    /// Conditionally creates the reservation and initializes the counter as one durable write.
    func reserveSeed(id: UUID, highWater: Int) async throws -> TrackerSyncRemoteSeed
    /// Conditionally completes this reservation without changing its counter value.
    func completeSeed(_ seed: TrackerSyncRemoteSeed) async throws -> TrackerSyncRemoteSeed
}

extension TrackerSyncEnrollmentTransport {
    package func provisionSeedZone() async throws {}

    package func requireGuidedClaim(_ id: UUID) async throws {
        throw ArcError.invalidArgument("This transport cannot verify a guided Production upload claim.")
    }
}
