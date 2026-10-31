import ArcCore
import Foundation

struct TicketDraft: Codable, Equatable {
    var title: String
    var details: String
    var pendingPastedImages: [PendingPastedImage]
    var projectID: String?
    var parentID: String?
    var status: TicketStatus
    var priority: TicketPriority
    var createMore: Bool
}

struct TicketDraftStore {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "arc.ticketDraft.v1") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> TicketDraft? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TicketDraft.self, from: data)
    }

    func save(_ draft: TicketDraft) {
        guard let data = try? JSONEncoder().encode(draft) else { return }
        defaults.set(data, forKey: key)
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }
}
