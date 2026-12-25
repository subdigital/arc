#if os(iOS)
    import ArcCore
    import ArcUI
    import SwiftUI

    /// New ticket from any scope, defaulting to the current project or parent (task 7.1).
    /// The unsent draft is kept through `TicketDraftStore`, so closing the app does not lose it.
    struct CreateTicketSheet: View {
        @Environment(AppModel.self) private var app
        @Environment(\.dismiss) private var dismiss
        let request: CreationRequest
        @State private var title = ""
        @State private var details = ""
        @State private var projectID: String?
        @State private var parent: Ticket?
        @State private var status = TicketStatus.todo
        @State private var priority = TicketPriority.none
        @State private var waitingOnMe = false
        @State private var choosingParent = false
        @State private var isSaving = false
        @FocusState private var titleFocused: Bool

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField("Title", text: $title, axis: .vertical)
                            .font(Theme.titleFont)
                            .focused($titleFocused)
                            .accessibilityIdentifier("newTicket.title")
                        TextField("Description (Markdown)", text: $details, axis: .vertical)
                            .lineLimit(4...12)
                            .accessibilityIdentifier("newTicket.description")
                    }
                    Section {
                        Picker("Project", selection: $projectID) {
                            if projectID == nil { Text("Choose…").tag(String?.none) }
                            ForEach(app.projects) { project in
                                Text(project.name).tag(Optional(project.id))
                            }
                        }
                        Button {
                            choosingParent = true
                        } label: {
                            LabeledContent("Parent", value: parent.map { "\($0.identifier) \($0.title)" } ?? "None")
                        }
                        .foregroundStyle(Theme.textPrimary)
                        Picker("Status", selection: $status) {
                            ForEach(TicketStatus.allCases, id: \.self) { status in
                                StatusMenuLabel(status: status).tag(status)
                            }
                        }
                        Picker("Priority", selection: $priority) {
                            ForEach(TicketPriority.menuOrder, id: \.self) { priority in
                                Label(priority.displayName, systemImage: priority.menuSymbol).tag(priority)
                            }
                        }
                        Toggle("Waiting on Me", isOn: $waitingOnMe)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.bgContent)
                .navigationTitle("New Ticket")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            app.ticketDraftStore.clear()
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") { create() }
                            .disabled(!canCreate)
                            .accessibilityIdentifier("newTicket.create")
                    }
                }
                .sheet(isPresented: $choosingParent) {
                    TicketPickerSheet(title: "Parent", noneTitle: "No Parent") { picked in
                        parent = picked
                        if let picked { projectID = picked.projectId }
                    }
                    .environment(app)
                }
            }
            .interactiveDismissDisabled(!title.isEmpty || !details.isEmpty)
            .task { await restore() }
            .task(id: projectID) {
                // Synced databases number tickets from a reserved block; ask for one as soon as the project is known.
                if let projectID { try? await app.store.prepareTicketNumbers(projectId: projectID) }
            }
            .onChange(of: draft) { app.ticketDraftStore.save(draft) }
        }

        private var canCreate: Bool {
            !isSaving && projectID != nil && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private var draft: TicketDraft {
            TicketDraft(
                title: title, details: details, pendingPastedImages: [], projectID: projectID, parentID: parent?.id,
                status: status, priority: priority, createMore: false)
        }

        private func restore() async {
            status = request.status
            priority = request.priority
            projectID = request.projectID ?? app.projects.first?.id
            if let parentID = request.parentID, let ticket = try? await app.store.ticket(id: parentID) {
                parent = ticket
                projectID = ticket.projectId
            }
            if request.projectID == nil, request.parentID == nil, let saved = app.ticketDraftStore.load() {
                title = saved.title
                details = saved.details
                status = saved.status
                priority = saved.priority
                projectID = saved.projectID ?? projectID
                if let parentID = saved.parentID { parent = try? await app.store.ticket(id: parentID) }
            }
            titleFocused = true
        }

        private func create() {
            guard let projectID else { return }
            isSaving = true
            let new = NewTicket(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                description: details,
                projectId: projectID,
                parentId: parent?.id,
                status: status,
                priority: priority,
                waitingOn: waitingOnMe ? .user : nil
            )
            Task {
                if let ticket = await app.perform({ try await app.store.createTicket(new) }) {
                    app.ticketDraftStore.clear()
                    app.showToast("Created \(ticket.identifier)", ticketID: ticket.id)
                    dismiss()
                }
                isSaving = false
            }
        }
    }
#endif
