import Foundation
import Testing

@testable import ArcCore

@Suite struct ProjectPrefixTests {
    @Test func suggestsPrefixesFromNames() {
        #expect(ProjectPrefix.suggest(forName: "Arc") == "ARC")
        #expect(ProjectPrefix.suggest(forName: "Gifty") == "GIFT")
        #expect(ProjectPrefix.suggest(forName: "SetlistHQ") == "SETHQ")
        #expect(ProjectPrefix.suggest(forName: "SetlistHQ-Mobile") == "SEHQM")
        #expect(ProjectPrefix.suggest(forName: "  ") == "PRJ")
        #expect(ProjectPrefix.suggest(forName: "Gifty", avoiding: ["GIFT"]) == "GIFT2")
        #expect(ProjectPrefix.suggest(forName: "Temp") == "TEMP2")
    }

    @Test func normalizeValidates() throws {
        #expect(try ProjectPrefix.normalize(" gift ") == "GIFT")
        for bad in ["", "1AB", "A-B", "TOOLONGPREFIX", "temp", "é"] {
            #expect(throws: ArcError.self) { try ProjectPrefix.normalize(bad) }
        }
    }

    @Test func projectsGetSuggestedPrefixesAndNumberIndependently() async throws {
        let store = try makeStore()
        let arc = try await store.createProject(name: "Arc")
        let gifty = try await store.createProject(name: "Gifty")
        #expect(try await store.ticketPrefixes() == [arc.id: "ARC", gifty.id: "GIFT"])
        #expect(try await store.task("One", in: arc).identifier == "ARC-1")
        #expect(try await store.task("Two", in: gifty).identifier == "GIFT-1")
        #expect(try await store.task("Three", in: arc).identifier == "ARC-2")
        #expect(try await store.resolveTicket("gift-1").title == "Two")
    }

    @Test func changingPrefixOnlyAffectsNewTickets() async throws {
        let store = try makeStore()
        let project = try await store.createProject(name: "Gifty")
        let old = try await store.task("Old", in: project)
        _ = try await store.updateProject(id: project.id, ticketPrefix: "gf")
        #expect(try await store.ticket(id: old.id).identifier == "GIFT-1")
        #expect(try await store.task("New", in: project).identifier == "GF-1")
        // Returning to a prefix continues after its highest number.
        try await store.setTicketPrefix(projectId: project.id, prefix: "GIFT")
        #expect(try await store.task("Newer", in: project).identifier == "GIFT-2")
        await #expect(throws: ArcError.self) { try await store.setTicketPrefix(projectId: project.id, prefix: "TEMP") }
    }

    @Test func movingCanRenumberIntoTheNewProject() async throws {
        let store = try makeStore()
        let arc = try await store.createProject(name: "Arc")
        let gifty = try await store.createProject(name: "Gifty")
        let ticket = try await store.task("Misfiled", in: arc)
        #expect(try await store.previewRenumber(ticketId: ticket.id, toProject: gifty.id) == "GIFT-1")

        let kept = try await store.updateTicket(id: ticket.id, TicketPatch(projectId: gifty.id))
        #expect(kept.identifier == "ARC-1" && kept.projectId == gifty.id)
        #expect(try await store.previewRenumber(ticketId: ticket.id, toProject: gifty.id) == nil)

        let moved = try await store.updateTicket(
            id: ticket.id, TicketPatch(projectId: arc.id, renumberOnMove: true))
        #expect(moved.identifier == "ARC-1")  // same prefix: nothing to renumber
        let renumbered = try await store.updateTicket(
            id: ticket.id, TicketPatch(projectId: gifty.id, renumberOnMove: true))
        #expect(renumbered.identifier == "GIFT-1")
        #expect(try await store.resolveTicket("GIFT-1").id == ticket.id)
        #expect(try await store.task("Next", in: gifty).identifier == "GIFT-2")
    }

    @Test func renumberedTicketsAnswerToTheirOldKeyAndRetireIt() async throws {
        let store = try makeStore()
        let arc = try await store.createProject(name: "Arc")
        let gifty = try await store.createProject(name: "Gifty")
        let first = try await store.task("First", in: gifty)
        let moved = try await store.updateTicket(id: first.id, TicketPatch(projectId: arc.id, renumberOnMove: true))
        #expect(moved.identifier == "ARC-1")
        let old = try await store.resolveTicket("GIFT-1")
        #expect(old.id == first.id && old.identifier == "ARC-1")
        // The retired key is not issued again.
        #expect(try await store.task("Second", in: gifty).identifier == "GIFT-2")
    }

    @Test func enrolledStoresWithoutReservedNumbersKeepTempKeysAndDoNotRenumberThem() async throws {
        let store = try makeStore()
        try await store.setSyncTrackerIDForTesting()
        let one = try await store.createProject(name: "Arc")
        let two = try await store.createProject(name: "Gifty")
        let ticket = try await store.task("Local", in: one)
        #expect(ticket.prefix == "TEMP")
        #expect(try await store.previewRenumber(ticketId: ticket.id, toProject: two.id) == nil)
        let moved = try await store.updateTicket(id: ticket.id, TicketPatch(projectId: two.id, renumberOnMove: true))
        #expect(moved.identifier == ticket.identifier)
    }
}
