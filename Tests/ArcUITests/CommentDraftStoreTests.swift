import Foundation
import Testing

@testable import ArcUI

@Suite struct CommentDraftStoreTests {
    private func makeStore() -> CommentDraftStore {
        let defaults = UserDefaults(suiteName: "CommentDraftStoreTests-\(UUID().uuidString)")!
        return CommentDraftStore(defaults: defaults)
    }

    @Test func roundTripsPerTicket() {
        let store = makeStore()
        store.save("first", ticketID: "a")
        store.save("second", ticketID: "b")
        #expect(store.load(ticketID: "a") == "first")
        #expect(store.load(ticketID: "b") == "second")
        #expect(store.load(ticketID: "c") == "")
    }

    @Test func blankTextClearsDraft() {
        let store = makeStore()
        store.save("text", ticketID: "a")
        store.save("  \n", ticketID: "a")
        #expect(store.load(ticketID: "a") == "")
    }
}
