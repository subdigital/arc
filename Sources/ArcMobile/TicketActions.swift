#if os(iOS)
    import ArcCore
    import ArcMarkdown
    import ArcUI
    import SwiftUI

    /// The context menu shared by rows, cards and the detail screen (task 5.5).
    struct TicketActions: View {
        @Environment(AppModel.self) private var app
        let ticket: Ticket

        var body: some View {
            Menu("Status", systemImage: ticket.status.menuSymbol) {
                Picker("Status", selection: statusBinding) {
                    ForEach(TicketStatus.allCases, id: \.self) { status in
                        StatusMenuLabel(status: status).tag(status)
                    }
                }
            }
            Menu("Priority", systemImage: ticket.priority.menuSymbol) {
                Picker("Priority", selection: priorityBinding) {
                    ForEach(TicketPriority.menuOrder, id: \.self) { priority in
                        Label(priority.displayName, systemImage: priority.menuSymbol).tag(priority)
                    }
                }
            }
            Button(
                ticket.waitingOn == .user ? "Not Waiting on Me" : "Waiting on Me",
                systemImage: "person.crop.circle.badge.clock"
            ) {
                let waiting: WaitingOn? = ticket.waitingOn == .user ? nil : .user
                Task { await app.setWaitingOn(waiting, for: [ticket.id]) }
            }
            Button("Set Parent…", systemImage: "arrow.turn.left.up") { app.parentPicking = [ticket.id] }
            if app.projects.count > 1 {
                Menu("Move to Project", systemImage: "folder") {
                    ForEach(app.projects.filter { $0.id != ticket.projectId }) { project in
                        Button(project.name) { Task { await app.move(ticket.id, toProject: project.id) } }
                    }
                }
            }
            Divider()
            Button("Copy ID", systemImage: "number") {
                app.copyToPasteboard(ticket.identifier)
                app.showToast("Copied \(ticket.identifier)")
            }
            Button("Copy Title", systemImage: "doc.on.doc") {
                app.copyToPasteboard(ticket.title)
                app.showToast("Copied title")
            }
            if let link = MarkdownLinker.ticketMarkdownLink(id: ticket.id) {
                Button("Copy Markdown Link", systemImage: "link") {
                    app.copyToPasteboard(link)
                    app.showToast("Copied Markdown link")
                }
            }
            ShareLink(item: "\(ticket.identifier) \(ticket.title)") {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { app.pendingDeletionIDs = [ticket.id] }
        }

        private var statusBinding: Binding<TicketStatus> {
            Binding(get: { ticket.status }, set: { status in Task { await app.setStatus(status, for: ticket.id) } })
        }

        private var priorityBinding: Binding<TicketPriority> {
            Binding(
                get: { ticket.priority }, set: { priority in Task { await app.setPriority(priority, for: ticket.id) } })
        }
    }
#endif
