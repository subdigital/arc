import ArcCore
import Foundation

package struct TicketDraft: Codable, Equatable {
    package var title: String
    package var details: String
    package var pendingPastedImages: [PendingPastedImage]
    package var projectID: String?
    package var parentID: String?
    package var status: TicketStatus
    package var priority: TicketPriority
    package var createMore: Bool

    package init(
        title: String, details: String, pendingPastedImages: [PendingPastedImage], projectID: String? = nil,
        parentID: String? = nil, status: TicketStatus, priority: TicketPriority, createMore: Bool
    ) {
        self.title = title
        self.details = details
        self.pendingPastedImages = pendingPastedImages
        self.projectID = projectID
        self.parentID = parentID
        self.status = status
        self.priority = priority
        self.createMore = createMore
    }
}

package struct TicketDraftStore {
    private let defaults: UserDefaults
    private let key: String

    package init(defaults: UserDefaults = .standard, key: String = "arc.ticketDraft.v1") {
        self.defaults = defaults
        self.key = key
    }

    package func load() -> TicketDraft? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TicketDraft.self, from: data)
    }

    package func save(_ draft: TicketDraft) {
        guard let data = try? JSONEncoder().encode(draft) else { return }
        defaults.set(data, forKey: key)
    }

    package func clear() {
        defaults.removeObject(forKey: key)
    }
}
