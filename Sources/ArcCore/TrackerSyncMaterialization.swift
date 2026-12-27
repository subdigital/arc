import Foundation
import GRDB

/// Applies complete fetched batches and retries durable dependencies without capturing remote writes.
enum TrackerSyncMaterialization {
    typealias Storage = TrackerSyncStorage
    typealias Fields = TrackerSyncFields

    private struct Incoming {
        let sequence: Int64
        let record: TrackerSyncRecord

        var key: Storage.Key { record.key }
        var fields: String? { record.body.fields }

        init(_ row: Row) {
            sequence = row["sequence"]
            record = TrackerSyncRecord(
                key: .init(kind: row["entity_kind"], id: row["entity_id"]), revision: row["revision"],
                body: .init(
                    operationID: row["operation_id"], fields: row["fields"],
                    assignedArcNumber: row["assigned_arc_number"], replacesTombstone: row["replaces_tombstone"]))
        }
    }

    enum Problem: Error {
        case deferred(String)
        case blocked(String)
    }

    static func install(_ db: Database) throws {
        try db.execute(
            sql: """
                ALTER TABLE tracker_sync_inbox ADD COLUMN apply_issue TEXT;
                ALTER TABLE tracker_sync_inbox ADD COLUMN apply_blocked INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE tracker_sync_applied_revision (
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    PRIMARY KEY (entity_kind, entity_id, revision)
                ) WITHOUT ROWID;
                CREATE TABLE tracker_sync_lookup_ahead (
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    PRIMARY KEY (entity_kind, entity_id)
                ) WITHOUT ROWID;
                CREATE TABLE tracker_sync_project_cascade (
                    ticket_id TEXT PRIMARY KEY NOT NULL,
                    project_id TEXT NOT NULL
                ) WITHOUT ROWID;
                CREATE INDEX tracker_sync_ticket_baseline_project ON tracker_sync_baseline (json_extract(fields, '$.projectId'))
                    WHERE entity_kind = 'ticket' AND fields IS NOT NULL;
                CREATE TABLE tracker_sync_conflict (
                    id INTEGER PRIMARY KEY,
                    entity_kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    entity_reference TEXT NOT NULL,
                    remote_revision TEXT NOT NULL,
                    field_group TEXT,
                    reason TEXT NOT NULL,
                    local_fields TEXT NOT NULL CHECK (json_type(local_fields) = 'object')
                );
                """)
    }

    static func apply(_ db: Database, confirmedEdgeReadds: [Storage.Key: String] = [:]) throws {
        // A receipt may be followed by another device's version in the same fetch. Recover our actual
        // accepted baseline first, so newer local work is compared to what was sent, not to no baseline.
        let receipts = try Row.fetchAll(
            db,
            sql: """
                SELECT inbox.* FROM tracker_sync_inbox inbox JOIN tracker_sync_upload upload USING (operation_id, entity_kind, entity_id)
                WHERE upload.accepted_revision IS NULL ORDER BY inbox.sequence
                """
        ).map(Incoming.init)
        for receipt in receipts {
            do {
                try db.inSavepoint {
                    _ = try TrackerSyncExchangeStorage.acknowledge(db, receipt.record)
                    return .commit
                }
            } catch let error as ArcError where error.code == .conflict {
                // The normal materializer can record the collision or process a newer tombstone.
                try note(db, receipt, .blocked(error.message))
            }
        }

        // Cascades and dependencies can unblock another row. A causal edge re-add can also
        // become the selected revision only after its tombstone is applied.
        while true {
            let remaining = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM tracker_sync_inbox AS inbox WHERE sequence = (
                        SELECT sequence FROM tracker_sync_inbox WHERE entity_kind = inbox.entity_kind AND entity_id = inbox.entity_id
                        ORDER BY fields IS NOT NULL, sequence DESC LIMIT 1
                    ) ORDER BY CASE
                        WHEN entity_kind = 'ticket' AND fields IS NULL THEN 0
                        WHEN entity_kind = 'project' AND fields IS NOT NULL THEN 1
                        WHEN entity_kind = 'milestone' AND fields IS NOT NULL THEN 2
                        WHEN entity_kind = 'ticket' THEN 3
                        WHEN fields IS NOT NULL THEN 4 ELSE 5 END, sequence
                    """
            ).map(Incoming.init)
            var madeProgress = false
            for incoming in remaining {
                // A coordinated move may have already consumed ticket revisions in this pass.
                guard
                    try Int64.fetchOne(
                        db, sql: "SELECT sequence FROM tracker_sync_inbox WHERE sequence = ?",
                        arguments: [incoming.sequence]) != nil
                else { continue }
                do {
                    try db.inSavepoint {
                        let confirmed = confirmedEdgeReadds[incoming.key]
                        try Storage.withoutCapture(db) { db in
                            try apply(db, incoming, isConfirmedEdgeReadd: confirmed == incoming.record.revision)
                        }
                        try finish(db, incoming, confirmedEdgeReadd: confirmed)
                        return .commit
                    }
                    madeProgress = true
                } catch let problem as Problem {
                    try note(db, incoming, problem)
                } catch let error as Fields.Invalid {
                    try note(db, incoming, .blocked(error.reason))
                } catch is DecodingError {
                    try note(db, incoming, .blocked("Invalid synced fields."))
                }
            }
            guard madeProgress else { break }
        }
    }

    static func cascadeLookupKeys(_ db: Database) throws -> [Storage.Key] {
        try projectCascadeTicketKeys(db) + movableCascadeKeys(db)
    }

    /// Project cascades must use accepted ticket membership, including versions not yet in the feed.
    private static func projectCascadeTicketKeys(_ db: Database) throws -> [TrackerSyncStorage.Key] {
        let ids = try String.fetchAll(
            db,
            sql: """
                WITH deletes AS (SELECT entity_id FROM tracker_sync_inbox WHERE entity_kind = 'project' AND fields IS NULL),
                candidates AS (
                    SELECT id FROM ticket WHERE project_id IN deletes
                    UNION SELECT entity_id FROM tracker_sync_baseline WHERE entity_kind = 'ticket' AND fields IS NOT NULL
                        AND json_extract(fields, '$.projectId') IN deletes
                )
                SELECT id FROM candidates WHERE NOT EXISTS (
                    SELECT 1 FROM tracker_sync_inbox WHERE entity_kind = 'ticket' AND entity_id = id AND fields IS NULL
                )
                """)
        return ids.map { .init(kind: .ticket, id: $0) }
    }

    static func blockedReason(_ db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: """
                SELECT entity_kind || ' ' || entity_id || ': ' || apply_issue FROM tracker_sync_inbox AS inbox
                WHERE apply_blocked = 1 AND sequence = (
                    SELECT sequence FROM tracker_sync_inbox WHERE entity_kind = inbox.entity_kind AND entity_id = inbox.entity_id
                    ORDER BY fields IS NOT NULL, sequence DESC LIMIT 1
                ) ORDER BY sequence LIMIT 1
                """)
    }

    private static func note(_ db: Database, _ incoming: Incoming, _ problem: Problem) throws {
        let reason: String
        let blocked: Bool
        switch problem {
        case .deferred(let message): (reason, blocked) = (message, false)
        case .blocked(let message): (reason, blocked) = (message, true)
        }
        try db.execute(
            sql: "UPDATE tracker_sync_inbox SET apply_issue = ?, apply_blocked = ? WHERE sequence = ?",
            arguments: [reason, blocked, incoming.sequence])
    }

    private static func finish(_ db: Database, _ incoming: Incoming, confirmedEdgeReadd: String?) throws {
        let body = incoming.record.body
        let key = incoming.key
        let superseded = """
            entity_kind = :kind AND entity_id = :id
                AND (:keep IS NULL OR (replaces_tombstone IS NOT :keep AND revision IS NOT :confirmed))
            """
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO tracker_sync_applied_revision
                    SELECT entity_kind, entity_id, revision FROM tracker_sync_inbox WHERE \(superseded);
                DELETE FROM tracker_sync_inbox WHERE \(superseded);
                DELETE FROM tracker_sync_upload WHERE operation_id = :delete_receipt AND accepted_revision IS NULL;
                """,
            arguments: [
                "kind": key.kind, "id": key.id,
                "delete_receipt": key.kind.isEdge && body.fields == nil ? body.operationID.uuidString : nil,
                "keep": key.kind.isEdge && body.fields == nil ? incoming.record.revision : nil,
                "confirmed": confirmedEdgeReadd,
            ])
    }

    private static func apply(_ db: Database, _ incoming: Incoming, isConfirmedEdgeReadd: Bool) throws {
        let key = incoming.key
        let body = incoming.record.body
        guard key.kind.accepts(id: key.id),
            body.assignedArcNumber.map({ key.kind == .ticket && $0 > 0 }) ?? true,
            body.replacesTombstone.map({ key.kind.isEdge && body.fields != nil && !$0.isEmpty }) ?? true
        else {
            throw Problem.blocked("Invalid tracker record identity or assignment.")
        }
        let baseline = try Storage.baseline(db, for: key)
        let pending = try Storage.pendingChange(db, for: key)
        guard let raw = incoming.fields else {
            try applyTombstone(db, incoming, baseline: baseline, pending: pending)
            try saveBaseline(db, incoming)
            return
        }
        // A stale live revision cannot erase a tombstone, even under a replay or a project cascade.
        if try isCascadeDeleted(db, key) { return }
        if let baseline, baseline.fields == nil,
            !(key.kind.isEdge && (body.replacesTombstone == baseline.revision || isConfirmedEdgeReadd))
        {
            return
        }

        let remote = try Fields(raw, kind: key.kind)
        let previous = try baseline?.fields.map { try Fields($0, kind: key.kind) }
        let local = try pending?.fields.map { try Fields($0, kind: key.kind) }
        var effectiveRemote = remote
        var effectivePrevious = previous
        if key.kind == .ticket {
            let ticket = try remote.ticket(id: key.id, assignedNumber: incoming.record.body.assignedArcNumber)
            if try isDeleted(db, .init(kind: .project, id: ticket.projectId)) {
                try cascadeDeleteTicket(db, id: key.id, projectID: ticket.projectId, revision: incoming.record.revision)
                return
            }
            effectiveRemote = try normalizingDeletedHierarchy(db, remote)
            effectivePrevious = try previous.map { try normalizingDeletedHierarchy(db, $0) }
            try validateTicketIdentity(db, remote: ticket, previous: previous)
        } else if key.kind == .project {
            let project = try remote.project(id: key.id)
            try validateExternalIdentity(
                project.externalId, previous: previous?.text("externalId"),
                local: Project.fetchOne(db, key: key.id)?.externalId)
        } else {
            try validateDependentVersion(db, key: key, remote: remote, previous: previous)
            if try cascadeIfDependencyDeleted(db, key: key, fields: remote, revision: incoming.record.revision) {
                return
            }
        }
        // A local deletion has precedence over a live remote version. Advance its conditional base,
        // but keep the deletion queued and never recreate the local row.
        if let pending, pending.fields == nil {
            try saveBaseline(db, incoming)
            return
        }

        let reference = try entityReference(db, for: key)
        let merged =
            try local.map { local in
                try Fields.merge(key.kind, local: local, remote: effectiveRemote, baseline: effectivePrevious) {
                    group, values in
                    try conflict(
                        db, key: key, reference: reference, revision: incoming.record.revision,
                        group: group.name, reason: "concurrent_edit", fields: Fields.json(values))
                }
            } ?? effectiveRemote
        switch key.kind {
        case .project:
            try saveProject(db, merged.project(id: key.id))
            try saveProjectPrefix(db, projectID: key.id, prefix: merged.text("prefix"))
        case .ticket:
            let ticket = try merged.ticket(id: key.id, assignedNumber: incoming.record.body.assignedArcNumber)
            try saveTicket(db, ticket)
            for alias in merged.aliasKeys where !(alias.prefix == ticket.prefix && alias.number == ticket.number) {
                // A key that is in use by another ticket is not taken over.
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO ticket_key_alias (prefix, number, ticket_id)
                        SELECT ?1, ?2, ?3 WHERE NOT EXISTS (SELECT 1 FROM ticket WHERE prefix = ?1 AND number = ?2)
                        """, arguments: [alias.prefix, alias.number, ticket.id])
            }
        case .milestone: try saveMilestoneAndAssignedTickets(db, key: key, fields: merged)
        default: try saveDependent(db, key: key, fields: merged)
        }
        try saveBaseline(db, incoming)
        try reconcile(db, pending, local: merged, accepted: effectiveRemote)
    }

    private static func saveMilestoneAndAssignedTickets(_ db: Database, key: Storage.Key, fields: Fields) throws {
        let projectID = try fields.requiredText("projectId")
        guard try fields.text("externalId")?.hasPrefix("linear:") == true,
            let prior = try Milestone.fetchOne(db, key: key.id), prior.projectId != projectID
        else {
            try saveDependent(db, key: key, fields: fields)
            return
        }
        let ticketIDs = try String.fetchAll(
            db, sql: "SELECT id FROM ticket WHERE milestone_id = ? AND project_id <> ?",
            arguments: [key.id, projectID])
        let moves = try ticketIDs.map { id in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT * FROM tracker_sync_inbox WHERE entity_kind = 'ticket' AND entity_id = ?
                        ORDER BY fields IS NOT NULL, sequence DESC LIMIT 1
                        """, arguments: [id])
            else {
                throw Problem.deferred("Waiting for ticket \(id) to move with imported milestone \(key.id).")
            }
            return Incoming(row)
        }
        // The caller's savepoint rolls back the milestone, tickets, baselines, and conflict entries together.
        try saveDependent(db, key: key, fields: fields, coordinatingMilestoneMove: true)
        for move in moves {
            try apply(db, move, isConfirmedEdgeReadd: false)
            try finish(db, move, confirmedEdgeReadd: nil)
        }
        if try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM ticket WHERE milestone_id = ? AND project_id <> ?)
                """, arguments: [key.id, projectID]) == true
        {
            throw Problem.deferred("Waiting for all assigned tickets to move with imported milestone \(key.id).")
        }
    }

    private static func saveBaseline(_ db: Database, _ incoming: Incoming) throws {
        try TrackerSyncExchangeStorage.rememberSupersededDeletion(db, record: incoming.record)
        try Storage.saveBaseline(
            db, .init(revision: incoming.record.revision, fields: incoming.fields), for: incoming.key)
    }

    static func validateExternalIdentity(_ remote: String?, previous: String?, local: String?) throws {
        // A project may be adopted by an import (nil -> external ID), but an issued ID is immutable.
        if let previous, previous != remote { throw Problem.blocked("Remote record changed its external identity.") }
        if let local, let remote, local != remote {
            throw Problem.blocked("Remote record conflicts with a different local external identity.")
        }
    }

    private static func validateTicketIdentity(_ db: Database, remote: Ticket, previous: Fields?) throws {
        let local = try Ticket.fetchOne(db, key: remote.id)
        let issued = try previous?.ticket(id: remote.id, assignedNumber: nil)
        try validateExternalIdentity(remote.externalId, previous: issued?.externalId, local: local?.externalId)
        // A key changes only when the ticket moves to another project (or a TEMP key is promoted).
        let remoteMoved = issued.map { $0.projectId != remote.projectId } ?? false
        if let issued, issued.identifier != remote.identifier, !remoteMoved {
            throw Problem.blocked("Remote record changed its issued ticket reference.")
        }
        if let local, local.identifier != remote.identifier {
            let localRenumbered = issued.map { $0.identifier != local.identifier } ?? false
            let promotion =
                try local.prefix == TicketTempAlias.prefix && local.externalId == nil && remote.externalId == nil
                && TicketTempAlias.ticketID(db, number: local.number) == local.id
            guard promotion || remoteMoved || localRenumbered else {
                throw Problem.blocked("Remote record conflicts with a different local issued ticket reference.")
            }
        }
    }

    private static func saveProjectPrefix(_ db: Database, projectID: String, prefix: String?) throws {
        guard let prefix else { return }
        let normalized: String
        do { normalized = try ProjectPrefix.normalize(prefix) } catch let error as ArcError {
            throw Problem.blocked(error.message)
        }
        let stored = try String.fetchOne(
            db, sql: "SELECT prefix FROM project_ticket_prefix WHERE project_id = ?", arguments: [projectID])
        if stored != normalized { try ArcStore.storePrefix(db, projectId: projectID, prefix: normalized) }
    }

    private static func saveProject(_ db: Database, _ project: Project) throws {
        if try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM project WHERE name_key = ? AND id <> ?)",
            arguments: [project.nameKey, project.id]) == true
        {
            throw Problem.blocked("Project name '\(project.name)' is already in use.")
        }
        try checkExternalCollision(db, kind: .project, id: project.id, externalId: project.externalId)
        try project.save(db)
    }

    private static func saveTicket(_ db: Database, _ ticket: Ticket) throws {
        guard try Project.fetchOne(db, key: ticket.projectId) != nil else {
            throw Problem.deferred("Waiting for project \(ticket.projectId).")
        }
        if let parentId = ticket.parentId {
            guard parentId != ticket.id else { throw Problem.blocked("A ticket cannot be its own parent.") }
            guard try Ticket.fetchOne(db, key: parentId) != nil else {
                try checkDeferredParentChain(db, ticketID: ticket.id, parentID: parentId)
                throw Problem.deferred("Waiting for parent \(parentId).")
            }
            do { try ArcStore.validateHierarchy(db, ticket) } catch let error as ArcError {
                throw Problem.blocked(error.message)
            }
        }
        if let milestoneId = ticket.milestoneId {
            guard let milestone = try Milestone.fetchOne(db, key: milestoneId) else {
                throw Problem.deferred("Waiting for milestone \(milestoneId).")
            }
            if milestone.projectId != ticket.projectId {
                if try
                    (milestone.externalId?.hasPrefix("linear:") == true
                    && ticket.externalId?.hasPrefix("linear:") == true)
                    || (Bool.fetchOne(
                        db,
                        sql: """
                            SELECT EXISTS (SELECT 1 FROM tracker_sync_inbox WHERE entity_kind = 'milestone' AND entity_id = ?
                                AND json_extract(fields, '$.projectId') = ?)
                            """, arguments: [milestoneId, ticket.projectId]) == true)
                {
                    throw Problem.deferred("Waiting for milestone \(milestoneId) to belong to the ticket's project.")
                }
                throw Problem.blocked("Milestone '\(milestone.name)' belongs to a different project.")
            }
        }
        if try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM ticket WHERE prefix = ? AND number = ? AND id <> ?
                    AND (prefix <> 'TEMP' OR external_id IS NOT NULL))
                """, arguments: [ticket.prefix, ticket.number, ticket.id]) == true
        {
            throw Problem.blocked("Ticket reference \(ticket.identifier) is already in use.")
        }
        try checkExternalCollision(db, kind: .ticket, id: ticket.id, externalId: ticket.externalId)
        // A key replaced by a move on another device keeps resolving.
        if let existing = try Ticket.fetchOne(db, key: ticket.id), existing.identifier != ticket.identifier,
            !(existing.prefix == TicketTempAlias.prefix && existing.externalId == nil)
        {
            try db.execute(
                sql: "INSERT OR REPLACE INTO ticket_key_alias (prefix, number, ticket_id) VALUES (?, ?, ?)",
                arguments: [existing.prefix, existing.number, existing.id])
        }
        try ticket.save(db)
    }

    private static func checkDeferredParentChain(_ db: Database, ticketID: String, parentID: String) throws {
        var seen = Set([ticketID])
        var next: String? = parentID
        while let id = next {
            guard seen.insert(id).inserted else {
                throw Problem.blocked("The remote ticket hierarchy contains a parent cycle.")
            }
            if let live = try Ticket.fetchOne(db, key: id) {
                next = live.parentId
            } else {
                next = try String.fetchOne(
                    db,
                    sql: """
                        SELECT json_extract(fields, '$.parentId') FROM tracker_sync_inbox
                        WHERE entity_kind = 'ticket' AND entity_id = ? ORDER BY sequence DESC LIMIT 1
                        """, arguments: [id])
            }
        }
    }

    static func checkExternalCollision(_ db: Database, kind: Storage.Kind, id: String, externalId: String?) throws {
        guard let externalId else { return }
        if try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(kind.rawValue) WHERE external_id = ? AND id <> ?)",
            arguments: [externalId, id]) == true
        {
            throw Problem.blocked("External ID '\(externalId)' is already in use.")
        }
    }

    static func reconcile(_ db: Database, _ pending: Storage.PendingChange?, local: Fields, accepted: Fields?) throws {
        guard let pending else { return }
        if let accepted, local.matches(accepted, kind: pending.key.kind) {
            try Storage.clear(db, matching: pending)
        } else if let raw = pending.fields,
            try !local.matches(Fields(raw, kind: pending.key.kind), kind: pending.key.kind)
        {
            try Storage.rebase(db, matching: pending, fields: local.json())
        }
    }

    static func entityReference(_ db: Database, for key: Storage.Key) throws -> String {
        switch key.kind {
        case .project: return try Project.fetchOne(db, key: key.id)?.name ?? key.id
        case .ticket: return try Ticket.fetchOne(db, key: key.id)?.identifier ?? key.id
        case .label: return try TicketLabel.fetchOne(db, key: key.id)?.name ?? key.id
        case .milestone: return try Milestone.fetchOne(db, key: key.id)?.name ?? key.id
        default: return key.id
        }
    }

    static func conflict(
        _ db: Database, key: Storage.Key, reference: String, revision: String, group: String?, reason: String,
        fields: String
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO tracker_sync_conflict (entity_kind, entity_id, entity_reference, remote_revision, field_group, reason, local_fields)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [key.kind, key.id, reference, revision, group, reason, fields])
    }

    static func isCascadeDeleted(_ db: Database, _ key: TrackerSyncStorage.Key) throws -> Bool {
        switch key.kind {
        case .ticket:
            return try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM tracker_sync_project_cascade WHERE ticket_id = ?)",
                arguments: [key.id]) == true
        case .project, .label: return false
        default:
            return try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (SELECT 1 FROM tracker_sync_dependent_cascade WHERE entity_kind = ? AND entity_id = ?)
                    """, arguments: [key.kind, key.id]) == true
        }
    }

    static func isDeleted(_ db: Database, _ key: Storage.Key) throws -> Bool {
        if let baseline = try Storage.baseline(db, for: key), baseline.fields == nil { return true }
        return try isCascadeDeleted(db, key)
    }

    private static func normalizingDeletedHierarchy(_ db: Database, _ fields: Fields) throws -> Fields {
        var result = fields
        if let id = try fields.text("parentId"), try isDeleted(db, .init(kind: .ticket, id: id)) {
            result.detach("parentId")
        }
        if let id = try fields.text("milestoneId"), try isDeleted(db, .init(kind: .milestone, id: id)) {
            result.detach("milestoneId")
        }
        return result
    }

    private static func applyTombstone(
        _ db: Database, _ incoming: Incoming, baseline: Storage.Baseline?, pending: Storage.PendingChange?
    ) throws {
        let key = incoming.key
        if let number = incoming.record.body.assignedArcNumber {
            if let previous = try baseline?.fields.map({
                try Fields($0, kind: .ticket).ticket(id: key.id, assignedNumber: nil)
            }),
                previous.prefix != Reference.identifierPrefix || previous.number != number
            {
                throw Problem.blocked("Tombstone changed the issued ticket number.")
            }
            try TrackerSyncExchangeStorage.rememberArcNumber(db, number: number)
        }
        if key.kind == .project {
            try cascadeProject(db, incoming)
        }
        try cascadeDependents(db, of: key, revision: incoming.record.revision)
        try preserveDraftAndDelete(
            db, key: key, pending: pending, revision: incoming.record.revision, reason: "remote_delete")
    }

    static func preserveDraftAndDelete(
        _ db: Database, key: Storage.Key, pending: Storage.PendingChange?, revision: String, reason: String
    ) throws {
        try preserveDraft(db, pending: pending, revision: revision, reason: reason)
        let columns = key.kind.identityColumns
        let parts = key.kind.isEdge ? key.id.components(separatedBy: ":") : [key.id]
        guard parts.count == columns.count else { throw Fields.Invalid(reason: "Invalid tracker record identity.") }
        let predicate = columns.map { "\($0) = ?" }.joined(separator: " AND ")
        try db.execute(
            sql: "DELETE FROM \(key.kind.rawValue) WHERE \(predicate)",
            arguments: StatementArguments(parts))
    }

    static func preserveDraft(_ db: Database, pending: Storage.PendingChange?, revision: String, reason: String) throws
    {
        guard let pending else { return }
        if let fields = pending.fields {
            try conflict(
                db, key: pending.key, reference: entityReference(db, for: pending.key), revision: revision,
                group: nil, reason: reason, fields: fields)
        }
        try Storage.clear(db, matching: pending)
    }

    private static func cascadeDeleteTicket(_ db: Database, id: String, projectID: String, revision: String) throws {
        let key = Storage.Key(kind: .ticket, id: id)
        try rememberCascade(db, ticketID: id, projectID: projectID)
        try cascadeDependents(db, of: key, revision: revision)
        try preserveDraftAndDelete(
            db, key: key, pending: Storage.pendingChange(db, for: key), revision: revision,
            reason: "project_delete")
    }

    private static func rememberCascade(_ db: Database, ticketID: String, projectID: String) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO tracker_sync_project_cascade (ticket_id, project_id) VALUES (?, ?)",
            arguments: [ticketID, projectID])
    }

    private static func cascadeProject(_ db: Database, _ incoming: Incoming) throws {
        let projectID = incoming.key.id
        let revision = incoming.record.revision
        let ticketIDs = try String.fetchAll(
            db,
            sql: """
                SELECT id FROM ticket WHERE project_id = ?1
                UNION SELECT entity_id FROM tracker_sync_baseline WHERE entity_kind = 'ticket' AND fields IS NOT NULL
                    AND json_extract(fields, '$.projectId') = ?1
                """, arguments: [projectID])
        let candidates = try ticketIDs.map { id -> (String, Fields?) in
            let key = Storage.Key(kind: .ticket, id: id)
            if let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT fields FROM tracker_sync_inbox WHERE entity_kind = 'ticket' AND entity_id = ?
                    ORDER BY fields IS NOT NULL, sequence DESC LIMIT 1
                    """, arguments: [id])
            {
                // A waiting ticket may already have moved on the server. Do not guess while that version is unapplied.
                guard let raw: String = row["fields"],
                    let candidate = try? Fields(raw, kind: .ticket), try candidate.text("projectId") == projectID
                else {
                    throw Problem.deferred("Waiting for the accepted state of ticket \(id).")
                }
            }
            let accepted = try Storage.baseline(db, for: key)?.fields.map { try Fields($0, kind: .ticket) }
            return (id, accepted)
        }
        // Persist complete drafts before any SET NULL actions can change a child's pending snapshot.
        for (id, accepted) in candidates where try accepted == nil || accepted?.text("projectId") == projectID {
            try rememberCascade(db, ticketID: id, projectID: projectID)
            try preserveDraft(
                db, pending: Storage.pendingChange(db, for: .init(kind: .ticket, id: id)),
                revision: revision, reason: "project_delete")
        }
        for (id, accepted) in candidates {
            let key = Storage.Key(kind: .ticket, id: id)
            if let accepted, try accepted.text("projectId") != projectID {
                // Only a stale local move refers to this project. Restore the cloud hierarchy, not a tombstone.
                guard let pending = try Storage.pendingChange(db, for: key), let raw = pending.fields else {
                    throw Problem.deferred("Waiting for the accepted hierarchy of ticket \(id).")
                }
                var local = try Fields(raw, kind: .ticket)
                let restored = try normalizingDeletedHierarchy(db, accepted)
                try conflict(
                    db, key: key, reference: entityReference(db, for: key), revision: revision,
                    group: Fields.hierarchy.name, reason: "project_delete",
                    fields: Fields.json(local.values(in: Fields.hierarchy)))
                local.replace(Fields.hierarchy, with: restored)
                try saveTicket(db, local.ticket(id: id, assignedNumber: nil))
                try reconcile(db, pending, local: local, accepted: restored)
            } else {
                try cascadeDeleteTicket(db, id: id, projectID: projectID, revision: revision)
            }
        }
    }

    static func detachTickets(
        _ db: Database, column: String, field: String, id: String, revision: String, reason: String
    ) throws {
        let children = try Ticket.fetchAll(db, sql: "SELECT * FROM ticket WHERE \(column) = ?", arguments: [id])
        for child in children {
            let key = Storage.Key(kind: .ticket, id: child.id)
            guard let pending = try Storage.pendingChange(db, for: key), let raw = pending.fields else { continue }
            var local = try Fields(raw, kind: .ticket)
            let previous = try Storage.baseline(db, for: key)?.fields.map { try Fields($0, kind: .ticket) }
            if try previous?.text(field) != id {
                try conflict(
                    db, key: key, reference: child.identifier, revision: revision, group: Fields.hierarchy.name,
                    reason: reason, fields: Fields.json(local.values(in: Fields.hierarchy)))
            }
            var accepted = try previous.map { try normalizingDeletedHierarchy(db, $0) }
            if try previous?.text(field) == id { accepted?.detach(field) }
            local.detach(field)
            try reconcile(db, pending, local: local, accepted: accepted)
        }
    }
}
