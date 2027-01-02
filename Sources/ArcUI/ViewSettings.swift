import ArcCore
import Foundation

/// What the content area is showing; the key for per-entry view settings.
package enum Scope: Hashable, Sendable {
    case allTasks
    case waitingOnMe
    case project(String)
    case children(String)
    /// One milestone, across the project it belongs to.
    case milestone(String)
    /// A saved filter from the sidebar.
    case savedFilter(String)

    /// Whether rows should name their project (scopes that span projects).
    package var showsProject: Bool { 
        switch self {
        case .allTasks, .waitingOnMe, .savedFilter: true
        case .project, .children, .milestone: false
        }
    }

    package var storageKey: String {
        switch self {
        case .allTasks: "all"
        case .waitingOnMe: "waiting-on-me"
        case .project(let id): "project:\(id)"
        case .children(let id): "children:\(id)"
        case .milestone(let id): "milestone:\(id)"
        case .savedFilter(let id): "saved-filter:\(id)"
        }
    }
}

package enum TicketLayout: String, Codable, CaseIterable, Sendable {
    case list, board

    package var toggled: TicketLayout { self == .list ? .board : .list }
}

/// Layout and filters for one sidebar entry. Remembered across launches.
package struct ViewSettings: Codable, Equatable, Sendable {
    package var layout: TicketLayout = .list
    /// All Tasks only: restrict to these projects (empty = every active project).
    package var projectFilter: Set<String> = []
    package var parentFilter: String?
    package var labelFilter: Set<String> = []
    package var milestoneFilter: String?
    package var priorityFilter: Set<Int> = []
    package var statusFilter: Set<TicketStatus> = []
    package var showSubtasks = true
    /// Board only: whether the Canceled column is shown.
    package var showCanceled = false
    /// List groups the user has collapsed. Done and Canceled start collapsed.
    package var collapsedStatuses: Set<TicketStatus> = [.done, .canceled]

    package var hasActiveFilters: Bool {
        !projectFilter.isEmpty || parentFilter != nil || !labelFilter.isEmpty || milestoneFilter != nil
            || !priorityFilter.isEmpty || !statusFilter.isEmpty || !showSubtasks
    }

    package init(
        layout: TicketLayout = .list, projectFilter: Set<String> = [], parentFilter: String? = nil,
        labelFilter: Set<String> = [], milestoneFilter: String? = nil, priorityFilter: Set<Int> = [],
        statusFilter: Set<TicketStatus> = [], showSubtasks: Bool = true, showCanceled: Bool = false,
        collapsedStatuses: Set<TicketStatus> = [.done, .canceled]
    ) {
        self.statusFilter = statusFilter
        self.layout = layout
        self.projectFilter = projectFilter
        self.parentFilter = parentFilter
        self.labelFilter = labelFilter
        self.milestoneFilter = milestoneFilter
        self.priorityFilter = priorityFilter
        self.showSubtasks = showSubtasks
        self.showCanceled = showCanceled
        self.collapsedStatuses = collapsedStatuses
    }

    /// Settings saved before a field existed decode with that field's default.
    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ViewSettings()
        layout = try container.decodeIfPresent(TicketLayout.self, forKey: .layout) ?? defaults.layout
        projectFilter = try container.decodeIfPresent(Set<String>.self, forKey: .projectFilter) ?? []
        parentFilter = try container.decodeIfPresent(String.self, forKey: .parentFilter)
        labelFilter = try container.decodeIfPresent(Set<String>.self, forKey: .labelFilter) ?? []
        milestoneFilter = try container.decodeIfPresent(String.self, forKey: .milestoneFilter)
        priorityFilter = try container.decodeIfPresent(Set<Int>.self, forKey: .priorityFilter) ?? []
        statusFilter = try container.decodeIfPresent(Set<TicketStatus>.self, forKey: .statusFilter) ?? []
        showSubtasks = try container.decodeIfPresent(Bool.self, forKey: .showSubtasks) ?? true
        showCanceled = try container.decodeIfPresent(Bool.self, forKey: .showCanceled) ?? false
        collapsedStatuses =
            try container.decodeIfPresent(Set<TicketStatus>.self, forKey: .collapsedStatuses)
            ?? defaults.collapsedStatuses
    }
}

/// Persists `ViewSettings` per scope as one JSON dictionary in `UserDefaults`.
package struct ViewSettingsStore {
    package let defaults: UserDefaults
    package let key: String

    package init(defaults: UserDefaults = .standard, key: String = "arc.viewSettings.v1") {
        self.defaults = defaults
        self.key = key
    }

    /// A store for another window, seeded with a copy of this one's settings so it starts out looking the same
    /// but changes afterwards stay in that window.
    package func windowLocal(id: String) -> ViewSettingsStore {
        let local = ViewSettingsStore(defaults: defaults, key: "\(key).window.\(id)")
        if defaults.data(forKey: local.key) == nil, let data = defaults.data(forKey: key) {
            defaults.set(data, forKey: local.key)
        }
        return local
    }

    private func load() -> [String: ViewSettings] {
        guard let data = defaults.data(forKey: key),
            let decoded = try? JSONDecoder().decode([String: ViewSettings].self, from: data)
        else { return [:] }
        return decoded
    }

    package func settings(for scope: Scope) -> ViewSettings {
        load()[scope.storageKey] ?? ViewSettings()
    }

    package func save(_ settings: ViewSettings, for scope: Scope) {
        var all = load()
        all[scope.storageKey] = settings
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }
}
