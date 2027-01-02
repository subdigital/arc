import ArcCore
import Foundation
import Testing

@testable import ArcUI

@MainActor
@Suite struct SavedFilterTests {
    private func model() throws -> (AppModel, UserDefaults) {
        let defaults = UserDefaults(suiteName: "arc-saved-\(UUID().uuidString)")!
        let app = AppModel(
            store: try ArcStore(path: temporaryDatabasePath()),
            settingsStore: ViewSettingsStore(defaults: defaults),
            ticketDraftStore: TicketDraftStore(defaults: defaults),
            savedFilterStore: SavedFilterStore(defaults: defaults))
        return (app, defaults)
    }

    @Test func savingCapturesTheListFiltersAndSelectsIt() throws {
        let (app, _) = try model()
        let settings = ViewSettings(
            projectFilter: ["p1"], labelFilter: ["l1"], priorityFilter: [2], statusFilter: [.todo, .inProgress])
        let filter = try #require(app.saveFilter(named: "  Urgent  ", from: settings, scope: .allTasks))
        #expect(filter.name == "Urgent")
        #expect(filter.projectIDs == ["p1"] && filter.labelIDs == ["l1"])
        #expect(filter.statuses == [.todo, .inProgress] && filter.priorities == [2])
        #expect(app.savedFilters == [filter])
        #expect(app.selection == .savedFilter(filter.id))
        #expect(app.saveFilter(named: "   ", from: settings, scope: .allTasks) == nil)
    }

    @Test func savingFromAProjectIncludesThatProject() throws {
        let (app, _) = try model()
        let filter = try #require(
            app.saveFilter(named: "Bugs", from: ViewSettings(labelFilter: ["bug"]), scope: .project("p9")))
        #expect(filter.projectIDs == ["p9"])
    }

    @Test func savedFiltersPersistAcrossModelsAndDeleteFallsBackToAllTasks() throws {
        let (app, defaults) = try model()
        let filter = try #require(app.saveFilter(named: "Mine", from: ViewSettings(statusFilter: [.backlog]), scope: .allTasks))
        #expect(SavedFilterStore(defaults: defaults).load() == [filter])

        app.deleteSavedFilter(id: filter.id)
        #expect(app.savedFilters.isEmpty)
        #expect(SavedFilterStore(defaults: defaults).load().isEmpty)
        #expect(app.selection == .allTasks)
    }

    @Test func editingTheFilterBarUpdatesTheSavedFilter() throws {
        let (app, _) = try model()
        let filter = try #require(app.saveFilter(named: "Mine", from: ViewSettings(labelFilter: ["a"]), scope: .allTasks))
        app.updateSavedFilter(id: filter.id, from: ViewSettings(labelFilter: ["a", "b"], statusFilter: [.done]))
        #expect(app.savedFilter(id: filter.id)?.labelIDs == ["a", "b"])
        #expect(app.savedFilter(id: filter.id)?.statuses == [.done])
    }

    @Test func listQueryUsesTheSavedCriteria() {
        let filter = SavedFilter(
            name: "F", projectIDs: ["p"], labelIDs: ["l"], statuses: [.inReview], priorities: [1])
        let settings = filter.applying(to: ViewSettings())
        let query = TicketListModel.query(for: .savedFilter(filter.id), settings: settings)
        #expect(query.projectIds == ["p"] && query.labelIds == ["l"])
        #expect(query.statuses == [.inReview] && query.priorities == [.urgent])
    }

    @Test func statusFilterNarrowsTickets() async throws {
        let (app, _) = try model()
        let project = try await app.store.createProject(name: "Arc")
        _ = try await app.store.createTicket(NewTicket(title: "Todo one", projectId: project.id, status: .todo))
        _ = try await app.store.createTicket(NewTicket(title: "Backlog one", projectId: project.id, status: .backlog))
        let filter = SavedFilter(name: "F", projectIDs: [project.id], statuses: [.backlog])
        let list = TicketListModel(
            scope: .savedFilter(filter.id), store: app.store, settingsStore: app.settingsStore, savedFilter: filter)
        await list.reload()
        #expect(list.tickets.map(\.ticket.title) == ["Backlog one"])
    }

    @Test func newTicketsInheritTheFilter() throws {
        let filter = SavedFilter(
            name: "F", projectIDs: ["p"], labelIDs: ["b", "a"], statuses: [.inProgress, .backlog], priorities: [3])
        let request = CreationRequest(filter: filter)
        #expect(request.projectID == "p")
        #expect(request.labelIDs == ["a", "b"])
        #expect(request.status == .backlog)
        #expect(request.priority == TicketPriority(rawValue: 3))

        let broad = CreationRequest(filter: SavedFilter(name: "G", projectIDs: ["p", "q"], priorities: [1, 2]))
        #expect(broad.projectID == nil && broad.labelIDs.isEmpty)
        #expect(broad.status == .todo && broad.priority == .none)
    }

    @Test func newTicketRequestFollowsTheSelection() throws {
        let (app, _) = try model()
        let filter = try #require(
            app.saveFilter(named: "F", from: ViewSettings(labelFilter: ["x"], statusFilter: [.backlog]), scope: .allTasks))
        #expect(app.newTicketRequest().labelIDs == ["x"])
        app.selection = .project("p")
        #expect(app.newTicketRequest().projectID == "p" && app.newTicketRequest().labelIDs.isEmpty)
        app.selection = .allTasks
        #expect(app.newTicketRequest().projectID == nil)
        _ = filter
    }

    @Test func viewSettingsSavedBeforeStatusFilterStillDecode() throws {
        let old = #"{"layout":"board","projectFilter":[],"labelFilter":["a"],"priorityFilter":[],"showSubtasks":false}"#
        let settings = try JSONDecoder().decode(ViewSettings.self, from: Data(old.utf8))
        #expect(settings.layout == .board && settings.labelFilter == ["a"])
        #expect(settings.statusFilter.isEmpty && !settings.showSubtasks && !settings.showCanceled)
    }
}
