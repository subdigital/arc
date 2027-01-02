import ArcCore
import Foundation

/// A named set of filters that shows up in the sidebar under "Saved Filters".
package struct SavedFilter: Codable, Equatable, Identifiable, Sendable {
    package var id: String
    package var name: String
    package var projectIDs: Set<String>
    package var labelIDs: Set<String>
    package var statuses: Set<TicketStatus>
    package var priorities: Set<Int>

    package init(
        id: String = UUID().uuidString, name: String, projectIDs: Set<String> = [], labelIDs: Set<String> = [],
        statuses: Set<TicketStatus> = [], priorities: Set<Int> = []
    ) {
        self.id = id
        self.name = name
        self.projectIDs = projectIDs
        self.labelIDs = labelIDs
        self.statuses = statuses
        self.priorities = priorities
    }

    /// A filter made from the filters currently set on a list. `projectID` is the project being viewed, if any.
    package init(name: String, settings: ViewSettings, projectID: String? = nil) {
        self.init(
            name: name, projectIDs: settings.projectFilter.union(projectID.map { [$0] } ?? []),
            labelIDs: settings.labelFilter, statuses: settings.statusFilter, priorities: settings.priorityFilter)
    }

    /// Copies the filter's criteria into list settings (the scope's other settings are kept).
    package func applying(to settings: ViewSettings) -> ViewSettings {
        var settings = settings
        settings.projectFilter = projectIDs
        settings.labelFilter = labelIDs
        settings.statusFilter = statuses
        settings.priorityFilter = priorities
        return settings
    }

    /// Takes the criteria back from list settings, after the filter bar changed them.
    package mutating func update(from settings: ViewSettings) {
        projectIDs = settings.projectFilter
        labelIDs = settings.labelFilter
        statuses = settings.statusFilter
        priorities = settings.priorityFilter
    }

    /// What a ticket created while this filter is showing starts out with.
    /// A single project or priority is inherited; with several statuses the earliest in the workflow is used.
    package var creationDefaults: (
        projectID: String?, labelIDs: [String], status: TicketStatus, priority: TicketPriority
    ) {
        (
            projectID: projectIDs.count == 1 ? projectIDs.first : nil,
            labelIDs: labelIDs.sorted(),
            status: TicketStatus.allCases.first { statuses.contains($0) } ?? .todo,
            priority: priorities.count == 1 ? priorities.first.flatMap(TicketPriority.init(rawValue:)) ?? .none : .none
        )
    }
}

/// Persists saved filters as one JSON array in `UserDefaults`. They are kept on this Mac, like view settings.
package struct SavedFilterStore {
    package let defaults: UserDefaults
    package let key: String

    package init(defaults: UserDefaults = .standard, key: String = "arc.savedFilters.v1") {
        self.defaults = defaults
        self.key = key
    }

    package func load() -> [SavedFilter] {
        guard let data = defaults.data(forKey: key), let decoded = try? JSONDecoder().decode([SavedFilter].self, from: data)
        else { return [] }
        return decoded
    }

    package func save(_ filters: [SavedFilter]) {
        if let data = try? JSONEncoder().encode(filters) { defaults.set(data, forKey: key) }
    }
}
