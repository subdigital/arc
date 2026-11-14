import AppKit
import ArcCore
import Foundation
import Testing
@testable import ArcApp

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
        let project = try await app.store.createProject(name: "A")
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
        let project = try await app.store.createProject(name: "A")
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
        let a = try await app.store.createProject(name: "A")
        let b = try await app.store.createProject(name: "B")
        let task = try await app.store.createTicket(NewTicket(title: "task", projectId: a.id))
        let sub = try await app.store.createTicket(NewTicket(title: "sub", parentId: task.id))

        await app.bulkUpdate([sub.id, task.id], TicketPatch(projectId: b.id), done: "Moved")
        #expect(try await app.store.ticket(id: task.id).projectId == b.id)
        #expect(try await app.store.ticket(id: sub.id).projectId == b.id)
        #expect(app.toast?.message == "Moved 2 tickets")
        #expect(app.error == nil)
    }

    @Test func settingAParentAppliesToEveryTicketAndReportsCycles() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A")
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
        let project = try await app.store.createProject(name: "A")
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
        let project = try await app.store.createProject(name: "A")
        let one = try await app.store.createTicket(NewTicket(title: "1", projectId: project.id))
        let two = try await app.store.createTicket(NewTicket(title: "2", projectId: project.id))
        let done = TicketStatus.allCases.firstIndex(of: .done)!
        await app.applyPick(done, for: PickerRequest(ticketIDs: [one.id, two.id], kind: .status))
        #expect(try await app.store.ticket(id: two.id).status == .done)
        let urgent = TicketPriority.menuOrder.firstIndex(of: .urgent)!
        await app.applyPick(urgent, for: PickerRequest(ticketIDs: [one.id], kind: .priority))
        #expect(try await app.store.ticket(id: one.id).priority == .urgent)
    }

    @Test func copiesTheOpenTicketIdentifierInsteadOfTheListCursor() async throws {
        let app = try model()
        let project = try await app.store.createProject(name: "A")
        let selected = try await app.store.createTicket(NewTicket(title: "Selected", projectId: project.id))
        let open = try await app.store.createTicket(NewTicket(title: "Open", projectId: project.id))
        let pasteboard = NSPasteboard.withUniqueName()

        app.selectedTicketID = selected.id
        app.open(ticket: open.id)
        await app.copyTicketIdentifier(to: pasteboard)

        #expect(pasteboard.string(forType: .string) == open.identifier)
        #expect(app.toast?.message == "Copied \(open.identifier)")
    }
}
