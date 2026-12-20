import AppKit
import ArcCore
import ArcUI

/// Window-level shortcuts that must work whatever has keyboard focus (and never beep):
/// C, ?, Esc (leave a ticket page), Delete (delete targets), and browser-style Back/Forward on ⌘← / ⌘→.
@MainActor
final class AppKeyboardMonitor {
    private let app: AppModel
    /// The window this monitor serves; events for any other window belong to that window's monitor.
    weak var window: NSWindow?
    private var keyMonitor: Any?
    private var mouseMonitor: Any?

    init(app: AppModel) {
        self.app = app
    }

    func uninstall() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        keyMonitor = nil
        mouseMonitor = nil
    }

    private var isKeyWindow: Bool {
        guard let window else { return false }
        return NSApp.keyWindow === window
    }

    func install() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let event = event  // delivered on the main thread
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
        guard isKeyWindow, NSApp.keyWindow?.attachedSheet == nil, !app.showingSearch, app.creation == nil,
            app.projectEditor == nil
        else { return false }
        switch event.buttonNumber {
        case 3:
            app.navigateBack()
            return true
        case 4:
            app.navigateForward()
            return true
        default: return false
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard isKeyWindow, let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil,
            window.firstResponder as? NSText == nil, !app.showingShortcuts, !app.showingSearch, app.creation == nil,
            app.projectEditor == nil
        else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.keyCode {
            case 9:  // ⌘V adds pasted images to an open ticket when no text control has focus.
                guard let ticketID = app.openTicketID else { return false }
                let images = PastedImages.read()
                guard !images.isEmpty else { return false }
                Task { await app.attach(images, to: ticketID) }
                return true
            case 123:
                app.navigateBack()
                return true  // ⌘←
            case 124:
                app.navigateForward()
                return true  // ⌘→
            default: return false
            }
        }
        if flags.isEmpty {
            switch event.keyCode {
            case 53 where !app.path.isEmpty:  // Esc leaves the ticket page
                app.goBack()
                return true
            case 51 where app.path.isEmpty && app.selection != .parents,
                117 where app.path.isEmpty && app.selection != .parents:  // Delete / Backspace
                let targets = app.actionTargets
                guard !targets.isEmpty else { return false }
                app.pendingDeletionIDs = targets
                return true
            default: break
            }
        }
        guard flags.subtracting(.shift).isEmpty, let characters = event.characters else { return false }
        switch characters {
        case "c" where flags.isEmpty:
            var projectID: String?
            if case .project(let id) = app.selection { projectID = id }
            app.creation = CreationRequest(projectID: projectID)
            return true
        case "?":
            app.showingShortcuts = true
            return true
        default:
            return false
        }
    }
}
