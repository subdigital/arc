import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct TicketTempAliasTests {
    @Test func enrolledStoreIssuesTempTicketsWithoutSyncRunningAndAfterRestart() async throws {
        let store = try makeStore()
        let trackerID = UUID()
        try await store.setSyncTrackerIDForTesting(trackerID)
        let project = try await store.createProject(name: "Offline", ticketPrefix: "ARC")
        let first = try await store.task("First offline ticket", in: project)
        #expect(first.identifier == "TEMP-1")
        #expect(UUID(uuidString: first.id) != nil)
        try store.pool.close()

        let reopened = try ArcStore(path: store.path)
        let second = try await reopened.task("Still offline", in: project)
        #expect(second.identifier == "TEMP-2")
        #expect(first.id != second.id)
        #expect(try await reopened.resolveTicket("temp-1") == first)
        try await reopened.pool.read { db throws in
            #expect(try ArcDatabase.syncTrackerID(db) == trackerID)
            #expect(try TicketTempAlias.ticketID(db, number: 1) == first.id)
            #expect(try TicketTempAlias.ticketID(db, number: 2) == second.id)
            #expect(try ArcDatabase.arcTicketNumberHighWater(db) == 0)
        }
    }

    @Test func concurrentWritesFromTwoOpenStoresShareOneLocalCounter() async throws {
        let first = try makeStore()
        let second = try ArcStore(path: first.path)
        // The second pool is already open when enrollment becomes visible.
        try await first.setSyncTrackerIDForTesting()
        let project = try await first.createProject(name: "Shared database", ticketPrefix: "ARC")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 1...40 {
                group.addTask { _ = try await first.task("First \(index)", in: project) }
                group.addTask { _ = try await second.task("Second \(index)", in: project) }
            }
            try await group.waitForAll()
        }

        try await second.pool.read { db in
            let tickets = try Ticket.fetchAll(db, sql: "SELECT * FROM ticket ORDER BY number")
            #expect(tickets.map(\.number) == Array(1...80))
            #expect(Set(tickets.map(\.prefix)) == ["TEMP"])
            let aliases = try String.fetchAll(db, sql: "SELECT ticket_id FROM ticket_temp_alias ORDER BY number")
            #expect(aliases == tickets.map(\.id))
        }
    }

    @Test func separateDatabasesForSameTrackerIssueTheirOwnAliases() async throws {
        let trackerID = UUID()
        let first = try makeStore()
        let second = try makeStore()
        try await first.setSyncTrackerIDForTesting(trackerID)
        try await second.setSyncTrackerIDForTesting(trackerID)
        let firstProject = try await first.createProject(name: "First device", ticketPrefix: "ARC")
        let secondProject = try await second.createProject(name: "Second device", ticketPrefix: "ARC")
        let firstTicket = try await first.task("First ticket", in: firstProject)
        let secondTicket = try await second.task("Second ticket", in: secondProject)
        #expect(firstTicket.identifier == "TEMP-1" && secondTicket.identifier == "TEMP-1")
        #expect(firstTicket.id != secondTicket.id)
    }

    @Test func failedCreationRollsBackAliasAndCounter() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        await #expect(throws: ArcError.self) {
            try await store.createTicket(
                NewTicket(title: "Invalid waiting state", projectId: project.id, status: .done, waitingOn: .user))
        }
        #expect(try await store.pool.read { try TicketTempAlias.ticketID($0, number: 1) } == nil)
        #expect(try await store.task("Valid ticket", in: project).identifier == "TEMP-1")
    }

    @Test func promotionKeepsUUIDDependentRowsAndAliasAndReplaysAfterRestart() async throws {
        let clock = TestClock()
        let store = try makeStore(now: clock.callback)
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let temporary = try await store.task("Parent", in: project)
        let child = try await store.child("Child", of: temporary)
        let comment = try await store.addComment(ticketId: temporary.id, body: "A comment", author: .user)
        let attachment = try await store.addLink(ticketId: temporary.id, title: nil, url: "https://example.com")
        let labels = try await store.addLabel(ticketId: temporary.id, name: "Testing")
        try await store.addRelation(from: temporary.id, to: child.id, type: .blocks)

        var expected = try await store.ticket(id: temporary.id)
        let promoted = try await store.promoteTicket(id: temporary.id, toArcNumber: 42)
        expected.prefix = "ARC"
        expected.number = 42
        #expect(promoted == expected)
        #expect(try await store.resolveTicket("ARC-42") == promoted)
        #expect(try await store.resolveTicket("temp-1") == promoted)
        #expect(try await store.ticketDetail(reference: "temp-1").ticket == promoted)
        #expect(try await store.tickets(matching: TicketQuery(text: "temp-1")).map(\.ticket) == [promoted])
        #expect(try await store.ticket(id: child.id).parentId == promoted.id)
        #expect(try await store.comments(ticketId: promoted.id) == [comment])
        #expect(try await store.attachments(ticketId: promoted.id) == [attachment])
        #expect(try await store.labels(ticketId: promoted.id) == labels)
        #expect(try await store.relations(ticketId: child.id).blockedBy.map(\.identifier) == ["ARC-42"])
        try store.pool.close()

        let reopened = try ArcStore(path: store.path)
        #expect(try await reopened.promoteTicket(id: promoted.id, toArcNumber: 42) == promoted)
        try await reopened.pool.read { db throws in
            #expect(try TicketTempAlias.ticketID(db, number: temporary.number) == promoted.id)
            #expect(try ArcDatabase.arcTicketNumberHighWater(db) == 42)
        }
        #expect(try await reopened.task("Still TEMP", in: project).identifier == "TEMP-3")
    }

    @Test func promotionRejectsOccupiedInvalidOrChangedNumberWithoutMutatingTickets() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let existing = try await store.task("Existing permanent ticket", in: project)
        try await store.setSyncTrackerIDForTesting()
        let first = try await store.task("First TEMP", in: project)
        let second = try await store.task("Second TEMP", in: project)

        await #expect(throws: ArcError.conflict("ARC-1 is already in use.")) {
            try await store.promoteTicket(id: first.id, toArcNumber: existing.number)
        }
        await #expect(throws: ArcError.conflict("Ticket ARC-1 has no local TEMP alias to promote.")) {
            try await store.promoteTicket(id: existing.id, toArcNumber: existing.number)
        }
        await #expect(throws: ArcError.invalidArgument("A permanent ARC ticket number must be positive.")) {
            try await store.promoteTicket(id: first.id, toArcNumber: 0)
        }
        #expect(try await store.ticket(id: first.id) == first)
        #expect(try await store.ticket(id: existing.id) == existing)
        #expect(try await store.pool.read { try ArcDatabase.arcTicketNumberHighWater($0) } == 1)

        let promoted = try await store.promoteTicket(id: first.id, toArcNumber: 3)
        await #expect(throws: ArcError.conflict("Ticket ARC-3 cannot be renumbered as ARC-4.")) {
            try await store.promoteTicket(id: first.id, toArcNumber: 4)
        }
        await #expect(throws: ArcError.conflict("ARC-3 is already in use.")) {
            try await store.promoteTicket(id: second.id, toArcNumber: 3)
        }
        #expect(try await store.ticket(id: first.id) == promoted)
        #expect(try await store.ticket(id: second.id) == second)
        // Committed assignments can arrive out of order.
        #expect(try await store.promoteTicket(id: second.id, toArcNumber: 2).identifier == "ARC-2")
        #expect(try await store.pool.read { try ArcDatabase.arcTicketNumberHighWater($0) } == 3)
    }

    @Test func deletingTemporaryOrPromotedTicketDoesNotReleaseItsAlias() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        let first = try await store.task("Deleted before promotion", in: project)
        let second = try await store.task("Deleted after promotion", in: project)
        try await store.promoteTicket(id: second.id, toArcNumber: 42)
        try await store.deleteTicket(id: first.id)
        try await store.deleteTicket(id: second.id)
        try store.pool.close()

        let reopened = try ArcStore(path: store.path)
        await #expect(throws: ArcError.notFound("Ticket not found.")) {
            try await reopened.promoteTicket(id: second.id, toArcNumber: 42)
        }
        #expect(try await reopened.task("Neither alias is reused", in: project).identifier == "TEMP-3")
        for reference in ["temp-1", "temp-2"] {
            await #expect(throws: ArcError.notFound("Ticket \(reference.uppercased()) not found.")) {
                try await reopened.resolveTicket(reference)
            }
        }
        try await reopened.pool.read { db throws in
            #expect(try TicketTempAlias.ticketID(db, number: first.number) == first.id)
            #expect(try TicketTempAlias.ticketID(db, number: second.number) == second.id)
            #expect(try ArcDatabase.arcTicketNumberHighWater(db) == 42)
        }
    }

    @Test func maximumTempAliasCanBeIssuedOnlyOnce() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let project = try await store.createProject(name: "Project", ticketPrefix: "ARC")
        try await store.pool.write { db in
            try db.execute(
                sql: "UPDATE meta SET value = ? WHERE key = 'next_temp_ticket_number'", arguments: [String(Int.max)])
        }
        let last = try await store.task("Last TEMP", in: project)
        #expect(last.number == Int.max)
        try await store.deleteTicket(id: last.id)
        await #expect(throws: ArcError.conflict("No TEMP ticket numbers remain.")) {
            try await store.task("Exhausted", in: project)
        }
    }

    @Test func unenrolledAndPreviewStoresKeepOrdinaryNumbering() async throws {
        let local = try makeStore()
        let project = try await local.createProject(name: "Local only", ticketPrefix: "ARC")
        let first = try await local.task("First", in: project)
        #expect(first.identifier == "ARC-1")
        try await local.deleteTicket(id: first.id)
        #expect(try await local.task("Second", in: project).identifier == "ARC-2")

        let preview = try makeStore()
        try await preview.bindTicketSyncPreview(to: "disposable-preview")
        let previewProject = try await preview.createProject(name: "Preview", ticketPrefix: "ARC")
        let previewTicket = try await preview.task("Preview outgoing ticket", in: previewProject)
        #expect(previewTicket.identifier == "ARC-1")
        #expect(try await preview.pendingTicketSyncPreviewRecords().map(\.ticket.id) == [previewTicket.id])
        for store in [local, preview] {
            try await store.pool.read { db throws in
                #expect(try ArcDatabase.syncTrackerID(db) == nil)
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ticket_temp_alias") == 0)
            }
        }
    }
}
