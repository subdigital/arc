import Foundation
import GRDB

public struct NewTicket: Sendable {
    public var title: String
    public var description: String
    public var projectId: String?
    public var parentId: String?
    public var status: TicketStatus
    public var priority: TicketPriority
    public var waitingOn: WaitingOn?

    public init(
        title: String,
        description: String = "",
        projectId: String? = nil,
        parentId: String? = nil,
        status: TicketStatus = .todo,
        priority: TicketPriority = .none,
        waitingOn: WaitingOn? = nil
    ) {
        self.title = title
        self.description = description
        self.projectId = projectId
        self.parentId = parentId
        self.status = status
        self.priority = priority
        self.waitingOn = waitingOn
    }
}

/// A field change that distinguishes "leave alone" from "set (possibly to nil)".
public enum Change<Value: Sendable>: Sendable {
    case keep
    case set(Value)
}

public struct TicketPatch: Sendable {
    public var title: String?
    public var description: String?
    public var status: TicketStatus?
    public var priority: TicketPriority?
    public var projectId: String?
    public var parentId: Change<String?>
    public var milestoneId: Change<String?>
    public var waitingOn: Change<WaitingOn?>
    /// With a new `projectId`: also give the ticket a key from the new project's prefix.
    public var renumberOnMove: Bool

    public init(
        title: String? = nil,
        description: String? = nil,
        status: TicketStatus? = nil,
        priority: TicketPriority? = nil,
        projectId: String? = nil,
        parentId: Change<String?> = .keep,
        milestoneId: Change<String?> = .keep,
        waitingOn: Change<WaitingOn?> = .keep,
        renumberOnMove: Bool = false
    ) {
        self.renumberOnMove = renumberOnMove
        self.title = title
        self.description = description
        self.status = status
        self.priority = priority
        self.projectId = projectId
        self.parentId = parentId
        self.milestoneId = milestoneId
        self.waitingOn = waitingOn
    }
}

/// Where to put a ticket within its status bucket. Ids are ticket ids (not numbers).
public enum TicketPosition: Sendable, Equatable {
    case top
    case bottom
    case before(String)
    case after(String)
}

extension ArcStore {
    static let minimumSortGap = 1e-6

    // MARK: - Lookup

    public func ticket(id: String) async throws -> Ticket {
        try await read { db in try Self.requireTicket(db, id: id) }
    }

    /// Resolves a case-insensitive ticket key or a bare ARC number, including retained local TEMP aliases.
    public func resolveTicket(_ reference: String) async throws -> Ticket {
        let lookup = try Reference.ticketLookup(reference)
        return try await read { db in try Self.requireTicket(db, lookup: lookup) }
    }

    static func requireTicket(_ db: Database, id: String) throws -> Ticket {
        guard let ticket = try Ticket.fetchOne(db, sql: "SELECT * FROM ticket WHERE id = ?", arguments: [id]) else {
            throw ArcError.notFound("Ticket not found.")
        }
        return ticket
    }

    static func requireTicket(_ db: Database, lookup: Reference.TicketLookup) throws -> Ticket {
        guard let ticket = try ticket(db, lookup: lookup) else {
            throw ArcError.notFound("Ticket \(lookup.identifier) not found.")
        }
        return ticket
    }

    static func ticket(_ db: Database, lookup: Reference.TicketLookup) throws -> Ticket? {
        let key = lookup.key
        guard key.prefix == TicketTempAlias.prefix else {
            if let ticket = try Ticket.fetchOne(
                db, sql: "SELECT * FROM ticket WHERE prefix = ? AND number = ?",
                arguments: [key.prefix, key.number])
            {
                return ticket
            }
            // A renumbered ticket still answers to its previous key.
            return try Ticket.fetchOne(
                db,
                sql: """
                    SELECT ticket.* FROM ticket_key_alias alias JOIN ticket ON ticket.id = alias.ticket_id
                    WHERE alias.prefix = ? AND alias.number = ?
                    """, arguments: [key.prefix, key.number])
        }
        let aliasID = try TicketTempAlias.ticketID(db, number: key.number)
        if lookup.namespace == .local {
            return try aliasID.flatMap { try Ticket.fetchOne(db, key: $0) }
        }
        let imported = try Ticket.fetchOne(
            db,
            sql: """
                SELECT * FROM ticket WHERE prefix = 'TEMP' AND number = ? AND external_id IS NOT NULL
                """, arguments: [key.number])
        if lookup.namespace == .linear { return imported }
        if let aliasID, let imported, aliasID != imported.id {
            throw ArcError.conflict(
                "Ticket reference \(key.identifier) matches both a local alias and an imported key. Use local:\(key.identifier) or linear:\(key.identifier)."
            )
        }
        if let aliasID { return try Ticket.fetchOne(db, key: aliasID) }
        return try imported
            ?? Ticket.fetchOne(
                db, sql: "SELECT * FROM ticket WHERE prefix = 'TEMP' AND number = ?",
                arguments: [key.number])
    }

    // MARK: - Create

    /// How long a create waits for the sync worker to reserve ticket numbers before issuing a TEMP key.
    public static let numberWait: Duration = .seconds(20)

    @discardableResult
    public func createTicket(_ new: NewTicket) async throws -> Ticket {
        // With no reserved number left, ask for a block, wait for the sync worker to deliver one, then fall back
        // to a TEMP key that is promoted later.
        let deadline = ContinuousClock.now + numberWaitDuration
        var allowTemp = false
        while true {
            do {
                return try await insertTicket(new, allowTemp: allowTemp)
            } catch is NoTicketNumbers {
                // Nobody can deliver a block unless a sync worker is running against this database.
                if ContinuousClock.now >= deadline || !syncWorkerIsRunning() {
                    allowTemp = true
                } else {
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    private func insertTicket(_ new: NewTicket, allowTemp: Bool) async throws -> Ticket {
        let timestamp = now()
        let (ticket, shortage) = try await write { db -> (Ticket?, NoTicketNumbers?) in
            let title = new.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw ArcError.invalidArgument("A title is required.") }

            // A child defaults to its parent's project.
            var projectId = new.projectId
            if projectId == nil, let parentId = new.parentId {
                projectId = try Self.requireTicket(db, id: parentId).projectId
            }
            guard let projectId else {
                throw ArcError.invalidArgument("A project is required (or a parent ticket to take it from).")
            }
            let project = try Self.requireProject(db, id: projectId)

            let ticketID = UUID().uuidString
            let key: TicketKey
            if let issued = try Self.allocateKey(db, project: project) {
                key = issued
            } else if allowTemp {
                key = try TicketTempAlias.allocate(db, ticketID: ticketID)
            } else {
                // Leave a request for the sync worker; this transaction commits without a ticket.
                return (nil, NoTicketNumbers(prefix: try Self.ensurePrefix(db, project: project)))
            }
            var ticket = Ticket(
                id: ticketID,
                prefix: key.prefix,
                number: key.number,
                projectId: projectId,
                parentId: new.parentId,
                title: title,
                description: new.description,
                status: new.status,
                priority: new.priority,
                sortKey: try Self.topSortKey(db, status: new.status, excluding: nil),
                createdAt: timestamp,
                updatedAt: timestamp,
                startedAt: nil,
                completedAt: nil,
                canceledAt: nil,
                archivedAt: nil,
                milestoneId: nil,
                waitingOn: nil,
                externalId: nil
            )
            Self.apply(status: new.status, to: &ticket, at: timestamp)
            if new.waitingOn != nil {
                try Self.requireOpen(ticket, forWaitingOn: new.waitingOn)
                ticket.waitingOn = new.waitingOn
            }
            try Self.validateHierarchy(db, ticket)
            try ticket.insert(db)
            ticket = try Self.requireTicket(db, id: ticket.id)
            return (ticket, nil)
        }
        if let shortage { throw shortage }
        return ticket!
    }

    // MARK: - Update

    @discardableResult
    public func updateTicket(id: String, _ patch: TicketPatch) async throws -> Ticket {
        do {
            return try await applyTicketUpdate(id: id, patch)
        } catch let error as NoTicketNumbers {
            // The move is blocked, but the sync worker is asked for a block so a retry can succeed.
            try await requestTicketNumbers(prefix: error.prefix)
            throw error.arcError
        }
    }

    private func applyTicketUpdate(id: String, _ patch: TicketPatch) async throws -> Ticket {
        let timestamp = now()
        return try await write { db in
            var ticket = try Self.requireTicket(db, id: id)

            if let title = patch.title {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw ArcError.invalidArgument("A title is required.") }
                ticket.title = trimmed
            }
            if let description = patch.description { ticket.description = description }
            if let priority = patch.priority { ticket.priority = priority }
            if case .set(let parentId) = patch.parentId { ticket.parentId = parentId }
            if let projectId = patch.projectId, projectId != ticket.projectId {
                let project = try Self.requireProject(db, id: projectId)
                if patch.renumberOnMove, try Self.canRenumber(db, ticket, toProject: projectId) {
                    guard let key = try Self.allocateKey(db, project: project) else {
                        throw NoTicketNumbers(prefix: try Self.ensurePrefix(db, project: project))
                    }
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO ticket_key_alias (prefix, number, ticket_id) VALUES (?, ?, ?)",
                        arguments: [ticket.prefix, ticket.number, ticket.id])
                    ticket.prefix = key.prefix
                    ticket.number = key.number
                }
                ticket.projectId = projectId
                ticket.milestoneId = nil  // milestones belong to a project
            }
            if case .set(let milestoneId) = patch.milestoneId { ticket.milestoneId = milestoneId }
            try Self.validateMilestone(db, ticket)

            try Self.validateHierarchy(db, ticket)

            if case .set(let waitingOn) = patch.waitingOn {
                try Self.requireOpen(ticket, status: patch.status, forWaitingOn: waitingOn)
                ticket.waitingOn = waitingOn
            }
            if let status = patch.status, status != ticket.status {
                Self.apply(status: status, to: &ticket, at: timestamp)
                ticket.sortKey = try Self.topSortKey(db, status: status, excluding: ticket.id)
            }

            ticket.updatedAt = timestamp
            try ticket.update(db)
            return ticket
        }
    }

    /// Moves a ticket within a status bucket, optionally changing its status.
    @discardableResult
    public func moveTicket(id: String, status: TicketStatus? = nil, position: TicketPosition) async throws -> Ticket {
        let timestamp = now()
        return try await write { db in
            var ticket = try Self.requireTicket(db, id: id)
            let target = status ?? ticket.status
            ticket.sortKey = try Self.sortKey(db, for: ticket.id, in: target, at: position)
            if target != ticket.status { Self.apply(status: target, to: &ticket, at: timestamp) }
            ticket.updatedAt = timestamp
            try ticket.update(db)
            return ticket
        }
    }

    /// Sets the status and the timestamps that go with it, the way Linear does: the first move into a started
    /// status sets `startedAt` (reopening keeps it), Done sets `completedAt`, Canceled sets `canceledAt`, and
    /// moving back to an open status clears both closing dates.
    static func apply(status: TicketStatus, to ticket: inout Ticket, at timestamp: Date) {
        ticket.status = status
        if status.isClosed { ticket.waitingOn = nil }
        switch status {
        case .backlog, .todo:
            ticket.completedAt = nil
            ticket.canceledAt = nil
        case .inProgress, .inReview:
            ticket.completedAt = nil
            ticket.canceledAt = nil
            if ticket.startedAt == nil { ticket.startedAt = timestamp }
        case .done:
            ticket.completedAt = timestamp
            ticket.canceledAt = nil
        case .canceled:
            ticket.canceledAt = timestamp
            ticket.completedAt = nil
        }
    }

    // MARK: - Delete

    /// Deletes a ticket and its comments. Its children are kept and become top-level tickets.
    public func deleteTicket(id: String) async throws {
        let attachments = try await write { db in
            _ = try Self.requireTicket(db, id: id)
            let attachments = try Attachment.fetchAll(
                db, sql: "SELECT * FROM attachment WHERE ticket_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM ticket WHERE id = ?", arguments: [id])
            return attachments
        }
        try await removeLocalAttachmentFiles(attachments)
    }

    // MARK: - Hierarchy rules

    /// A parent must exist, may live in any project, and must not be the ticket itself or one of its descendants.
    static func validateHierarchy(_ db: Database, _ ticket: Ticket) throws {
        guard let parentId = ticket.parentId else { return }
        let parent = try requireTicket(db, id: parentId)
        guard parent.id != ticket.id else {
            throw ArcError.invalidArgument("A ticket cannot be its own parent.")
        }
        let cycle =
            try Bool.fetchOne(
                db,
                sql: """
                    WITH RECURSIVE ancestors(id, parent_id) AS (
                        SELECT id, parent_id FROM ticket WHERE id = ?
                        UNION ALL
                        SELECT t.id, t.parent_id FROM ticket t JOIN ancestors a ON t.id = a.parent_id
                    )
                    SELECT EXISTS (SELECT 1 FROM ancestors WHERE id = ?)
                    """, arguments: [parent.id, ticket.id]) ?? false
        if cycle {
            throw ArcError.invalidArgument(
                "\(parent.identifier) is a descendant of \(ticket.identifier); a ticket cannot be moved under its own descendant."
            )
        }
    }

    // MARK: - Ordering

    private static func topSortKey(_ db: Database, status: TicketStatus, excluding id: String?) throws -> Double {
        let minimum = try Double.fetchOne(
            db,
            sql: "SELECT MIN(sort_key) FROM ticket WHERE status = ? AND id <> ?",
            arguments: [status, id ?? ""]
        )
        return minimum.map { $0 - 1 } ?? 0
    }

    private static func bottomSortKey(_ db: Database, status: TicketStatus, excluding id: String) throws -> Double {
        let maximum = try Double.fetchOne(
            db,
            sql: "SELECT MAX(sort_key) FROM ticket WHERE status = ? AND id <> ?",
            arguments: [status, id]
        )
        return maximum.map { $0 + 1 } ?? 0
    }

    private static func sortKey(_ db: Database, for id: String, in status: TicketStatus, at position: TicketPosition)
        throws -> Double
    {
        switch position {
        case .top:
            return try topSortKey(db, status: status, excluding: id)
        case .bottom:
            return try bottomSortKey(db, status: status, excluding: id)
        case .before(let neighborId), .after(let neighborId):
            guard neighborId != id else {
                throw ArcError.invalidArgument("A ticket cannot be positioned relative to itself.")
            }
            let isBefore: Bool = if case .before = position { true } else { false }
            // At most one renormalization is ever needed: afterwards every gap is 1.
            for attempt in 0..<2 {
                let neighbor = try requireTicket(db, id: neighborId)
                guard neighbor.status == status else {
                    throw ArcError.invalidArgument("\(neighbor.identifier) is not in \(status.displayName).")
                }
                let adjacent = try Double.fetchOne(
                    db,
                    sql: isBefore
                        ? "SELECT MAX(sort_key) FROM ticket WHERE status = ? AND id <> ? AND sort_key < ?"
                        : "SELECT MIN(sort_key) FROM ticket WHERE status = ? AND id <> ? AND sort_key > ?",
                    arguments: [status, id, neighbor.sortKey]
                )
                guard let adjacent else {
                    return isBefore ? neighbor.sortKey - 1 : neighbor.sortKey + 1
                }
                if abs(neighbor.sortKey - adjacent) >= minimumSortGap || attempt == 1 {
                    return (neighbor.sortKey + adjacent) / 2
                }
                try renormalize(db, status: status)
            }
            fatalError("unreachable")
        }
    }

    /// Renumbers a status bucket to 1, 2, 3, … keeping its current order.
    static func renormalize(_ db: Database, status: TicketStatus) throws {
        let ids = try String.fetchAll(
            db,
            sql: "SELECT id FROM ticket WHERE status = ? ORDER BY sort_key, number",
            arguments: [status]
        )
        for (index, id) in ids.enumerated() {
            try db.execute(sql: "UPDATE ticket SET sort_key = ? WHERE id = ?", arguments: [Double(index + 1), id])
        }
    }

    // MARK: - Comments

    public func comments(ticketId: String) async throws -> [Comment] {
        try await read { db in
            try Comment.fetchAll(
                db,
                sql: "SELECT * FROM comment WHERE ticket_id = ? ORDER BY created_at, rowid",
                arguments: [ticketId]
            )
        }
    }

    @discardableResult
    public func addComment(
        ticketId: String, body: String, author: CommentAuthor, parentId: String? = nil, authorName: String? = nil
    ) async throws -> Comment {
        let timestamp = now()
        return try await write { db in
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ArcError.invalidArgument("A comment body is required.")
            }
            let ticket = try Self.requireTicket(db, id: ticketId)
            if let parentId {
                guard
                    let parent = try Comment.fetchOne(
                        db, sql: "SELECT * FROM comment WHERE id = ?", arguments: [parentId]),
                    parent.ticketId == ticketId
                else { throw ArcError.invalidArgument("A reply must answer a comment on the same ticket.") }
            }
            let comment = Comment(
                id: UUID().uuidString, ticketId: ticketId, body: body, author: author, createdAt: timestamp,
                parentId: parentId, authorName: authorName, updatedAt: nil, externalId: nil
            )
            try comment.insert(db)
            // Answering counts as the user's reply: whatever the ticket was waiting on them for is now with the agents.
            if author == .user, ticket.waitingOn == .user {
                try db.execute(
                    sql: "UPDATE ticket SET waiting_on = NULL, updated_at = ? WHERE id = ?",
                    arguments: [timestamp.timeIntervalSince1970, ticketId]
                )
            }
            return comment
        }
    }

    @discardableResult
    public func updateComment(id: String, body: String) async throws -> Comment {
        let timestamp = now()
        return try await write { db in
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ArcError.invalidArgument("A comment body is required.")
            }
            guard var comment = try Comment.fetchOne(db, sql: "SELECT * FROM comment WHERE id = ?", arguments: [id])
            else {
                throw ArcError.notFound("Comment not found.")
            }
            comment.body = body
            comment.updatedAt = timestamp
            try comment.update(db)
            return comment
        }
    }
}

extension ArcStore {
    /// A closed ticket (Done or Canceled) cannot be waiting on anyone.
    static func requireOpen(_ ticket: Ticket, status: TicketStatus? = nil, forWaitingOn waitingOn: WaitingOn?) throws {
        guard waitingOn != nil, (status ?? ticket.status).isClosed else { return }
        throw ArcError.invalidArgument("\(ticket.identifier) is closed, so it cannot be waiting on anyone.")
    }

    /// A milestone must belong to the ticket's own project.
    static func validateMilestone(_ db: Database, _ ticket: Ticket) throws {
        guard let milestoneId = ticket.milestoneId else { return }
        guard
            let milestone = try Milestone.fetchOne(
                db, sql: "SELECT * FROM milestone WHERE id = ?", arguments: [milestoneId])
        else {
            throw ArcError.notFound("Milestone not found.")
        }
        guard milestone.projectId == ticket.projectId else {
            throw ArcError.invalidArgument("Milestone '\(milestone.name)' belongs to a different project.")
        }
    }
}
