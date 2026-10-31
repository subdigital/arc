import ArcCore
import Foundation
import Testing
@testable import ArcApp

@Suite struct TicketDraftStoreTests {
    @Test func roundTripsAndClearsDraftIncludingPastedImages() {
        let defaults = UserDefaults(suiteName: "arc-draft-\(UUID().uuidString)")!
        let store = TicketDraftStore(defaults: defaults)
        let draft = TicketDraft(
            title: "Draft title",
            details: "Description with an image",
            pendingPastedImages: [
                PendingPastedImage(
                    id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
                    image: PastedImage(data: Data([1, 2, 3]), filename: "image.png")
                )
            ],
            projectID: "project",
            parentID: "parent",
            status: .inProgress,
            priority: .high,
            createMore: true
        )

        store.save(draft)
        #expect(store.load() == draft)

        store.clear()
        #expect(store.load() == nil)
    }
}
