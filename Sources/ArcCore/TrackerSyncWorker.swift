import Darwin
import Foundation
import GRDB
import OSLog

/// Exchanges tracker records for one enrolled database.
package struct TrackerSyncWorker: Sendable {
    private typealias Storage = TrackerSyncStorage
    private let store: ArcStore
    private let transport: any TrackerSyncTransport
    private let allowInitialCounterCreation: Bool
    private let lease: TrackerSyncFence.Lease
    private let productionStore: TrackerSyncProductionStore?

    package init(
        store: ArcStore, transport: any TrackerSyncTransport, allowInitialCounterCreation: Bool = false,
        lease: TrackerSyncFence.Lease? = nil
    ) {
        self.store = store
        self.transport = transport
        self.allowInitialCounterCreation = allowInitialCounterCreation
        self.lease = lease ?? .independent()
        productionStore = nil
    }

    package init(
        productionStore: TrackerSyncProductionStore, transport: any TrackerSyncTransport, lease: TrackerSyncFence.Lease
    ) {
        store = productionStore.store
        self.productionStore = productionStore
        self.transport = transport
        self.lease = lease
        allowInitialCounterCreation = false
    }

    package enum Work: Equatable, Sendable {
        case preparingUpload
        case uploadingSeed(acknowledged: Int, total: Int)
        case finishingUpload
        case downloading
        case exchanging
    }

    package enum Status: Sendable {
        case working(Work)
        case active
        case retrying
        case attention(String)
    }

    private static let logger = Logger(subsystem: "com.ficklebits.arc", category: "TrackerSync")

    /// The runner holds the database lock across polls, but never holds a SQLite transaction over the network.
    package func run(
        pollInterval: Duration = .seconds(10),
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onStatus: @Sendable (Status) async -> Void = { _ in }
    ) async throws {
        try await requireAllowedScope(productionSmokeStore: nil)
        let lock = try acquireDatabaseLock()
        defer { close(lock) }
        var backoff: Double = 1
        while true {
            let delay: Duration
            do {
                let reason = try await exchange { await onStatus(.working($0)) }
                await onStatus(reason.map(Status.attention) ?? .active)
                backoff = 1
                delay = pollInterval
            } catch TrackerSyncTransportError.retryable(let retryAfter) {
                await onStatus(.retrying)
                let serverDelay = retryAfter.flatMap { $0.isFinite ? $0 : nil } ?? 0
                delay = .seconds(max(backoff, serverDelay))
                Self.logger.info(
                    "Sync pass will retry in \(max(backoff, serverDelay), privacy: .public) s: iCloud asked to retry")
                backoff = min(backoff * 2, 60)
            } catch let error as ArcError where error.code == .databaseBusy {
                // Another process (the arc CLI, an agent) held the database past the busy timeout.
                await onStatus(.retrying)
                delay = .seconds(backoff)
                Self.logger.info(
                    "Sync pass will retry in \(backoff, privacy: .public) s: \(error.message, privacy: .public)")
                backoff = min(backoff * 2, 60)
            } catch {
                if !(error is CancellationError) {
                    Self.logger.error("Sync worker stopped: \(TrackerSyncLog.describe(error), privacy: .public)")
                }
                throw error
            }
            try await sleep(delay)
        }
    }

    package func syncOnce() async throws {
        try await syncOnce(productionSmokeStore: nil)
    }

    package func syncProductionSmokeOnce(for scratch: TrackerSyncProductionSmokeStores.ScratchStore) async throws {
        try await syncOnce(productionSmokeStore: scratch)
    }

    private func syncOnce(productionSmokeStore: TrackerSyncProductionSmokeStores.ScratchStore?) async throws {
        try await requireAllowedScope(productionSmokeStore: productionSmokeStore)
        let lock = try acquireDatabaseLock()
        defer { close(lock) }
        if let reason = try await exchange(productionSmokeStore: productionSmokeStore) {
            throw ArcError.conflict("Tracker sync needs attention: \(reason)")
        }
    }

    private func requireAllowedScope(productionSmokeStore: TrackerSyncProductionSmokeStores.ScratchStore?) async throws
    {
        let scope = transport.scope
        let allowed =
            productionSmokeStore.map { productionStore == nil && $0.permits(scope, for: store) }
            ?? productionStore.map { $0.permits(scope, for: store) }
            ?? (scope.environment != TrackerSyncProductionStore.environment)
        guard allowed else {
            throw ArcError.invalidArgument("Production tracker sync requires explicit Production authorization.")
        }
        if let productionStore {
            try await store.read { try productionStore.requireBound($0, scope: scope) }
        }
    }

    private func acquireDatabaseLock() throws -> Int32 {
        let path =
            URL(fileURLWithPath: store.path).resolvingSymlinksInPath().standardizedFileURL.path + ".tracker-sync.lock"
        // Use a sidecar rather than opening the SQLite file, which has its own process-scoped locks.
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw ArcError(.internal, "Could not open tracker sync worker lock (errno \(errno)).")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { throw ArcError.conflict("A sync worker is already running for this database.") }
            throw ArcError(.internal, "Could not acquire tracker sync worker lock (errno \(code)).")
        }
        return descriptor
    }

    private func exchange(
        productionSmokeStore: TrackerSyncProductionSmokeStores.ScratchStore? = nil,
        onWork: @Sendable (Work) async -> Void = { _ in }
    ) async throws -> String? {
        try await checkAccount()
        let scope = transport.scope
        let (cursor, enrollment) = try await lease.write(to: store) { db in
            try productionStore?.requireBound(db, scope: scope)
            return (try TrackerSyncExchangeStorage.open(db, scope: scope), try TrackerSyncEnrollmentStorage.state(db))
        }
        try lease.check()
        if let enrollment, enrollment.phase == .seeding || enrollment.phase == .joining {
            guard let enrollmentTransport = transport as? any TrackerSyncEnrollmentTransport else {
                throw ArcError.invalidArgument("This transport cannot resume tracker enrollment.")
            }
            if enrollment.phase == .seeding {
                try await TrackerSyncEnrollment(
                    store: store, transport: enrollmentTransport, lease: lease,
                    productionSmokeStore: productionSmokeStore,
                    productionStore: productionStore
                ).resumeSeed(enrollment, onWork: onWork)
                return nil
            }
            await onWork(.downloading)
            try await checkAccount()
            guard let seed = try await enrollmentTransport.seed(), seed.id == enrollment.seedID, seed.isComplete else {
                throw ArcError.conflict("The confirmed tracker seed marker is no longer available.")
            }
            try await checkAccount()
            return try await finishJoin(since: cursor)
        }
        await onWork(.exchanging)
        try lease.check()
        try await lease.traceOperation("record-feed") {
            try await receivePages(since: cursor)
            try await applyInbox()
        }
        try await serveNumberRequests()
        let keys = try await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT entity_kind, entity_id FROM tracker_sync_outbox ORDER BY generation
                    """
            ).map { TrackerSyncStorage.Key(kind: $0["entity_kind"], id: $0["entity_id"]) }
        }
        for key in keys {
            try lease.check()
            try await lease.traceOperation("record-upload") { try await upload(key) }
        }
        let assetProblem = try await uploadStagedFiles()
        let recordProblem = try await store.read { try TrackerSyncMaterialization.blockedReason($0) }
        return recordProblem ?? assetProblem
    }

    private func finishJoin(since cursor: Data?) async throws -> String? {
        try await receivePages(since: cursor)
        guard try await store.read({ try TrackerSyncEnrollmentStorage.state($0)?.joinMarkerSeen == true }) else {
            return "The completed seed marker has not reached the change feed yet."
        }
        try await applyInbox()
        try await checkAccount()
        return try await write { db in
            if let reason = try TrackerSyncEnrollmentStorage.unresolvedReason(db) { return reason }
            try TrackerSyncEnrollmentStorage.finish(db, phase: .joined)
            return nil
        }
    }

    private func uploadStagedFiles() async throws -> String? {
        let attachments = TrackerSyncAttachments(store: store)
        let staged = try await attachments.stagedFiles()
        guard !staged.isEmpty else { return nil }
        guard let assetTransport = transport as? any TrackerSyncAssetTransport else {
            return "Attachment upload is not available for this transport."
        }
        var missingTitle: String?
        for file in staged {
            try lease.check()
            let confirmation = try await lease.traceOperation("attachment-upload") {
                try await attachments.confirm(file, using: assetTransport, lease: lease)
            }
            switch confirmation {
            case .confirmed:
                try await lease.traceOperation("record-upload") {
                    try await upload(.init(kind: .attachment, id: file.id))
                }
            case .missingSource:
                missingTitle = missingTitle ?? file.title
            case .superseded:
                continue
            }
        }
        return missingTitle.map { "Attachment \($0) has no readable local bytes; upload remains pending." }
    }

    private func applyInbox() async throws {
        let (keys, edgeReadds) = try await store.read { db in
            let ahead = try TrackerSyncExchangeStorage.lookupAheadKeys(db)
            let cascade = try TrackerSyncMaterialization.cascadeLookupKeys(db)
            let readds = try TrackerSyncExchangeStorage.edgeReaddLookupKeys(db)
            return (Set(ahead + cascade + readds), Set(readds))
        }
        var verifiedReadds: [Storage.Key: String] = [:]
        for key in keys {
            let current = try await transport.record(for: key)
            try await checkAccount()
            if let current {
                guard current.key == key else { throw ArcError(.internal, "Mismatched tracker sync record identity.") }
                let verifyReadd =
                    edgeReadds.contains(key) && current.body.replacesTombstone != nil && current.body.fields != nil
                try await write { db in
                    try TrackerSyncExchangeStorage.refreshLookup(db, current)
                    if verifyReadd {
                        try TrackerSyncExchangeStorage.discardSupersededEdgeTombstones(db, current: current)
                    }
                }
                if verifyReadd { verifiedReadds[key] = current.revision }
            } else if try await store.read({ try Storage.baseline($0, for: key) != nil }) {
                throw ArcError.conflict("Tracker sync record \(key.id) is missing without a tombstone.")
            }
        }
        let confirmations = verifiedReadds
        try await checkAccount()
        try await write(committing: "inbox-apply") {
            try TrackerSyncMaterialization.apply($0, confirmedEdgeReadds: confirmations)
        }
    }

    private func receivePages(since cursor: Data?) async throws {
        var token = cursor
        var restarted = false
        while true {
            let page: TrackerSyncPage
            do {
                page = try await transport.changes(since: token)
            } catch TrackerSyncTransportError.tokenExpired where token != nil && !restarted {
                try await checkAccount()
                try await write { db in
                    try TrackerSyncExchangeStorage.saveToken(db, nil)
                    try TrackerSyncEnrollmentStorage.resetJoinMarker(db)
                }
                restarted = true
                token = nil
                continue
            }
            try await checkAccount()
            try await write(committing: "cursor-and-inbox") { try TrackerSyncExchangeStorage.savePage($0, page) }
            guard page.moreComing else { return }
            token = page.token
        }
    }

    private struct UploadSnapshot: Sendable {
        let generation: Int64
        let fields: String?
        let assignedNumber: Int?
        let needsNumber: Bool
        let replacesTombstone: String?
    }

    private func upload(_ key: TrackerSyncStorage.Key) async throws {
        guard
            try await store.read({ db in
                try !TrackerSyncExchangeStorage.hasInbox(db, for: key) && Storage.pendingChange(db, for: key) != nil
            })
        else { return }

        // A race may change the ticket, the counter, or both; reread the UUID before every retry.
        for _ in 0..<4 {
            let current = try await transport.record(for: key)
            try await checkAccount()
            if let current {
                guard current.key == key else { throw ArcError(.internal, "Mismatched tracker sync record identity.") }
                let reconciled = try await write { db in
                    guard try Storage.baseline(db, for: key)?.revision != current.revision else { return false }
                    try TrackerSyncExchangeStorage.saveLookup(db, current)
                    return true
                }
                if reconciled {
                    try await applyInbox()
                    return
                }
            }
            let snapshot = try await store.read { db in
                try Self.snapshotForUpload(db, key: key, current: current)
            }
            guard let snapshot else { return }

            var fields = snapshot.fields
            var assignedNumber = snapshot.assignedNumber
            var advance: TrackerSyncCounterAdvance?
            if snapshot.needsNumber {
                guard let counterAdvance = try await nextNumber() else { return }
                advance = counterAdvance
                assignedNumber = counterAdvance.highWater
                if let originalFields = fields {
                    fields = try await store.read {
                        try TrackerSyncExchangeStorage.numberingFields(
                            $0, originalFields, with: counterAdvance.highWater)
                    }
                }
            }
            try await checkAccount()
            let operationID = try await write { db in
                try TrackerSyncExchangeStorage.prepareUpload(
                    db, key: key, generation: snapshot.generation, expectedRevision: current?.revision,
                    assigningNumber: snapshot.needsNumber
                )
            }
            guard let operationID else { continue }
            let body = TrackerSyncRecordBody(
                operationID: operationID, fields: fields, assignedArcNumber: assignedNumber,
                replacesTombstone: snapshot.replacesTombstone)
            try lease.check()
            let saved: TrackerSyncRecord
            do {
                saved = try await transport.save(
                    body, for: key, expectedRevision: current?.revision, advancing: advance)
            } catch TrackerSyncTransportError.conditionalConflict {
                continue
            }
            try await checkAccount()
            guard saved.key == key, saved.body == body else {
                throw ArcError(.internal, "Unexpected acknowledgement for tracker sync record \(key.id).")
            }
            do {
                guard
                    try await write(
                        committing: "record-ack-transaction", { try TrackerSyncExchangeStorage.acknowledge($0, saved) })
                else {
                    guard key.kind.isEdge, saved.body.fields == nil else {
                        throw ArcError(.internal, "Unexpected acknowledgement for tracker sync record \(key.id).")
                    }
                    try await write { try TrackerSyncExchangeStorage.saveLookup($0, saved) }
                    try await applyInbox()
                    return
                }
            } catch let error as ArcError where error.code == .conflict {
                // A local issued-key collision discovered during promotion must not hide the accepted receipt.
                try await write { try TrackerSyncExchangeStorage.saveLookup($0, saved) }
                try await applyInbox()
            }
            return
        }
        throw TrackerSyncTransportError.retryable()
    }

    private static func snapshotForUpload(
        _ db: Database, key: TrackerSyncStorage.Key, current: TrackerSyncRecord?
    ) throws -> UploadSnapshot? {
        let baseline = try TrackerSyncStorage.baseline(db, for: key)
        guard current?.revision == baseline?.revision,
            try !TrackerSyncMaterialization.isCascadeDeleted(db, key),
            try !TrackerSyncExchangeStorage.hasInbox(db, for: key),
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT generation, fields, replaces_tombstone, json_type(fields, '$.reference') AS reference_type
                    FROM tracker_sync_outbox WHERE entity_kind = ? AND entity_id = ?
                    """, arguments: [key.kind, key.id])
        else { return nil }
        var fields: String? = row["fields"]
        var replacesTombstone: String?
        if fields != nil, let current {
            if current.body.fields == nil {
                guard key.kind.isEdge, row["replaces_tombstone"] as String? == current.revision else { return nil }
                replacesTombstone = current.revision
            } else {
                replacesTombstone = current.body.replacesTombstone
            }
        }
        let unnumbered = key.kind == .ticket && row["reference_type"] as String? == "null"
        let localNumber: Int? =
            key.kind == .ticket
            ? try Int.fetchOne(
                db,
                sql: """
                    SELECT json_extract(?1, '$.reference.number')
                    WHERE json_extract(?1, '$.reference.prefix') = 'ARC' AND json_type(?1, '$.reference.number') = 'integer'
                      AND json_extract(?1, '$.reference.number') > 0
                    """, arguments: [fields]) : nil
        let remoteNumber = current?.body.assignedArcNumber
        if unnumbered, current == nil, let fields {
            // Other projects wait for a reserved block of their own prefix instead of drawing a global ARC number.
            let prefixes = try ArcStore.ticketPrefixes(db)
            let projectID = try String.fetchOne(db, sql: "SELECT json_extract(?, '$.projectId')", arguments: [fields])
            if let projectID, let prefix = prefixes[projectID], prefix != Reference.identifierPrefix { return nil }
        }
        if unnumbered, current != nil, let ticketFields = fields {
            guard let remoteNumber else { return nil }
            fields = try TrackerSyncExchangeStorage.numberingFields(db, ticketFields, with: remoteNumber)
        } else if let remoteNumber, let fields, remoteNumber != localNumber {
            // An issued ARC number changes only when the ticket moved to another project (and took that key).
            let projectID = try String.fetchOne(db, sql: "SELECT json_extract(?, '$.projectId')", arguments: [fields])
            let issuedProjectID = try current?.body.fields.flatMap {
                try String.fetchOne(db, sql: "SELECT json_extract(?, '$.projectId')", arguments: [$0])
            }
            guard projectID != issuedProjectID else { return nil }
        }
        let movedAway = fields != nil && remoteNumber != nil && localNumber != remoteNumber
        return UploadSnapshot(
            generation: row["generation"], fields: fields, assignedNumber: movedAway ? localNumber : remoteNumber ?? localNumber,
            needsNumber: unnumbered && current == nil, replacesTombstone: replacesTombstone)
    }

    /// Reserves blocks of ticket numbers that clients asked for, then numbers tickets that fell back to TEMP keys.
    private func serveNumberRequests() async throws {
        try await write { db in
            // Projects synced before prefixes travelled with them get their prefix published once.
            try db.execute(
                sql: """
                    UPDATE project SET updated_at = updated_at
                    WHERE EXISTS (SELECT 1 FROM project_ticket_prefix WHERE project_id = project.id)
                      AND EXISTS (SELECT 1 FROM tracker_sync_baseline b WHERE b.entity_kind = 'project'
                          AND b.entity_id = project.id AND b.fields IS NOT NULL AND json_extract(b.fields, '$.prefix') IS NULL)
                      AND NOT EXISTS (SELECT 1 FROM tracker_sync_outbox o WHERE o.entity_kind = 'project' AND o.entity_id = project.id)
                    """)
            try ArcStore.promoteTempTickets(db)
        }
        let prefixes = try await store.read { db in
            try String.fetchAll(db, sql: "SELECT prefix FROM ticket_number_request ORDER BY prefix")
        }
        for prefix in prefixes {
            try lease.check()
            do { try await reserveBlock(prefix: prefix) } catch is TrackerSyncBlocksUnsupported { return }
        }
    }

    private func reserveBlock(prefix: String) async throws {
        for _ in 0..<4 {
            let counter =
                try await prefix == Reference.identifierPrefix
                ? transport.counter() : transport.prefixCounter(prefix)
            try await checkAccount()
            // The original shared counter exists from enrollment (or the first TEMP upload creates it).
            if counter == nil && prefix == Reference.identifierPrefix { return }
            let plan = try await store.read { db -> (Int, Bool) in
                let stocked = try ArcStore.remainingNumbers(db, prefix: prefix) >= ArcStore.blockLowWater
                return (try ArcStore.highestKnownNumber(db, prefix: prefix), stocked)
            }
            if plan.1 {
                try await write { try $0.execute(sql: "DELETE FROM ticket_number_request WHERE prefix = ?", arguments: [prefix]) }
                return
            }
            let base = max(counter?.highWater ?? 0, plan.0)
            guard base >= 0, base <= Int.max - ArcStore.blockSize else {
                throw ArcError.conflict("No \(prefix) ticket numbers remain.")
            }
            let last = base + ArcStore.blockSize
            do {
                _ = try await transport.advancePrefixCounter(prefix, to: last, expectedRevision: counter?.revision)
            } catch TrackerSyncTransportError.conditionalConflict {
                continue
            }
            try await checkAccount()
            try await write { db in
                try db.execute(
                    sql: "INSERT OR REPLACE INTO ticket_number_block (prefix, next, last) VALUES (?, ?, ?)",
                    arguments: [prefix, base + 1, last])
                try db.execute(sql: "DELETE FROM ticket_number_request WHERE prefix = ?", arguments: [prefix])
                try ArcStore.promoteTempTickets(db)
            }
            return
        }
        throw TrackerSyncTransportError.retryable()
    }

    private func nextNumber() async throws -> TrackerSyncCounterAdvance? {
        let counter = try await transport.counter()
        try await checkAccount()
        let highWater: Int
        if let counter {
            try await write { try TrackerSyncExchangeStorage.markCounterSeen($0) }
            highWater = counter.highWater
        } else {
            guard allowInitialCounterCreation,
                try await store.read({ try !TrackerSyncExchangeStorage.counterWasSeen($0) })
            else { return nil }
            highWater = try await store.read { try ArcDatabase.arcTicketNumberHighWater($0) }
        }
        guard highWater >= 0, highWater < Int.max else {
            throw ArcError.conflict("No permanent ARC ticket numbers remain.")
        }
        return TrackerSyncCounterAdvance(highWater: highWater + 1, expectedRevision: counter?.revision)
    }

    private func checkAccount() async throws {
        try await lease.checkAccount(using: transport)
    }

    private func write<T: Sendable>(
        committing name: StaticString? = nil, _ body: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        let scope = transport.scope
        return try await lease.write(to: store, committing: name) { db in
            guard try TrackerSyncExchangeStorage.boundScope(db) == scope else {
                throw ArcError.invalidArgument("The database no longer matches the tracker sync scope.")
            }
            return try body(db)
        }
    }
}

/// Describes a sync error for the unified log without ticket content: ArcError
/// messages are Arc's own text, and other errors are named by type and code.
package enum TrackerSyncLog {
    package static func describe(_ error: any Error) -> String {
        if let error = error as? ArcError { return "\(error.code.rawValue): \(error.message)" }
        let nsError = error as NSError
        return "\(type(of: error)) \(nsError.domain) \(nsError.code)"
    }
}
