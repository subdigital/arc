import GRDB

/// Device-local references whose claims survive promotion and deletion.
enum TicketTempAlias {
    static let prefix = "TEMP"

    static func ticketID(_ db: Database, number: Int) throws -> String? {
        try String.fetchOne(db, sql: "SELECT ticket_id FROM ticket_temp_alias WHERE number = ?", arguments: [number])
    }

    static func installReferenceNamespaces(_ db: Database) throws {
        // Replace the old UNIQUE(prefix, number) without modifying issued keys or UUIDs.
        // GRDB temporarily disables FK actions and checks every reference before committing.
        try db.execute(
            sql: """
                CREATE TABLE ticket_namespaced (
                    id TEXT NOT NULL PRIMARY KEY,
                    prefix TEXT NOT NULL,
                    number INTEGER NOT NULL,
                    project_id TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
                    parent_id TEXT REFERENCES ticket(id) ON DELETE SET NULL,
                    title TEXT NOT NULL,
                    description TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL,
                    priority INTEGER NOT NULL,
                    sort_key DOUBLE NOT NULL,
                    created_at DOUBLE NOT NULL,
                    updated_at DOUBLE NOT NULL,
                    completed_at DOUBLE,
                    started_at DOUBLE,
                    canceled_at DOUBLE,
                    archived_at DOUBLE,
                    milestone_id TEXT REFERENCES milestone(id) ON DELETE SET NULL,
                    external_id TEXT,
                    waiting_on TEXT CHECK (waiting_on IS NULL OR waiting_on IN ('user'))
                );
                INSERT INTO ticket_namespaced SELECT * FROM ticket;
                DROP TABLE ticket;
                ALTER TABLE ticket_namespaced RENAME TO ticket;
                CREATE UNIQUE INDEX ticket_reference ON ticket (prefix, number, (prefix = 'TEMP' AND external_id IS NULL));
                CREATE INDEX ticket_project_status_sort ON ticket (project_id, status, sort_key);
                CREATE INDEX ticket_parent ON ticket (parent_id);
                CREATE INDEX ticket_milestone ON ticket (milestone_id);
                CREATE INDEX ticket_waiting_on ON ticket (waiting_on) WHERE waiting_on IS NOT NULL;
                CREATE UNIQUE INDEX ticket_external ON ticket (external_id) WHERE external_id IS NOT NULL;
                """)
    }

    /// Reserve the alias inside the transaction that creates the ticket.
    static func allocate(_ db: Database, ticketID: String) throws -> TicketKey {
        let value = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'next_temp_ticket_number'")
        guard let value, var number = Int(value), number > 0 else {
            throw ArcError(.internal, "Invalid TEMP ticket counter.")
        }

        // An imported ticket may already use a TEMP key without owning a local alias.
        while try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM ticket_temp_alias WHERE number = ?1)
                    OR EXISTS (SELECT 1 FROM ticket WHERE number = ?1 AND prefix = ?2)
                """, arguments: [number, prefix]) == true
        {
            guard number < Int.max else { throw ArcError.conflict("No TEMP ticket numbers remain.") }
            number += 1
        }

        try db.execute(
            sql: "INSERT INTO ticket_temp_alias (number, ticket_id) VALUES (?, ?)", arguments: [number, ticketID])
        // At Int.max the retained alias distinguishes the available last number from exhaustion.
        let next = number < Int.max ? number + 1 : number
        try db.execute(
            sql: "UPDATE meta SET value = ? WHERE key = 'next_temp_ticket_number'", arguments: [String(next)])
        return TicketKey(prefix: prefix, number: number)
    }

    /// Apply an already-assigned number to a live local ticket without changing its identity.
    static func promote(_ db: Database, ticket: Ticket, toArcNumber number: Int) throws -> Ticket {
        guard number > 0 else { throw ArcError.invalidArgument("A permanent ARC ticket number must be positive.") }
        let id = ticket.id
        guard ticket.externalId == nil,
            let aliasNumber = try Int.fetchOne(
                db, sql: "SELECT number FROM ticket_temp_alias WHERE ticket_id = ?", arguments: [id])
        else {
            throw ArcError.conflict("Ticket \(ticket.identifier) has no local TEMP alias to promote.")
        }
        let permanentPrefix = Reference.identifierPrefix
        if ticket.prefix == permanentPrefix && ticket.number == number { return ticket }
        guard ticket.prefix == prefix, ticket.number == aliasNumber else {
            throw ArcError.conflict("Ticket \(ticket.identifier) cannot be renumbered as ARC-\(number).")
        }
        if try String.fetchOne(
            db, sql: "SELECT id FROM ticket WHERE prefix = ? AND number = ?", arguments: [permanentPrefix, number])
            != nil
        {
            throw ArcError.conflict("ARC-\(number) is already in use.")
        }
        try db.execute(
            sql: "UPDATE ticket SET prefix = ?, number = ? WHERE id = ?", arguments: [permanentPrefix, number, id])
        return try ArcStore.requireTicket(db, id: id)
    }
}

extension ArcStore {
    @discardableResult
    func promoteTicket(id: String, toArcNumber number: Int) async throws -> Ticket {
        try await write { db in
            try TicketTempAlias.promote(db, ticket: Self.requireTicket(db, id: id), toArcNumber: number)
        }
    }
}
