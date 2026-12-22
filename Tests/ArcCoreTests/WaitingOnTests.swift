import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct WaitingOnTests {
    @Test func defaultsToNobodyAndCanBeSetAndCleared() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let ticket = try await store.task("Needs an answer", in: project)
        #expect(ticket.waitingOn == nil)

        let waiting = try await store.updateTicket(id: ticket.id, TicketPatch(waitingOn: .set(.user)))
        #expect(waiting.waitingOn == .user)
        #expect(try await store.ticketSummary(id: ticket.id).ticket.waitingOn == .user)

        let cleared = try await store.updateTicket(id: ticket.id, TicketPatch(waitingOn: .set(nil)))
        #expect(cleared.waitingOn == nil)
    }

    @Test func otherEditsLeaveItAlone() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let ticket = try await store.createTicket(NewTicket(title: "T", projectId: project.id, waitingOn: .user))
        #expect(ticket.waitingOn == .user)

        let edited = try await store.updateTicket(
            id: ticket.id, TicketPatch(title: "Renamed", status: .inReview, priority: .high))
        #expect(edited.waitingOn == .user)
        let moved = try await store.moveTicket(id: ticket.id, status: .inProgress, position: .top)
        #expect(moved.waitingOn == .user)
    }

    @Test func queryFiltersByWhoTheTicketWaitsOn() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let waiting = try await store.createTicket(NewTicket(title: "Waiting", projectId: project.id, waitingOn: .user))
        try await store.task("Free", in: project)

        let found = try await store.tickets(matching: TicketQuery(waitingOn: .user))
        #expect(found.map(\.ticket.id) == [waiting.id])
        #expect(try await store.tickets(matching: TicketQuery()).count == 2)
    }

    @Test func closingATicketClearsIt() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let viaUpdate = try await store.createTicket(NewTicket(title: "U", projectId: project.id, waitingOn: .user))
        let viaMove = try await store.createTicket(NewTicket(title: "M", projectId: project.id, waitingOn: .user))
        let canceled = try await store.createTicket(NewTicket(title: "C", projectId: project.id, waitingOn: .user))

        #expect(try await store.updateTicket(id: viaUpdate.id, TicketPatch(status: .done)).waitingOn == nil)
        #expect(try await store.moveTicket(id: viaMove.id, status: .done, position: .top).waitingOn == nil)
        #expect(try await store.updateTicket(id: canceled.id, TicketPatch(status: .canceled)).waitingOn == nil)
    }

    @Test func closedTicketsCannotWaitOnAnyone() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let done = try await store.task("Done", in: project, status: .done)
        let open = try await store.task("Open", in: project)

        await #expect(throws: ArcError.self) {
            try await store.updateTicket(id: done.id, TicketPatch(waitingOn: .set(.user)))
        }
        // Closing and waiting in the same change is just as contradictory.
        await #expect(throws: ArcError.self) {
            try await store.updateTicket(id: open.id, TicketPatch(status: .done, waitingOn: .set(.user)))
        }
        await #expect(throws: ArcError.self) {
            try await store.createTicket(
                NewTicket(title: "X", projectId: project.id, status: .canceled, waitingOn: .user))
        }
        #expect(try await store.ticket(id: open.id).waitingOn == nil)
        // Clearing a closed ticket is fine.
        #expect(try await store.updateTicket(id: done.id, TicketPatch(waitingOn: .set(nil))).waitingOn == nil)
    }

    @Test func aUserCommentClearsItButAnAgentCommentDoesNot() async throws {
        let clock = TestClock()
        let store = try makeStore(now: clock.callback)
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let ticket = try await store.createTicket(NewTicket(title: "T", projectId: project.id, waitingOn: .user))

        clock.advance()
        try await store.addComment(
            ticketId: ticket.id, body: "Question for you", author: .agent, authorName: "Director")
        #expect(try await store.ticket(id: ticket.id).waitingOn == .user)

        clock.advance()
        try await store.addComment(ticketId: ticket.id, body: "Use the second option", author: .user)
        let after = try await store.ticket(id: ticket.id)
        #expect(after.waitingOn == nil)
        #expect(after.updatedAt == clock.now)
    }

    @Test func aUserCommentOnATicketNotWaitingDoesNotTouchIt() async throws {
        let clock = TestClock()
        let store = try makeStore(now: clock.callback)
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let ticket = try await store.task("T", in: project)

        clock.advance()
        try await store.addComment(ticketId: ticket.id, body: "FYI", author: .user)
        #expect(try await store.ticket(id: ticket.id).updatedAt == ticket.updatedAt)
    }

    @Test func databaseRejectsUnknownValues() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "A", ticketPrefix: "ARC")
        let ticket = try await store.task("T", in: project)
        await #expect(throws: DatabaseError.self) {
            try await store.pool.write {
                try $0.execute(sql: "UPDATE ticket SET waiting_on = 'robot' WHERE id = ?", arguments: [ticket.id])
            }
        }
    }

    @Test func referenceParsing() throws {
        #expect(try Reference.waitingOn("user") == .user)
        #expect(try Reference.waitingOn(" Me ") == .user)
        #expect(try Reference.waitingOn("human") == .user)
        #expect(try Reference.waitingOn("none") == nil)
        #expect(try Reference.waitingOn("") == nil)
        #expect(throws: ArcError.self) { try Reference.waitingOn("robot") }
    }
}
