#if os(iOS)
    import ArcCore
    import ArcSync
    import ArcUI
    import SwiftUI

    /// One scope's tickets as a status-grouped list or a board, with filters and search (tasks 5.2–5.6).
    struct TicketListScreen: View {
        @Environment(AppModel.self) private var app
        let scope: Scope
        let title: String
        @State private var list: TicketListModel?
        @State private var searchText = ""
        @State private var searchResults: [TicketSummary] = []

        var body: some View {
            Group {
                if let list {
                    ScopeContent(list: list, scope: scope, searchText: searchText, searchResults: searchResults)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Theme.bgContent)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search tickets")
            .toolbar {
                if let list {
                    ToolbarItem(placement: .topBarTrailing) { FilterMenu(list: list, scope: scope) }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            list.settings.layout = list.settings.layout.toggled
                        } label: {
                            Image(systemName: list.settings.layout == .list ? "rectangle.split.3x1" : "list.bullet")
                        }
                        .accessibilityLabel(list.settings.layout == .list ? "Show Board" : "Show List")
                        .accessibilityIdentifier("layoutToggle")
                    }
                }
                ToolbarItem(placement: .bottomBar) { Spacer() }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        app.creation = creationRequest
                    } label: {
                        Label("New Ticket", systemImage: "square.and.pencil")
                    }
                    .accessibilityIdentifier("newTicket")
                }
            }
            .task {
                if list == nil {
                    list = TicketListModel(scope: scope, store: app.store, settingsStore: app.settingsStore)
                }
            }
            .task(id: ReloadKey(generation: app.feed.generation, settings: list?.settings)) { await list?.reload() }
            .task(id: SearchKey(text: searchText, generation: app.feed.generation)) { await search() }
            .refreshable {
                app.trackerSync?.retry()
                await list?.reload()
            }
        }

        private var creationRequest: CreationRequest {
            switch scope {
            case .allTasks, .waitingOnMe, .savedFilter: CreationRequest()
            case .project(let id): CreationRequest(projectID: id)
            case .children(let id): CreationRequest(parentID: id)
            case .milestone: CreationRequest()
            }
        }

        private func search() async {
            let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let list else {
                searchResults = []
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            var query = TicketListModel.query(for: scope, settings: list.settings)
            query.text = text
            query.topLevelOnly = false
            if case .children = scope {} else { query.parentId = nil }
            let found = (try? await app.store.tickets(matching: query)) ?? []
            guard !Task.isCancelled else { return }
            searchResults = MobileSearch.rank(found, for: text)
        }
    }

    private struct ReloadKey: Equatable {
        var generation: Int
        var settings: ViewSettings?
    }

    private struct SearchKey: Equatable {
        var text: String
        var generation: Int
    }

    enum MobileSearch {
        /// Exact identifier matches first, then the store's order.
        static func rank(_ tickets: [TicketSummary], for text: String) -> [TicketSummary] {
            let needle = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let exact = tickets.filter { $0.ticket.identifier.uppercased() == needle }
            return exact + tickets.filter { $0.ticket.identifier.uppercased() != needle }
        }
    }

    private struct ScopeContent: View {
        @Environment(AppModel.self) private var app
        @Environment(\.isSearching) private var isSearching
        let list: TicketListModel
        let scope: Scope
        let searchText: String
        let searchResults: [TicketSummary]

        var body: some View {
            if isSearching, !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                if searchResults.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List(searchResults) { summary in
                        TicketRowLink(summary: summary, depth: 0, showsProject: showsProject)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            } else if list.hasLoaded, list.tickets.isEmpty {
                ContentUnavailableView {
                    Label(list.settings.hasActiveFilters ? "No Matching Tickets" : "No Tickets", systemImage: "tray")
                } description: {
                    Text(emptyDescription)
                } actions: {
                    if list.settings.hasActiveFilters {
                        Button("Clear Filters") { list.settings.clearFilters() }
                    }
                }
            } else if list.settings.layout == .board {
                BoardView(list: list, showsProject: showsProject)
            } else {
                GroupedList(list: list, showsProject: showsProject)
            }
        }

        private var showsProject: Bool {
            scope.showsProject
        }

        private var emptyDescription: String {
            if list.settings.hasActiveFilters { return "No tickets match the current filters." }
            if let progress = app.trackerSync?.progress?.label { return progress }
            return "Tap New Ticket to add one."
        }
    }

    private struct GroupedList: View {
        let list: TicketListModel
        let showsProject: Bool

        var body: some View {
            List {
                ForEach(list.listGroups) { group in
                    let collapsed = list.isCollapsed(group.status)
                    Section {
                        if !collapsed {
                            ForEach(group.rows) { row in
                                TicketRowLink(summary: row.summary, depth: row.depth, showsProject: showsProject)
                            }
                        }
                    } header: {
                        Button {
                            withAnimation { list.toggleCollapsed(group.status) }
                        } label: {
                            HStack(spacing: 6) {
                                StatusGlyph(status: group.status)
                                Text(group.status.displayName)
                                Text("\(group.count)").foregroundStyle(Theme.textTertiary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .font(Theme.headerFont)
                            .foregroundStyle(Theme.textSecondary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(Text(collapsed ? "Collapsed" : "Expanded"))
                        .accessibilityIdentifier("group.\(group.status.rawValue)")
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    /// A list row that opens the ticket, with the shared context menu and swipe actions.
    struct TicketRowLink: View {
        @Environment(AppModel.self) private var app
        let summary: TicketSummary
        let depth: Int
        let showsProject: Bool

        var body: some View {
            NavigationLink(value: Route.ticket(summary.id)) {
                TicketRowContent(summary: summary, showsProject: showsProject)
                    .padding(.leading, CGFloat(min(depth, 4)) * 16)
            }
            .listRowBackground(Theme.bgContent)
            .contextMenu { TicketActions(ticket: summary.ticket) }
            .swipeActions(edge: .leading) {
                if summary.ticket.status != .done {
                    Button {
                        Task { await app.setStatus(.done, for: summary.id) }
                    } label: {
                        Label("Done", systemImage: "checkmark")
                    }
                    .tint(Theme.accent)
                }
            }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                    app.pendingDeletionIDs = [summary.id]
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                Button {
                    let waiting: WaitingOn? = summary.ticket.waitingOn == .user ? nil : .user
                    Task { await app.setWaitingOn(waiting, for: [summary.id]) }
                } label: {
                    Label(
                        summary.ticket.waitingOn == .user ? "Not Waiting" : "Waiting on Me",
                        systemImage: "person.crop.circle.badge.clock")
                }
                .tint(Theme.urgent)
            }
            .accessibilityIdentifier("ticket.\(summary.ticket.identifier)")
        }
    }

    struct TicketRowContent: View {
        let summary: TicketSummary
        let showsProject: Bool

        var body: some View {
            let ticket = summary.ticket
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                PriorityGlyph(priority: ticket.priority)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                StatusGlyph(status: ticket.status)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                VStack(alignment: .leading, spacing: 2) {
                    Text(ticket.title)
                        .font(Theme.rowFont)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        TicketNumber(ticket.identifier).monospacedDigit()
                        if showsProject { Text(summary.projectName) }
                        if summary.childCount > 0 {
                            Label("\(summary.childrenDone)/\(summary.childCount)", systemImage: "list.bullet.indent")
                                .labelStyle(.titleAndIcon)
                        }
                        if summary.isBlocked {
                            Image(systemName: "nosign").foregroundStyle(Theme.urgent).accessibilityLabel("Blocked")
                        }
                        ForEach(summary.labels.prefix(2)) { label in
                            Text(label.name)
                                .padding(.horizontal, 5)
                                .background(Color(hexString: label.color).opacity(0.25), in: Capsule())
                        }
                    }
                    .font(Theme.metaFont)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                if ticket.waitingOn == .user {
                    Image(systemName: "person.crop.circle.badge.clock")
                        .foregroundStyle(Theme.urgent)
                        .accessibilityLabel("Waiting on you")
                }
            }
            .frame(minHeight: Theme.rowHeight)
            .accessibilityElement(children: .combine)
        }
    }

    /// Status columns as swipeable pages. The chips above them switch columns, and dropping a card on a chip
    /// moves it to that status (task 5.3).
    private struct BoardView: View {
        @Environment(AppModel.self) private var app
        let list: TicketListModel
        let showsProject: Bool
        @State private var page: TicketStatus?
        @State private var targetedStatus: TicketStatus?

        var body: some View {
            let columns = list.boardColumns
            let current =
                page.flatMap { status in columns.first { $0.status == status }?.status } ?? firstBusyColumn(columns)
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(columns) { column in
                        chip(column, isCurrent: column.status == current)
                    }
                }
                .padding(.horizontal, 12)
                TabView(selection: Binding(get: { current }, set: { page = $0 })) {
                    ForEach(columns) { column in
                        columnView(column).tag(column.status)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
            .padding(.top, 8)
        }

        private func firstBusyColumn(_ columns: [BoardColumn]) -> TicketStatus {
            (columns.first { $0.status == .inProgress && !$0.cards.isEmpty } ?? columns.first { !$0.cards.isEmpty }
                ?? columns.first)?.status ?? .todo
        }

        private func chip(_ column: BoardColumn, isCurrent: Bool) -> some View {
            Button {
                withAnimation { page = column.status }
            } label: {
                HStack(spacing: 4) {
                    StatusGlyph(status: column.status, size: 13)
                    Text("\(column.cards.count)").monospacedDigit()
                }
                .font(Theme.metaFont)
                .foregroundStyle(isCurrent ? Theme.textPrimary : Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(
                    Capsule().fill(
                        targetedStatus == column.status
                            ? Theme.accent.opacity(0.4)
                            : isCurrent ? Theme.bgSelected : Theme.bgElevated)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(column.status.displayName), \(column.cards.count)")
            .accessibilityIdentifier("column.\(column.status.rawValue)")
            .dropDestination(for: String.self) { ids, _ in
                let moving = ids.filter { id in list.summary(id: id)?.ticket.status != column.status }
                guard !moving.isEmpty else { return false }
                Task { await app.bulkUpdate(moving, TicketPatch(status: column.status), done: "Moved") }
                return true
            } isTargeted: { targeted in
                if targeted {
                    targetedStatus = column.status
                } else if targetedStatus == column.status {
                    targetedStatus = nil
                }
            }
        }

        private func columnView(_ column: BoardColumn) -> some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        StatusGlyph(status: column.status)
                        Text(column.status.displayName)
                        Text("\(column.cards.count)").foregroundStyle(Theme.textTertiary)
                    }
                    .font(Theme.headerFont)
                    .foregroundStyle(Theme.textSecondary)
                    if column.cards.isEmpty {
                        Text("No tickets").font(Theme.metaFont).foregroundStyle(Theme.textTertiary).padding(
                            .vertical, 12)
                    }
                    LazyVStack(spacing: 8) {
                        ForEach(column.cards) { summary in
                            NavigationLink(value: Route.ticket(summary.id)) {
                                BoardCard(summary: summary, showsProject: showsProject)
                            }
                            .buttonStyle(.plain)
                            .draggable(summary.id)
                            .contextMenu { TicketActions(ticket: summary.ticket) }
                            .accessibilityIdentifier("card.\(summary.ticket.identifier)")
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 80)
            }
        }
    }

    private struct BoardCard: View {
        let summary: TicketSummary
        let showsProject: Bool

        var body: some View {
            let ticket = summary.ticket
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TicketNumber(ticket.identifier).monospacedDigit()
                    if showsProject { Text(summary.projectName).lineLimit(1) }
                    Spacer()
                    if ticket.waitingOn == .user {
                        Image(systemName: "person.crop.circle.badge.clock").foregroundStyle(Theme.urgent)
                    }
                }
                .font(Theme.metaFont)
                .foregroundStyle(Theme.textTertiary)
                Text(ticket.title)
                    .font(Theme.rowFont)
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                HStack(spacing: 8) {
                    PriorityGlyph(priority: ticket.priority)
                    if summary.childCount > 0 {
                        Label("\(summary.childrenDone)/\(summary.childCount)", systemImage: "list.bullet.indent")
                    }
                    if summary.isBlocked {
                        Image(systemName: "nosign").foregroundStyle(Theme.urgent)
                    }
                }
                .font(Theme.metaFont)
                .foregroundStyle(Theme.textTertiary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// Parent, priority, project, label and milestone filters, and Show subtasks. Stored on this device only.
    private struct FilterMenu: View {
        @Environment(AppModel.self) private var app
        let list: TicketListModel
        let scope: Scope

        var body: some View {
            Menu {
                Toggle("Show Subtasks", isOn: binding(\.showSubtasks))
                if list.settings.layout == .board {
                    Toggle("Show Canceled", isOn: binding(\.showCanceled))
                }
                Menu("Priority") {
                    ForEach(TicketPriority.menuOrder, id: \.self) { priority in
                        Toggle(priority.displayName, isOn: membership(\.priorityFilter, priority.rawValue))
                    }
                }
                if scope.showsProject, !app.projects.isEmpty {
                    Menu("Project") {
                        ForEach(app.projects) { project in
                            Toggle(project.name, isOn: membership(\.projectFilter, project.id))
                        }
                    }
                }
                if case .children = scope {
                } else if !list.availableParents.isEmpty {
                    Picker("Parent", selection: binding(\.parentFilter)) {
                        Text("Any Parent").tag(String?.none)
                        ForEach(list.availableParents) { parent in
                            Text("\(parent.identifier) \(parent.title)").tag(Optional(parent.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
                if !list.availableLabels.isEmpty {
                    Menu("Labels") {
                        ForEach(list.availableLabels) { label in
                            Toggle(label.name, isOn: membership(\.labelFilter, label.id))
                        }
                    }
                }
                if case .project = scope, !list.availableMilestones.isEmpty {
                    Picker("Milestone", selection: binding(\.milestoneFilter)) {
                        Text("Any Milestone").tag(String?.none)
                        ForEach(list.availableMilestones) { milestone in
                            Text(milestone.name).tag(Optional(milestone.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
                if list.settings.hasActiveFilters {
                    Divider()
                    Button("Clear Filters", systemImage: "xmark.circle", role: .destructive) {
                        list.settings.clearFilters()
                    }
                }
            } label: {
                Image(
                    systemName: list.settings.hasActiveFilters
                        ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .accessibilityLabel("Filters")
            .accessibilityIdentifier("filters")
        }

        private func binding<Value>(_ keyPath: WritableKeyPath<ViewSettings, Value>) -> Binding<Value> {
            Binding(get: { list.settings[keyPath: keyPath] }, set: { list.settings[keyPath: keyPath] = $0 })
        }

        private func membership<Element: Hashable>(
            _ keyPath: WritableKeyPath<ViewSettings, Set<Element>>, _ element: Element
        ) -> Binding<Bool> {
            Binding(
                get: { list.settings[keyPath: keyPath].contains(element) },
                set: { isOn in
                    if isOn {
                        list.settings[keyPath: keyPath].insert(element)
                    } else {
                        list.settings[keyPath: keyPath].remove(element)
                    }
                }
            )
        }
    }

    extension ViewSettings {
        mutating func clearFilters() {
            projectFilter = []
            parentFilter = nil
            labelFilter = []
            milestoneFilter = nil
            priorityFilter = []
            showSubtasks = true
        }
    }

    /// The children of one ticket, as a list scope.
    struct ChildrenScreen: View {
        @Environment(AppModel.self) private var app
        let parentID: String
        @State private var title = "Sub-tickets"

        var body: some View {
            TicketListScreen(scope: .children(parentID), title: title)
                .task(id: app.feed.generation) {
                    if let ticket = try? await app.store.ticket(id: parentID) {
                        title = "\(ticket.identifier) Sub-tickets"
                    }
                }
        }
    }

    /// Parent tickets with their progress.
    struct ParentsScreen: View {
        @Environment(AppModel.self) private var app
        @State private var parents: [ParentProgress] = []
        @State private var hasLoaded = false

        var body: some View {
            Group {
                if hasLoaded, parents.isEmpty {
                    ContentUnavailableView(
                        "No Parents", systemImage: "list.bullet.indent",
                        description: Text("Tickets with sub-tickets appear here."))
                } else {
                    List(parents) { parent in
                        NavigationLink(value: Route.children(parent.id)) {
                            HStack(spacing: 10) {
                                StatusGlyph(status: parent.ticket.status)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(parent.ticket.title).font(Theme.rowFont).foregroundStyle(Theme.textPrimary)
                                        .lineLimit(2)
                                    Text("\(parent.ticket.identifier) · \(parent.projectName)")
                                        .font(Theme.metaFont).foregroundStyle(Theme.textTertiary)
                                }
                                Spacer()
                                Gauge(value: Double(parent.done), in: 0...Double(max(parent.total, 1))) {
                                    EmptyView()
                                } currentValueLabel: {
                                    Text("\(parent.done)/\(parent.total)")
                                }
                                .gaugeStyle(.accessoryCircularCapacity)
                                .tint(Theme.accent)
                                .scaleEffect(0.6)
                                .frame(width: 34, height: 34)
                            }
                            .frame(minHeight: Theme.rowHeight)
                        }
                        .listRowBackground(Theme.bgContent)
                        .contextMenu { TicketActions(ticket: parent.ticket) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bgContent)
            .navigationTitle("Parents")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: app.feed.generation) {
                if let loaded = try? await app.store.parentsWithProgress() { parents = loaded }
                hasLoaded = true
            }
        }
    }

    /// One milestone's tickets, as a list or board scope.
    struct MilestoneScreen: View {
        @Environment(AppModel.self) private var app
        let milestoneID: String
        @State private var title = "Milestone"

        var body: some View {
            TicketListScreen(scope: .milestone(milestoneID), title: title)
                .task(id: app.feed.generation) {
                    if let milestone = try? await app.store.milestone(id: milestoneID) { title = milestone.name }
                }
        }
    }

    /// Every milestone with a progress bar by status.
    struct MilestonesScreen: View {
        @Environment(AppModel.self) private var app
        @State private var milestones: [MilestoneProgress] = []
        @State private var hasLoaded = false

        var body: some View {
            Group {
                if hasLoaded, milestones.isEmpty {
                    ContentUnavailableView(
                        "No Milestones", systemImage: "flag",
                        description: Text("Milestones you add to a project appear here."))
                } else {
                    List {
                        ForEach(projectNames, id: \.self) { name in
                            Section(name) {
                                ForEach(milestones.filter { $0.projectName == name }) { item in
                                    NavigationLink(value: Route.milestone(item.milestone.id)) { row(item) }
                                        .listRowBackground(Theme.bgContent)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bgContent)
            .navigationTitle("Milestones")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: app.feed.generation) {
                if let loaded = try? await app.store.milestonesWithProgress() { milestones = loaded }
                hasLoaded = true
            }
        }

        private var projectNames: [String] {
            var seen = Set<String>()
            return milestones.map(\.projectName).filter { seen.insert($0).inserted }
        }

        private func row(_ item: MilestoneProgress) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(item.milestone.name).font(Theme.rowFont).foregroundStyle(Theme.textPrimary).lineLimit(2)
                    Spacer()
                    Text("\(item.done)/\(item.total)").font(Theme.metaFont.monospacedDigit()).foregroundStyle(
                        Theme.textSecondary)
                }
                MilestoneProgressBar(progress: item)
                MilestoneLegend(progress: item)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(item.milestone.name), \(item.done) of \(item.total) done")
            .accessibilityValue(item.summary)
        }
    }
#endif
