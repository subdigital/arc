import AppKit
import ArcCore
import ArcMarkdown
import ArcSync
import ArcUI
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Always dark, whatever the system appearance is; this also covers sheets, menus and popovers.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // Launched outside a .app bundle (running the bare executable), the
        // process defaults to a background policy: no Dock icon, no key window, no keyboard focus.
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        guard !CommandLine.arguments.contains(TrackerSyncDevelopmentUI.flag),
            !CommandLine.arguments.contains(TrackerSyncProductionUI.flag),
            ProcessInfo.processInfo.environment["ARC_SYNC_PREVIEW_SESSION"] != nil
        else { return }
        Task { @concurrent in
            guard let container = try? TrackerSyncDevelopment.signedDevelopmentContainer() else { return }
            if await CloudKitZoneBootstrap(containerIdentifier: container).bootstrap() == .ready {
                await CloudKitTicketSyncPreview.startIfConfigured()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Called by the app target's main.swift (macOS/App).
@MainActor
public enum ArcAppEntryPoint {
    public static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains(TrackerSyncProductionSmoke.flag) {
            do {
                try await TrackerSyncProductionSmoke.run(arguments: arguments)
            } catch {
                let message = (error as? ArcError)?.message ?? String(describing: error)
                FileHandle.standardError.write(Data("Production smoke stopped: \(message)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if arguments.contains(TrackerSyncDevelopment.flag) {
            await TrackerSyncDevelopment.run(arguments: arguments)
            return
        }
        ArcApp.main()
    }
}

struct ArcApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// Owns what every window shares (database, change feed, sync); each window makes its own model from it.
    @State private var model: AppModel?
    @State private var startupError: String?
    @State private var showingDataSelectionWarning = false
    private var dataSelectionWarning: String?
    private var persistsNavigation = true

    init() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let model: AppModel
            if arguments.contains(TrackerSyncDevelopmentUI.flag) {
                let (store, session) = try TrackerSyncDevelopmentUI.open(arguments: arguments)
                model = AppModel(store: store, trackerSync: session)
            } else if arguments.contains(TrackerSyncProductionUI.flag)
                || arguments.contains(TrackerSyncProductionUI.prepareFlag)
            {
                let (store, session) = try TrackerSyncProductionUI.open(arguments: arguments)
                model = AppModel(store: store, trackerSync: session)
            } else {
                let launch = try TrackerSyncProductionUI.openNormal()
                model = AppModel(store: launch.store, trackerSync: launch.session)
                dataSelectionWarning = launch.warning
                _showingDataSelectionWarning = State(initialValue: launch.warning != nil)
            }
            persistsNavigation = model.trackerSync?.dataSelection?.current != .iCloud
            model.start()
            _model = State(initialValue: model)
        } catch {
            _startupError = State(initialValue: (error as? ArcError)?.message ?? error.localizedDescription)
        }
    }

    var body: some Scene {
        // The value is the window's ID: "main" for the first window, a UUID for each ⌘⇧N window.
        // SwiftUI restores every open window with its value on relaunch.
        WindowGroup("Arc", for: String.self) { $windowID in
            Group {
                if let model {
                    ArcWindow(root: model, windowID: windowID, persistsNavigation: persistsNavigation)
                        .alert("Using This Mac’s Arc Data", isPresented: $showingDataSelectionWarning) {
                            Button("OK", role: .cancel) {}
                        } message: {
                            Text(dataSelectionWarning ?? "")
                        }
                } else {
                    StartupErrorView(message: startupError ?? "Arc could not open its database.")
                }
            }
            .frame(minWidth: 820, minHeight: 480)
            .preferredColorScheme(.dark)
        } defaultValue: {
            AppModel.mainWindowID
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1180, height: 760)
        .commands { ArcCommands() }

        Settings {
            if let model {
                SettingsView().environment(model).preferredColorScheme(.dark)
            }
        }
    }
}

/// One window: its own `AppModel` (selection, history, sheets, view settings) over the shared store.
private struct ArcWindow: View {
    @State private var model: AppModel
    @State private var keyboard: AppKeyboardMonitor

    init(root: AppModel, windowID: String, persistsNavigation: Bool) {
        // The first window keeps the original view-settings key; other windows start from a copy of it.
        let settings =
            windowID == AppModel.mainWindowID ? root.settingsStore : root.settingsStore.windowLocal(id: windowID)
        let model = root.makeWindowModel(windowID: windowID, settingsStore: settings)
        if persistsNavigation { model.persistNavigation() }
        _model = State(initialValue: model)
        _keyboard = State(initialValue: AppKeyboardMonitor(app: model))
    }

    var body: some View {
        MainWindow()
            .environment(model)
            .focusedSceneValue(model)
            .background(WindowReader { keyboard.window = $0 })
            .onAppear { keyboard.install() }
            .onDisappear { keyboard.uninstall() }
            // arc://ticket/... links from other apps open the ticket here instead of a new window.
            .handlesExternalEvents(preferring: [], allowing: ["*"])
            .onOpenURL { url in
                guard let destination = MarkdownLinker.ticketDestination(from: url) else { return }
                NSApp.activate(ignoringOtherApps: true)
                Task { await model.open(ticketLink: destination) }
            }
    }
}

/// Hands the hosting `NSWindow` to `onWindow` once the view is in a window.
private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
    }
}

/// Menu commands act on the window that has focus.
private struct ArcCommands: Commands {
    @FocusedValue(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(value: UUID().uuidString) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button("New Task") {
                model?.creation = CreationRequest(projectID: nil)
            }
            .disabled(model == nil)
            Button("New Project") {
                model?.projectEditor = ProjectEditorRequest(mode: .create)
            }
            .keyboardShortcut("n")
            .disabled(model == nil)
            Divider()
            Button("Open Ticket…") {
                model?.showingSearch = true
            }
            .keyboardShortcut("o")
            .disabled(model == nil)
        }
        CommandGroup(after: .sidebar) {
            Button("Back") { model?.navigateBack() }
                .keyboardShortcut("[")
                .disabled(!(model?.canGoBack ?? false))
            Button("Forward") { model?.navigateForward() }
                .keyboardShortcut("]")
                .disabled(!(model?.canGoForward ?? false))
        }
        CommandGroup(after: .toolbar) {
            Button("Switch Between List and Board") {
                model?.requestLayoutToggle()
            }
            .keyboardShortcut("b")
            .disabled(model == nil)

            Button("Copy Ticket ID") {
                Task { await model?.copyTicketIdentifier() }
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(model?.ticketIDForCopy == nil)

            Button("Add or Remove Labels…") {
                model?.showingLabelPicker = true
            }
            .keyboardShortcut("l")
            .disabled(model?.openTicketID == nil)

            Button("Copy Markdown Link") {
                Task { await model?.copyTicketMarkdownLink() }
            }
            .disabled(model?.ticketIDForCopy == nil)
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { model?.showingShortcuts = true }
                .keyboardShortcut("/", modifiers: [.command, .shift])
                .disabled(model == nil)
        }
    }
}

private struct StartupErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Text("Arc can't open its database").font(.system(size: 15, weight: .semibold))
            Text(message).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bgContent)
    }
}
