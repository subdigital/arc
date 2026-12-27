import ArcMarkdown
import Foundation
import Testing

@testable import ArcCore
@testable import ArcUI

@MainActor
@Suite struct AppModelTests {
    private func model() throws -> AppModel {
        let defaults = UserDefaults(suiteName: "arc-\(UUID().uuidString)")!
        return AppModel(
            store: try ArcStore(path: temporaryDatabasePath()),
            settingsStore: ViewSettingsStore(defaults: defaults),
            ticketDraftStore: TicketDraftStore(defaults: defaults)
        )
    }

    // MARK: Prefixes

    @Test func toastCarriesTheTicketItOpens() throws {
        let app = try model()
        app.showToast("Created ARC-1", ticketID: "t1")
        #expect(app.toast?.ticketID == "t1")
        app.showToast("Copied title")
        #expect(app.toast?.ticketID == nil)
    }

    @Test func movingAcrossPrefixesAsksBeforeRenumbering() async throws {
        let app = try model()
        let arc = try await app.store.createProject(name: "Arc")
        let gifty = try await app.store.createProject(name: "Gifty")
        await app.reload()
        let ticket = try await app.store.createTicket(NewTicket(title: "Misfiled", projectId: arc.id))

        await app.move(ticket.id, toProject: gifty.id)
        let pending = try #require(app.pendingMove)
        #expect(pending.oldIdentifier == "ARC-1" && pending.newIdentifier == "GIFT-1")
        #expect(try await app.store.ticket(id: ticket.id).projectId == arc.id)

        await app.confirm(pending, renumber: true)
        #expect(app.pendingMove == nil)
        #expect(try await app.store.ticket(id: ticket.id).identifier == "GIFT-1")

        // Same prefix: nothing to ask.
        let sibling = try await app.store.createProject(name: "Gifty Two", ticketPrefix: "GIFT")
        await app.reload()
        await app.move(ticket.id, toProject: sibling.id)
        #expect(app.pendingMove == nil)
        #expect(try await app.store.ticket(id: ticket.id).projectId == sibling.id)
    }

    @Test func keepingTheKeyStillMoves() async throws {
        let app = try model()
        let arc = try await app.store.createProject(name: "Arc")
        let gifty = try await app.store.createProject(name: "Gifty")
        await app.reload()
        let ticket = try await app.store.createTicket(NewTicket(title: "Misfiled", projectId: arc.id))
        await app.move(ticket.id, toProject: gifty.id)
        let pending = try #require(app.pendingMove)
        app.pendingMove = nil  // The prompt clears this as it closes, before its button's task runs.
        await app.confirm(pending, renumber: false)
        let moved = try await app.store.ticket(id: ticket.id)
        #expect(moved.identifier == "ARC-1" && moved.projectId == gifty.id)
    }

    @Test func movingFromAListAsksLikeTheTicketPage() async throws {
        let app = try model()
        let web = try await app.store.createProject(name: "Website", ticketPrefix: "WEB")
        let mobile = try await app.store.createProject(name: "Mobile", ticketPrefix: "MOB")
        await app.reload()
        let ticket = try await app.store.createTicket(NewTicket(title: "One", projectId: web.id))

        await app.move([ticket.id], toProject: mobile.id)
        let pending = try #require(app.pendingMove)
        #expect(pending.title == "Move to Mobile?")
        #expect(pending.renumberLabel == "Move and Renumber as MOB-1" && pending.keepLabel == "Move and Keep WEB-1")
        #expect(pending.message.hasPrefix("WEB-1 would become MOB-1. "))
        #expect(try await app.store.ticket(id: ticket.id).projectId == web.id)

        await app.confirm(pending, renumber: true)
        #expect(try await app.store.ticket(id: ticket.id).identifier == "MOB-1")
        #expect(app.toast?.message == "Moved 1 ticket")
    }

    @Test(arguments: [true, false])
    func movingSeveralTicketsAsksOnceAndRenumbersInOrder(renumber: Bool) async throws {
        let app = try model()
        let web = try await app.store.createProject(name: "Website", ticketPrefix: "WEB")
        let mobile = try await app.store.createProject(name: "Mobile", ticketPrefix: "MOB")
        await app.reload()
        var tickets: [Ticket] = []
        for index in 1...10 {
            tickets.append(try await app.store.createTicket(NewTicket(title: "\(index)", projectId: web.id)))
        }
        let already = try await app.store.createTicket(NewTicket(title: "Already there", projectId: mobile.id))

        await app.move(tickets.reversed().map(\.id) + [already.id], toProject: mobile.id)
        let pending = try #require(app.pendingMove)
        #expect(pending.title == "Move 10 tickets to Mobile?")
        #expect(pending.renumberLabel == "Move and Renumber" && pending.keepLabel == "Move and Keep Numbers")
        #expect(pending.message.hasPrefix("They would get new numbers, starting with WEB-1 as MOB-2. "))
        #expect(try await app.store.ticket(id: tickets[0].id).projectId == web.id)

        await app.confirm(pending, renumber: renumber)
        for (index, ticket) in tickets.enumerated() {
            let moved = try await app.store.ticket(id: ticket.id)
            #expect(moved.projectId == mobile.id)
            #expect(moved.identifier == (renumber ? "MOB-\(index + 2)" : "WEB-\(index + 1)"))
        }
        #expect(try await app.store.ticket(id: already.id).identifier == "MOB-1")
        #expect(app.toast?.message == "Moved 10 tickets")
    }

    @Test func movingAMixSaysHowManyTicketsGetNewNumbers() async throws {
        let app = try model()
        let web = try await app.store.createProject(name: "Website", ticketPrefix: "WEB")
        let mobile = try await app.store.createProject(name: "Mobile", ticketPrefix: "MOB")
        let sibling = try await app.store.createProject(name: "Mobile Two", ticketPrefix: "MOB")
        await app.reload()
        let one = try await app.store.createTicket(NewTicket(title: "One", projectId: web.id))
        let two = try await app.store.createTicket(NewTicket(title: "Two", projectId: sibling.id))

        await app.move([one.id, two.id], toProject: mobile.id)
        let pending = try #require(app.pendingMove)
        #expect(pending.message.hasPrefix("1 of them would get a new number: WEB-1 as MOB-2. "))

        await app.confirm(pending, renumber: true)
        #expect(try await app.store.ticket(id: one.id).identifier == "MOB-2")
        #expect(try await app.store.ticket(id: two.id).identifier == "MOB-1")
    }

    // MARK: Windows

    @Test func windowModelsShareDataButKeepTheirOwnNavigation() throws {
        let root = try model()
        let first = root.makeWindowModel(windowID: "a", settingsStore: root.settingsStore)
        let second = root.makeWindowModel(windowID: "b", settingsStore: root.settingsStore)
        #expect(first.store === root.store && second.feed === root.feed)

        first.selection = .parents
        first.open(ticket: "t1")
        #expect(second.selection == .allTasks && second.path.isEmpty)
        #expect(!second.canGoBack)
    }

    @Test func eachWindowRestoresItsOwnPlace() throws {
        let root = try model()
        let defaults = UserDefaults(suiteName: "arc-\(UUID().uuidString)")!
        let a = root.makeWindowModel(windowID: "a", settingsStore: root.settingsStore)
        let b = root.makeWindowModel(windowID: "b", settingsStore: root.settingsStore)
        a.persistNavigation(in: defaults)
        b.persistNavigation(in: defaults)
        a.selection = .project("p1")
        b.selection = .parents
        b.open(ticket: "t9")

        let restoredA = root.makeWindowModel(windowID: "a", settingsStore: root.settingsStore)
        let restoredB = root.makeWindowModel(windowID: "b", settingsStore: root.settingsStore)
        restoredA.persistNavigation(in: defaults)
        restoredB.persistNavigation(in: defaults)
        #expect(restoredA.selection == .project("p1") && restoredA.path.isEmpty)
        #expect(restoredB.selection == .parents && restoredB.path == [.ticket("t9")])
    }

    @Test func windowLocalViewSettingsStartAsACopyThenDiverge() {
        let defaults = UserDefaults(suiteName: "arc-\(UUID().uuidString)")!
        let shared = ViewSettingsStore(defaults: defaults)
        shared.save(ViewSettings(layout: .board), for: .project("p"))

        let one = shared.windowLocal(id: "one")
        let two = shared.windowLocal(id: "two")
        #expect(one.settings(for: .project("p")).layout == .board)

        one.save(ViewSettings(layout: .list, showSubtasks: false), for: .project("p"))
        #expect(two.settings(for: .project("p")).layout == .board)
        #expect(shared.settings(for: .project("p")).layout == .board)
        #expect(shared.windowLocal(id: "one").settings(for: .project("p")).showSubtasks == false)
    }

    // MARK: History

    @Test func backAndForwardWalkSelectionAndPages() throws {
        let app = try model()
        #expect(!app.canGoBack && !app.canGoForward)

        app.selection = .parents
        app.open(ticket: "t1")
        app.open(ticket: "t2")
        #expect(app.canGoBack)

        app.navigateBack()
        #expect(app.path == [.ticket("t1")] && app.selection == .parents)
        app.navigateBack()
        #expect(app.path.isEmpty && app.selection == .parents)
        app.navigateBack()
        #expect(app.selection == .allTasks)
        #expect(!app.canGoBack && app.canGoForward)

        app.navigateForward()
        #expect(app.selection == .parents && app.path.isEmpty)
        app.navigateForward()
        app.navigateForward()
        #expect(app.path == [.ticket("t1"), .ticket("t2")])
        #expect(!app.canGoForward)
    }

    @Test func navigatingAfterGoingBackDropsTheForwardHistory() throws {
        let app = try model()
        app.open(ticket: "a")
        app.open(ticket: "b")
        app.navigateBack()
        app.open(ticket: "c")
        #expect(!app.canGoForward)
        #expect(app.path == [.ticket("a"), .ticket("c")])
    }

    @Test func restoringDoesNotAddHistoryEntries() throws {
        let app = try model()
        app.open(ticket: "a")
        app.navigateBack()
        app.navigateForward()
        app.navigateBack()
        app.navigateBack()
        #expect(app.selection == .allTasks && app.path.isEmpty)
        #expect(!app.canGoBack)
    }

    // MARK: Multi-select

    @Test func toggleAndRangeSelection() throws {
        let app = try model()
        let order = ["a", "b", "c", "d", "e"]
        app.toggleChecked("b")
        app.checkRange(to: "d", order: order)
        #expect(app.checkedTicketIDs == ["b", "c", "d"])
        app.toggleChecked("c")
        #expect(app.checkedTicketIDs == ["b", "d"])
    }

    @Test func rangeStartsAtTheCursorRowWhenNothingIsTicked() throws {
        let app = try model()
        app.selectedTicketID = "b"
        app.checkRange(to: "d", order: ["a", "b", "c", "d", "e"])
        #expect(app.checkedTicketIDs == ["b", "c", "d"])
    }

    @Test func actionTargetsPreferTickedRowsOverTheCursor() throws {
        let app = try model()
        app.selectedTicketID = "cursor"
        #expect(app.actionTargets == ["cursor"])
        app.toggleChecked("x")
        app.toggleChecked("y")
        #expect(Set(app.actionTargets) == ["x", "y"])
    }

    @Test func changingSidebarSelectionClearsTicks() throws {
        let app = try model()
        app.toggleChecked("x")
        app.selection = .parents
        #expect(app.checkedTicketIDs.isEmpty)
    }

    // MARK: Bulk operations

    @Test func bulkStatusAndPriorityApplyToEveryTicket() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let one = try await app.store.createTicket(NewTicket(title: "1", projectId: project.id))
        let two = try await app.store.createTicket(NewTicket(title: "2", projectId: project.id))

        await app.bulkUpdate([one.id, two.id], TicketPatch(status: .inProgress, priority: .high), done: "Updated")
        for id in [one.id, two.id] {
            let ticket = try await app.store.ticket(id: id)
            #expect(ticket.status == .inProgress && ticket.priority == .high)
        }
        #expect(app.toast?.message == "Updated 2 tickets")
        #expect(app.error == nil)
    }

    @Test func waitingOnAppliesToEveryTicketAndRefusesClosedOnes() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let one = try await app.store.createTicket(NewTicket(title: "1", projectId: project.id))
        let two = try await app.store.createTicket(NewTicket(title: "2", projectId: project.id, status: .inReview))
        let closed = try await app.store.createTicket(NewTicket(title: "3", projectId: project.id, status: .done))

        await app.setWaitingOn(.user, for: [one.id, two.id])
        for id in [one.id, two.id] { #expect(try await app.store.ticket(id: id).waitingOn == .user) }
        #expect(app.toast?.message == "Updated 2 tickets")
        #expect(app.error == nil)

        await app.setWaitingOn(nil, for: [one.id])
        #expect(try await app.store.ticket(id: one.id).waitingOn == nil)
        #expect(try await app.store.ticket(id: two.id).waitingOn == .user)

        await app.setWaitingOn(.user, for: [closed.id])
        #expect(try await app.store.ticket(id: closed.id).waitingOn == nil)
        #expect(app.error != nil)
    }

    @Test func rowActionsTargetAllTickedRowsOnlyWhenActingOnOne() throws {
        let app = try model()
        app.checkedTicketIDs = ["a", "b"]
        #expect(Set(app.selectionTargets(for: "a")) == ["a", "b"])
        #expect(app.selectionTargets(for: "c") == ["c"])
        app.checkedTicketIDs = []
        #expect(app.selectionTargets(for: "a") == ["a"])
    }

    @Test func bulkMoveChangesEveryTicketsProject() async throws {
        let app = try model()
        let a = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let b = try await app.store.createProject(name: "B", ticketPrefix: "ARC")
        let task = try await app.store.createTicket(NewTicket(title: "task", projectId: a.id))
        let sub = try await app.store.createTicket(NewTicket(title: "sub", parentId: task.id))

        await app.move([sub.id, task.id], toProject: b.id)
        #expect(app.pendingMove == nil)
        #expect(try await app.store.ticket(id: task.id).projectId == b.id)
        #expect(try await app.store.ticket(id: sub.id).projectId == b.id)
        #expect(app.toast?.message == "Moved 2 tickets")
        #expect(app.error == nil)
    }

    @Test func settingAParentAppliesToEveryTicketAndReportsCycles() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let parent = try await app.store.createTicket(NewTicket(title: "parent", projectId: project.id))
        let one = try await app.store.createTicket(NewTicket(title: "one", projectId: project.id))
        let two = try await app.store.createTicket(NewTicket(title: "two", projectId: project.id))

        await app.setParent(parent.id, for: [one.id, two.id])
        #expect(try await app.store.ticket(id: one.id).parentId == parent.id)
        #expect(try await app.store.ticket(id: two.id).parentId == parent.id)

        // The parent cannot move under its own child.
        await app.setParent(one.id, for: [parent.id])
        #expect(app.error != nil)
        #expect(try await app.store.ticket(id: parent.id).parentId == nil)

        await app.setParent(nil, for: [one.id])
        #expect(try await app.store.ticket(id: one.id).parentId == nil)
    }

    @Test func savedNavigationRestoresOnLaunch() throws {
        let defaults = UserDefaults(suiteName: "arc-nav-\(UUID().uuidString)")!
        let first = try model()
        first.persistNavigation(in: defaults)
        first.selection = .project("p1")
        first.open(ticket: "t1")
        first.open(ticket: "t2")

        let second = try model()
        second.persistNavigation(in: defaults)
        #expect(second.selection == .project("p1"))
        #expect(second.path == [.ticket("t1"), .ticket("t2")])
    }

    @Test func bulkDeleteRemovesTicketsAndClearsTicks() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let one = try await app.store.createTicket(NewTicket(title: "1", projectId: project.id))
        let two = try await app.store.createTicket(NewTicket(title: "2", projectId: project.id))
        app.toggleChecked(one.id)
        app.toggleChecked(two.id)

        await app.bulkDelete([one.id, two.id])
        #expect(app.checkedTicketIDs.isEmpty)
        #expect(try await app.store.ticketIdentifiers().isEmpty)
        #expect(app.toast?.message == "Deleted 2 tickets")
    }

    @Test func pickerAppliesToAllTargets() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let one = try await app.store.createTicket(NewTicket(title: "1", projectId: project.id))
        let two = try await app.store.createTicket(NewTicket(title: "2", projectId: project.id))
        let done = TicketStatus.allCases.firstIndex(of: .done)!
        await app.applyPick(done, for: PickerRequest(ticketIDs: [one.id, two.id], kind: .status))
        #expect(try await app.store.ticket(id: two.id).status == .done)
        let urgent = TicketPriority.menuOrder.firstIndex(of: .urgent)!
        await app.applyPick(urgent, for: PickerRequest(ticketIDs: [one.id], kind: .priority))
        #expect(try await app.store.ticket(id: one.id).priority == .urgent)
    }

    @Test func explicitNavigationAcceptsLegacyAndLocalTempReferences() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let arc = try await app.store.createTicket(NewTicket(title: "Legacy ARC", projectId: project.id))
        let imported = try await app.store.createTicket(NewTicket(title: "Imported", projectId: project.id))
        let importedTemp = try await app.store.createTicket(NewTicket(title: "Imported TEMP", projectId: project.id))
        try await app.store.write { db in
            try db.execute(
                sql: "UPDATE ticket SET prefix = 'FIC', number = 7, external_id = 'test:fic' WHERE id = ?",
                arguments: [imported.id])
            try db.execute(
                sql: "UPDATE ticket SET prefix = 'TEMP', number = 7, external_id = 'test:temp' WHERE id = ?",
                arguments: [importedTemp.id])
        }
        try await enroll(app.store)
        let temporary = try await app.store.createTicket(NewTicket(title: "Offline", projectId: project.id))

        for (reference, id) in [
            ("1", arc.id), ("fic-7", imported.id), ("temp-7", importedTemp.id), ("temp-1", temporary.id),
        ] {
            await app.open(ticketIdentifier: reference)
            #expect(app.path.last == .ticket(id))
        }
        try await app.store.promoteTicket(id: temporary.id, toArcNumber: 42)
        app.goBack()
        await app.open(ticketIdentifier: "temp-1")
        #expect(app.path.last == .ticket(temporary.id))
        #expect(app.error == nil)
    }

    @Test func qualifiedTempNavigationFailsClosedAndUUIDLinksStillOpenBothTickets() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        try await enroll(app.store)
        let local = try await app.store.createTicket(NewTicket(title: "Local", projectId: project.id))
        let imported = UUID().uuidString
        try await app.store.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at, external_id)
                    VALUES (?, 'TEMP', 1, ?, 'Imported', 'todo', 0, 0, 1, 1, 'linear:issue:fixture')
                    """, arguments: [imported, project.id])
        }
        await app.reload()
        for id in [local.id, imported] {
            let markdown = try #require(MarkdownLinker.ticketMarkdownLink(id: id))
            let blocks = MarkdownLinker.link(MarkdownParser.parse(markdown), tickets: app.markdownTickets)
            guard case .paragraph(let text) = try #require(blocks.first) else {
                Issue.record("Expected a paragraph with the UUID link")
                return
            }
            #expect(String(text.characters) == "TEMP-1")
            let url = try #require(text.link)
            let destination = try #require(MarkdownLinker.ticketDestination(from: url))
            await app.open(ticketLink: destination)
            #expect(app.path.last == .ticket(id))
        }
        await app.open(ticketIdentifier: "lOcAl:TeMp-1")
        #expect(app.path.last == .ticket(local.id))
        await app.open(ticketIdentifier: "LiNeAr:tEmP-1")
        #expect(app.path.last == .ticket(imported))
        let before = app.path
        await app.open(ticketIdentifier: "temp-1")
        #expect(app.path == before)
        #expect(app.error?.message.contains("local:TEMP-1 or linear:TEMP-1") == true)
        try await app.store.deleteTicket(id: local.id)
        app.error = nil
        await app.open(ticketIdentifier: "TEMP-1")
        #expect(app.path == before)
        #expect(app.error?.message.contains("local:TEMP-1 or linear:TEMP-1") == true)
        await app.open(ticketIdentifier: "local:temp-1")
        #expect(app.error?.message == "Ticket local:TEMP-1 not found.")
    }

    @Test func copiedMarkdownLinkSurvivesPromotionAndNeverRoutesToAnotherDevicesAlias() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let source = try await app.store.createTicket(NewTicket(title: "Source", projectId: project.id))
        try await enroll(app.store)
        let target = try await app.store.createTicket(NewTicket(title: "Offline", projectId: project.id))
        app.open(ticket: target.id)
        let pasteboard = RecordingPasteboard()
        await app.copyTicketMarkdownLink(to: pasteboard.textPasteboard)
        let markdown = try #require(pasteboard.string)
        #expect(!markdown.contains("TEMP-1"))
        try await app.store.updateTicket(id: source.id, TicketPatch(description: markdown))

        var originalURL: URL?
        for identifier in ["TEMP-1", "ARC-42"] {
            if identifier == "ARC-42" { try await app.store.promoteTicket(id: target.id, toArcNumber: 42) }
            await app.reload()
            let stored = try await app.store.ticket(id: source.id)
            #expect(stored.description == markdown)
            let blocks = MarkdownLinker.link(MarkdownParser.parse(stored.description), tickets: app.markdownTickets)
            guard case .paragraph(let text) = try #require(blocks.first) else {
                Issue.record("Expected a paragraph with the copied link")
                return
            }
            #expect(String(text.characters) == identifier)
            let url = try #require(text.link)
            if let originalURL { #expect(url == originalURL) } else { originalURL = url }
            let destination = try #require(MarkdownLinker.ticketDestination(from: url))
            #expect(destination == .id(target.id))
            app.open(ticket: source.id)
            await app.open(ticketLink: destination)
            #expect(app.path.last == .ticket(target.id))
        }

        let otherApp = try model()
        let otherProject = try await otherApp.store.createProject(name: "B", ticketPrefix: "ARC")
        try await enroll(otherApp.store)
        let otherTarget = try await otherApp.store.createTicket(
            NewTicket(title: "Unrelated", projectId: otherProject.id))
        #expect(otherTarget.identifier == "TEMP-1")
        let url = try #require(originalURL)
        let destination = try #require(MarkdownLinker.ticketDestination(from: url))
        await otherApp.open(ticketLink: destination)
        #expect(otherApp.path.isEmpty)
        #expect(otherApp.error != nil)
    }

    @Test func markdownImageResolverUsesAttachmentIdentityAndBlocksUnmatchedLocalFilesWhenEnrolled() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "Images", ticketPrefix: "ARC")
        let ticket = try await app.store.createTicket(NewTicket(title: "Paste", projectId: project.id))
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        let attachment = try await app.store.addFile(ticketId: ticket.id, data: bytes, filename: "pasted.png")
        let stable = try #require(attachment.referenceURL?.absoluteString)
        let local = try #require(app.store.fileURL(for: attachment)).absoluteString
        let resolve = app.markdownAttachmentResolver
        #expect(await resolve(local) == nil, "Unenrolled Markdown keeps its existing local loader")
        try await enroll(app.store)
        #expect(await resolve(stable) == .loaded(bytes))
        #expect(await resolve(local) == .unavailable)
        #expect(await resolve("https://example.invalid/external.png") == nil)
        try await app.store.removeAttachment(id: attachment.id)
        #expect(await resolve(stable) == .unavailable)
    }

    private func enroll(_ store: ArcStore) async throws {
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [UUID().uuidString])
        }
    }

    @Test func copiesTheOpenTicketIdentifierInsteadOfTheListCursor() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A", ticketPrefix: "ARC")
        let selected = try await app.store.createTicket(NewTicket(title: "Selected", projectId: project.id))
        let open = try await app.store.createTicket(NewTicket(title: "Open", projectId: project.id))
        let pasteboard = RecordingPasteboard()

        app.selectedTicketID = selected.id
        app.open(ticket: open.id)
        await app.copyTicketIdentifier(to: pasteboard.textPasteboard)

        #expect(pasteboard.string == open.identifier)
        #expect(app.toast?.message == "Copied \(open.identifier)")
    }
}
