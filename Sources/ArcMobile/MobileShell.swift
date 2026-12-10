#if os(iOS)
import ArcCore
import ArcMarkdown
import ArcSync
import ArcUI
import SwiftUI

/// The joined tracker: a sidebar of scopes and a navigation stack of lists and tickets (tasks 5.1, 7.2).
/// On iPhone the split view collapses into a single stack; on iPad it shows the sidebar.
struct MobileShell: View {
    @Bindable var app: AppModel
    @State private var sidebarSelection: SidebarSelection?
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    /// iPhone opens on the selected list; the back button reaches the sidebar.
    @State private var compactColumn = NavigationSplitViewColumn.detail

    init(app: AppModel) {
        self.app = app
        _sidebarSelection = State(initialValue: app.selection)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            SidebarView(selection: $sidebarSelection)
        } detail: {
            NavigationStack(path: $app.path) {
                scopeView(app.selection)
                    .navigationDestination(for: Route.self) { route in
                        switch route {
                        case .ticket(let id): TicketDetailScreen(ticketID: id)
                        case .children(let id): ChildrenScreen(parentID: id)
                        }
                    }
            }
            .id(app.selection)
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
        .sheet(isPresented: Binding(get: { app.parentPicking != nil }, set: { if !$0 { app.parentPicking = nil } })) {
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
            app.pendingDeletionIDs.count > 1 ? "Delete \(app.pendingDeletionIDs.count) tickets?" : "Delete this ticket?",
            isPresented: Binding(get: { !app.pendingDeletionIDs.isEmpty }, set: { if !$0 { app.pendingDeletionIDs = [] } }),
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
                Text(toast.message)
                    .font(Theme.metaFont)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect()
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("toast")
            }
        }
        .animation(.default, value: app.toast)
    }

    @ViewBuilder private func scopeView(_ selection: SidebarSelection) -> some View {
        switch selection {
        case .allTasks: TicketListScreen(scope: .allTasks, title: "All Tasks")
        case .parents: ParentsScreen()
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
                Label("Parents", systemImage: "list.bullet.indent").tag(SidebarSelection.parents)
                    .accessibilityIdentifier("sidebar.parents")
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
                Button { showingSync = true } label: {
                    if let session = app.trackerSync { SyncStatusBadge(session: session) } else { Image(systemName: "gearshape") }
                }
                .accessibilityLabel("Sync")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { app.projectEditor = ProjectEditorRequest(mode: .create) } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("New Project")
            }
        }
        .sheet(isPresented: $showingSync) { SyncSettingsSheet().environment(app) }
        .confirmationDialog(
            "Delete \(pendingProjectDeletion?.name ?? "project")?",
            isPresented: Binding(get: { pendingProjectDeletion != nil }, set: { if !$0 { pendingProjectDeletion = nil } }),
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
            Button("Rename", systemImage: "pencil") { app.projectEditor = ProjectEditorRequest(mode: .rename(project)) }
            Button(project.isArchived ? "Unarchive" : "Archive", systemImage: project.isArchived ? "tray.and.arrow.up" : "archivebox") {
                Task { await app.perform { try await app.store.setProjectArchived(id: project.id, archived: !project.isArchived) } }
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

    var body: some View {
        NavigationStack {
            Form {
                TextField("Project name", text: $name)
                    .accessibilityIdentifier("projectName")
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
            if case .rename(let project) = request.mode { name = project.name }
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
                if let project = await app.perform({ try await app.store.createProject(name: trimmed) }) {
                    app.selection = .project(project.id)
                }
            case .rename(let project):
                await app.perform { try await app.store.updateProject(id: project.id, name: trimmed) }
            }
            dismiss()
        }
    }
}
#endif
