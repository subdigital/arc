import Testing

@testable import ArcUI

@Suite struct SideBySideRoutesTests {
    @Test func splitsAtTheFirstTicket() {
        let path: [Route] = [.children("p"), .ticket("t1"), .ticket("t2")]
        #expect(path.listRoutes == [.children("p")])
        #expect(path.ticketRoutes == [.ticket("t1"), .ticket("t2")])
    }

    @Test func aPathWithoutATicketIsAllList() {
        let path: [Route] = [.children("p")]
        #expect(path.listRoutes == [.children("p")])
        #expect(path.ticketRoutes.isEmpty)
        #expect([Route]().listRoutes.isEmpty)
    }

    @Test func openingATicketFromTheListReplacesTheOpenOne() {
        let path: [Route] = [.ticket("t1"), .ticket("t2")]
        #expect(path.replacingListRoutes(with: [.ticket("t3")]) == [.ticket("t3")])
    }

    @Test func anUnchangedListKeepsTheOpenTicket() {
        let path: [Route] = [.children("p"), .ticket("t1")]
        #expect(path.replacingListRoutes(with: [.children("p")]) == path)
    }

    @Test func poppingTheListClosesTheTicket() {
        let path: [Route] = [.children("p"), .ticket("t1")]
        #expect(path.replacingListRoutes(with: []) == [])
    }

    @Test func theTicketColumnPushesAndPopsAboveTheOpenTicket() {
        let path: [Route] = [.children("p"), .ticket("t1")]
        let pushed = path.replacingTicketStack(with: [.ticket("t2")])
        #expect(pushed == [.children("p"), .ticket("t1"), .ticket("t2")])
        #expect(pushed.replacingTicketStack(with: []) == path)
        #expect([Route.children("p")].replacingTicketStack(with: [.ticket("t2")]) == [.children("p")])
    }
}
