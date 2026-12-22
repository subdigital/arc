import ArcCore
import Foundation
import Testing

@testable import ArcUI

@Suite struct TicketSearchRankingTests {
    /// Searches a fresh store the way the overlay does, then ranks.
    private func search(_ text: String, in store: ArcStore) async throws -> [TicketSearchRanking.Result] {
        let found = try await store.tickets(matching: TicketQuery(text: text, includeClosed: true, limit: 50))
        return TicketSearchRanking.rank(found, for: text)
    }

    @Test func bareNumberPutsTheExactTicketFirst() async throws {
        let store = try ArcStore(path: temporaryDatabasePath())
        let project = try await store.createProject(name: "Search", ticketPrefix: "ARC")
        var tickets: [Ticket] = []
        for number in 1...12 {
            tickets.append(try await store.createTicket(NewTicket(title: "Ticket \(number)", projectId: project.id)))
        }
        let twelve = tickets[11]

        let byNumber = try await search("12", in: store)
        #expect(byNumber.first?.id == twelve.id)
        #expect(byNumber.first?.match == .identifier)

        let byKey = try await search(twelve.identifier.lowercased(), in: store)
        #expect(byKey.first?.id == twelve.id)
    }

    @Test func titleMatchesOutrankDescriptionMatches() async throws {
        let store = try ArcStore(path: temporaryDatabasePath())
        let project = try await store.createProject(name: "Search", ticketPrefix: "ARC")
        let inDescription = try await store.createTicket(
            NewTicket(
                title: "Crash on launch",
                description: "Happens after the keyboard shortcut overlay opens.",
                projectId: project.id
            ))
        let inTitle = try await store.createTicket(NewTicket(title: "Overlay for search", projectId: project.id))

        let results = try await search("overlay", in: store)
        #expect(results.map(\.id) == [inTitle.id, inDescription.id])
        #expect(results[0].match == .title && results[0].snippet == nil)
        #expect(results[1].match == .description)
        #expect(results[1].snippet?.localizedCaseInsensitiveContains("overlay") == true)
    }

    @Test func snippetCollapsesWhitespaceAndMarksTrimmedEnds() {
        let text = String(repeating: "lead ", count: 40) + "the\n\nneedle here" + String(repeating: " tail", count: 40)
        let snippet = TicketSearchRanking.snippet(of: text, around: "NEEDLE")
        #expect(snippet?.hasPrefix("…") == true)
        #expect(snippet?.hasSuffix("…") == true)
        #expect(snippet?.contains("the needle here") == true)
        #expect(TicketSearchRanking.snippet(of: "short needle", around: "needle") == "short needle")
        #expect(TicketSearchRanking.snippet(of: "nothing", around: "needle") == nil)
    }
}
