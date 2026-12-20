import Foundation
import GRDB

/// The create-only wire format for an isolated two-Mac sync test.
public struct TicketSyncPreviewRecord: Codable, Sendable {
    public let project: Project
    public let ticket: Ticket
}

extension ArcStore {
    /// Pin a throwaway SQLite database to one CloudKit container, account, and test session.
    public func bindTicketSyncPreview(to scope: String) async throws {
        try await write { db in
            let key = "ticket_sync_preview_scope"
            if let existing = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]) {
                guard existing == scope else {
                    throw ArcError.invalidArgument(
                        "The sync test database belongs to a different account, container, or session.")
                }
                return
            }
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM project")
            guard count == 0 else {
                throw ArcError.invalidArgument(
                    "Start the sync test with a new, empty database before creating tickets.")
            }
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [key, scope])
        }
    }

    /// Reads committed tickets from SQLite, including tickets created by other processes.
    public func pendingTicketSyncPreviewRecords() async throws -> [TicketSyncPreviewRecord] {
        try await read { db in
            let tickets = try Ticket.fetchAll(
                db,
                sql: """
                    SELECT * FROM ticket
                    WHERE prefix = 'ARC' AND parent_id IS NULL AND milestone_id IS NULL AND external_id IS NULL
                    AND project_id IN (SELECT id FROM project WHERE external_id IS NULL)
                    AND NOT EXISTS (SELECT 1 FROM sync_preview_receipt WHERE ticket_id = ticket.id)
                    ORDER BY number
                    """)
            return try tickets.map { ticket in
                let project = try Self.requireProject(db, id: ticket.projectId)
                return TicketSyncPreviewRecord(project: project, ticket: ticket)
            }
        }
    }

    /// Record an acknowledged upload without recreating a ticket deleted during the request.
    public func acknowledgeTicketSyncPreviewUpload(ticketID: String) async throws {
        try await write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO sync_preview_receipt (ticket_id) VALUES (?)", arguments: [ticketID])
        }
    }

    /// Applying a replay and recording its receipt are atomic. A collision never replaces a local record.
    @discardableResult
    public func applyTicketSyncPreviewRecord(_ record: TicketSyncPreviewRecord) async throws -> Bool {
        try await write { db in
            let ticket = record.ticket
            guard UUID(uuidString: ticket.id) != nil, UUID(uuidString: record.project.id) != nil,
                ticket.projectId == record.project.id, ticket.prefix == Reference.identifierPrefix,
                ticket.number > 0, ticket.number < Int.max, ticket.parentId == nil,
                ticket.milestoneId == nil, ticket.externalId == nil, record.project.externalId == nil
            else {
                throw ArcError.invalidArgument("Unsupported sync test record.")
            }
            if try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM sync_preview_receipt WHERE ticket_id = ?)",
                arguments: [ticket.id]) == true
            {
                return false
            }
            let exists = try Ticket.fetchOne(db, key: ticket.id) != nil
            if !exists {
                if try Project.fetchOne(db, key: record.project.id) == nil {
                    try record.project.insert(db)
                }
                try ticket.insert(db)
                try db.execute(
                    sql: """
                        UPDATE meta SET value = CAST(MAX(CAST(value AS INTEGER), ?) AS TEXT)
                        WHERE key = 'next_ticket_number'
                        """, arguments: [ticket.number + 1])
            }
            try db.execute(sql: "INSERT INTO sync_preview_receipt (ticket_id) VALUES (?)", arguments: [ticket.id])
            return !exists
        }
    }
}
