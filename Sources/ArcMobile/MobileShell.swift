#if os(iOS)
    import ArcCore
    import ArcMarkdown
    import ArcSync
    import ArcUI
    import SwiftUI

    /// The joined tracker: a sidebar of scopes and a navigation stack of lists and tickets (tasks 5.1, 7.2).
    /// At compact width (an iPhone, or a folded iPhone Duo) the split view collapses into a single stack.
    /// At regular width (an unfolded iPhone Duo, or an iPad) it has three columns: the sidebar, the list, and
    /// the open ticket. Both layouts read `app.path`, so folding or unfolding keeps the same place.
    struct MobileShell: View {
        @Bindable var app: AppModel
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var sidebarSelection: SidebarSelection?
        @State private var columnVisibility = NavigationSplitViewVisibility.automatic
        /// Regular width keeps the list and the ticket on screen; the sidebar button shows the scopes.
        @State private var regularColumnVisibility = NavigationSplitViewVisibility.doubleColumn
        /// iPhone opens on the selected list; the back button reaches the sidebar.
        @State private var compactColumn = NavigationSplitViewColumn.detail

        init(app: AppModel) {
            self.app = app
            _sidebarSelection = State(initialValue: app.selection)
        }

        var body: some View {
            Group {
                if horizontalSizeClass == .regular {
                    NavigationSplitView(columnVisibility: $regularColumnVisibility) {
                        SidebarView(selection: $sidebarSelection)
                    } content: {
                        listColumn
                    } detail: {
                        ticketColumn
                    }
                    .navigationSplitViewStyle(.balanced)
                } else {
                    NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
                        SidebarView(selection: $sidebarSelection)
                    } detail: {
                        NavigationStack(path: $app.path) {
                            scopeView(app.selection)
                                .navigationDestination(for: Route.self, destination: destination)
                        }
                        .id(app.selection)
                    }
                }
            }
            .onChange(of: sidebarSelection) {
                if let sidebarSelection, sidebarSelection != app.selection { app.selection = sidebarSelection }
            }
            .onChange(of: app.selection) {
                if sidebarSelection != nil, sidebarSelection != app.selection { sidebarSelection = app.selection }
            }
            .task(id: app.feed.generation) { await app.reload() }
            .environment(app)
            .environment(\.openURL, OpenURLAction { url in MobileLinks.route(url, app: app, attachment: nil) })
            .sheet(item: $app.creation) { request in
                CreateTicketSheet(request: request).environment(app)
            }
            .sheet(isPresented: Binding(get: { app.parentPicking != nil }, set: { if !$0 { app.parentPicking = nil } }))
            {
                ParentPickerSheet(ticketIDs: app.parentPicking ?? []).environment(app)
            }
            .sheet(item: $app.projectEditor) { request in
                ProjectEditorSheet(request: request).environment(app)
            }
            .alert(
                "Something Went Wrong",
                isPresented: Binding(get: { app.error != nil }, set: { if !$0 { app.error = nil } }),
                presenting: app.error
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { error in
                Text(error.message)
            }
            .confirmationDialog(
                "Move to \(app.pendingMove?.projectName ?? "project")?",
                isPresented: Binding(get: { app.pendingMove != nil }, set: { if !$0 { app.pendingMove = nil } }),
                titleVisibility: .visible,
                presenting: app.pendingMove
            ) { move in
                Button("Move and Renumber as \(move.newIdentifier)") {
                    Task { await app.confirmPendingMove(renumber: true) }
                }
                Button("Move and Keep \(move.oldIdentifier)") {
                    Task { await app.confirmPendingMove(renumber: false) }
                }
                Button("Cancel", role: .cancel) { app.pendingMove = nil }
            } message: { move in
                Text(
                    "\(move.oldIdentifier) would become \(move.newIdentifier). The old number keeps working as an alias in Arc, but links, commit messages and notes outside Arc will show the new number."
                )
            }
            .confirmationDialog(
                app.pendingDeletionIDs.count > 1
                    ? "Delete \(app.pendingDeletionIDs.count) tickets?" : "Delete this ticket?",
                isPresented: Binding(
                    get: { !app.pendingDeletionIDs.isEmpty }, set: { if !$0 { app.pendingDeletionIDs = [] } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    let ids = app.pendingDeletionIDs
                    app.pendingDeletionIDs = []
                    Task { await app.bulkDelete(ids) }
                }
                Button("Cancel", role: .cancel) { app.pendingDeletionIDs = [] }
            } message: {
                Text("Deleting a ticket also deletes its comments; its sub-tickets are kept. This cannot be undone.")
            }
            .overlay(alignment: .bottom) {
                if let toast = app.toast {
                    Button {
                        if let id = toast.ticketID { app.open(ticket: id) }
                    } label: {
                        Text(toast.message)
                            .font(Theme.metaFont)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glassEffect()
                    }
                    .buttonStyle(.plain)
                    .disabled(toast.ticketID == nil)
                    .accessibilityHint(toast.ticketID == nil ? "" : "Opens the ticket")
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("toast")
                }
            }
            .animation(.default, value: app.toast)
        }

        /// Regular width: the list and the pages it pushed, such as sub-ticket lists. Opening a ticket here
        /// shows it in the ticket column.
        private var listColumn: some View {
            NavigationStack(
                path: Binding(
                    get: { app.path.listRoutes },
                    set: { app.path = app.path.replacingListRoutes(with: $0) }
                )
            ) {
                scopeView(app.selection)
                    .navigationDestination(for: Route.self, destination: destination)
            }
            .id(app.selection)
            .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
        }

        /// Regular width: the open ticket and what it pushed, such as related tickets.
        private var ticketColumn: some View {
            NavigationStack(
                path: Binding(
                    get: { Array(app.path.ticketRoutes.dropFirst()) },
                    set: { app.path = app.path.replacingTicketStack(with: $0) }
                )
            ) {
                Group {
                    if case .ticket(let id)? = app.path.ticketRoutes.first {
                        TicketDetailScreen(ticketID: id).id(id)
                    } else {
                        ContentUnavailableView(
                            "No Ticket Selected", systemImage: "doc.text",
                            description: Text("Choose a ticket to see it here.")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Theme.bgContent)
                        .accessibilityIdentifier("detail.empty")
                    }
                }
                .navigationDestination(for: Route.self, destination: destination)
            }
        }

        @ViewBuilder private func destination(_ route: Route) -> some View {
            switch route {
            case .ticket(let id): TicketDetailScreen(ticketID: id)
            case .children(let id): ChildrenScreen(parentID: id)
            case .milestone(let id): MilestoneScreen(milestoneID: id)
            }
        }

        @ViewBuilder private func scopeView(_ selection: SidebarSelection) -> some View {
            switch selection {
            case .allTasks: TicketListScreen(scope: .allTasks, title: "All Tasks")
            case .waitingOnMe: TicketListScreen(scope: .waitingOnMe, title: "Waiting on Me")
            case .parents: ParentsScreen()
            case .milestones: MilestonesScreen()
            case .project(let id): TicketListScreen(scope: .project(id), title: app.project(id: id)?.name ?? "Project")
            }
        }
    }

    /// All Tasks, Parents, active projects, and archived projects behind a disclosure.
    private struct SidebarView: View {
        @Environment(AppModel.self) private var app
        @Binding var selection: SidebarSelection?
        @State private var showArchived = false
        @State private var showingSync = false
        @State private var pendingProjectDeletion: Project?

        var body: some View {
            List(selection: $selection) {
                Section {
                    Label("All Tasks", systemImage: "tray.full").tag(SidebarSelection.allTasks)
                        .accessibilityIdentifier("sidebar.allTasks")
                    Label("Waiting on Me", systemImage: "person.fill.questionmark").tag(SidebarSelection.waitingOnMe)
                        .accessibilityIdentifier("sidebar.waitingOnMe")
                    Label("Parents", systemImage: "list.bullet.indent").tag(SidebarSelection.parents)
                        .accessibilityIdentifier("sidebar.parents")
                    Label("Milestones", systemImage: "flag").tag(SidebarSelection.milestones)
                        .accessibilityIdentifier("sidebar.milestones")
                }
                Section("Projects") {
                    ForEach(app.projects) { project in
                        projectRow(project)
                    }
                    if !app.archivedProjects.isEmpty {
                        DisclosureGroup("Archived", isExpanded: $showArchived) {
                            ForEach(app.archivedProjects) { project in
                                projectRow(project)
                            }
                        }
                        .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bgSidebar)
            .navigationTitle("Arc")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingSync = true
                    } label: {
                        if let session = app.trackerSync {
                            SyncStatusBadge(session: session)
                        } else {
                            Image(systemName: "gearshape")
                        }
                    }
                    .accessibilityLabel("Sync")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        app.projectEditor = ProjectEditorRequest(mode: .create)
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .accessibilityLabel("New Project")
                }
            }
            .sheet(isPresented: $showingSync) { SyncSettingsSheet().environment(app) }
            .confirmationDialog(
                "Delete \(pendingProjectDeletion?.name ?? "project")?",
                isPresented: Binding(
                    get: { pendingProjectDeletion != nil }, set: { if !$0 { pendingProjectDeletion = nil } }),
                titleVisibility: .visible,
                presenting: pendingProjectDeletion
            ) { project in
                Button("Delete Project", role: .destructive) {
                    Task { await app.perform { try await app.store.deleteProject(id: project.id) } }
                }
            } message: { _ in
                Text("The project and all of its tickets are deleted. This cannot be undone.")
            }
        }

        private func projectRow(_ project: Project) -> some View {
            Label {
                Text(project.name)
            } icon: {
                Image(systemName: project.isArchived ? "archivebox" : "square.stack.3d.up.fill")
                    .foregroundStyle(Color(hexString: project.color))
            }
            .tag(SidebarSelection.project(project.id))
            .contextMenu {
                Button("Rename", systemImage: "pencil") {
                    app.projectEditor = ProjectEditorRequest(mode: .rename(project))
                }
                Button(
                    project.isArchived ? "Unarchive" : "Archive",
                    systemImage: project.isArchived ? "tray.and.arrow.up" : "archivebox"
                ) {
                    Task {
                        await app.perform {
                            try await app.store.setProjectArchived(id: project.id, archived: !project.isArchived)
                        }
                    }
                }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { pendingProjectDeletion = project }
            }
        }
    }

    /// Create or rename a project.
    private struct ProjectEditorSheet: View {
        @Environment(AppModel.self) private var app
        @Environment(\.dismiss) private var dismiss
        let request: ProjectEditorRequest
        @State private var name = ""
        @State private var prefix = ""

        /// The prefix used when the field is left empty.
        private var suggestedPrefix: String {
            ProjectPrefix.suggest(forName: name, avoiding: Set(app.ticketPrefixes.values))
        }

        var body: some View {
            NavigationStack {
                Form {
                    TextField("Project name", text: $name)
                        .accessibilityIdentifier("projectName")
                    Section {
                        TextField(suggestedPrefix, text: $prefix)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("ticketPrefix")
                    } header: {
                        Text("Ticket prefix")
                    } footer: {
                        Text("Tickets created from now on are numbered like \(prefix.isEmpty ? suggestedPrefix : prefix.uppercased())-1. Existing tickets keep their numbers.")
                    }
                }
                .navigationTitle(isCreating ? "New Project" : "Rename Project")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(isCreating ? "Create" : "Save") { save() }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
            .onAppear {
                if case .rename(let project) = request.mode {
                    name = project.name
                    prefix = app.ticketPrefixes[project.id] ?? ""
                }
            }
        }

        private var isCreating: Bool {
            if case .create = request.mode { return true }
            return false
        }

        private func save() {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            Task {
                switch request.mode {
                case .create:
                    if let project = await app.perform({ try await app.store.createProject(name: trimmed, ticketPrefix: prefix.isEmpty ? nil : prefix)
                    }) {
                        app.selection = .project(project.id)
                    }
                case .rename(let project):
                    await app.perform { 
                        try await app.store.updateProject(
                            id: project.id, name: trimmed, ticketPrefix: prefix.isEmpty ? nil : prefix)
                    }
                }
                dismiss()
            }
        }
    }
#endif
