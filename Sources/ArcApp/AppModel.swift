import AppKit
import ArcCore
import ArcMarkdown
import Foundation
import Observation

/// What the sidebar has selected.
enum SidebarSelection: Hashable, Sendable {
    case allTasks
    case parents
    case project(String)

    var scope: Scope? {
        switch self {
        case .allTasks: .allTasks
        case .parents: nil
        case .project(let id): .project(id)
        }
    }
}

/// Pushed onto the content `NavigationStack`.
enum Route: Hashable, Sendable {
    case ticket(String)
    case children(String)
}

/// Which ticket property picker the keyboard asked for (S / P).
struct PickerRequest: Equatable, Identifiable {
    enum Kind { case status, priority }
    var ticketIDs: [String]
    var kind: Kind

    var id: String { "\(ticketIDs.joined(separator: ","))-\(kind)" }
}

/// A place in the app's navigation history.
struct NavigationState: Equatable {
    var selection: SidebarSelection
    var path: [Route]
}

@MainActor
@Observable
final class AppModel {
    let store: ArcStore
    let feed: ChangeFeed
    let trackerSync: TrackerSyncSession?
    let settingsStore: ViewSettingsStore
    let ticketDraftStore: TicketDraftStore

    var selection: SidebarSelection = .allTasks {
        didSet {
            if selection != oldValue { path = []; checkedTicketIDs = [] }
            recordNavigation()
        }
    }
    var path: [Route] = [] {
        didSet { recordNavigation() }
    }

    // MARK: Navigation history (Back / Forward)

    @ObservationIgnored private var history = [NavigationState(selection: .allTasks, path: [])]
    @ObservationIgnored private var historyIndex = 0
    @ObservationIgnored private var isRestoringHistory = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false

    /// When set, the current place is saved here so a relaunch (e.g. the dev watch script) lands on the same screen.
    @ObservationIgnored var navigationDefaults: UserDefaults?

    /// Restores the saved place, then keeps saving it; call once at launch.
    func persistNavigation(in defaults: UserDefaults = .standard) {
        if let saved = defaults.string(forKey: "navigation.selection") {
            switch saved {
            case "all": selection = .allTasks
            case "parents", "epics": selection = .parents
            default: if saved.hasPrefix("project:") { selection = .project(String(saved.dropFirst(8))) }
            }
            path = (defaults.stringArray(forKey: "navigation.path") ?? []).compactMap { entry in
                if entry.hasPrefix("ticket:") { return .ticket(String(entry.dropFirst(7))) }
                if entry.hasPrefix("children:") { return .children(String(entry.dropFirst(9))) }
                if entry.hasPrefix("epic:") { return .children(String(entry.dropFirst(5))) }
                return nil
            }
        }
        navigationDefaults = defaults
    }

    private func saveNavigation() {
        guard let defaults = navigationDefaults else { return }
        let saved: String = switch selection {
        case .allTasks: "all"
        case .parents: "parents"
        case .project(let id): "project:\(id)"
        }
        defaults.set(saved, forKey: "navigation.selection")
        defaults.set(path.map { route in
            switch route {
            case .ticket(let id): "ticket:\(id)"
            case .children(let id): "children:\(id)"
            }
        }, forKey: "navigation.path")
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

    func navigateBack() { restore(historyIndex - 1) }
    func navigateForward() { restore(historyIndex + 1) }

    private func restore(_ index: Int) {
        guard history.indices.contains(index) else { return }
        historyIndex = index
        isRestoringHistory = true
        selection = history[index].selection
        path = history[index].path
        isRestoringHistory = false
        updateHistoryFlags()
    }

    private(set) var projects: [Project] = []
    private(set) var archivedProjects: [Project] = []
    private(set) var markdownTickets = MarkdownTicketIndex()
    private(set) var hasLoaded = false
    /// Tickets the "Set Parent" picker is choosing a parent for.
    var parentPicking: [String]?

    var ticketIDForCopy: String? {
        switch path.last {
        case .ticket(let id), .children(let id): id
        case nil: selectedTicketID
        }
    }

    private var openTicketID: String? {
        guard case .ticket(let id) = path.last else { return nil }
        return id
    }

    var creation: CreationRequest?
    var projectEditor: ProjectEditorRequest?
    var error: PresentedError?
    var picker: PickerRequest?
    /// The ticket the keyboard (or a click) last targeted in a list or board.
    var selectedTicketID: String?
    var pendingDeletionIDs: [String] = []
    /// Convenience for the single-ticket call sites.
    var pendingDeletion: String? {
        get { pendingDeletionIDs.count == 1 ? pendingDeletionIDs.first : nil }
        set { pendingDeletionIDs = newValue.map { [$0] } ?? [] }
    }
    /// Rows ticked for bulk actions (the cursor is `selectedTicketID`).
    var checkedTicketIDs: Set<String> = []
    @ObservationIgnored var selectionAnchor: String?
    var showingShortcuts = false
    private(set) var toast: Toast?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var mouseMonitor: Any?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// Bumped to ask the visible ticket list to toggle between list and board.
    private(set) var layoutToggleRequests = 0

    init(
        store: ArcStore,
        trackerSync: TrackerSyncSession? = nil,
        settingsStore: ViewSettingsStore = ViewSettingsStore(),
        ticketDraftStore: TicketDraftStore = TicketDraftStore()
    ) {
        self.store = store
        self.trackerSync = trackerSync
        self.settingsStore = settingsStore
        self.ticketDraftStore = ticketDraftStore
        self.feed = ChangeFeed(store: store)
    }

    func start() {
        trackerSync?.start()
        feed.start()
        installKeyMonitor()
    }

    /// Window-level shortcuts that must work whatever has keyboard focus (and never beep):
    /// C, ?, Esc (leave a ticket page), Delete (delete targets), and browser-style Back/Forward on ⌘← / ⌘→.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let event = event // delivered on the main thread
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
            nonisolated(unsafe) let event = event
            let consumed = MainActor.assumeIsolated { self?.handleMouse(event) ?? false }
            return consumed ? nil : event
        }
    }

    /// Mouse side buttons: 3 is Back and 4 is Forward, as in browsers.
    private func handleMouse(_ event: NSEvent) -> Bool {
        guard NSApp.keyWindow?.attachedSheet == nil, creation == nil, projectEditor == nil else { return false }
        switch event.buttonNumber {
        case 3: navigateBack(); return true
        case 4: navigateForward(); return true
        default: return false
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil,
              window.firstResponder as? NSText == nil, !showingShortcuts, creation == nil, projectEditor == nil
        else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.keyCode {
            case 9: // ⌘V adds pasted images to an open ticket when no text control has focus.
                guard let ticketID = openTicketID else { return false }
                let images = PastedImages.read()
                guard !images.isEmpty else { return false }
                Task { await attach(images, to: ticketID) }
                return true
            case 123: navigateBack(); return true      // ⌘←
            case 124: navigateForward(); return true   // ⌘→
            default: return false
            }
        }
        if flags.isEmpty {
            switch event.keyCode {
            case 53 where !path.isEmpty:  // Esc leaves the ticket page
                goBack()
                return true
            case 51 where path.isEmpty && selection != .parents, 117 where path.isEmpty && selection != .parents:  // Delete / Backspace
                let targets = actionTargets
                guard !targets.isEmpty else { return false }
                pendingDeletionIDs = targets
                return true
            default: break
            }
        }
        guard flags.subtracting(.shift).isEmpty, let characters = event.characters else { return false }
        switch characters {
        case "c" where flags.isEmpty:
            var projectID: String?
            if case .project(let id) = selection { projectID = id }
            creation = CreationRequest(projectID: projectID)
            return true
        case "?":
            showingShortcuts = true
            return true
        default:
            return false
        }
    }

    /// Shows a short confirmation in the corner of the window.
    func showToast(_ message: String) {
        let toast = Toast(message: message)
        self.toast = toast
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            if self.toast?.id == toast.id { self.toast = nil }
        }
    }

    func requestLayoutToggle() { layoutToggleRequests += 1 }

    // MARK: Loading

    func reload() async {
        do {
            let allProjects = try await store.projects(includeArchived: true)
            projects = allProjects.filter { !$0.isArchived }
            archivedProjects = allProjects.filter(\.isArchived)
            let references = try await store.ticketReferenceIndex()
            markdownTickets = MarkdownTicketIndex(idsByIdentifier: references.idsByIdentifier, identifiersByID: references.identifiersByID)
            hasLoaded = true

            // A selected project that was deleted or archived elsewhere falls back to All Tasks.
            if case .project(let id) = selection, !projects.contains(where: { $0.id == id }) {
                selection = .allTasks
            }
        } catch {
            present(error)
        }
    }

    func project(id: String) -> Project? {
        projects.first { $0.id == id } ?? archivedProjects.first { $0.id == id }
    }

    // MARK: Navigation

    func open(ticket id: String) {
        if path.last != .ticket(id) { path.append(.ticket(id)) }
    }

    func open(ticketIdentifier identifier: String) async {
        do {
            let ticket = try await store.resolveTicket(identifier)
            open(ticket: ticket.id)
        } catch {
            present(error)
        }
    }

    func open(ticketLink destination: MarkdownLinker.TicketDestination) async {
        switch destination {
        case .id(let id):
            if let ticket = await perform({ try await store.ticket(id: id) }) { open(ticket: ticket.id) }
        case .reference(let identifier):
            await open(ticketIdentifier: identifier)
        }
    }

    func goBack() {
        if !path.isEmpty { path.removeLast() }
    }

    // MARK: Errors

    func present(_ error: Error) {
        let message = (error as? ArcError)?.message ?? error.localizedDescription
        self.error = PresentedError(message: message)
    }

    /// Runs a store operation and reports failure in an alert instead of throwing.
    @discardableResult
    func perform<T>(_ operation: () async throws -> T) async -> T? {
        do {
            return try await operation()
        } catch {
            present(error)
            return nil
        }
    }

    // MARK: Common ticket actions (shared by list, board, context menus and keyboard)

    func setStatus(_ status: TicketStatus, for id: String) async {
        await perform { try await store.updateTicket(id: id, TicketPatch(status: status)) }
    }

    func setPriority(_ priority: TicketPriority, for id: String) async {
        await perform { try await store.updateTicket(id: id, TicketPatch(priority: priority)) }
    }

    /// Closed tickets cannot wait on anyone; marking one reports that instead of changing it.
    func setWaitingOn(_ waitingOn: WaitingOn?, for ids: [String]) async {
        await bulkUpdate(ids, TicketPatch(waitingOn: .set(waitingOn)), done: "Updated")
    }

    func setParent(_ parentID: String?, for ids: [String]) async {
        await bulkUpdate(ids, TicketPatch(parentId: .set(parentID)), done: "Updated")
    }

    func move(_ id: String, toProject projectID: String) async {
        await perform { try await store.updateTicket(id: id, TicketPatch(projectId: projectID)) }
    }

    func delete(ticket id: String) async {
        checkedTicketIDs.remove(id)
        if await perform({ try await store.deleteTicket(id: id) }) != nil {
            path.removeAll { $0 == .ticket(id) }
            if selectedTicketID == id { selectedTicketID = nil }
        }
    }

    // MARK: Multi-select

    func toggleChecked(_ id: String) {
        if checkedTicketIDs.contains(id) { checkedTicketIDs.remove(id) } else { checkedTicketIDs.insert(id) }
        selectionAnchor = id
    }

    /// Ticks every row between the anchor and `id` (inclusive), in display order.
    func checkRange(to id: String, order: [String]) {
        guard let anchor = selectionAnchor ?? selectedTicketID,
              let from = order.firstIndex(of: anchor), let to = order.firstIndex(of: id)
        else { return toggleChecked(id) }
        checkedTicketIDs.formUnion(order[min(from, to)...max(from, to)])
        selectionAnchor = anchor
    }

    /// The tickets an action should apply to: the ticked rows, or else the cursor row.
    var actionTargets: [String] {
        if !checkedTicketIDs.isEmpty { return Array(checkedTicketIDs) }
        return selectedTicketID.map { [$0] } ?? []
    }

    /// The tickets a row action on `id` should affect: all ticked rows when `id` is one of them.
    func selectionTargets(for id: String) -> [String] {
        checkedTicketIDs.contains(id) ? Array(checkedTicketIDs) : [id]
    }

    /// Applies `patch` to each ticket; reports how many could not be changed.
    func bulkUpdate(_ ids: [String], _ patch: TicketPatch, done: String) async {
        var failures: [String] = []
        for id in ids {
            do {
                try await store.updateTicket(id: id, patch)
            } catch {
                failures.append((error as? ArcError)?.message ?? error.localizedDescription)
            }
        }
        let succeeded = ids.count - failures.count
        if succeeded > 0 { showToast("\(done) \(succeeded) \(succeeded == 1 ? "ticket" : "tickets")") }
        if let first = failures.first {
            present(ArcError.invalidArgument(failures.count == 1 ? first : "\(failures.count) tickets could not be changed. \(first)"))
        }
    }

    func bulkDelete(_ ids: [String]) async {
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
    func applyPick(_ index: Int, for request: PickerRequest) async {
        switch request.kind {
        case .status:
            guard let status = TicketStatus.allCases[safe: index] else { return }
            await bulkUpdate(request.ticketIDs, TicketPatch(status: status), done: "Updated")
        case .priority:
            guard let priority = TicketPriority.menuOrder[safe: index] else { return }
            await bulkUpdate(request.ticketIDs, TicketPatch(priority: priority), done: "Updated")
        }
    }

    private func attach(_ images: [PastedImage], to ticketID: String) async {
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

    func copyTicketIdentifier(to pasteboard: NSPasteboard = .general) async {
        guard let id = ticketIDForCopy else { return }
        guard let ticket = await perform({ try await store.ticket(id: id) }) else { return }
        copyToPasteboard(ticket.identifier, pasteboard: pasteboard)
        showToast("Copied \(ticket.identifier)")
    }

    func copyTicketMarkdownLink(to pasteboard: NSPasteboard = .general) async {
        guard let id = ticketIDForCopy,
              let ticket = await perform({ try await store.ticket(id: id) }) else { return }
        guard let link = MarkdownLinker.ticketMarkdownLink(id: ticket.id) else {
            present(ArcError.invalidArgument("Ticket \(ticket.identifier) does not have a UUID for a Markdown link."))
            return
        }
        copyToPasteboard(link, pasteboard: pasteboard)
        showToast("Copied Markdown link for \(ticket.identifier)")
    }

    func copyToPasteboard(_ text: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

struct PresentedError: Identifiable {
    let id = UUID()
    let message: String
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    var message: String
}

struct CreationRequest: Identifiable {
    let id = UUID()
    var projectID: String?
    var parentID: String?
    var status: TicketStatus = .todo
    var priority: TicketPriority = .none
    /// Set when the form was reopened by "Create more": the toggle starts on.
    var createMore = false
}

struct ProjectEditorRequest: Identifiable {
    enum Mode { case create, rename(Project) }
    let id = UUID()
    var mode: Mode
}
