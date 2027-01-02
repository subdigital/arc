#if os(iOS) && DEBUG
    import ArcCore
    import UIKit

    /// A small tracker for UI tests and screenshots (launch with `-ArcDemoTracker`).
    enum MobileDemoData {
        static func seed(_ store: ArcStore) async throws {
            let app = try await store.createProject(name: "Arc iOS", ticketPrefix: "ARC", color: "#5E6AD2")
            let site = try await store.createProject(name: "Website", ticketPrefix: "WEB", color: "#4CB782")
            let epic = try await store.createTicket(
                NewTicket(
                    title: "Ship the iPhone app",
                    description: "Parity with the Mac.\n\n- [x] Join a tracker\n- [ ] Ticket detail",
                    projectId: app.id, status: .inProgress, priority: .high))
            let detail = try await store.createTicket(
                NewTicket(
                    title: "Ticket detail screen", projectId: app.id, parentId: epic.id, status: .inProgress,
                    priority: .medium))
            let board = try await store.createTicket(
                NewTicket(
                    title: "Board with drag between columns", projectId: app.id, parentId: epic.id, status: .todo,
                    priority: .low))
            _ = try await store.createTicket(
                NewTicket(
                    title: "Answer the sync question", projectId: app.id, status: .inReview, priority: .urgent,
                    waitingOn: .user))
            let done = try await store.createTicket(
                NewTicket(title: "Join flow", projectId: app.id, parentId: epic.id, status: .done))
            _ = try await store.createTicket(
                NewTicket(title: "Pricing page copy", projectId: site.id, status: .backlog))
            _ = try await store.createTicket(
                NewTicket(title: "Fix footer links", projectId: site.id, status: .todo, priority: .medium))
            let beta = try await store.createMilestone(projectId: app.id, name: "Beta")
            _ = try await store.createMilestone(projectId: app.id, name: "1.0 Launch")
            for ticket in [epic, detail, board, done] {
                try await store.updateTicket(id: ticket.id, TicketPatch(milestoneId: .set(beta.id)))
            }
            try await store.addRelation(from: detail.id, to: board.id, type: .blocks)
            _ = try await store.setLabels(ticketId: detail.id, names: ["mobile", "ui"])
            try await store.addComment(
                ticketId: detail.id, body: "Started on the property rows.", author: .agent, authorName: "Engineer")
            _ = try await store.addLink(ticketId: detail.id, title: "Design", url: "https://example.com/design")
            for (name, title, color) in [
                ("home.png", "Home screen mockup", UIColor.systemIndigo),
                ("detail.png", "Ticket detail, dark", UIColor.systemTeal),
                ("board.png", "", UIColor.systemOrange),
            ] {
                let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { context in
                    color.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                }
                _ = try await store.addFile(
                    ticketId: detail.id, data: image.pngData() ?? Data(), filename: name,
                    title: title.isEmpty ? nil : title)
            }
        }
    }
#endif
