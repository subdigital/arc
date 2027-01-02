import ArcCore
import ArcMarkdown
import ArcSync
import Foundation
import Observation

/// What the sidebar has selected.
package enum SidebarSelection: Hashable, Sendable {
    case allTasks
    case waitingOnMe
    case parents
    case milestones
    case project(String)
    case savedFilter(String)

    package var scope: Scope? {
        switch self {
        case .allTasks: .allTasks
        case .waitingOnMe: .waitingOnMe
        case .parents, .milestones: nil
        case .project(let id): .project(id)
        case .savedFilter(let id): .savedFilter(id)
        }
    }
}

/// Pushed onto the content `NavigationStack`.
package enum Route: Hashable, Sendable {
    case ticket(String)
    case children(String)
    case milestone(String)
}

/// Which ticket property picker the keyboard asked for (S / P).
package struct PickerRequest: Equatable, Identifiable {
    package enum Kind { case status, priority }
    package var ticketIDs: [String]
    package var kind: Kind

    package var id: String { "\(ticketIDs.joined(separator: ","))-\(kind)" }

    package init(ticketIDs: [String], kind: Kind) {
        self.ticketIDs = ticketIDs
        self.kind = kind
    }
}

/// A place in the app's navigation history.
package struct NavigationState: Equatable {
    package var selection: SidebarSelection
    package var path: [Route]

    package init(selection: SidebarSelection, path: [Route]) {
        self.selection = selection
        self.path = path
    }
}

@MainActor
@Observable
package final class AppModel {
    package let store: ArcStore
    package let feed: ChangeFeed
    package let trackerSync: TrackerSyncSession?
    package let settingsStore: ViewSettingsStore
    package let ticketDraftStore: TicketDraftStore
    package let savedFilterStore: SavedFilterStore
    /// Identifies this window. `"main"` is the original window and keeps the pre-multi-window storage keys.
    package let windowID: String

    package var selection: SidebarSelection = .allTasks {
        didSet {
            if selection != oldValue {
                path = []
                checkedTicketIDs = []
            }
            recordNavigation()
        }
    }
    package var path: [Route] = [] {
        didSet { recordNavigation() }
    }

    // MARK: Navigation history (Back / Forward)

    @ObservationIgnored private var history = [NavigationState(selection: .allTasks, path: [])]
    @ObservationIgnored private var historyIndex = 0
    @ObservationIgnored private var isRestoringHistory = false
    package private(set) var canGoBack = false
    package private(set) var canGoForward = false

    /// When set, the current place is saved here so a relaunch (e.g. the dev watch script) lands on the same screen.
    @ObservationIgnored package var navigationDefaults: UserDefaults?

    /// Restores the saved place, then keeps saving it; call once at launch.
    package func persistNavigation(in defaults: UserDefaults = .standard) {
        let selectionKey = navigationKey("selection")
        let pathKey = navigationKey("path")
        if let saved = defaults.string(forKey: selectionKey) {
            switch saved {
            case "all": selection = .allTasks
            case "waiting-on-me": selection = .waitingOnMe
            case "parents", "epics": selection = .parents
            case "milestones": selection = .milestones
            default:
                if saved.hasPrefix("project:") {
                    selection = .project(String(saved.dropFirst(8)))
                } else if saved.hasPrefix("saved-filter:") {
                    let id = String(saved.dropFirst(13))
                    if savedFilters.contains(where: { $0.id == id }) { selection = .savedFilter(id) }
                }
            }
            path = (defaults.stringArray(forKey: pathKey) ?? []).compactMap { entry in
                if entry.hasPrefix("ticket:") { return .ticket(String(entry.dropFirst(7))) }
                if entry.hasPrefix("children:") { return .children(String(entry.dropFirst(9))) }
                if entry.hasPrefix("milestone:") { return .milestone(String(entry.dropFirst(10))) }
                if entry.hasPrefix("epic:") { return .children(String(entry.dropFirst(5))) }
                return nil
            }
        }
        navigationDefaults = defaults
    }

    private func navigationKey(_ name: String) -> String {
        windowID == AppModel.mainWindowID ? "navigation.\(name)" : "navigation.\(windowID).\(name)"
    }

    private func saveNavigation() {
        guard let defaults = navigationDefaults else { return }
        let saved: String =
            switch selection {
            case .allTasks: "all"
            case .waitingOnMe: "waiting-on-me"
            case .parents: "parents"
            case .milestones: "milestones"
            case .project(let id): "project:\(id)"
            case .savedFilter(let id): "saved-filter:\(id)"
            }
        defaults.set(saved, forKey: navigationKey("selection"))
        defaults.set(
            path.map { route in
                switch route {
                case .ticket(let id): "ticket:\(id)"
                case .children(let id): "children:\(id)"
                case .milestone(let id): "milestone:\(id)"
                }
            }, forKey: navigationKey("path"))
    }

    private func recordNavigation() {
        saveNavigation()
        guard !isRestoringHistory else { return }
        let state = NavigationState(selection: selection, path: path)
        guard state != history[historyIndex] else { return }
        history.removeSubrange((historyIndex + 1)...)
        history.append(state)
        if history.count > 200 { history.removeFirst() }
        historyIndex = history.count - 1
        updateHistoryFlags()
    }

    private func updateHistoryFlags() {
        canGoBack = historyIndex > 0
        canGoForward = historyIndex < history.count - 1
    }

    package func navigateBack() { restore(historyIndex - 1) }
    package func navigateForward() { restore(historyIndex + 1) }

    private func restore(_ index: Int) {
        guard history.indices.contains(index) else { return }
        historyIndex = index
        isRestoringHistory = true
        selection = history[index].selection
        path = history[index].path
        isRestoringHistory = false
        updateHistoryFlags()
    }

    package private(set) var projects: [Project] = []
    /// Project ID → the prefix its new tickets get.
    package private(set) var ticketPrefixes: [String: String] = [:]
    package private(set) var archivedProjects: [Project] = []
    package private(set) var markdownTickets = MarkdownTicketIndex()
    package private(set) var hasLoaded = false
    /// Tickets the "Set Parent" picker is choosing a parent for.
    package var parentPicking: [String]?

    package var ticketIDForCopy: String? {
        switch path.last {
        case .ticket(let id), .children(let id): id
        case .milestone: nil
        case nil: selectedTicketID
        }
    }

    package var openTicketID: String? {
        guard case .ticket(let id) = path.last else { return nil }
        return id
    }

    package var creation: CreationRequest?
    /// The sidebar's "Saved Filters". Kept in `savedFilterStore`, so every window shows the same ones.
    package private(set) var savedFilters: [SavedFilter] = []
    package var projectEditor: ProjectEditorRequest?
    package var error: PresentedError?
    package var picker: PickerRequest?
    /// Set by ⌘L: opens the label picker on the open ticket page.
    package var showingLabelPicker = false
    /// The ticket the keyboard (or a click) last targeted in a list or board.
    package var selectedTicketID: String?
    package var pendingDeletionIDs: [String] = []
    /// Convenience for the single-ticket call sites.
    package var pendingDeletion: String? {
        get { pendingDeletionIDs.count == 1 ? pendingDeletionIDs.first : nil }
        set { pendingDeletionIDs = newValue.map { [$0] } ?? [] }
    }
    /// Rows ticked for bulk actions (the cursor is `selectedTicketID`).
    package var checkedTicketIDs: Set<String> = []
    @ObservationIgnored package var selectionAnchor: String?
    package var showingShortcuts = false
    package var showingSearch = false
    package private(set) var toast: Toast?
    /// A project move waiting for the user to choose whether the ticket gets a new key.
    package var pendingMove: PendingMove?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// Bumped to ask the visible ticket list to toggle between list and board.
    package private(set) var layoutToggleRequests = 0

    package static let mainWindowID = "main"

    package init(
        store: ArcStore,
        trackerSync: TrackerSyncSession? = nil,
        settingsStore: ViewSettingsStore = ViewSettingsStore(),
        ticketDraftStore: TicketDraftStore = TicketDraftStore(),
        savedFilterStore: SavedFilterStore = SavedFilterStore(),
        feed: ChangeFeed? = nil,
        windowID: String = AppModel.mainWindowID
    ) {
        self.store = store
        self.trackerSync = trackerSync
        self.settingsStore = settingsStore
        self.ticketDraftStore = ticketDraftStore
        self.savedFilterStore = savedFilterStore
        self.savedFilters = savedFilterStore.load()
        self.feed = feed ?? ChangeFeed(store: store)
        self.windowID = windowID
    }

    /// A model for another window: it shares the database, change feed and sync session (so edits show up in
    /// every window), but has its own selection, navigation history, pickers and, via `settingsStore`, view settings.
    package func makeWindowModel(windowID: String, settingsStore: ViewSettingsStore) -> AppModel {
        AppModel(
            store: store, trackerSync: trackerSync, settingsStore: settingsStore,
            ticketDraftStore: ticketDraftStore, savedFilterStore: savedFilterStore, feed: feed, windowID: windowID)
    }

    package func start() {
        trackerSync?.start()
        feed.start()
    }

    /// Shows a short confirmation in the corner of the window.
    /// With `ticketID`, tapping the toast opens that ticket.
    package func showToast(_ message: String, ticketID: String? = nil) {
        let toast = Toast(message: message, ticketID: ticketID)
        self.toast = toast
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(ticketID == nil ? 2.5 : 5))
            guard !Task.isCancelled else { return }
            if self.toast?.id == toast.id { self.toast = nil }
        }
    }

    package func requestLayoutToggle() { layoutToggleRequests += 1 }

    // MARK: Loading

    package func reload() async {
        do {
            let allProjects = try await store.projects(includeArchived: true)
            ticketPrefixes = try await store.ticketPrefixes()
            projects = allProjects.filter { !$0.isArchived }
            archivedProjects = allProjects.filter(\.isArchived)
            let references = try await store.ticketReferenceIndex()
            markdownTickets = MarkdownTicketIndex(
                idsByIdentifier: references.idsByIdentifier, identifiersByID: references.identifiersByID)
            savedFilters = savedFilterStore.load()
            hasLoaded = true

            if case .savedFilter(let id) = selection, !savedFilters.contains(where: { $0.id == id }) {
                selection = .allTasks
            }
            // A selected project that was deleted or archived elsewhere falls back to All Tasks.
            if case .project(let id) = selection, !projects.contains(where: { $0.id == id }) {
                selection = .allTasks
            }
        } catch {
            present(error)
        }
    }

    // MARK: Saved filters

    package func savedFilter(id: String) -> SavedFilter? { savedFilters.first { $0.id == id } }

    /// Saves the filters set on a list under a name, and shows the new saved filter.
    @discardableResult
    package func saveFilter(named name: String, from settings: ViewSettings, scope: Scope) -> SavedFilter? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var projectID: String?
        if case .project(let id) = scope { projectID = id }
        let filter = SavedFilter(name: trimmed, settings: settings, projectID: projectID)
        savedFilters = savedFilterStore.load() + [filter]
        savedFilterStore.save(savedFilters)
        selection = .savedFilter(filter.id)
        return filter
    }

    /// Stores the criteria of a saved filter after its filter bar changed them.
    package func updateSavedFilter(id: String, from settings: ViewSettings) {
        var all = savedFilterStore.load()
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].update(from: settings)
        guard all != savedFilters else { return }
        savedFilterStore.save(all)
        savedFilters = all
    }

    package func deleteSavedFilter(id: String) {
        let remaining = savedFilterStore.load().filter { $0.id != id }
        savedFilterStore.save(remaining)
        savedFilters = remaining
        if selection == .savedFilter(id) { selection = .allTasks }
    }

    /// The form for a new ticket created from the current sidebar selection: a project or saved filter
    /// passes its project, labels, status and priority on to the ticket.
    package func newTicketRequest(parentID: String? = nil) -> CreationRequest {
        switch selection {
        case .project(let id): CreationRequest(projectID: id, parentID: parentID)
        case .savedFilter(let id):
            savedFilter(id: id).map { CreationRequest(filter: $0, parentID: parentID) }
                ?? CreationRequest(parentID: parentID)
        case .allTasks, .waitingOnMe, .parents, .milestones: CreationRequest(parentID: parentID)
        }
    }

    package func project(id: String) -> Project? {
        projects.first { $0.id == id } ?? archivedProjects.first { $0.id == id }
    }

    // MARK: Navigation

    package func open(ticket id: String) {
        if path.last != .ticket(id) { path.append(.ticket(id)) }
    }

    package func open(ticketIdentifier identifier: String) async {
        do {
            let ticket = try await store.resolveTicket(identifier)
            open(ticket: ticket.id)
        } catch {
            present(error)
        }
    }

    package func open(ticketLink destination: MarkdownLinker.TicketDestination) async {
        switch destination {
        case .id(let id):
            if let ticket = await perform({ try await store.ticket(id: id) }) { open(ticket: ticket.id) }
        case .reference(let identifier):
            await open(ticketIdentifier: identifier)
        }
    }

    package func goBack() {
        if !path.isEmpty { path.removeLast() }
    }

    // MARK: Errors

    package func present(_ error: Error) {
        let message = (error as? ArcError)?.message ?? error.localizedDescription
        self.error = PresentedError(message: message)
    }

    /// Runs a store operation and reports failure in an alert instead of throwing.
    @discardableResult
    package func perform<T>(_ operation: () async throws -> T) async -> T? {
        do {
            return try await operation()
        } catch {
            present(error)
            return nil
        }
    }

    // MARK: Common ticket actions (shared by list, board, context menus and keyboard)

    package func setStatus(_ status: TicketStatus, for id: String) async {
        await perform { try await store.updateTicket(id: id, TicketPatch(status: status)) }
    }

    package func setPriority(_ priority: TicketPriority, for id: String) async {
        await perform { try await store.updateTicket(id: id, TicketPatch(priority: priority)) }
    }

    /// Closed tickets cannot wait on anyone; marking one reports that instead of changing it.
    package func setWaitingOn(_ waitingOn: WaitingOn?, for ids: [String]) async {
        await bulkUpdate(ids, TicketPatch(waitingOn: .set(waitingOn)), done: "Updated")
    }

    package func setParent(_ parentID: String?, for ids: [String]) async {
        await bulkUpdate(ids, TicketPatch(parentId: .set(parentID)), done: "Updated")
    }

    /// Moves a ticket to another project. When that would give it a new key (`ARC-4` → `GIFT-1`), asks first,
    /// because links, commits and notes elsewhere may use the old one.
    package func move(_ id: String, toProject projectID: String) async {
        await move([id], toProject: projectID, showsToast: false)
    }

    /// Moves tickets to another project, asking once when any of them would get a new key. Tickets already in the
    /// project are left alone.
    package func move(_ ids: [String], toProject projectID: String, showsToast: Bool = true) async {
        var tickets: [Ticket] = []
        var renumbered: [(old: String, new: String)] = []
        do {
            for id in ids {
                let ticket = try await store.ticket(id: id)
                if ticket.projectId != projectID { tickets.append(ticket) }
            }
            // Selections are unordered; number the tickets in the order of their current keys.
            tickets.sort { $0.identifier.localizedStandardCompare($1.identifier) == .orderedAscending }
            for ticket in tickets {
                if let new = try await store.previewRenumber(ticketId: ticket.id, toProject: projectID) {
                    renumbered.append((ticket.identifier, new))
                }
            }
        } catch {
            // Usually no numbers are available for the destination prefix: block the move and say why.
            await perform { throw error }
            return
        }
        guard !tickets.isEmpty else { return }
        let ticketIDs = tickets.map(\.id)
        guard let first = renumbered.first, let project = projects.first(where: { $0.id == projectID }) else {
            await applyMove(ticketIDs, toProject: projectID, renumber: false, showsToast: showsToast)
            return
        }
        pendingMove = PendingMove(
            ticketIDs: ticketIDs, projectID: projectID, projectName: project.name, renumberCount: renumbered.count,
            oldIdentifier: first.old, newIdentifier: first.new, showsToast: showsToast)
    }

    /// Carries out the move the prompt asked about. Takes the move itself because the prompt clears `pendingMove`
    /// as it closes, before its button's task runs.
    package func confirm(_ move: PendingMove, renumber: Bool) async {
        pendingMove = nil
        await applyMove(
            move.ticketIDs, toProject: move.projectID, renumber: renumber, showsToast: move.showsToast)
    }

    private func applyMove(_ ids: [String], toProject projectID: String, renumber: Bool, showsToast: Bool) async {
        await bulkUpdate(
            ids, TicketPatch(projectId: projectID, renumberOnMove: renumber), done: showsToast ? "Moved" : nil)
    }

    package func delete(ticket id: String) async {
        checkedTicketIDs.remove(id)
        if await perform({ try await store.deleteTicket(id: id) }) != nil {
            path.removeAll { $0 == .ticket(id) }
            if selectedTicketID == id { selectedTicketID = nil }
        }
    }

    // MARK: Multi-select

    package func toggleChecked(_ id: String) {
        if checkedTicketIDs.contains(id) { checkedTicketIDs.remove(id) } else { checkedTicketIDs.insert(id) }
        selectionAnchor = id
    }

    /// Ticks every row between the anchor and `id` (inclusive), in display order.
    package func checkRange(to id: String, order: [String]) {
        guard let anchor = selectionAnchor ?? selectedTicketID,
            let from = order.firstIndex(of: anchor), let to = order.firstIndex(of: id)
        else { return toggleChecked(id) }
        checkedTicketIDs.formUnion(order[min(from, to)...max(from, to)])
        selectionAnchor = anchor
    }

    /// The tickets an action should apply to: the ticked rows, or else the cursor row.
    package var actionTargets: [String] {
        if !checkedTicketIDs.isEmpty { return Array(checkedTicketIDs) }
        return selectedTicketID.map { [$0] } ?? []
    }

    /// The tickets a row action on `id` should affect: all ticked rows when `id` is one of them.
    package func selectionTargets(for id: String) -> [String] {
        checkedTicketIDs.contains(id) ? Array(checkedTicketIDs) : [id]
    }

    /// Applies `patch` to each ticket; reports how many could not be changed. `done` starts the toast; nil shows none.
    package func bulkUpdate(_ ids: [String], _ patch: TicketPatch, done: String?) async {
        var failures: [String] = []
        for id in ids {
            do {
                try await store.updateTicket(id: id, patch)
            } catch {
                failures.append((error as? ArcError)?.message ?? error.localizedDescription)
            }
        }
        let succeeded = ids.count - failures.count
        if let done, succeeded > 0 { showToast("\(done) \(succeeded) \(succeeded == 1 ? "ticket" : "tickets")") }
        if let first = failures.first {
            present(
                ArcError.invalidArgument(
                    failures.count == 1 ? first : "\(failures.count) tickets could not be changed. \(first)"))
        }
    }

    package func bulkDelete(_ ids: [String]) async {
        var deleted = 0
        for id in ids {
            if await perform({ try await store.deleteTicket(id: id) }) != nil { deleted += 1 }
            path.removeAll { $0 == .ticket(id) }
        }
        checkedTicketIDs.subtract(ids)
        if let selected = selectedTicketID, ids.contains(selected) { selectedTicketID = nil }
        if deleted > 0 { showToast("Deleted \(deleted) \(deleted == 1 ? "ticket" : "tickets")") }
    }

    /// Applies a status/priority picked from a `PickerPopover` to every ticket in the request.
    package func applyPick(_ index: Int, for request: PickerRequest) async {
        switch request.kind {
        case .status:
            guard let status = TicketStatus.allCases[safe: index] else { return }
            await bulkUpdate(request.ticketIDs, TicketPatch(status: status), done: "Updated")
        case .priority:
            guard let priority = TicketPriority.menuOrder[safe: index] else { return }
            await bulkUpdate(request.ticketIDs, TicketPatch(priority: priority), done: "Updated")
        }
    }

    /// Adds images to a ticket as files and confirms with a toast.
    package func attach(_ images: [PastedImage], to ticketID: String) async {
        var attachedCount = 0
        for image in images {
            if await perform({
                try await store.addFile(ticketId: ticketID, data: image.data, filename: image.filename)
            }) != nil {
                attachedCount += 1
            }
        }
        guard attachedCount > 0 else { return }
        showToast("Attached \(attachedCount) \(attachedCount == 1 ? "image" : "images")")
    }

    package func copyTicketIdentifier(to pasteboard: TextPasteboard = .general) async {
        guard let id = ticketIDForCopy else { return }
        guard let ticket = await perform({ try await store.ticket(id: id) }) else { return }
        copyToPasteboard(ticket.identifier, pasteboard: pasteboard)
        showToast("Copied \(ticket.identifier)")
    }

    package func copyTicketMarkdownLink(to pasteboard: TextPasteboard = .general) async {
        guard let id = ticketIDForCopy,
            let ticket = await perform({ try await store.ticket(id: id) })
        else { return }
        guard let link = MarkdownLinker.ticketMarkdownLink(id: ticket.id) else {
            present(ArcError.invalidArgument("Ticket \(ticket.identifier) does not have a UUID for a Markdown link."))
            return
        }
        copyToPasteboard(link, pasteboard: pasteboard)
        showToast("Copied Markdown link for \(ticket.identifier)")
    }

    package func copyToPasteboard(_ text: String, pasteboard: TextPasteboard = .general) {
        pasteboard.setString(text)
    }
}

package struct PresentedError: Identifiable {
    package let id = UUID()
    package let message: String

    package init(message: String) {
        self.message = message
    }
}

package struct Toast: Identifiable, Equatable {
    package let id = UUID()
    package var message: String
    /// The ticket a tap on the toast opens.
    package var ticketID: String?

    package init(message: String, ticketID: String? = nil) {
        self.message = message
        self.ticketID = ticketID
    }
}

/// A move that would give at least one ticket a new key, with the wording of the question it asks.
package struct PendingMove: Identifiable, Equatable {
    package let id = UUID()
    package var ticketIDs: [String]
    package var projectID: String
    package var projectName: String
    /// How many of the tickets would get a new key.
    package var renumberCount: Int
    /// The first ticket that would get a new key, before and after.
    package var oldIdentifier: String
    package var newIdentifier: String
    package var showsToast: Bool

    private var isSingle: Bool { ticketIDs.count == 1 }

    package var title: String {
        isSingle ? "Move to \(projectName)?" : "Move \(ticketIDs.count) tickets to \(projectName)?"
    }

    package var renumberLabel: String {
        isSingle ? "Move and Renumber as \(newIdentifier)" : "Move and Renumber"
    }

    package var keepLabel: String {
        isSingle ? "Move and Keep \(oldIdentifier)" : "Move and Keep Numbers"
    }

    package var message: String {
        let outside = "but links, commit messages and notes outside Arc won't be updated."
        if isSingle {
            return "\(oldIdentifier) would become \(newIdentifier). The old number still works in Arc, \(outside)"
        }
        let subject = renumberCount == ticketIDs.count ? "They" : "\(renumberCount) of them"
        let object = renumberCount == 1 ? "a new number:" : "new numbers, starting with"
        return "\(subject) would get \(object) \(oldIdentifier) as \(newIdentifier). "
            + "Old numbers still work in Arc, \(outside)"
    }
}

package struct CreationRequest: Identifiable {
    package let id = UUID()
    package var projectID: String?
    package var parentID: String?
    package var status: TicketStatus = .todo
    package var priority: TicketPriority = .none
    /// Labels the new ticket starts with (ids), inherited from a saved filter.
    package var labelIDs: [String] = []
    /// Set when the form was reopened by "Create more": the toggle starts on.
    package var createMore = false

    package init(
        projectID: String? = nil, parentID: String? = nil, status: TicketStatus = .todo,
        priority: TicketPriority = .none, labelIDs: [String] = [], createMore: Bool = false
    ) {
        self.labelIDs = labelIDs
        self.projectID = projectID
        self.parentID = parentID
        self.status = status
        self.priority = priority
        self.createMore = createMore
    }

    /// A ticket created while a saved filter is showing inherits the filter's project, labels, status and priority.
    package init(filter: SavedFilter, parentID: String? = nil) {
        let defaults = filter.creationDefaults
        self.init(
            projectID: defaults.projectID, parentID: parentID, status: defaults.status, priority: defaults.priority,
            labelIDs: defaults.labelIDs)
    }
}

package struct ProjectEditorRequest: Identifiable {
    package enum Mode {
        case create
        case rename(Project)
    }
    package let id = UUID()
    package var mode: Mode

    package init(mode: Mode) {
        self.mode = mode
    }
}
