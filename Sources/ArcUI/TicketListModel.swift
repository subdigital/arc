import ArcCore
import Foundation
import Observation

package struct TicketRowItem: Identifiable, Equatable {
    package var summary: TicketSummary
    /// How many ancestors are shown above this row (0 = top level).
    package var depth: Int

    package var isNested: Bool { depth > 0 }

    package var id: String { summary.id }

    package init(summary: TicketSummary, depth: Int) {
        self.summary = summary
        self.depth = depth
    }
}

package struct StatusGroup: Identifiable, Equatable {
    package var status: TicketStatus
    package var rows: [TicketRowItem]

    package var id: TicketStatus { status }
    package var count: Int { rows.count }

    package init(status: TicketStatus, rows: [TicketRowItem]) {
        self.status = status
        self.rows = rows
    }
}

package struct BoardColumn: Identifiable, Equatable {
    package var status: TicketStatus
    package var cards: [TicketSummary]

    package var id: TicketStatus { status }

    package init(status: TicketStatus, cards: [TicketSummary]) {
        self.status = status
        self.cards = cards
    }
}

/// Fetches and arranges the tickets for one scope (All Tasks, a project, or the children of a ticket).
@MainActor
@Observable
package final class TicketListModel {
    package let scope: Scope
    private let store: ArcStore
    private let settingsStore: ViewSettingsStore

    package var settings: ViewSettings {
        didSet {
            guard settings != oldValue else { return }
            settingsStore.save(settings, for: scope)
        }
    }

    package private(set) var tickets: [TicketSummary] = []
    /// Tickets with children that a user can filter by within this scope.
    package private(set) var availableParents: [Ticket] = []
    package private(set) var availableLabels: [TicketLabel] = []
    /// Milestones of the project being viewed (project scope only).
    package private(set) var availableMilestones: [Milestone] = []
    /// Not-yet-closed ticket counts per milestone id (project scope only).
    package private(set) var openMilestoneCounts: [String: Int] = [:]
    package private(set) var hasLoaded = false

    /// With a `savedFilter`, its criteria replace the remembered filters: the saved filter is the source of truth.
    package init(
        scope: Scope, store: ArcStore, settingsStore: ViewSettingsStore, savedFilter: SavedFilter? = nil
    ) {
        self.scope = scope
        self.store = store
        self.settingsStore = settingsStore
        let remembered = settingsStore.settings(for: scope)
        self.settings = savedFilter?.applying(to: remembered) ?? remembered
    }

    // MARK: Query

    /// The store query for a scope plus its filters. Pure, so it can be tested directly.
    package nonisolated static func query(for scope: Scope, settings: ViewSettings) -> TicketQuery {
        var query = TicketQuery(includeClosed: true)
        switch scope {
        case .allTasks, .savedFilter:
            query.projectIds = settings.projectFilter
        case .waitingOnMe:
            query.projectIds = settings.projectFilter
            query.waitingOn = .user
        case .project(let id):
            query.projectIds = [id]
        case .children(let id):
            query.parentId = id
        case .milestone(let id):
            query.milestoneId = id
        }
        if !settings.showSubtasks {
            if case .children = scope {} else { query.topLevelOnly = true }
        }
        if case .children = scope {
        } else {
            query.parentId = settings.parentFilter
        }
        query.priorities = Set(settings.priorityFilter.compactMap(TicketPriority.init(rawValue:)))
        query.labelIds = settings.labelFilter
        query.statuses = settings.statusFilter
        if case .project = scope { query.milestoneId = settings.milestoneFilter }
        return query
    }

    package func reload() async {
        do {
            let query = Self.query(for: scope, settings: settings)
            tickets = try await store.tickets(matching: query)

            var parentQuery = TicketQuery(includeClosed: true)
            switch scope {
            case .allTasks, .savedFilter: parentQuery.projectIds = settings.projectFilter
            case .waitingOnMe:
                parentQuery.projectIds = settings.projectFilter
                parentQuery.waitingOn = .user
            case .project(let id): parentQuery.projectIds = [id]
            case .children: break
            case .milestone(let id):
                if let milestone = try? await store.milestone(id: id) { parentQuery.projectIds = [milestone.projectId] }
            }
            let scopeTickets = try await store.tickets(matching: parentQuery)
            availableParents = scopeTickets.filter { $0.childCount > 0 }.map(\.ticket)
            openMilestoneCounts = Self.openCounts(by: scopeTickets)
            availableLabels = try await store.labels()
            if case .project(let id) = scope { availableMilestones = try await store.milestones(projectId: id) }
            hasLoaded = true
        } catch {
            // Keep showing the last good data; the next change tick retries.
        }
    }

    /// Number of tickets still open (not Done or Canceled) per milestone id.
    package nonisolated static func openCounts(by summaries: [TicketSummary]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for summary in summaries where summary.ticket.status.isOpen {
            if let id = summary.ticket.milestoneId { counts[id, default: 0] += 1 }
        }
        return counts
    }

    // MARK: Arrangement

    /// Status groups for the list view: workflow-active first, empty groups hidden.
    package var listGroups: [StatusGroup] {
        let byStatus = Dictionary(grouping: tickets, by: { $0.ticket.status })
        return TicketStatus.listOrder.compactMap { status in
            guard let members = byStatus[status], !members.isEmpty else { return nil }
            return StatusGroup(status: status, rows: Self.nest(members))
        }
    }

    /// Children directly follow their parent when the parent is in the same group, at any depth.
    package nonisolated static func nest(_ members: [TicketSummary]) -> [TicketRowItem] {
        let ids = Set(members.map(\.ticket.id))
        var childrenByParent: [String: [TicketSummary]] = [:]
        for member in members {
            if let parent = member.ticket.parentId, ids.contains(parent) {
                childrenByParent[parent, default: []].append(member)
            }
        }
        var rows: [TicketRowItem] = []
        func append(_ member: TicketSummary, depth: Int) {
            rows.append(TicketRowItem(summary: member, depth: depth))
            for child in childrenByParent[member.ticket.id] ?? [] { append(child, depth: depth + 1) }
        }
        for member in members {
            if let parent = member.ticket.parentId, ids.contains(parent) { continue }
            append(member, depth: 0)
        }
        return rows
    }

    package var boardColumns: [BoardColumn] {
        let byStatus = Dictionary(grouping: tickets, by: { $0.ticket.status })
        return TicketStatus.boardOrder
            .filter { $0 != .canceled || settings.showCanceled }
            .map { BoardColumn(status: $0, cards: byStatus[$0] ?? []) }
    }

    package func isCollapsed(_ status: TicketStatus) -> Bool { settings.collapsedStatuses.contains(status) }

    package func toggleCollapsed(_ status: TicketStatus) {
        if settings.collapsedStatuses.contains(status) {
            settings.collapsedStatuses.remove(status)
        } else {
            settings.collapsedStatuses.insert(status)
        }
    }

    // MARK: Keyboard navigation

    /// Ticket ids in the order arrow keys / J / K walk them.
    package var navigationOrder: [String] {
        switch settings.layout {
        case .list:
            listGroups.filter { !isCollapsed($0.status) }.flatMap { $0.rows.map(\.id) }
        case .board:
            boardColumns.flatMap { $0.cards.map(\.id) }
        }
    }

    package func neighbor(of id: String?, offset: Int) -> String? {
        let order = navigationOrder
        guard !order.isEmpty else { return nil }
        guard let id, let index = order.firstIndex(of: id) else { return offset >= 0 ? order.first : order.last }
        return order[min(max(index + offset, 0), order.count - 1)]
    }

    /// Board: the card in the adjacent column at the same height (clamped).
    package func boardNeighbor(of id: String?, columnOffset: Int) -> String? {
        let columns = boardColumns
        guard let id,
            let columnIndex = columns.firstIndex(where: { $0.cards.contains { $0.id == id } }),
            let row = columns[columnIndex].cards.firstIndex(where: { $0.id == id })
        else { return neighbor(of: id, offset: 1) }
        var target = columnIndex + columnOffset
        while columns.indices.contains(target) {
            let cards = columns[target].cards
            if !cards.isEmpty { return cards[min(row, cards.count - 1)].id }
            target += columnOffset
        }
        return id
    }

    package func summary(id: String) -> TicketSummary? { tickets.first { $0.id == id } }
}
